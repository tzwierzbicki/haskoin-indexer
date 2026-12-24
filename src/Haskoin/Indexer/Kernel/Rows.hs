{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE MagicHash #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE UnliftedFFITypes #-}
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
-- A t'Row' is 64 bytes of an array. 'txRows' and 'outputRows' fill the array
-- of a part of a page: they read the ids themselves, wait for those that are
-- not in memory by the rule of "Haskoin.Indexer.Cold", and find the blocks in
-- the table in memory. What they do not decide is for the path in Haskell of
-- "Haskoin.Indexer.Settled.Rows", which names each defect, as for the
-- lookups of "Haskoin.Indexer.Kernel.Lookup". 'mergeNewest' joins the outputs of several
-- addresses before that, 'orderRows' puts the outputs of each transaction
-- in the order of haskoin-store, and 'txRowsJson' and 'unspentRowsJson'
-- write the rows as the encoders of "Haskoin.Indexer.Web.Json" write the
-- same values. The C header says why, and what each call wants.
--
-- == The foreign calls
--
-- The calls are @unsafe@: they never wait, and each writes some thousand
-- rows at most, or 256 for the JSON (@rowsACall@), and a call that reads
-- ends after some 30 µs, so that no collection waits long for one. The merge
-- is one call for all the outputs of the question: 2,500 outputs of 100
-- addresses take some 50 µs.
module Haskoin.Indexer.Kernel.Rows
  ( -- * Rows
    Row (..),
    pokeRow,
    orderRows,

    -- * Rows from the files
    DirectIds,
    directIds,
    txRows,
    outputRows,

    -- * The outputs of several addresses
    mergeNewest,

    -- * Rows as JSON
    txRowsJson,
    OwnerTexts,
    ownerTexts,
    unspentRowsJson,
  )
where

import Data.Array.Byte (ByteArray (..), MutableByteArray (..))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal (unsafeCreateUptoN)
import Data.ByteString.Unsafe (unsafeUseAsCString)
import Data.Int (Int64)
import Data.Vector.Primitive qualified as VP
import Data.Vector.Primitive.Mutable qualified as VPM
import Data.Vector.Storable qualified as VS
import Data.Vector.Storable.Mutable qualified as VSM
import Data.Vector.Unboxed qualified as VU
import Data.Vector.Unboxed.Base qualified as VUB
import Data.Word (Word32, Word64, Word8)
import Foreign.C.String (CString)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.ForeignPtr (ForeignPtr, mallocForeignPtrBytes, withForeignPtr)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (FunPtr, Ptr, castPtr, plusPtr)
import Foreign.Storable (Storable (..))
import GHC.Exts (ByteArray#, MutableByteArray#, RealWorld)
import Haskoin.Indexer.Cold (ColdRead (..), mostRounds, waitFor)
import Haskoin.Indexer.Files.Address.Record (Output (..), columnsOf, outputsOf)
import Haskoin.Indexer.Files.Blocks (Blocks, HeightSearch (..), blockCount, heightSearch, settledTxCount, tableBytes)
import Haskoin.Indexer.Kernel.Descriptors (Descriptors, descriptor)
import Haskoin.Indexer.Kernel.Lookup (CachedRead, c_cachedRead)
import Haskoin.Indexer.Scan.BuildRecord (WholeId (..))
import System.IO.Unsafe (unsafePerformIO)
import System.Posix.Types (Fd (..))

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

-- | The table of ids and the table of blocks as the kernel reads them.
data DirectIds = DirectIds
  { -- | @struct haskoin_indexer_rows_chain@, which points into the arrays
    -- of the table of blocks
    chain :: !(ForeignPtr Chain),
    blocks :: !Blocks,
    ids :: !Descriptors
  }

-- | The struct of the C header, only ever passed.
data Chain

-- | The tables of an index: that of its blocks, and that of its ids by its
-- descriptors, which must stay open while a page can be read; and whether
-- its outputs can hold tokens.
directIds :: Blocks -> Descriptors -> Bool -> IO DirectIds
directIds blocks ids tokens = do
  chain <- mallocForeignPtrBytes 40
  let direct = DirectIds {chain, blocks, ids}
  withChain direct $ \at firstTxs runs entries -> do
    pokeByteOff at 0 firstTxs
    pokeByteOff at 8 runs
    pokeByteOff at 16 entries
    pokeByteOff at 24 (fromIntegral (blockCount blocks) :: Word32)
    pokeByteOff at 28 (fromIntegral (heightSearch blocks).runBits :: Word32)
    pokeByteOff at 32 (settledTxCount blocks)
    pokeByteOff at 36 (if tokens then 1 else 0 :: Word32)
  pure direct

-- | The struct and the arrays that it points into, which stay in memory
-- while an action runs.
withChain :: DirectIds -> (Ptr Chain -> Ptr Word32 -> Ptr Word32 -> CString -> IO a) -> IO a
withChain direct action =
  withForeignPtr direct.chain $ \chain ->
    VS.unsafeWith search.firstTxs $ \firstTxs ->
      VS.unsafeWith search.runs $ \runs ->
        unsafeUseAsCString (tableBytes direct.blocks) (action chain firstTxs runs)
  where
    search = heightSearch direct.blocks
{-# INLINE withChain #-}

-- | The rows of transactions of a history, by their numbers. 'Nothing'
-- when the kernel leaves one of them: it is not settled, or the system
-- cannot say whether its id is in memory.
txRows :: DirectIds -> VU.Vector Word32 -> IO (Maybe (VSM.IOVector Row))
txRows direct txs = filled direct (VU.length txs) (\chain ids -> c_fillTxs chain c_cachedRead ids bytes)
  where
    !(ByteArray bytes) = column txs

-- | The rows of unspent outputs, given with the rank of the owner of each.
-- 'Nothing' also for an output whose record does not give its index, and
-- for one that its block cannot have.
outputRows :: DirectIds -> VU.Vector Output -> VU.Vector Word32 -> IO (Maybe (VSM.IOVector Row))
outputRows direct outputs owners =
  filled direct (VU.length owners) (\chain ids -> c_fillOutputs chain c_cachedRead ids txBytes positionBytes amountBytes ownerBytes)
  where
    (txs, positions, VUB.V_Word64 amounts) = columnsOf outputs
    !(ByteArray txBytes) = column txs
    !(ByteArray positionBytes) = column positions
    !(ByteArray ownerBytes) = column owners
    !(ByteArray amountBytes) = fromFirst amounts

-- | The memory of an array of numbers, from its first one, as the kernel
-- takes the columns of a page.
column :: VU.Vector Word32 -> ByteArray
column (VUB.V_Word32 numbers) = fromFirst numbers

-- | The memory of an array, from its first element: a copy only for a part
-- of an array that starts after its first element.
fromFirst :: (VP.Prim a) => VP.Vector a -> ByteArray
fromFirst = \case
  VP.Vector 0 _ bytes -> bytes
  part -> let VP.Vector _ _ bytes = VP.force part in bytes

-- | An array of so many rows that the kernel fills, by calls that are given
-- the rank of the first row that is left and how many are left. A call that
-- fills none leaves that row to the caller, or notes the reads of all the
-- rows left, which are not in memory: they are then waited for together
-- ("Haskoin.Indexer.Cold").
filled :: DirectIds -> Int -> (Ptr Chain -> Fd -> CSize -> CSize -> Ptr Row -> IO Int64) -> IO (Maybe (VSM.IOVector Row))
filled direct count fill = do
  rows <- VSM.unsafeNew count
  ids <- descriptor direct.ids
  let go rounds chain at from
        | from >= count = pure (Just rows)
        | otherwise = do
            got <- fromIntegral <$> fill chain ids (fromIntegral from) (fromIntegral (count - from)) at
            if
              | got > 0 -> go rounds chain at (from + got)
              | got < 0, rounds > 0 -> do
                  mapM (coldAt (castPtr (at `plusPtr` (64 * from)))) [0 .. negate got - 1] >>= waitFor
                  go (rounds - 1) chain at from
              | otherwise -> pure Nothing
  VSM.unsafeWith rows $ \at -> withChain direct (\chain _ _ _ -> go mostRounds chain at 0)
{-# INLINE filled #-}

-- | A read that the kernel notes, in the memory of the rows left.
coldAt :: Ptr Word64 -> Int -> IO ColdRead
coldAt at rank = ColdRead <$> (fromIntegral <$> field 0) <*> (fromIntegral <$> field 1) <*> (fromIntegral <$> field 2)
  where
    field n = peekElemOff at (3 * rank + n)

-- | The unspent outputs of several addresses, each newest first as the
-- address file holds them, as one list in that order, with the rank of
-- the address of each: by falling transaction number, then by rising
-- position. The list is cut once it has so many outputs and its last
-- transaction is whole.
mergeNewest :: Int -> [VU.Vector Output] -> (VU.Vector Output, VU.Vector Word32)
mergeNewest wanted lists = unsafePerformIO $ do
  mergedTxs@(VPM.MVector _ _ (MutableByteArray txsTo)) <- VPM.unsafeNew count
  mergedPositions@(VPM.MVector _ _ (MutableByteArray positionsTo)) <- VPM.unsafeNew count
  mergedAmounts@(VPM.MVector _ _ (MutableByteArray amountsTo)) <- VPM.unsafeNew count
  owners@(VPM.MVector _ _ (MutableByteArray ownersTo)) <- VPM.unsafeNew count
  -- 4 numbers for the cursor of each list
  VPM.MVector _ _ (MutableByteArray cursors) <- VPM.unsafeNew @_ @Word64 (4 * length lists)
  done <- fromIntegral <$> c_merge txBytes positionBytes amountBytes startBytes (fromIntegral (length lists)) (fromIntegral (max 0 wanted)) cursors txsTo positionsTo amountsTo ownersTo
  let first :: (VP.Prim a) => VPM.IOVector a -> IO (VP.Vector a)
      first = fmap (VP.unsafeTake done) . VP.unsafeFreeze
      numbers = fmap VUB.V_Word32 . first
  merged <- outputsOf <$> numbers mergedTxs <*> numbers mergedPositions <*> (VUB.V_Word64 <$> first mergedAmounts)
  (merged,) <$> numbers owners
  where
    outputs = VU.concat lists
    count = VU.length outputs
    (txs, positions, VUB.V_Word64 amounts) = columnsOf outputs
    !(ByteArray txBytes) = column txs
    !(ByteArray positionBytes) = column positions
    !(ByteArray amountBytes) = fromFirst amounts
    !(ByteArray startBytes) = fromFirst (VP.fromList (scanl (+) 0 (map (fromIntegral . VU.length) lists)) :: VP.Vector Word64)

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

-- | @haskoin_indexer_rows_fill_txs@
foreign import ccall unsafe "haskoin_indexer_rows_fill_txs"
  c_fillTxs :: Ptr Chain -> FunPtr CachedRead -> Fd -> ByteArray# -> CSize -> CSize -> Ptr Row -> IO Int64

-- | @haskoin_indexer_rows_fill_outputs@
foreign import ccall unsafe "haskoin_indexer_rows_fill_outputs"
  c_fillOutputs :: Ptr Chain -> FunPtr CachedRead -> Fd -> ByteArray# -> ByteArray# -> ByteArray# -> ByteArray# -> CSize -> CSize -> Ptr Row -> IO Int64

-- | @haskoin_indexer_rows_merge@
foreign import ccall unsafe "haskoin_indexer_rows_merge"
  c_merge ::
    ByteArray# ->
    ByteArray# ->
    ByteArray# ->
    ByteArray# ->
    CSize ->
    CSize ->
    MutableByteArray# RealWorld ->
    MutableByteArray# RealWorld ->
    MutableByteArray# RealWorld ->
    MutableByteArray# RealWorld ->
    MutableByteArray# RealWorld ->
    IO CSize

-- | @haskoin_indexer_rows_txs@
foreign import ccall unsafe "haskoin_indexer_rows_txs"
  c_txs :: Ptr Row -> CSize -> Ptr Word8 -> IO CSize

-- | @haskoin_indexer_rows_unspent@
foreign import ccall unsafe "haskoin_indexer_rows_unspent"
  c_unspent :: Ptr Row -> CSize -> Ptr Word8 -> Ptr Word32 -> Ptr Word8 -> CSize -> Ptr Word8 -> IO CSize
