{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE MagicHash #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE UnboxedTuples #-}
{-# LANGUAGE UnliftedFFITypes #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Kernel.Fetch
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The fetch kernel in C, @cbits\/haskoin_indexer_fetch.c@: a settled
-- transaction by its id, from the pages of the files in memory to the JSON
-- or the raw bytes of an answer, in two calls. Either says which reads are
-- not in memory, and is made again after a wait ("Haskoin.Indexer.Cold").
--
-- The C header says why the two calls, and what they leave to the path in
-- Haskell. "Haskoin.Indexer.Settled.CachedTxs" makes the calls and opens
-- the node's files between them.
--
-- == The memory of an index
--
-- The kernel reads the tables that an open index holds in memory, and its
-- descriptors. 'fetchIndex' writes their addresses once, in the C
-- structure, for all the calls: a t'FetchIndex' keeps the tables alive, and
-- the descriptors must stay open while a call can run. There is one structure
-- for each descriptor of a file ("Haskoin.Indexer.Kernel.Descriptors"), and
-- a call takes the one of its core.
--
-- == The foreign calls
--
-- The calls are @unsafe@: they never wait for a drive, and read 16 kB of a
-- transaction and of its undo entries at most, or a raw transaction of
-- 'largestRaw'. So the place of a transaction is an array that is not
-- pinned, a few words of the young heap.
module Haskoin.Indexer.Kernel.Fetch
  ( -- * An index
    FetchIndex,
    FetchFiles (..),
    fetchIndex,

    -- * A transaction
    FetchPlace,
    Fetched (..),
    placeOf,
    placeField,
    PlaceField (..),
    largestRaw,
    rawAt,
    Wrote (..),
    writeJsonAt,
  )
where

import Control.Monad (forM, forM_)
import Data.Array.Byte (MutableByteArray (..))
import Data.ByteString (ByteString)
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Short (ShortByteString (..))
import Data.Int (Int64)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64, Word8)
import Foreign.C.Types (CInt (..))
import Foreign.ForeignPtr (ForeignPtr, castForeignPtr, withForeignPtr)
import Foreign.ForeignPtr.Unsafe (unsafeForeignPtrToPtr)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, plusPtr)
import Foreign.Storable (Storable, pokeByteOff)
import GHC.Exts (ByteArray#, Int (..), MutableByteArray#, RealWorld, newByteArray#, readWord64Array#, touch#, writeWord64Array#)
import GHC.IO (IO (..))
import GHC.Word (Word64 (..))
import Haskoin.Indexer.Cold (ColdRead (..))
import Haskoin.Indexer.Files.Blocks (Blocks, HeightSearch (..), blockCount, heightSearch, settledOutputCount, settledTxCount, tableBytes)
import Haskoin.Indexer.Kernel.Descriptors (Descriptors, countOf, descriptorOf, rankAmong)
import Haskoin.Indexer.Kernel.Json (AddressRules (..))
import Haskoin.Indexer.Kernel.Lookup (DirectFile (..), c_cachedRead)
import Haskoin.Indexer.Node.BlockFiles (XorKey, xorKeyBytes)
import Haskoin.Transaction.Common (TxHash (..))
import System.Posix.Types (Fd (..))

-- | An open index as the kernel reads it: @struct
-- haskoin_indexer_fetch_index@, for each core, with the memory that they
-- point into.
data FetchIndex = FetchIndex
  { structs :: !(ForeignPtr Word8),
    count :: !Int,
    -- | not unpacked, so that one value keeps all of it alive
    held :: [ForeignPtr Word8]
  }

-- | What the kernel reads of an open index.
data FetchFiles = FetchFiles
  { -- | the base file of ids, and the recent one
    txids :: !(DirectFile, Maybe DirectFile),
    blocks :: !Blocks,
    -- | the number of the first undo group of each block, then their count
    firstGroups :: !(VS.Vector Word32),
    -- | the count of entries of an undo group
    groupSize :: !Int,
    -- | the descriptors of the flat files
    txs, ids, spenders, undoGroups :: !Descriptors,
    -- | the key that masks the node's files
    key :: !XorKey,
    -- | how the network writes its addresses
    rules :: !AddressRules
  }

-- | The files of an open index, for the calls of the kernel. The table of
-- blocks is not empty, as the one of a manifest is.
fetchIndex :: FetchFiles -> IO FetchIndex
fetchIndex files = do
  structs <- BI.mallocByteString (count * structSize)
  withForeignPtr structs $ \first -> forM_ [0 .. count - 1] $ \rank -> do
    let p = first `plusPtr` (rank * structSize)
        word :: (Storable a) => Int -> a -> IO ()
        word at = pokeByteOff p (8 * at)
        number at n = word at (fromIntegral (n :: Int) :: Word64)
        descriptor at file = let Fd fd = descriptorOf rank file in word at (fromIntegral fd :: Int64)
        sorted at file = do
          word at (start file.entries)
          number (at + 1) file.blocks
          number (at + 2) file.end
          descriptor (at + 3) file.descriptors
        bytes at from size = withForeignPtr (memoryOf from) (\source -> copyBytes (p `plusPtr` (8 * at)) source size)
    sorted 0 (fst files.txids)
    maybe (mapM_ (`number` 0) [4 .. 6] >> word 7 (-1 :: Int64)) (sorted 4) (snd files.txids)
    word 8 (start (tableBytes files.blocks))
    word 9 (begin search.firstTxs)
    word 10 (begin search.runs)
    word 11 (begin files.firstGroups)
    number 12 (blockCount files.blocks)
    number 13 (VS.length search.runs)
    number 14 search.runBits
    word 15 (fromIntegral (settledTxCount files.blocks) :: Word64)
    word 16 (settledOutputCount files.blocks)
    word 17 (fromIntegral (VS.last files.firstGroups) :: Word64)
    number 18 files.groupSize
    descriptor 19 files.txs
    descriptor 20 files.ids
    descriptor 21 files.spenders
    descriptor 22 files.undoGroups
    word 23 c_cachedRead
    bytes 24 (xorKeyBytes files.key) 8
    bytes 25 rules 32
  pure FetchIndex {structs, count, held}
  where
    count = maximum (map countOf [files.txs, files.ids, files.spenders, files.undoGroups])
    search = heightSearch files.blocks
    AddressRules rules = files.rules
    memoryOf (BI.BS memory _) = memory
    start = unsafeForeignPtrToPtr . memoryOf
    begin :: VS.Vector Word32 -> Ptr Word32
    begin = unsafeForeignPtrToPtr . fst . VS.unsafeToForeignPtr0
    held =
      map memoryOf (tableBytes files.blocks : (fst files.txids).entries : maybe [] (pure . (.entries)) (snd files.txids))
        <> map (castForeignPtr . fst . VS.unsafeToForeignPtr0) [search.firstTxs, search.runs, files.firstGroups]

-- | Where a transaction is: @struct haskoin_indexer_fetch_place@, written
-- by 'placeOf'.
newtype FetchPlace = FetchPlace (MutableByteArray RealWorld)

-- | What a call finds.
data Fetched a
  = -- | the path in Haskell answers: see the C header
    Undecided
  | -- | nothing yet: these reads are not in memory
    Cold ![ColdRead]
  | -- | no settled transaction has the id
    Absent
  | Fetched !a
  deriving (Functor)

-- | A field of the place of a transaction: its rank is the one of the
-- field in the C structure.
data PlaceField
  = -- | the count of its outputs
    Outputs
  | -- | the number of its first output
    FirstOutput
  | -- | the number of the node's block file that holds it
    InBlockFile
  | Offset
  | -- | its size
    Size
  | -- | the number of the node's undo file that holds the undo data of its
    -- block
    InUndoFile
  | UndoOffset
  | -- | 0 for a coinbase, which needs no undo file
    UndoSize
  | Height
  | Position
  | -- | the bytes of the buffer that are taken
    Used
  | -- | the bytes that the JSON may need
    Needed
  | -- | How many reads are not in memory. The fields after it are the
    -- descriptor, the offset and the size of each.
    ColdCount
  deriving (Enum)

-- | A field of a place.
placeField :: FetchPlace -> PlaceField -> IO Int
placeField place field = wordOf place (fromEnum field)
{-# INLINE placeField #-}

-- | The reads that the last call on a place did not find in memory.
coldOf :: FetchPlace -> IO [ColdRead]
coldOf place = do
  count <- placeField place ColdCount
  forM [0 .. count - 1] $ \rank -> do
    let field n = wordOf place (fromEnum ColdCount + 1 + 3 * rank + n)
    ColdRead <$> (fromIntegral <$> field 0) <*> field 1 <*> field 2

-- | The number at a rank of a place.
wordOf :: FetchPlace -> Int -> IO Int
wordOf (FetchPlace (MutableByteArray place)) = \case
  I# rank -> IO $ \s -> case readWord64Array# place rank s of
    (# s1, n #) -> (# s1, fromIntegral (W64# n) #)
{-# INLINE wordOf #-}

-- | Where the settled transaction of an id is, with 2 or 3 reads: its place
-- in the file of ids, whose other transactions with the same start of id
-- would be 'Undecided', and its record in the file of transactions.
placeOf :: FetchIndex -> TxHash -> IO (Fetched FetchPlace)
placeOf index txid = do
  place@(MutableByteArray memory) <- IO $ \s -> case newByteArray# 200# s of
    (# s1, bytes #) -> (# s1, MutableByteArray bytes #)
  status <- withIndex index (\p -> c_place p id# memory)
  case status of
    1 -> pure (Fetched (FetchPlace place))
    0 -> pure Absent
    -2 -> Cold <$> coldOf (FetchPlace place)
    _ -> pure Undecided
  where
    !(SBS id#) = idBytes txid

-- | The largest transaction that 'rawAt' reads, in bytes, for the reason of
-- 'Haskoin.Indexer.Kernel.Scan.scanTx': a hash of 64 kB takes some 40 µs.
largestRaw :: Int
largestRaw = 65536

-- | The bytes of the transaction of an id at its place, of 'largestRaw' at
-- most, from the open block file: checked, or 'Undecided' for the path in
-- Haskell.
rawAt :: FetchIndex -> TxHash -> FetchPlace -> Fd -> IO (Fetched ByteString)
rawAt index txid at@(FetchPlace (MutableByteArray place)) file = do
  size <- placeField at Size
  if size > largestRaw
    then pure Undecided
    else do
      memory <- BI.mallocByteString size
      status <- withForeignPtr memory $ \out -> withIndex index (\p -> c_raw p id# place file out)
      case status of
        1 -> pure (Fetched (BI.BS memory size))
        -2 -> Cold <$> coldOf at
        _ -> pure Undecided
  where
    !(SBS id#) = idBytes txid

-- | What 'writeJsonAt' did.
data Wrote
  = -- | the bytes of the buffer that are now taken
    Wrote !Int
  | -- | nothing: so many bytes may be needed, and fewer are left
    NoRoom !Int
  | -- | nothing: these reads are not in memory
    WroteCold ![ColdRead]
  | -- | nothing: the path in Haskell answers
    NotWritten

-- | Writes the JSON of the transaction of an id at its place, after a
-- comma, with its settled spenders: from the open block file, and the undo
-- file, which a coinbase does not read; into a buffer of a size of which so
-- many bytes are taken.
writeJsonAt :: FetchIndex -> TxHash -> FetchPlace -> Fd -> Fd -> Ptr Word8 -> Int -> Int -> IO Wrote
writeJsonAt index txid at@(FetchPlace (MutableByteArray place)) blockFile undoFile out size used = do
  setUsed (fromIntegral used)
  status <- withIndex index (\p -> c_json p id# place blockFile undoFile out (fromIntegral size))
  case status of
    1 -> Wrote <$> placeField at Used
    2 -> NoRoom <$> placeField at Needed
    -2 -> WroteCold <$> coldOf at
    _ -> pure NotWritten
  where
    !(SBS id#) = idBytes txid
    !(I# usedRank) = fromEnum Used
    setUsed (W64# n) = IO $ \s -> (# writeWord64Array# place usedRank n s, () #)

-- | The 32 bytes of an id, in the order of the hash.
idBytes :: TxHash -> ShortByteString
idBytes txid = txid.get.get

-- | The bytes of the structure.
structSize :: Int
structSize = 29 * 8

-- | Runs a call on an index, whose memory stays until it ends.
withIndex :: FetchIndex -> (Ptr Word8 -> IO a) -> IO a
withIndex index call = do
  rank <- rankAmong index.count
  result <- withForeignPtr index.structs (\first -> call (first `plusPtr` (rank * structSize)))
  IO $ \s -> (# touch# index.held s, () #)
  pure result
{-# INLINE withIndex #-}

foreign import ccall unsafe "haskoin_indexer_fetch_place"
  c_place :: Ptr Word8 -> ByteArray# -> MutableByteArray# RealWorld -> IO CInt

foreign import ccall unsafe "haskoin_indexer_fetch_raw"
  c_raw :: Ptr Word8 -> ByteArray# -> MutableByteArray# RealWorld -> Fd -> Ptr Word8 -> IO CInt

foreign import ccall unsafe "haskoin_indexer_fetch_json"
  c_json :: Ptr Word8 -> ByteArray# -> MutableByteArray# RealWorld -> Fd -> Fd -> Ptr Word8 -> Word64 -> IO CInt
