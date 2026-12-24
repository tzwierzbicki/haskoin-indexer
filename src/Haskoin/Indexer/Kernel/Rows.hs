{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Kernel.Rows
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The row kernel in C, @cbits\/haskoin_indexer_rows.c@: the rows of a
-- page of an address, its transactions or its unspent outputs, merged,
-- ordered and written as JSON.
--
-- == The problem
--
-- A page has up to 200,000 rows. A row that is a value of the heap from
-- the files to the JSON made 0.8 to 3 kB of garbage, for 115 to 300 bytes
-- of JSON, and the collector took a third of the time of a page.
--
-- == The design
--
-- A t'Row' is 64 bytes of an array, which "Haskoin.Indexer.Settled.Rows"
-- fills from the files. 'mergeNewest' joins the outputs of several
-- addresses before that, 'orderRows' puts the outputs of each transaction
-- in the order of haskoin-store, and 'txRowsJson' and 'unspentRowsJson'
-- write the rows as the encoders of "Haskoin.Indexer.Web.Json" write the
-- same values. The C header says why, and what each call wants.
--
-- == The foreign calls
--
-- The calls are @unsafe@: they never wait, and each writes some thousand
-- rows at most, or 256 for the JSON (@rowsACall@), so that no
-- collection waits long for one. The merge is one call for all the
-- outputs of the question: 2,500 outputs of 100 addresses take some 50 µs.
module Haskoin.Indexer.Kernel.Rows
  ( -- * Rows
    Row (..),
    pokeRow,
    orderRows,

    -- * The outputs of several addresses
    mergeNewest,

    -- * Rows as JSON
    txRowsJson,
    OwnerTexts,
    ownerTexts,
    unspentRowsJson,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal (unsafeCreateUptoN)
import Data.ByteString.Unsafe (unsafeUseAsCString)
import Data.Vector.Storable qualified as VS
import Data.Vector.Storable.Mutable qualified as VSM
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64, Word8)
import Foreign.C.Types (CSize (..))
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Storable (Storable (..))
import Haskoin.Indexer.Files.Address.Record (Output (..))
import Haskoin.Indexer.Scan.BuildRecord (WholeId (..))
import System.IO.Unsafe (unsafePerformIO)

-- | A row of a page: a transaction of the chain, or an unspent output of
-- it. @struct haskoin_indexer_rows_row@, 64 bytes. A transaction of a
-- history has zeros for the fields of an output.
data Row = Row
  { txid :: !WholeId,
    -- | the amount in satoshis, with no mark
    amount :: !Word64,
    -- | the height of the block of the transaction
    height :: !Word32,
    -- | the index of the transaction in its block
    position :: !Word32,
    -- | the index of the output in its transaction
    index :: !Word32,
    -- | the rank of the address among those of the question
    owner :: !Word32,
    -- | the number of the transaction
    tx :: !Word32,
    -- | whether the output holds tokens
    tokens :: !Bool
  }
  deriving (Eq, Show)

instance Storable Row where
  sizeOf _ = 64
  alignment _ = 8
  peek at =
    Row
      <$> peek (castPtr at)
      <*> peekByteOff at 32
      <*> peekByteOff at 40
      <*> peekByteOff at 44
      <*> peekByteOff at 48
      <*> peekByteOff at 52
      <*> peekByteOff at 56
      <*> ((/= (0 :: Word32)) <$> peekByteOff at 60)
  poke at row = do
    poke (castPtr at) row.txid
    pokeFacts at row.amount row.height row.position row.index row.owner row.tx row.tokens

-- | Writes a row whose id is the 32 bytes at a pointer, with no value of
-- the heap for the id: the amount, the height, the position, the index,
-- the owner, the number of the transaction and whether it holds tokens.
pokeRow :: Ptr Row -> Ptr Word8 -> Word64 -> Word32 -> Word32 -> Word32 -> Word32 -> Word32 -> Bool -> IO ()
pokeRow at txid amount height position index owner tx tokens = do
  copyBytes (castPtr at) txid 32
  pokeFacts at amount height position index owner tx tokens
{-# INLINE pokeRow #-}

-- | The fields of a row after its id.
pokeFacts :: Ptr Row -> Word64 -> Word32 -> Word32 -> Word32 -> Word32 -> Word32 -> Bool -> IO ()
pokeFacts at amount height position index owner tx tokens = do
  pokeByteOff at 32 amount
  pokeByteOff at 40 height
  pokeByteOff at 44 position
  pokeByteOff at 48 index
  pokeByteOff at 52 owner
  pokeByteOff at 56 tx
  pokeByteOff at 60 (if tokens then 1 else 0 :: Word32)
{-# INLINE pokeFacts #-}

-- | Puts the outputs of each transaction, which are next to each other,
-- in the order of haskoin-store: by the bytes of their index, the least
-- significant first, so that output 256 comes before output 1.
orderRows :: VSM.IOVector Row -> IO ()
orderRows rows = VSM.unsafeWith rows $ \at -> c_order at (fromIntegral (VSM.length rows))

-- | The unspent outputs of several addresses, each newest first as the
-- address file holds them, as one list in that order, with the rank of
-- the address of each: by falling transaction number, then by rising
-- position. The list is cut once it has so many outputs and its last
-- transaction is whole.
mergeNewest :: Int -> [VU.Vector Output] -> (VU.Vector Output, VU.Vector Word32)
mergeNewest wanted lists = unsafePerformIO $ do
  mergedTxs <- VSM.unsafeNew count
  mergedPositions <- VSM.unsafeNew count
  mergedAmounts <- VSM.unsafeNew count
  owners <- VSM.unsafeNew count
  -- 4 numbers for the cursor of each list
  cursors <- VSM.unsafeNew (4 * length lists)
  done <-
    VS.unsafeWith (column (.tx)) $ \txs -> VS.unsafeWith (column (.position)) $ \positions -> VS.unsafeWith (column (.amount)) $ \amounts ->
      VS.unsafeWith starts $ \startsAt -> VSM.unsafeWith cursors $ \cursorsAt ->
        VSM.unsafeWith mergedTxs $ \txsTo -> VSM.unsafeWith mergedPositions $ \positionsTo -> VSM.unsafeWith mergedAmounts $ \amountsTo -> VSM.unsafeWith owners $ \ownersTo ->
          fromIntegral <$> c_merge txs positions amounts startsAt (fromIntegral (length lists)) (fromIntegral (max 0 wanted)) cursorsAt txsTo positionsTo amountsTo ownersTo
  let first :: (Storable a) => VSM.IOVector a -> IO (VS.Vector a)
      first = fmap (VS.unsafeTake done) . VS.unsafeFreeze
  txs <- first mergedTxs
  positions <- first mergedPositions
  amounts <- first mergedAmounts
  merged <- VU.generateM done (\at -> pure Output {tx = VS.unsafeIndex txs at, position = VS.unsafeIndex positions at, amount = VS.unsafeIndex amounts at})
  (merged,) . VS.convert <$> first owners
  where
    outputs = VU.concat lists
    count = VU.length outputs
    column :: (Storable a) => (Output -> a) -> VS.Vector a
    column field = VS.generate count (field . VU.unsafeIndex outputs)
    starts = VS.fromList (scanl (+) 0 (map (fromIntegral . VU.length) lists)) :: VS.Vector Word64

-- | Rows as the transactions of an address in JSON, each with a comma
-- before it.
txRowsJson :: VS.Vector Row -> ByteString
txRowsJson = written txBound c_txs
  where
    txBound = 128

-- | What is the same in the JSON of every unspent output of an address,
-- for each address of a question, and what ends each output.
data OwnerTexts = OwnerTexts
  { pieces :: !ByteString,
    -- | where each piece starts, two for an address, then the end
    starts :: !(VS.Vector Word32),
    -- | the most bytes of the two pieces of one address
    longest :: !Int,
    tailText :: !ByteString
  }

-- | The texts of addresses, in the order of their ranks: for each, the
-- JSON of an output up to the height of its block, and from the end of its
-- index to its amount. Then the JSON after the amount, the same for all.
ownerTexts :: [(ByteString, ByteString)] -> ByteString -> OwnerTexts
ownerTexts texts tailText =
  OwnerTexts
    { pieces = BS.concat both,
      starts = VS.fromList (scanl (+) 0 (map (fromIntegral . BS.length) both)),
      longest = maximum (0 : map (\(before, after) -> BS.length before + BS.length after) texts),
      tailText
    }
  where
    both = concatMap (\(before, after) -> [before, after]) texts

-- | Rows as unspent outputs in JSON, each with a comma before it. The
-- owner of each row must be an address of the texts.
unspentRowsJson :: OwnerTexts -> VS.Vector Row -> ByteString
unspentRowsJson texts = written (unspentBound + texts.longest + BS.length texts.tailText) $ \rows count out ->
  unsafeUseAsCString texts.pieces $ \pieces ->
    VS.unsafeWith texts.starts $ \starts ->
      unsafeUseAsCString texts.tailText $ \tailAt ->
        c_unspent rows count (castPtr pieces) starts (castPtr tailAt) (fromIntegral (BS.length texts.tailText)) out
  where
    unspentBound = 152

-- | The bytes that a writer of the kernel makes of rows, given the most
-- bytes of a row, by calls of 'rowsACall' rows.
written :: Int -> (Ptr Row -> CSize -> Ptr Word8 -> IO CSize) -> VS.Vector Row -> ByteString
written bound write rows = unsafeCreateUptoN (bound * VS.length rows) $ \out ->
  VS.unsafeWith rows $ \from ->
    let go !at !size
          | at >= VS.length rows = pure size
          | otherwise = do
              let count = min rowsACall (VS.length rows - at)
              more <- write (from `plusPtr` (64 * at)) (fromIntegral count) (out `plusPtr` size)
              go (at + count) (size + fromIntegral more)
     in go 0 0
{-# INLINE written #-}

-- | The most rows that one call writes: 5 to 15 µs of work.
rowsACall :: Int
rowsACall = 256

-- | @haskoin_indexer_rows_order@
foreign import ccall unsafe "haskoin_indexer_rows_order"
  c_order :: Ptr Row -> CSize -> IO ()

-- | @haskoin_indexer_rows_merge@
foreign import ccall unsafe "haskoin_indexer_rows_merge"
  c_merge ::
    Ptr Word32 ->
    Ptr Word32 ->
    Ptr Word64 ->
    Ptr Word64 ->
    CSize ->
    CSize ->
    Ptr Word64 ->
    Ptr Word32 ->
    Ptr Word32 ->
    Ptr Word64 ->
    Ptr Word32 ->
    IO CSize

-- | @haskoin_indexer_rows_txs@
foreign import ccall unsafe "haskoin_indexer_rows_txs"
  c_txs :: Ptr Row -> CSize -> Ptr Word8 -> IO CSize

-- | @haskoin_indexer_rows_unspent@
foreign import ccall unsafe "haskoin_indexer_rows_unspent"
  c_unspent :: Ptr Row -> CSize -> Ptr Word8 -> Ptr Word32 -> Ptr Word8 -> CSize -> Ptr Word8 -> IO CSize
