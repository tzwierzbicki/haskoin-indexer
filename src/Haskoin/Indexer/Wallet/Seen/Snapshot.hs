{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Seen.Snapshot
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The checks of the seen set of wallet mode: whether an address key was
-- paid in a folded block, on a snapshot of the runs that stays readable
-- while the writer merges.
--
-- == The problem
--
-- When an address starts to be watched, a check says whether a folded
-- block paid it: if one did, the wallet index has no history of it, and
-- must find it in the whole chain before it answers. It must never
-- say "not seen" for a key that the set holds: a missed key is a wrong
-- answer. It may say "seen" for a key that it does not hold: a false
-- alarm, with the chance that "Haskoin.Indexer.Wallet.Seen.Coder"
-- gives. The answers read while the follower folds and merges, as they
-- read the whole index while it folds ("Haskoin.Indexer.Follow").
--
-- == The design
--
-- A snapshot holds every file that one state of the set names open, with
-- the tables of first fingerprints of the writer, which it shares. A
-- file that a later merge deletes stays on the drive while a snapshot
-- holds it open, so a snapshot reads the state it was opened on, whole,
-- until 'closeSnapshot'. The caller counts the users of a snapshot, as
-- the follower counts those of an index, and closes it after the last.
--
-- A check of one key reads, in each file whose part holds its
-- fingerprint, the one block whose first fingerprint is the last not
-- above it: no read when the fingerprint is the first of a block or is
-- below the first of the file. It stops at the first file that holds the
-- fingerprint, so a key that is not seen costs a read in every file of
-- its part: one for each run. A check of many keys ('seenMask') reads
-- each block once for all the keys that fall in it, many blocks at once.
module Haskoin.Indexer.Wallet.Seen.Snapshot
  ( Snapshot,
    SnapshotFile (..),
    openSnapshot,
    snapshotOf,
    snapshotFiles,
    closeSnapshot,
    isSeen,
    seenMask,
    seenAmong,
  )
where

import Control.Concurrent.Async (forConcurrently)
import Control.Exception (evaluate, onException)
import Control.Monad (forM, forM_)
import Control.Monad.ST (runST)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Vector.Unboxed qualified as VU
import Data.Vector.Unboxed.Mutable qualified as VUM
import Haskoin.Indexer.Exceptions (closeEach)
import Haskoin.Indexer.Files.Manifest (fileNameText)
import Haskoin.Indexer.Files.Sorted (recordsBelow)
import Haskoin.Indexer.Node.BlockFiles (File (..))
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Settled.Index (positionedFile)
import Haskoin.Indexer.Wallet.Seen.Coder (Width, blockBytes, decodeBlock, fingerprint, widthBytes)
import Haskoin.Indexer.Wallet.Seen.State (Part, RunFile (..), Run (..), SeenState (..), bytesOf, partHigh, partLow, valueOf)
import Haskoin.Indexer.Wallet.Seen.Writer (Writer, writerFolder, writerState, writerTables)
import System.FilePath ((</>))
import System.Posix.Files (fileSize)
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)
import System.Posix.Files qualified as Files (getFdStatus)

-- | A file of a snapshot: its part, its table of first fingerprints, and
-- its bytes, read at a place.
data SnapshotFile = SnapshotFile
  { part :: !Part,
    table :: !ByteString,
    file :: !(File IO)
  }

-- | The files of one state of a seen set, open: see the head of the
-- module.
data Snapshot = Snapshot
  { width :: !Width,
    files :: ![SnapshotFile],
    close :: !(IO ())
  }

-- | Opens every file of the state of a writer, for checks that read that
-- state whatever the writer does after.
openSnapshot :: Writer -> IO Snapshot
openSnapshot writer = do
  let state = writerState writer
  opened <- newIORef []
  let closeAll = readIORef opened >>= closeEach . map closeFd
  files <-
    ( forM [file | run <- state.runs, file <- run.files] $ \runFile -> do
        let path = writerFolder writer </> fileNameText runFile.name
        fd <- openFd path ReadOnly defaultFileFlags
        atomicModifyIORef' opened (\fds -> (fd : fds, ()))
        size <- fromIntegral . fileSize <$> Files.getFdStatus fd
        table <- maybe (ioError (userError ("the seen set has no table of " <> path))) pure (Map.lookup runFile.name (writerTables writer))
        pure SnapshotFile {part = runFile.part, table, file = positionedFile path size fd}
      )
      `onException` closeAll
  pure Snapshot {width = state.width, files, close = closeAll}

-- | A snapshot of files that the caller gives, with the action that
-- closes them: for tests that count the reads.
snapshotOf :: Width -> [SnapshotFile] -> IO () -> Snapshot
snapshotOf width files close = Snapshot {width, files, close}

-- | The files of a snapshot.
snapshotFiles :: Snapshot -> [SnapshotFile]
snapshotFiles snapshot = snapshot.files

-- | Closes the files of a snapshot. No check may run on it after.
closeSnapshot :: Snapshot -> IO ()
closeSnapshot snapshot = snapshot.close

-- | Where a fingerprint is in a file, by its table.
data Place
  = -- | below the first fingerprint of the file: not in it
    Below
  | -- | the first fingerprint of a block: in it
    First
  | -- | in this block, if in the file
    InBlock !Int

-- | The place of a fingerprint in a file, by its table.
placeOf :: Width -> ByteString -> ByteString -> Place
placeOf width table fp
  | below < count && entry below == fp = First
  | below == 0 = Below
  | otherwise = InBlock (below - 1)
  where
    bytes = widthBytes width
    count = BS.length table `div` bytes
    below = recordsBelow bytes fp table
    entry i = BS.take bytes (BS.drop (i * bytes) table)

-- | Whether a part holds a fingerprint.
holds :: Width -> Part -> ByteString -> Bool
holds width part fp = let value = valueOf fp in value >= partLow width part && value < partHigh width part

-- | The fingerprints of a block of a file, read and decoded.
blockOf :: Width -> SnapshotFile -> Int -> IO (Either String ByteString)
blockOf width file block = do
  bytes <- file.file.range (block * blockBytes) blockBytes
  pure (decodeBlock width (BS.take (widthBytes width) (BS.drop (block * widthBytes width) file.table)) bytes)

-- | Whether sorted fingerprints hold one.
among :: Width -> ByteString -> ByteString -> Bool
among width fingerprints fp =
  let bytes = widthBytes width
      at = recordsBelow bytes fp fingerprints
   in at < BS.length fingerprints `div` bytes && BS.take bytes (BS.drop (at * bytes) fingerprints) == fp

-- | Whether the seen set holds the fingerprint of an address key: 'False'
-- only when no file of the snapshot holds it. A block that does not
-- decode, or a file shorter than its table, ends with the reason, and
-- never with 'False'.
isSeen :: Snapshot -> AddressKey -> IO (Either String Bool)
isSeen snapshot key = go [file | file <- snapshot.files, holds width file.part fp]
  where
    width = snapshot.width
    fp = fingerprint width key
    go = \case
      [] -> pure (Right False)
      file : rest -> case placeOf width file.table fp of
        First -> pure (Right True)
        Below -> go rest
        InBlock block ->
          blockOf width file block >>= \case
            Left why -> pure (Left why)
            Right decoded
              | among width decoded fp -> pure (Right True)
              | otherwise -> go rest

-- | For each of sorted fingerprints, which may repeat, whether the seen
-- set holds it: one read for each block that one of them may be in,
-- many blocks at once. A block that does not decode ends the check with
-- the reason.
--
-- The fingerprints found in a block are kept as an unboxed vector, built
-- as soon as the block is read: a lazy list of them would hold the
-- decoded block until the end, and a batch of 100,001 keys reads a block
-- for most keys in each run.
seenMask :: Snapshot -> ByteString -> IO (Either String (VU.Vector Bool))
seenMask snapshot fingerprints = do
  -- For each file, the blocks to read with the fingerprints of each, and
  -- the fingerprints that the table alone finds
  results <- forM snapshot.files $ \file -> do
    let (lowAt, highAt) = rangeIn file.part
        places = [(i, placeOf width file.table (fpAt i)) | i <- [lowAt .. highAt - 1]]
        blocks = groupByBlock [(block, i) | (i, InBlock block) <- places]
    firsts <- evaluate (VU.fromList [i | (i, First) <- places])
    found <- forConcurrentlyIn 32 blocks $ \(block, indices) ->
      blockOf width file block >>= traverse (\decoded -> evaluate (VU.fromList [i | i <- indices, among width decoded (fpAt i)]))
    pure (VU.concat . (firsts :) <$> sequence found)
  pure $ do
    seen <- sequence results
    pure $ runST $ do
      mask <- VUM.replicate count False
      forM_ seen (VU.mapM_ (\i -> VUM.write mask i True))
      VU.freeze mask
  where
    width = snapshot.width
    bytes = widthBytes width
    count = BS.length fingerprints `div` bytes
    fpAt i = BS.take bytes (BS.drop (i * bytes) fingerprints)
    -- The indices of the fingerprints that a part may hold
    rangeIn part =
      let low = recordsBelow bytes (bytesOf width (partLow width part)) fingerprints
          highValue = partHigh width part
          high = if highValue >= 2 ^ (8 * bytes) then count else recordsBelow bytes (bytesOf width highValue) fingerprints
       in (low, high)
    -- Sorted fingerprints fall in blocks in order
    groupByBlock = \case
      [] -> []
      (block, i) : rest -> let (same, other) = span ((== block) . fst) rest in (block, i : map snd same) : groupByBlock other

-- | The address keys, of any order, that the seen set holds: the
-- check of a window of 100,001 addresses when an account is added. A
-- key whose fingerprint another key shares is seen with it.
seenAmong :: Snapshot -> [AddressKey] -> IO (Either String [AddressKey])
seenAmong snapshot keys = do
  let fps = map (fingerprint snapshot.width) keys
      sorted = sort fps
  mask <- seenMask snapshot (BS.concat sorted)
  pure $ do
    flags <- mask
    let seenFps = Map.fromList (zip sorted (VU.toList flags))
    pure [key | (key, fp) <- zip keys fps, Map.findWithDefault False fp seenFps]

-- | Runs an action on each item, so many at a time, and gives the
-- results in the order of the items.
forConcurrentlyIn :: Int -> [a] -> (a -> IO b) -> IO [b]
forConcurrentlyIn lanes items action = do
  let numbered = zip [0 :: Int ..] items
      lane k = [x | (i, x) <- numbered, i `mod` lanes == k]
  parts <- forConcurrently [0 .. min lanes (length items) - 1] (mapM action . lane)
  -- Back to the order of the items: lane k holds items k, k + lanes, ...
  pure (interleave parts)
  where
    interleave parts
      | all null parts = []
      | otherwise = [x | x : _ <- parts] <> interleave (map (drop 1) parts)
