{-# LANGUAGE CApiFFI #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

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
-- The tip layer holds up to 243 blocks, and up to 531 while the index is
-- far behind its node (the larger folds of "Haskoin.Indexer.Wallet.Index"),
-- and a key set costs 12 bytes a key. A block of Bitcoin Cash of 32 MB
-- pays up to a million keys: 243 of them held 1.2 to 2.6 GB of key sets
-- in memory (measured), where the rest of the wallet index holds tens of
-- megabytes. Yet the sets are read only when keys enter the window, a
-- search of a few pages in each block, and by a fold, once, in order.
--
-- == The design
--
-- The sets of a block are written to a file of the folder of the wallet
-- that has no name, and that is mapped into memory, read only
-- ('mappedBytes'). They read as any 'ByteString', so the
-- searches and the fold do not change; the system reads their pages from
-- the drive when asked, and drops them from memory again as it does for
-- any file. A search then reads back the pages that it needs: 1,000 keys
-- that entered the window, looked for in 100 blocks of 32 MB, took 94 ms
-- with every page in memory, and 338 ms when the system had dropped
-- pages that 1,791 reads from the drive brought back (measured).
--
-- The blocks share their files. A first sync of Bitcoin connects 980,000
-- blocks, most of them with sets of some kilobytes, and a file made,
-- mapped and deleted for each of them cost more than the write of the
-- sets: 44 s of the 66 s that they took of the thread of the steps, the
-- limit of that sync (measured, 2026-12-25). So a t'KeySetRoom' holds one
-- file of 'sharedBytes' (16 MiB), mapped whole once, and each block takes
-- the next bytes of it; the block that does not fit starts a new file, as
-- large as its sets if they are larger than that. The file has its size
-- from the start and takes room on the drive only as it is written.
--
-- The sets of a block are a slice of the mapping, which lives as long as
-- one of its slices: when the last block of a file left the layer and the
-- collector finds its sets unused, it unmaps the file, and the system
-- frees its room on the drive. No code counts the blocks of a file. The
-- price is room: a file stays whole until its last block is folded, so
-- the layer holds up to one file of 16 MiB more on the drive than its
-- sets.
--
-- A write takes bytes of the file that no slice covers, and never the
-- bytes of a write before it, not even when the block of that write was
-- refused after it: a slice never changes. That is why the room is a
-- variable and not a part of the value of the wallet, which a caller may
-- go on from twice.
--
-- A stop leaves no file: it has no name. A stop between the creation of
-- a file and the deletion of its name leaves a file named
-- @tip-keys….new@, which a start of the store deletes, as every file
-- whose name ends with @.new@ ("Haskoin.Indexer.Wallet.Store").
--
-- The sort and the write are two steps. 'sortedKeySets' is pure: the
-- follower runs it in the reader thread that read the block
-- ("Haskoin.Indexer.Wallet.Follow.Steps", t'Haskoin.Indexer.Wallet.Follow.Steps.BlockSorts'),
-- so that the thread of the steps, which every block goes through, does
-- not sort. 'mappedKeySets' writes the sets, in the thread of the steps, by
-- the rule of the failures below. The sorted sets stay in memory only
-- until that write: a few blocks at most, those that the readers hold
-- ahead.
--
-- == Failures
--
-- 'mappedKeySets' runs before any write of the step that connects a block
-- ("Haskoin.Indexer.Wallet.Index"): a full drive or a mapping that fails
-- throws, and leaves the wallet and its files as they were, so the
-- caller may run the step again (the follower of wallet mode does, after
-- a pause). A write that failed takes no room of the shared file: the
-- next one goes to the same place. An error of the
-- drive on a page that a search reads cannot come back as an exception:
-- the system ends the program (@SIGBUS@), and a start reads the blocks
-- of the tip layer again from the node.
--
-- Rejected: the sets in memory (above), also only those of small blocks,
-- outside the heap (up to 531 sets of 100 kB, 53 MB more at the peak of a
-- first sync of Bitcoin, for a write of 25 µs a block); a file kept open
-- for each block, read at a place (up to 532 descriptors, against a limit
-- of 1,024 on many systems); a filter in memory that may answer yes for a key that
-- the block does not hold (at 1 byte a key, still 531 MB for the largest
-- blocks); and no sets, with every block of the layer read again from the
-- node whenever keys enter, up to 7.8 GB on Bitcoin Cash.
module Haskoin.Indexer.Wallet.Tip.KeySets
  ( KeySets (..),
    sortedKeySets,
    uniqueKeys,

    -- * On the drive
    KeySetRoom,
    newKeySetRoom,
    closeKeySetRoom,
    mappedKeySets,
    mappedBytes,
    sharedBytes,
  )
where

import Control.Concurrent.MVar (MVar, modifyMVarMasked, modifyMVarMasked_, newMVar)
import Control.Exception (bracketOnError, onException)
import Control.Monad (foldM_, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Unsafe qualified as BU
import Data.Vector.Storable qualified as VS
import Data.Word (Word8)
import Foreign.C.Error (throwErrno)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Concurrent qualified as Concurrent
import Foreign.ForeignPtr (ForeignPtr)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr, nullPtr, plusPtr)
import Foreign.Storable (Storable (..))
import Haskoin.Indexer.Scan.AddressKey (addressKeySize)
import Haskoin.Indexer.Wallet.Rest.Block (CheckedBlock (..))
import Sediment.Drive (writeAt)
import Sediment.Sort (sortedFields)
import System.Directory (removeFile)
import System.IO (openBinaryTempFile)
import System.Posix.Files (setFdSize)
import System.Posix.IO (closeFd, handleToFd)
import System.Posix.Types (COff (..), Fd (..))

-- | The key sets of a block in memory, each sorted and each key once:
-- the keys of its outputs, and those of the outputs that it spends. Built
-- apart from their write to the drive ('mappedKeySets') so that a reader
-- thread of the first sync can sort them while the thread of the steps,
-- which every block goes through, only writes them
-- ("Haskoin.Indexer.Wallet.Follow.Steps").
data KeySets = KeySets
  { outputs :: !ByteString,
    spent :: !ByteString
  }
  deriving (Eq, Show)

-- | The key sets of a block, sorted, in memory: pure, and the same bytes
-- in any thread.
sortedKeySets :: CheckedBlock -> KeySets
sortedKeySets block =
  KeySets
    { outputs = sortedKeys block.outputs,
      spent = sortedKeys block.inputs
    }

-- | The keys of the records of a scan, sorted and each once: the records
-- are outputs or inputs of a t'CheckedBlock', whose first 32 bytes are an
-- output; its key is at 16, and its byte 28 is 0 when it has none
-- ("Haskoin.Indexer.Wallet.Rest.Block").
sortedKeys :: forall record. (Storable record) => VS.Vector record -> ByteString
sortedKeys records = uniqueKeys (sortedFields size 16 addressKeySize hasKey bytes)
  where
    bytes = VS.unsafeCast records :: VS.Vector Word8
    size = sizeOf (undefined :: record)
    hasKey at = VS.unsafeIndex bytes (size * at + 28) /= 0

-- | Sorted keys of 12 bytes, each once: a key that repeats the one
-- before it is left out. Each run of keys with no repeat is copied at
-- once.
uniqueKeys :: ByteString -> ByteString
uniqueKeys sorted =
  BI.unsafeCreateUptoN (BS.length sorted) $ \out ->
    BU.unsafeUseAsCString sorted $ \chars -> do
      let keyAt n = castPtr chars `plusPtr` (addressKeySize * n) :: Ptr Word8
          -- Copies the keys of a run, from a start up to an end, after
          -- the bytes written: the bytes written then
          copyRun start end written = do
            copyBytes (out `plusPtr` written) (keyAt start) (addressKeySize * (end - start))
            pure (written + addressKeySize * (end - start))
          go n start written
            | n >= count = copyRun start count written
            | otherwise = do
                repeated <- (== 0) <$> BI.memcmp (keyAt (n - 1)) (keyAt n) addressKeySize
                if repeated
                  then copyRun start n written >>= go (n + 1) (n + 1)
                  else go (n + 1) start written
      go 1 0 0
  where
    count = BS.length sorted `div` addressKeySize

-- | Where the key sets of the next blocks go: the file of a folder that
-- the blocks share, with its bytes taken so far (see the head of the
-- module). One for each open wallet index.
data KeySetRoom = KeySetRoom
  { folder :: !FilePath,
    -- | none before the first set, and once closed
    shared :: !(MVar (Maybe SharedFile))
  }

-- | A file with no name that the sets of several blocks share: its
-- descriptor, for the writes, its bytes mapped into memory, read only,
-- its size, and the bytes that the sets took.
data SharedFile = SharedFile
  { descriptor :: !Fd,
    memory :: !(ForeignPtr Word8),
    size :: !Int,
    taken :: !Int
  }

-- | The room of a folder, with no file yet.
newKeySetRoom :: FilePath -> IO KeySetRoom
newKeySetRoom folder = KeySetRoom folder <$> newMVar Nothing

-- | Closes the file that the next sets would go to. The sets given stay
-- readable: a mapping holds its file without the descriptor.
closeKeySetRoom :: KeySetRoom -> IO ()
closeKeySetRoom room = modifyMVarMasked_ room.shared (\now -> Nothing <$ mapM_ (closeFd . (.descriptor)) now)

-- | The bytes of a file that blocks share: 16 MiB, the sets of some 110
-- to 160 late blocks of Bitcoin. Larger files would keep more room on the
-- drive for blocks that were folded; the cost of a file, about 0.1 ms, is
-- nothing already for so many blocks.
sharedBytes :: Int
sharedBytes = 16 * 1024 * 1024

-- | The key sets of a block kept on the drive ('mappedBytes'): the keys
-- of its outputs, and those of the outputs that it spends. It throws when
-- they cannot be written, or a new file cannot be made or mapped.
mappedKeySets :: KeySetRoom -> KeySets -> IO (ByteString, ByteString)
mappedKeySets room sets = do
  both <- mappedBytes room [sets.outputs, sets.spent]
  pure (BS.take (BS.length sets.outputs) both, BS.drop (BS.length sets.outputs) both)

-- | Pieces of bytes, one after the other, kept on the drive instead of the
-- heap: written to the shared file of a room, or to a new one when they
-- do not fit in what is left of it, and read from its mapping. No bytes
-- make no file.
mappedBytes :: KeySetRoom -> [ByteString] -> IO ByteString
mappedBytes room pieces
  | needed == 0 = pure BS.empty
  | otherwise = modifyMVarMasked room.shared $ \case
      Just file | file.size - file.taken >= needed -> append file
      full -> bracketOnError (newSharedFile room.folder (max sharedBytes needed)) (closeFd . (.descriptor)) $ \file ->
        append file <* mapM_ (closeFd . (.descriptor)) full
  where
    needed = sum (map BS.length pieces)
    append file = do
      foldM_ (writePiece file) file.taken pieces
      pure (Just file {taken = file.taken + needed}, BS.take needed (BS.drop file.taken (BI.fromForeignPtr0 file.memory file.size)))
    -- Writes a piece at a place of the file: the place after it
    writePiece file at piece = do
      BU.unsafeUseAsCStringLen piece $ \(bytes, count) -> writeAt "the key sets of a block" file.descriptor at (castPtr bytes) count
      pure (at + BS.length piece)

-- | A new file of a folder of this size, which takes no room on the drive
-- until it is written, mapped into memory whole, and its name deleted.
newSharedFile :: FilePath -> Int -> IO SharedFile
newSharedFile folder size = do
  (path, handle) <- openBinaryTempFile folder "tip-keys.new"
  removeFile path
  descriptor <- handleToFd handle
  memory <- (setFdSize descriptor (fromIntegral size) >> mapFile size descriptor) `onException` closeFd descriptor
  pure SharedFile {descriptor, memory, size, taken = 0}

-- | The bytes of a file, mapped into memory, read only, until the
-- collector finds them unused. The mapping holds the file without its
-- descriptor.
mapFile :: Int -> Fd -> IO (ForeignPtr Word8)
mapFile size (Fd descriptor) = do
  pointer <- c_mmap nullPtr (fromIntegral size) protRead mapShared descriptor 0
  when (pointer == nullPtr `plusPtr` (-1)) (throwErrno "mmap of the key sets of the tip layer")
  Concurrent.newForeignPtr pointer (void (c_munmap pointer (fromIntegral size)))

foreign import capi unsafe "sys/mman.h mmap"
  c_mmap :: Ptr Word8 -> CSize -> CInt -> CInt -> CInt -> COff -> IO (Ptr Word8)

foreign import capi unsafe "sys/mman.h munmap"
  c_munmap :: Ptr Word8 -> CSize -> IO CInt

foreign import capi "sys/mman.h value PROT_READ" protRead :: CInt

foreign import capi "sys/mman.h value MAP_SHARED" mapShared :: CInt
