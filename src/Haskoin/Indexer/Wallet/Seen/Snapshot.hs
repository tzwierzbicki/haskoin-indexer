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
    seenAmongBytes,
  )
where

import Control.Concurrent.Async (forConcurrently)
import Control.Exception (evaluate, onException)
import Control.Monad (foldM, forM, forM_)
import Control.Monad.ST (runST)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short (toShort)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Vector.Unboxed qualified as VU
import Data.Vector.Unboxed.Mutable qualified as VUM
import Haskoin.Indexer.Exceptions (closeEach)
import Haskoin.Indexer.Files.Manifest (fileNameText)
import Haskoin.Indexer.Files.Sorted (recordsBelow)
import Haskoin.Indexer.Node.BlockFiles (File (..))
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), addressKeySize)
import Haskoin.Indexer.Settled.Index (positionedFile)
import Haskoin.Indexer.Wallet.Seen.Coder (Width, blockBytes, decodeBlock, fingerprint, fingerprintsOf, widthBytes)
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
-- The places of the fingerprints, the blocks to read and the indices
-- found are unboxed vectors, and what a file keeps until the end is
-- copied to its size: a slice keeps the array of all the indices that it
-- was cut from. A batch of 200,000 keys, the first window of an account
-- that a start adds, held 24 MB more than the store with lists of indices
-- and places, and holds 4.4 MB (measured on testnet4 on 2026-12-09).
-- Sorted fingerprints fall in the blocks of a file in order, so a block
-- is read for a run of indices, by one of 32 threads; each keeps
-- the indices found, a vector for each block, built as soon as the block
-- is read: a lazy list of them would hold the decoded block until the
-- end.
seenMask :: Snapshot -> ByteString -> IO (Either String (VU.Vector Bool))
seenMask snapshot fingerprints = do
  -- For each file, the fingerprints that the table alone finds, and
  -- those found in the blocks that the others may be in
  results <- forM snapshot.files $ \file -> do
    let (lowAt, highAt) = rangeIn file.part
        places = VU.generate (highAt - lowAt) (\k -> placeCode (placeOf width file.table (fpAt (lowAt + k))))
        runs = blockRuns lowAt places
    firsts <- evaluate (VU.force (VU.map (+ lowAt) (VU.findIndices (== firstCode) places)))
    found <- forConcurrently [0 .. min lanes (VU.length runs) - 1] $ \lane ->
      runExceptT (foldM (readRun file runs) [] [lane, lane + lanes .. VU.length runs - 1])
    pure (VU.concat . (firsts :) . concat <$> sequence found)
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
    -- The threads that read the blocks of a file
    lanes = 32
    -- The indices found in the block of a run, kept with those before,
    -- at once: a lazy list would keep each vector, empty or not, with
    -- the array of the run that it was cut from
    readRun file runs kept r = do
      let (block, from, to) = runs VU.! r
      decoded <- ExceptT (blockOf width file block)
      hits <- lift (evaluate (VU.filter (among width decoded . fpAt) (VU.enumFromN from (to - from))))
      pure $! if VU.null hits then kept else VU.force hits : kept

-- | A 'Place' as a number: the block, or 'firstCode', or 'belowCode'.
placeCode :: Place -> Int
placeCode = \case
  InBlock block -> block
  First -> firstCode
  Below -> belowCode

firstCode, belowCode :: Int
firstCode = -1
belowCode = -2

-- | The runs of places of one block, from places by rising index from an
-- offset: the block, the first index of the run and the index past it.
blockRuns :: Int -> VU.Vector Int -> VU.Vector (Int, Int, Int)
blockRuns offset places = VU.unfoldr next 0
  where
    count = VU.length places
    next k
      | k >= count = Nothing
      | places VU.! k < 0 = next (k + 1)
      | otherwise =
          let block = places VU.! k
              end = maybe count (+ k) (VU.findIndex (/= block) (VU.drop k places))
           in Just ((block, offset + k, offset + end), end)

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

-- | 'seenAmong' of keys given one after the other, 'addressKeySize'
-- bytes each, in their order: the check of the first window of an
-- account that a later start adds, 200,000 keys, with no list of them.
-- The fingerprints are sorted packed, and only the keys that the seen
-- set holds are made, which are few.
seenAmongBytes :: Snapshot -> ByteString -> IO (Either String [AddressKey])
seenAmongBytes snapshot keys = case fingerprintsOf snapshot.width keys of
  Left why -> pure (Left why)
  Right sorted -> do
    mask <- seenMask snapshot sorted
    pure $ do
      flags <- mask
      let seenPrints = Set.fromList [BS.take bytes (BS.drop (i * bytes) sorted) | i <- VU.toList (VU.findIndices id flags)]
      pure [AddressKey (toShort key) | i <- [0 .. BS.length keys `div` addressKeySize - 1], let key = BS.take addressKeySize (BS.drop (i * addressKeySize) keys), Set.member (BS.take bytes key) seenPrints]
  where
    bytes = widthBytes snapshot.width
