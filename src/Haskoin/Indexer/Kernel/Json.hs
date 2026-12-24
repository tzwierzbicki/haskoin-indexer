{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Kernel.Json
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The writer of the JSON of confirmed transactions in C
-- (@cbits\/haskoin_indexer_json.h@), which writes it from the bytes of
-- the node's files into a buffer.
--
-- The encoder "Haskoin.Indexer.Web.Json" writes the same bytes from
-- values. A transaction decoded, its spent outputs restored, its
-- spenders joined and its value built only to be written cost most of
-- the time of an answer, and all the garbage of it. The C header says how
-- the writer avoids them, and which rare transactions it leaves to the
-- encoder ('ForEncoder').
--
-- A caller makes the t'Run's of its answer
-- ("Haskoin.Indexer.Settled.FullTxs") and gives the buffers
-- ("Haskoin.Indexer.Web.TxsJson"): many transactions go into one buffer,
-- so a buffer is no cost of a transaction.
module Haskoin.Indexer.Kernel.Json
  ( -- * What is written
    Run (..),
    RunSpender (..),
    AddressRules (..),
    addressRules,

    -- * The writer
    withRun,
    KernelRun,
    writeTxs,
    Written (..),
    Stop (..),
    bufferSize,

    -- * An address alone
    addressJson,
  )
where

import Control.Applicative ((<|>))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Maybe (fromMaybe)
import Data.Text.Encoding (encodeUtf8)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word8)
import Foreign.C.Types (CSize (..))
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Ptr (Ptr, castPtr)
import Foreign.Storable (Storable (..))
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds (..), addressKinds)
import Haskoin.Indexer.Scan.Record (TxRecord, peekHash, pokeHash)
import Haskoin.Network.Data (Network)
import Haskoin.Transaction.Common (TxHash)
import System.IO.Unsafe (unsafeDupablePerformIO)

-- | Transactions of one block that follow each other in it, with all that
-- their JSON says: @struct haskoin_indexer_json_run@. The C header says
-- what each field holds. An answer about one transaction is a run of one.
data Run = Run
  { -- | the bytes that hold the transactions, at the offsets of 'txs'
    bytes :: !ByteString,
    -- | the undo data, or the part of it that has their entries
    undo :: !ByteString,
    txs :: !(VS.Vector TxRecord),
    -- | where the entry of each transaction starts in 'undo', and where
    -- the last one ends at most
    undoStarts :: !(VS.Vector Word32),
    -- | the count of outputs before each transaction, and of all
    firstOutputs :: !(VS.Vector Word32),
    -- | the spender of each output of the run
    spenders :: !(VS.Vector RunSpender),
    -- | the index in its block of the first transaction
    firstPosition :: !Word32,
    -- | the height of the block
    height :: !Word32,
    -- | the time of the block
    time :: !Word32
  }
  deriving (Show)

-- | The input that spends an output, if one does: @struct
-- haskoin_indexer_json_spender@.
data RunSpender
  = NotSpent
  | -- | the id of the transaction, and the index of its input
    SpentBy !TxHash !Word32
  deriving (Eq, Show)

-- | The layout of the C structure, which the C compiler checks against
-- the same numbers.
instance Storable RunSpender where
  sizeOf _ = 40
  alignment _ = 4
  peek p =
    (peekByteOff p 36 :: IO Word32) >>= \case
      0 -> pure NotSpent
      _ -> SpentBy <$> peekHash (castPtr p) <*> peekByteOff p 32
  poke p = \case
    NotSpent -> pokeByteOff p 36 (0 :: Word32)
    SpentBy txid input -> do
      pokeHash (castPtr p) txid
      pokeByteOff p 32 input
      pokeByteOff p 36 (1 :: Word32)

-- | How a network writes the address of a script: @struct
-- haskoin_indexer_json_rules@, as its bytes.
newtype AddressRules = AddressRules ByteString

-- | The rules of a network, from its values in haskoin-core.
addressRules :: Network n -> AddressRules
addressRules network = AddressRules . BI.unsafeCreate 32 $ \p -> do
  pokeByteOff p 0 kinds
  pokeByteOff p 4 network.addrPrefix
  pokeByteOff p 5 network.scriptPrefix
  -- The whole size: the writer takes no transaction of a network whose
  -- prefix is longer than its field
  pokeByteOff p 6 (fromIntegral (min 255 (BS.length prefix)) :: Word8)
  mapM_ (\(at, byte) -> pokeByteOff p at (byte :: Word8)) (zip [7 .. 31] (BS.unpack prefix <> repeat 0))
  where
    AddressKinds kinds = addressKinds network
    prefix = encodeUtf8 (fromMaybe "" (network.bech32Prefix <|> network.cashAddrPrefix))

-- | A run in the memory of the kernel.
data KernelRun

-- | Gives a run to the kernel, for as many calls of 'writeTxs' as an
-- action makes, or 'Nothing' when the arrays of the run do not have the
-- sizes that its count of transactions gives: the kernel trusts them.
withRun :: Run -> (Maybe (Ptr KernelRun) -> IO a) -> IO a
withRun run action
  | not wellFormed = action Nothing
  | otherwise =
      unsafeUseAsCStringLen run.bytes $ \(bytes, size) ->
        unsafeUseAsCStringLen run.undo $ \(undo, undoSize) ->
          VS.unsafeWith run.txs $ \txs ->
            VS.unsafeWith run.undoStarts $ \undoStarts ->
              VS.unsafeWith run.firstOutputs $ \firstOutputs ->
                VS.unsafeWith run.spenders $ \spenders ->
                  allocaBytes (8 * word + 16) $ \p -> do
                    pokeByteOff p 0 bytes
                    pokeByteOff p word (fromIntegral size :: CSize)
                    pokeByteOff p (2 * word) undo
                    pokeByteOff p (3 * word) (fromIntegral undoSize :: CSize)
                    pokeByteOff p (4 * word) txs
                    pokeByteOff p (5 * word) undoStarts
                    pokeByteOff p (6 * word) firstOutputs
                    pokeByteOff p (7 * word) spenders
                    pokeByteOff p (8 * word) (fromIntegral count :: Word32)
                    pokeByteOff p (8 * word + 4) run.firstPosition
                    pokeByteOff p (8 * word + 8) run.height
                    pokeByteOff p (8 * word + 12) run.time
                    action (Just p)
  where
    word = sizeOf (0 :: CSize)
    count = VS.length run.txs
    wellFormed =
      VS.length run.undoStarts == count + 1
        && VS.length run.firstOutputs == count + 1
        && VS.length run.spenders == fromIntegral (VS.last run.firstOutputs)

-- | What a call of 'writeTxs' did.
data Written = Written
  { -- | the bytes of the buffer that are taken
    used :: !Int,
    -- | the rank in the run of the first transaction that is not written
    next :: !Int,
    stop :: !Stop
  }

-- | Why the writer stopped: @enum haskoin_indexer_json_status@.
data Stop
  = -- | all is written
    Done
  | -- | the next transaction may need so many bytes, and fewer are left
    Full !Int
  | -- | The next transaction is for the encoder in Haskell: see
    -- @HASKOIN_INDEXER_JSON_OTHER@ of the C header.
    ForEncoder

-- | The most bytes of a buffer of an answer, but for one that a larger
-- transaction has alone.
bufferSize :: Int
bufferSize = 65536

-- | Writes the JSON of the transactions of a run from a rank to another,
-- the last one left out, each after a comma, in a buffer of a size of
-- which so many bytes are taken: the rules, the run, the two ranks, the
-- buffer, its size and the bytes taken.
--
-- A call that can write 128 kB at most is @unsafe@: it keeps the core for
-- some 50 µs at most, less than a @safe@ call costs a small answer. A
-- larger one, for a transaction larger than any buffer of an answer,
-- leaves the core to the collector.
writeTxs :: AddressRules -> Ptr KernelRun -> Int -> Int -> Ptr Word8 -> Int -> Int -> IO Written
writeTxs (AddressRules rules) run from to buffer size used =
  unsafeUseAsCStringLen rules $ \(rulesPtr, _) ->
    allocaBytes (3 * word) $ \progress -> do
      pokeByteOff progress 0 (fromIntegral used :: CSize)
      pokeByteOff progress (2 * word) (fromIntegral from :: Word32)
      status <- call (castPtr rulesPtr) run (fromIntegral to) buffer (fromIntegral size) progress
      taken <- peekByteOff progress 0 :: IO CSize
      next <- peekByteOff progress (2 * word) :: IO Word32
      stop <- case status of
        0 -> pure Done
        1 -> Full . fromIntegral <$> (peekByteOff progress word :: IO CSize)
        _ -> pure ForEncoder
      pure Written {used = fromIntegral taken, next = fromIntegral next, stop}
  where
    word = sizeOf (0 :: CSize)
    call = if size - used <= 131072 then c_writeSmall else c_write

-- | The address of a script as the writer puts it in the JSON: between
-- quotes, or @null@. For the tests, which compare it with haskoin-core.
addressJson :: AddressRules -> ByteString -> ByteString
addressJson (AddressRules rules) script =
  unsafeDupablePerformIO . BI.createUptoN 128 $ \out ->
    unsafeUseAsCStringLen rules $ \(rulesPtr, _) ->
      unsafeUseAsCStringLen script $ \(bytes, size) ->
        fromIntegral <$> c_address (castPtr rulesPtr) (castPtr bytes) (fromIntegral size) out

-- | @haskoin_indexer_json_write@.
foreign import ccall safe "haskoin_indexer_json_write"
  c_write :: Ptr Word8 -> Ptr KernelRun -> Word32 -> Ptr Word8 -> CSize -> Ptr Word8 -> IO Word32

-- | The same, for a call that writes little.
foreign import ccall unsafe "haskoin_indexer_json_write"
  c_writeSmall :: Ptr Word8 -> Ptr KernelRun -> Word32 -> Ptr Word8 -> CSize -> Ptr Word8 -> IO Word32

-- | @haskoin_indexer_json_address@.
foreign import ccall unsafe "haskoin_indexer_json_address"
  c_address :: Ptr Word8 -> Ptr Word8 -> CSize -> Ptr Word8 -> IO CSize
