{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE MagicHash #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE UnboxedTuples #-}
{-# LANGUAGE UnliftedFFITypes #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Kernel.Lookup
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The lookup kernel in C, @cbits\/haskoin_indexer_lookup.c@: the record of
-- a key in the sorted files of the index, in one call.
--
-- == The problem
--
-- A balance looks up the key of its address, and a transaction the start
-- of its id. 'Haskoin.Indexer.Files.Address.Lookup.findAddress' and
-- 'Haskoin.Indexer.Files.Txids.candidates' do it over any
-- 'Haskoin.Indexer.Node.BlockFiles.File', in Haskell: they take a buffer of
-- 4,096 bytes for the page, which the runtime allocates under the lock of
-- its storage, search the table of first keys by halves, and walk the
-- records of the page. Of the 3.1 µs that each address of a question of
-- 100 balances took, the read of the page was 0.8.
--
-- == The design
--
-- A call searches the table, reads the page into its own stack and gives
-- the few numbers that the question wants. A page that is not in memory is
-- waited for by the rule of "Haskoin.Indexer.Cold", and the call made again.
-- The kernel answers only what is certain. For the rest it gives 'Nothing',
-- and the caller takes the path in Haskell, which names each defect: the
-- rules of what is refused stay in one place, and a test compares both
-- paths on every address and every id of the regtest chains.
--
-- == The foreign calls
--
-- The calls are @unsafe@: they never wait for a drive, and take 0.5 to 1
-- µs. So they can take the memory of an array that is not pinned, such as
-- the bytes of a t'ShortByteString', which no collection moves meanwhile.
module Haskoin.Indexer.Kernel.Lookup
  ( -- * A sorted file
    DirectFile (..),
    directFile,
    startIn,
    foundIn,
    numbersIn,

    -- * Sorted records in memory
    recordsOf,

    -- * The read of a kernel
    CachedRead,
    c_cachedRead,
  )
where

import Control.Monad (forM)
import Data.Array.Byte (MutableByteArray (..))
import Data.ByteString (ByteString)
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Short (ShortByteString (..))
import Data.ByteString.Short qualified as SBS
import Data.ByteString.Unsafe (unsafeDrop, unsafeTake, unsafeUseAsCString)
import Data.Word (Word32, Word64, Word8)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Ptr (FunPtr, castPtr)
import GHC.Exts (ByteArray#, Int (..), MutableByteArray#, Ptr (..), RealWorld, copyMutableByteArrayToAddr#, newByteArray#, readWord32Array#, readWord64Array#)
import GHC.IO (IO (..))
import GHC.Word (Word32 (..), Word64 (..))
import Haskoin.Indexer.Cold (Asked (..), ColdRead (..), untilRead)
import Haskoin.Indexer.Files.Address.Lookup (Found (..))
import Haskoin.Indexer.Files.Address.Record (Kind (..), Start (..))
import Haskoin.Indexer.Kernel.Descriptors (Descriptors, descriptor)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), addressKeySize)
import Haskoin.Indexer.Scan.BuildRecord (IdPrefix (..), idPrefixSize)
import Sediment.Packed (Packed, packedBytes, recordCount, recordSize)
import Sediment.Run (FirstKeys, keysBlockCount, keysEnd, storedKeys)
import System.IO.Unsafe (unsafeDupablePerformIO)
import System.Posix.Types (Fd (..))

-- | A sorted file of the index that the kernel reads itself: its table of
-- first keys, in memory, and its descriptors, which must stay open while a
-- lookup can run.
data DirectFile = DirectFile
  { -- | the entries of the table
    entries :: !ByteString,
    blocks :: !Int,
    -- | the end of the records in the file
    end :: !Int,
    descriptors :: !Descriptors
  }

-- | The sorted file of a table and of its descriptors.
directFile :: FirstKeys -> Descriptors -> DirectFile
directFile keys descriptors = DirectFile {entries = storedKeys keys, blocks = keysBlockCount keys, end = keysEnd keys, descriptors}

-- | The start of the record of an address in a file of a kind, for the
-- question of its balance: no byte of the record is kept. The inner
-- 'Nothing' for an address that the file does not have, and the outer one
-- when the kernel does not decide.
startIn :: Kind -> DirectFile -> AddressKey -> IO (Maybe (Maybe Start))
startIn kind file key = do
  none <- newNumbers 0
  lookupAddress kind file key none 0 (\start _ -> pure start)

-- | The record of an address in a file of a kind, for a question of its
-- lists: 'startIn' with the place of the record and its first 3,072 bytes,
-- which hold the lists of most addresses. A list past them costs one read
-- of its own, as past the 4,096 bytes of
-- 'Haskoin.Indexer.Files.Address.Lookup.findAddress'.
--
-- The kernel writes these bytes into memory of the young heap, and the few
-- that it kept are copied. Pinned memory for all of them, as a string of
-- bytes has it, takes a block of the runtime for each lookup, under the lock
-- of its storage.
foundIn :: Kind -> DirectFile -> AddressKey -> IO (Maybe (Maybe Found))
foundIn kind file key = do
  record <- newNumbers room
  lookupAddress kind file key record room $ \start numbers -> do
    place <- numberAt numbers 11
    held <- numberAt numbers 12
    loaded <- BI.create held (copyFrom record held)
    pure Found {start, place, loaded}
  where
    room = 3072

-- | Asks the kernel for the record of an address, with room for its first
-- bytes, and makes a value of its start and of the numbers of the answer.
lookupAddress :: Kind -> DirectFile -> AddressKey -> MutableByteArray RealWorld -> Int -> (Start -> MutableByteArray RealWorld -> IO a) -> IO (Maybe (Maybe a))
lookupAddress kind file key@(AddressKey (SBS keyBytes)) (MutableByteArray record) room make
  | SBS.length (SBS keyBytes) /= addressKeySize = pure Nothing
  | otherwise = do
      numbers@(MutableByteArray answer) <- newNumbers (13 * 8)
      fd <- descriptor file.descriptors
      untilRead $ do
        status <- unsafeUseAsCString file.entries $ \entries ->
          c_address (castPtr entries) (fromIntegral file.blocks) (fromIntegral file.end) c_cachedRead fd (if kind == Recent then 1 else 0) keyBytes answer record (fromIntegral room) answer
        case status of
          1 -> do
            start <- startFrom numbers
            Answered . Just <$> make start numbers
          0 -> pure (Answered Nothing)
          -2 -> coldIn numbers
          _ -> pure Undecided
  where
    startFrom numbers = do
      size <- numberAt numbers 0
      txCount <- numberAt numbers 1
      unspentCount <- numberAt numbers 2
      received <- wordAt numbers 3
      balance <- wordAt numbers 4
      spentCount <- numberAt numbers 5
      spentAmount <- wordAt numbers 6
      unspentAt <- numberAt numbers 7
      spentAt <- numberAt numbers 8
      directoryAt <- numberAt numbers 9
      historyAt <- numberAt numbers 10
      pure Start {key, size, txCount, unspentCount, received, balance, spentCount, spentAmount, unspentAt, spentAt, directoryAt, historyAt}
{-# INLINE lookupAddress #-}

-- | The numbers of the transactions of a file of ids whose id starts with
-- 8 bytes, newest first, as
-- 'Haskoin.Indexer.Files.Txids.candidates' gives them. 'Nothing' when the
-- kernel does not decide, among others for more than 8 of them.
numbersIn :: DirectFile -> IdPrefix -> IO (Maybe [Word32])
numbersIn file (IdPrefix (SBS prefix))
  | SBS.length (SBS prefix) /= idPrefixSize = pure Nothing
  | otherwise = do
      numbers@(MutableByteArray answer) <- newNumbers (most * 4)
      fd <- descriptor file.descriptors
      untilRead $ do
        count <- unsafeUseAsCString file.entries $ \entries ->
          c_ids (castPtr entries) (fromIntegral file.blocks) (fromIntegral file.end) c_cachedRead fd prefix answer (fromIntegral most) answer
        case count of
          -2 -> coldIn numbers
          _ | count < 0 -> pure Undecided
          _ -> Answered <$> forM [fromIntegral count - 1, fromIntegral count - 2 .. 0] (word32At numbers)
  where
    most = 8

-- | The records of an array of the tip layer that start with a key of 8
-- bytes at least, in their order: 'Sediment.Packed.startingWith', whose
-- search by halves was 5 % of a question of 100 balances.
recordsOf :: ShortByteString -> Packed -> [ByteString]
recordsOf key@(SBS keyBytes) packed
  | size < 8 || size > stride = []
  | otherwise = go first
  where
    size = SBS.length key
    stride = recordSize packed
    count = recordCount packed
    bytes = packedBytes packed
    first = unsafeDupablePerformIO . unsafeUseAsCString bytes $ \records ->
      fromIntegral <$> c_rank (castPtr records) (fromIntegral count) (fromIntegral stride) keyBytes (fromIntegral size) 0
    go rank
      | rank < count, SBS.toShort (unsafeTake size record) == key = record : go (rank + 1)
      | otherwise = []
      where
        record = unsafeTake stride (unsafeDrop (rank * stride) bytes)

-- | The read that a kernel misses, @struct haskoin_indexer_cold_read@: its 24
-- bytes are in the memory of the answer, which the kernel does not give then.
coldIn :: MutableByteArray RealWorld -> IO (Asked a)
coldIn numbers = do
  file <- numberAt numbers 0
  offset <- numberAt numbers 1
  size <- numberAt numbers 2
  pure (Cold [ColdRead {file = fromIntegral file, offset, size}])

-- | Memory for the numbers of an answer, of so many bytes.
newNumbers :: Int -> IO (MutableByteArray RealWorld)
newNumbers (I# size) = IO $ \s -> case newByteArray# size s of
  (# s1, bytes #) -> (# s1, MutableByteArray bytes #)

-- | Copies the first bytes of such memory to a place.
copyFrom :: MutableByteArray RealWorld -> Int -> Ptr Word8 -> IO ()
copyFrom (MutableByteArray bytes) (I# size) (Ptr to) = IO $ \s -> (# copyMutableByteArrayToAddr# bytes 0# to size s, () #)

-- | The number of 8 bytes at a rank of an answer.
wordAt :: MutableByteArray RealWorld -> Int -> IO Word64
wordAt (MutableByteArray bytes) (I# rank) = IO $ \s -> case readWord64Array# bytes rank s of
  (# s1, number #) -> (# s1, W64# number #)

-- | The same, for a count or an offset, which the kernel keeps below
-- 2^46.
numberAt :: MutableByteArray RealWorld -> Int -> IO Int
numberAt bytes rank = fromIntegral <$> wordAt bytes rank

-- | The number of 4 bytes at a rank of an answer.
word32At :: MutableByteArray RealWorld -> Int -> IO Word32
word32At (MutableByteArray bytes) (I# rank) = IO $ \s -> case readWord32Array# bytes rank s of
  (# s1, number #) -> (# s1, W32# number #)

-- | The read of a kernel, from the memory of the system only: the one of
-- "Sediment.CacheFirst", which knows the file systems that hold their
-- files in memory.
foreign import ccall "&sediment_cached_read"
  c_cachedRead :: FunPtr CachedRead

-- | @haskoin_indexer_lookup_read@ of the C header, only ever passed.
data CachedRead

foreign import ccall unsafe "haskoin_indexer_lookup_address"
  c_address :: Ptr Word8 -> CSize -> Word64 -> FunPtr CachedRead -> Fd -> CInt -> ByteArray# -> MutableByteArray# RealWorld -> MutableByteArray# RealWorld -> CSize -> MutableByteArray# RealWorld -> IO CInt

foreign import ccall unsafe "haskoin_indexer_lookup_ids"
  c_ids :: Ptr Word8 -> CSize -> Word64 -> FunPtr CachedRead -> Fd -> ByteArray# -> MutableByteArray# RealWorld -> CSize -> MutableByteArray# RealWorld -> IO CInt

foreign import ccall unsafe "haskoin_indexer_lookup_rank"
  c_rank :: Ptr Word8 -> CSize -> CSize -> ByteArray# -> CSize -> CInt -> IO CSize
