{-# LANGUAGE CApiFFI #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Tip.KeySets
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The key sets of a block of the tip layer of wallet mode: the keys of
-- its outputs, and those of the outputs that it spends, each sorted and
-- each key once. "Haskoin.Indexer.Wallet.Tip" searches them when keys
-- enter the window.
--
-- == The problem
--
-- The tip layer holds up to 243 blocks, and a key set costs 12 bytes a
-- key. A block of Bitcoin Cash of 32 MB pays up to a million keys: 243
-- of them held 1.2 to 2.6 GB of key sets in memory (measured), where
-- the rest of the wallet index holds tens of megabytes. Yet the sets are
-- read only when keys enter the window, a search of a few pages in each
-- block, and by a fold, once, in order.
--
-- == The design
--
-- The sets of a block are written to a file of the folder of the wallet,
-- whose name is deleted at once, and the file is mapped into memory,
-- read only ('mappedBytes'). They read as any 'ByteString', so the
-- searches and the fold do not change; the system reads their pages from
-- the drive when asked, and drops them from memory again as it does for
-- any file. A search then reads back the pages that it needs: 1,000 keys
-- that entered the window, looked for in 100 blocks of 32 MB, took 94 ms
-- with every page in memory, and 338 ms when the system had dropped
-- pages that 1,791 reads from the drive brought back (measured). When
-- the block leaves the layer and the collector finds its
-- sets unused, it unmaps them, and the system frees the room of the file
-- on the drive. A stop leaves no file: it has no name. A stop between
-- the write and the deletion of the name leaves a file named
-- @tip-keys….new@, which a start of the store deletes, as every file
-- whose name ends with @.new@ ("Haskoin.Indexer.Wallet.Store").
--
-- == Failures
--
-- 'keySetsOf' runs before any write of the step that connects a block
-- ("Haskoin.Indexer.Wallet.Index"): a full drive or a mapping that fails
-- throws, and leaves the wallet and its files as they were, so the
-- caller may run the step again (the follower of wallet mode does, after
-- a pause). The file of a write that failed is deleted. An error of the
-- drive on a page that a search reads cannot come back as an exception:
-- the system ends the program (@SIGBUS@), and a start reads the blocks
-- of the tip layer again from the node.
--
-- Rejected: the sets in memory (above); a file kept open for each block,
-- read at a place (up to 244 descriptors, against a limit of 1,024 on
-- many systems); a filter in memory that may answer yes for a key that
-- the block does not hold (at 1 byte a key, still 243 MB for the largest
-- blocks); and no sets, with every block of the layer read again from the
-- node whenever keys enter, up to 7.8 GB on Bitcoin Cash.
module Haskoin.Indexer.Wallet.Tip.KeySets
  ( keySetsOf,
    uniqueKeys,
    mappedBytes,
  )
where

import Control.Exception (bracket, finally)
import Control.Monad (void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Unsafe qualified as BU
import Data.Vector.Storable qualified as VS
import Data.Word (Word8)
import Foreign.C.Error (throwErrno)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Concurrent qualified as Concurrent
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr, nullPtr, plusPtr)
import Haskoin.Indexer.Kernel.Sort (Layout (..), sortRecords)
import Haskoin.Indexer.Scan.AddressKey (addressKeySize)
import Haskoin.Indexer.Wallet.Rest.Block (CheckedBlock (..))
import System.Directory (removeFile)
import System.IO (hClose, openBinaryTempFile)
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)
import System.Posix.Types (COff (..), Fd (..))

-- | The key sets of a block, each sorted and each key once, kept on the
-- drive in a file of a folder ('mappedBytes'): the keys of its outputs,
-- and those of the outputs that it spends.
keySetsOf :: FilePath -> CheckedBlock -> IO (ByteString, ByteString)
keySetsOf folder block = do
  let outputs = sortedKeys 32 (VS.unsafeCast block.outputs)
      spent = sortedKeys 40 (VS.unsafeCast block.inputs)
  both <- mappedBytes folder [outputs, spent]
  pure (BS.take (BS.length outputs) both, BS.drop (BS.length outputs) both)

-- | The keys of the records of a size of a scan, sorted and each once:
-- the key of a record is at 16, and its byte 28 is 0 when it has none
-- ("Haskoin.Indexer.Wallet.Rest.Block").
sortedKeys :: Int -> VS.Vector Word8 -> ByteString
sortedKeys size bytes =
  let count = VS.length bytes `div` size
      keyed = [at | at <- [0 .. count - 1], VS.unsafeIndex bytes (size * at + 28) /= 0]
      packed = BI.unsafeCreate (addressKeySize * length keyed) $ \out ->
        VS.unsafeWith bytes $ \from ->
          mapM_ (\(n, at) -> copyBytes (out `plusPtr` (addressKeySize * n)) (from `plusPtr` (size * at + 16)) addressKeySize) (zip [0 ..] keyed)
   in either (error . ("the sort of the keys of a block: " <>) . show) uniqueKeys (sortRecords Layout {recordSize = addressKeySize, keyOffset = 0, keySize = addressKeySize} packed)

-- | Sorted keys of 12 bytes, each once: a key that repeats the one
-- before it is left out.
uniqueKeys :: ByteString -> ByteString
uniqueKeys sorted =
  BI.unsafeCreateUptoN (BS.length sorted) $ \out ->
    BU.unsafeUseAsCString sorted $ \chars -> do
      let from = castPtr chars :: Ptr Word8
          keyAt pointer n = pointer `plusPtr` (addressKeySize * n)
          go n kept
            | n >= count = pure (addressKeySize * kept)
            | otherwise = do
                repeated <- if kept == 0 then pure False else (== 0) <$> BI.memcmp (keyAt out (kept - 1)) (keyAt from n) addressKeySize
                if repeated
                  then go (n + 1) kept
                  else copyBytes (keyAt out kept) (keyAt from n) addressKeySize >> go (n + 1) (kept + 1)
      go 0 (0 :: Int)
  where
    count = BS.length sorted `div` addressKeySize

-- | Pieces of bytes, one after the other, kept on the drive instead of the
-- heap: written to a new file of a folder, which is mapped into memory,
-- read only, and whose name is deleted at once (see the head of the
-- module). No bytes make no file.
mappedBytes :: FilePath -> [ByteString] -> IO ByteString
mappedBytes folder pieces
  | size == 0 = pure BS.empty
  | otherwise = do
      (path, handle) <- openBinaryTempFile folder "tip-keys.new"
      let mapped = do
            mapM_ (BS.hPut handle) pieces
            hClose handle
            bracket (openFd path ReadOnly defaultFileFlags) closeFd (mapFile size)
      mapped `finally` (hClose handle >> removeFile path)
  where
    size = sum (map BS.length pieces)

-- | The bytes of a file, mapped into memory, read only, until the
-- collector finds them unused. The mapping holds the file without its
-- descriptor.
mapFile :: Int -> Fd -> IO ByteString
mapFile size (Fd descriptor) = do
  pointer <- c_mmap nullPtr (fromIntegral size) protRead mapShared descriptor 0
  when (pointer == nullPtr `plusPtr` (-1)) (throwErrno "mmap of the key sets of a block")
  memory <- Concurrent.newForeignPtr (castPtr pointer) (void (c_munmap pointer (fromIntegral size)))
  pure (BI.fromForeignPtr0 memory size)

foreign import capi unsafe "sys/mman.h mmap"
  c_mmap :: Ptr Word8 -> CSize -> CInt -> CInt -> CInt -> COff -> IO (Ptr Word8)

foreign import capi unsafe "sys/mman.h munmap"
  c_munmap :: Ptr Word8 -> CSize -> IO CInt

foreign import capi "sys/mman.h value PROT_READ" protRead :: CInt

foreign import capi "sys/mman.h value MAP_SHARED" mapShared :: CInt
