{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Build.PartsFile
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- A file that several tasks write at once, each its part, whose checksum
-- is made meanwhile from the memory of the tasks.
--
-- == The problem
--
-- Steps 4 and 5 of the first build write the two largest sorted files of
-- the index, 49 GB and 18 GB on mainnet, by buckets: many tasks write at
-- once, each at its place. The manifest holds the XXH64 of each file,
-- which takes the bytes in the order of the file and cannot be put
-- together from the checksums of parts. A step that reads its file back
-- for it, when all is written, has one thread at work and waits for the
-- drive: 45 of the 114 seconds of step 4 on mainnet, with 24 cores.
--
-- == The checksum
--
-- One thread makes the checksum beside the tasks ('checksumOfParts'). A
-- task offers the bytes of its part, by the rank of the part in the file,
-- while it writes them ('writePart'), and keeps their memory until the
-- checksum has passed them. The thread takes the parts in the order of
-- their ranks, and looks at the bytes where they are: it copies only a
-- piece that lies in several parts. Nothing is read from the drive.
--
-- The parts must be started in the order of their ranks: a part that
-- waits for the checksum waits for the parts before it.
-- "Sediment.Tasks" gives its jobs in their order.
--
-- == The writes to the drive
--
-- A write gives its bytes to the system, which writes them to the drive
-- later. The sync at the end of the step waits for what is left: gigabytes,
-- as nothing takes time any more between the last write and the sync. So
-- 'writePart' has the system start on the bytes of a part at once, and does
-- not wait for them.
--
-- == Failures and stops
--
-- A task that fails, or that is stopped, takes its bytes back before it
-- lets go of their memory, and waits for the thread if it looks at them:
-- the time to go through 1 MiB at most. The failure ends the thread of
-- the checksum, and a failure of that thread stops the tasks. The call
-- returns when all of them have ended.
--
-- == Rejected
--
-- A thread that reads the file behind the tasks, from the cache of the
-- system. It copies every byte once more, and where the cache is small,
-- as with 8 GB or in a build inside a memory limit, it reads the file
-- from the drive while the step needs the drive for its own work.
module Haskoin.Indexer.Build.PartsFile
  ( Parts,
    checksumOfParts,
    writePart,
    withPart,
  )
where

import Control.Concurrent.Async (concurrently)
import Control.Concurrent.STM (TVar, atomically, check, modifyTVar', newTVarIO, readTVar, readTVarIO, retry, writeTVar)
import Control.Exception (finally, mask, onException, uninterruptibleMask_)
import Control.Monad (when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafePackCStringLen)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.Word (Word8)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Sediment.Checksum (Checksum, checksumOf)
import Sediment.Drive (timed, writeAt)
import Sediment.File (File (..))
import System.Posix.Fcntl (Advice (AdviceDontNeed), fileAdvise)
import System.Posix.Types (Fd)

-- | The parts of a file on their way to its checksum.
data Parts = Parts
  { -- | where the bytes of each part that has a task are, and their count
    offered :: !(TVar (IntMap (Ptr Word8, Int))),
    -- | the first part that the checksum has not passed
    next :: !(TVar Int),
    -- | whether the thread of the checksum looks at the bytes of that part
    looking :: !(TVar Bool)
  }

-- | Runs an action that writes a file of this count of parts, and makes
-- the checksum of the file beside it. The action must give each part, by
-- its rank from 0, to 'writePart' once. See the head of the module.
checksumOfParts :: Int -> (Parts -> IO a) -> IO (a, Checksum)
checksumOfParts count write = do
  parts <- Parts <$> newTVarIO IntMap.empty <*> newTVarIO 0 <*> newTVarIO False
  passed <- newIORef 0
  let file =
        File
          { size = ioError (userError "the size of a file is not known while its parts are written"),
            -- 'checksumOf' asks for one piece after the other, and is done
            -- with a piece when it asks for the next
            range = \_ wanted -> nextPiece parts count passed wanted
          }
  concurrently (write parts) (checksumOf file `finally` atomically (writeTVar parts.looking False))

-- | Writes a part at its place in the file, through a descriptor that no
-- other thread uses, and gives its bytes to the checksum: the place, then
-- the bytes and their count. Gives the seconds of the write, and those
-- that the part then waited for the checksum. The path is for the message
-- of a failed write.
writePart :: Parts -> Int -> FilePath -> Fd -> Int -> Ptr Word8 -> Int -> IO (Double, Double)
writePart parts part path descriptor at start size = do
  (((), writing), waited) <- withPart parts part start size . timed $ do
    writeAt path descriptor at start size
    -- Linux starts to write the bytes to the drive on this advice, and
    -- drops from its cache only those that are there already. A count of
    -- 0 would stand for the rest of the file.
    when (size > 0) (fileAdvise descriptor (fromIntegral at) (fromIntegral size) AdviceDontNeed)
  pure (writing, waited)

-- | Offers the bytes of a part to the checksum while an action writes
-- them, and returns when the checksum has passed them too: their memory
-- is then free for another use. Gives what the action gives, and the
-- seconds that the part waited for the checksum after its action. Tests
-- use it with actions of their own.
--
-- When it throws, the checksum does not look at the memory any more.
withPart :: Parts -> Int -> Ptr Word8 -> Int -> IO a -> IO (a, Double)
withPart parts part start size write =
  mask $ \restore -> do
    atomically (modifyTVar' parts.offered (IntMap.insert part (start, size)))
    restore ((,) <$> write <*> (snd <$> timed waitPassed)) `onException` uninterruptibleMask_ takeBack
  where
    waitPassed = atomically (readTVar parts.next >>= check . (> part))
    takeBack = do
      atomically (modifyTVar' parts.offered (IntMap.delete part))
      atomically $ do
        next <- readTVar parts.next
        looking <- readTVar parts.looking
        check (next /= part || not looking)

-- | The next bytes of the file, as many as asked but at its end: waits
-- until the parts that hold them are offered. The bytes are those of the
-- task itself when one part has them all, and are good until the next
-- call; the reference counts the bytes given of the part that is next.
nextPiece :: Parts -> Int -> IORef Int -> Int -> IO ByteString
nextPiece parts count passed wanted = look False >> gather wanted []
  where
    look = atomically . writeTVar parts.looking
    gather missing copies = do
      part <- readTVarIO parts.next
      if missing == 0 || part == count
        then pure (BS.concat (reverse copies))
        else do
          (start, size) <- atomically $ do
            offer <- readTVar parts.offered >>= maybe retry pure . IntMap.lookup part
            offer <$ writeTVar parts.looking True
          from <- readIORef passed
          let bytes = min missing (size - from)
              there = (castPtr start `plusPtr` from, bytes)
          writeIORef passed (from + bytes)
          if bytes == wanted
            then unsafePackCStringLen there
            else do
              copy <- BS.packCStringLen there
              if from + bytes == size then passOn part else look False
              gather (missing - bytes) (copy : copies)
    passOn part = do
      writeIORef passed 0
      atomically $ do
        writeTVar parts.looking False
        writeTVar parts.next (part + 1)
        modifyTVar' parts.offered (IntMap.delete part)
