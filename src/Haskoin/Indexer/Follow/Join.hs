{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Follow.Join
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The join of the base and recent sorted files into a new base
-- (@docs\/design\/following-the-chain.md@, "Following the chain").
--
-- == The problem
--
-- Each fold writes the recent files again, whole: the file of ids and
-- the address file of all the blocks since the last base. They grow by
-- about 22 MB a day on mainnet, and a fold takes longer each day. A new
-- base that holds them both makes the recent files empty again. It must
-- be written beside the calls, while every question still reads the
-- files before: 67 GB of base files on mainnet, read and written in
-- under 3 minutes on the 4 cores of a server ('joinThreads'), before the
-- join also read them for their checksums.
--
-- == The design
--
-- The new base is the base that a first build whose settled part ends
-- at the same block writes: the same bytes, with its table of first keys.
-- Only the names differ: @txids-base-H@ and @addresses-base-H@, with the
-- height of the last settled block, so that they never take the name of
-- a file that is open. The flat files (@blocks.dat@, @txs.dat@ and
-- @spenders.dat@) are not touched: they have no base and no recent part.
--
-- 1. The room: the join writes nothing when the drive has not the room
--    for the files that it joins, with their tables, and a margin (1 GiB
--    by default, 'roomMargin'). The two files of records are then created
--    at their size at once, so that the room is taken before anything is
--    written.
-- 2. The file of ids, by the buckets of step 5 of the first build
--    ("Haskoin.Indexer.Build.TxidsPlan"): their count and their first
--    ids depend on the count of transactions only, and the table of the
--    file starts a block at each bucket. The records of a bucket in the
--    base and in the recent file merge ('mergeFixed'), and the place of
--    a bucket in the new file is the sum of its places in the two files,
--    known before any is written: the buckets merge at once, a few
--    threads at a time.
-- 3. The address file, by parts that start at blocks of the base or of
--    the recent file, of about 64 MiB each by default (the setting
--    @partBytes@ of the follower): a part of the base and the recent
--    records of the same keys join into one part ('joinPart'), which
--    copies the base records that the recent file does not touch, nearly
--    all of them, without decoding them. Of a record of both files, it
--    decodes only the newest block of the base history, and copies the
--    bytes of the older blocks and of the outputs that are still unspent
--    ("Haskoin.Indexer.Files.Address.Join"). The parts
--    join a few at a time, and take their turn to add their entries to
--    the table and to learn their place in the file, in the order of the
--    file, as the buckets of step 4 of the first build do: the table of
--    first keys of the whole file does not depend on the parts.
--    The new files are read back once for their checksums.
-- 4. The manifest names the new base files and no recent file, in one
--    rename. This is the commit of the join.
--
-- Once the room is there, and before it writes anything, the join reads
-- the files that it joins and compares them with the checksums of the
-- manifest: a new base made of a damaged file would have a good checksum,
-- and hide the damage for good. So the join reads its input twice, and
-- its output once. It checks what it merges, the open files of records
-- and the tables in memory of the open index, and not the files that
-- have their names now: a file put back from a copy since the opening
-- would pass, and the damaged one, still open, be merged. A table that
-- was damaged on the drive after the opening does not stop a join, which
-- does not read it, and writes a good one.
--
-- The follower ("Haskoin.Indexer.Follow") then opens the new index,
-- gives it to new questions, and deletes the base and recent files
-- before. Questions that hold the index before keep it open: a file that
-- is deleted while it is open stays on the drive until it is closed.
--
-- == Stops and failures
--
-- Nothing that the join writes before its manifest is named by the
-- manifest before, so a stop before it leaves an index that answers as
-- before. The next start, or the next join, deletes the files that the
-- manifest does not name ("Haskoin.Indexer.Follow.Fold"). A stop after
-- the manifest leaves the new index, and the next start deletes the
-- files before. A join that fails deletes what it wrote, and the index
-- stays as it was. A join that finds a damaged file writes nothing, and
-- throws 'Haskoin.Indexer.Files.Damage.DamagedFile', which ends the
-- program: no later join can pass.
--
-- == Why the bytes of a first build
--
-- An index after a join is then the index that a first build makes: a
-- test compares the bytes, and no reader needs to know where an index
-- comes from. Rejected: a new base with blocks of another size, or
-- without the cut at each bucket of ids. It would save no time: the cost
-- of a join is in reading and writing 67 GB.
module Haskoin.Indexer.Follow.Join
  ( JoinStep (..),
    DriveRoom (..),
    joinFiles,
    recentBytes,
    roomMargin,
    joinThreads,
  )
where

import Control.Concurrent (getNumCapabilities)
import Control.Concurrent.STM (atomically, check, newTVarIO, readTVar, readTVarIO, writeTVar)
import Control.Exception (IOException, evaluate, throwIO, try)
import Control.Monad (unless)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, throwE)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (toLazyByteString, word32BE)
import Data.ByteString.Lazy qualified as BL
import Data.Foldable (toList)
import Data.List (sortOn)
import Data.Set qualified as Set
import Haskoin.Indexer.Build.TxidsPlan (bucketStart, txidBuckets)
import Haskoin.Indexer.Files.Address.Join (joinPart)
import Haskoin.Indexer.Files.Address.Record (recordSizeAt)
import Haskoin.Indexer.Files.Damage (refuseDamaged)
import Haskoin.Indexer.Files.Manifest (FileName, Manifest (..), SortedFile (..), SortedFiles (..), checksums, encodeManifest, fileName, fileNameText, manifestPath, sortedFiles)
import Haskoin.Indexer.Files.Txids (txidKeySize, txidKeys, txidSize)
import Haskoin.Indexer.Follow.Fold (removeUnnamed)
import Haskoin.Indexer.Scan.AddressKey (addressKeySize)
import Haskoin.Indexer.Settled.Index (Index (..))
import Sediment.Checksum (Checksum, checksumBytes, checksumFile, checksumOf)
import Sediment.Drive (createFlat, freeBytes, syncFile, withFd, writeDurably, writeDurablyWith)
import Sediment.Join (Defect (..), Sorted (..), SortedPair (..), orDefect, placesOf, readSpan, spans, writeBytes)
import Sediment.Run (FirstKeys, Span (..), blockOf, concatKeys, cutsOf, fileStart, keysEnd, mergeFixed, partKeys, seamEnd, storedKeys)
import Sediment.Tasks (inThreads)
import System.FilePath ((</>))
import System.IO (Handle)
import System.Posix.Files (fileSize, getFileStatus, setFileSize)
import System.Posix.IO (OpenMode (WriteOnly))

-- | The steps of a join, in their order: the join tells each when it is
-- done, and the follower tells the last. A test stops a join after each.
data JoinStep
  = -- | the room is there, and the two files of records are created at
    -- their size
    RoomReserved
  | -- | the file of ids and its table are written
    TxidsJoined
  | -- | the address file and its table are written
    AddressesJoined
  | -- | the manifest names the new base files
    JoinCommitted
  | -- | the files before are deleted
    JoinCleaned
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | The room on the drive for a join that did not start: the bytes that
-- it needs, its margin included, and the bytes that are free.
data DriveRoom = DriveRoom
  { needed :: !Int,
    free :: !Int
  }
  deriving (Eq, Show)

-- | The bytes of the recent files of a manifest, both kinds: what makes
-- a join fall due.
recentBytes :: Manifest -> Int
recentBytes manifest = sum [file.size | files <- [manifest.txids, manifest.addresses], Just file <- [files.recent]]

-- | The bytes that a join leaves free on the drive by default, beyond
-- its files: 1 GiB. Bitcoin Core stops when its drive has less than
-- 50 MB, and the node and the folds go on writing while the join writes:
-- blocks and undo data, about 0.3 GB a day on mainnet, and the recent
-- files of a fold, after the join.
roomMargin :: Int
roomMargin = 1024 * 1024 * 1024

-- | Joins the base and recent files of an index into a new base, in the
-- folder of the index, from the open index that the manifest of the
-- folder names: see the head of the module. Gives the new manifest, on
-- the drive, or the room that the drive lacks, when it wrote nothing:
-- the join needs the bytes of the files that it joins, with their
-- tables, and the margin. The action is told each step when it is done.
--
-- A join that fails gives the reason, and deletes what it wrote: the
-- manifest before stays. One that finds a damaged file throws
-- 'Haskoin.Indexer.Files.Damage.DamagedFile' before it writes anything.
joinFiles ::
  FilePath ->
  Index n ->
  -- | the bytes of a part of the address file
  Int ->
  -- | the bytes to leave free on the drive
  Int ->
  (JoinStep -> IO ()) ->
  IO (Either String (Either DriveRoom Manifest))
joinFiles folder index partSize margin tell = do
  -- What a join that stopped left
  removeUnnamed folder before
  needed <- (margin +) . sum <$> mapM (fmap (fromIntegral . fileSize) . getFileStatus . path . fst) (concatMap checksums joined)
  free <- fromIntegral <$> freeBytes folder
  if free < needed
    then pure (Right (Left DriveRoom {needed, free}))
    else do
      written <- either (Left . show @IOException) (either (\(Defect why) -> Left why) id) <$> try (try (runExceptT write))
      either (\why -> removeUnnamed folder before >> pure (Left why)) (pure . Right . Right) written
  where
    before = index.manifest
    path :: FileName -> FilePath
    path name = folder </> fileNameText name
    -- The sorted files that the join reads
    joined = sortedFiles before
    recentSize files = maybe 0 (\file -> file.size) files.recent
    write = do
      (idsName, idsKeys) <- named "txids"
      (addressesName, addressesKeys) <- named "addresses"
      let idsSize = txidSize * fromIntegral before.txCount
      unless (before.txids.base.size + recentSize before.txids == idsSize) $
        throwE "the files of ids do not hold one record for each settled transaction"
      lift (refuseDamaged (merged before.txids index.txids <> merged before.addresses index.addresses))
      threads <- lift (joinThreads <$> getNumCapabilities)
      lift $ do
        createFlat (path idsName) idsSize
        createFlat (path addressesName) (before.addresses.base.size + recentSize before.addresses)
        tell RoomReserved
      (idsTable, idsSum) <- lift (joinTxids threads (path idsName) (fromIntegral before.txCount) index.txids)
      lift (writeDurably (path idsKeys) (storedKeys idsTable) >> tell TxidsJoined)
      (addressesEnd, addressesSum) <- lift (writeDurablyWith (path addressesKeys) (joinAddresses threads partSize (path addressesName) index.addresses))
      lift (tell AddressesJoined)
      idsKeysSum <- lift (checksumFile (path idsKeys))
      addressesKeysSum <- lift (checksumFile (path addressesKeys))
      let after =
            Manifest
              { height = before.height,
                hash = before.hash,
                txCount = before.txCount,
                outputCount = before.outputCount,
                blocks = before.blocks,
                txs = before.txs,
                ids = before.ids,
                spenders = before.spenders,
                undoGroups = before.undoGroups,
                txids = SortedFiles {base = SortedFile {records = idsName, keys = idsKeys, size = keysEnd idsTable, checksum = idsSum, keysChecksum = idsKeysSum}, recent = Nothing},
                addresses = SortedFiles {base = SortedFile {records = addressesName, keys = addressesKeys, size = addressesEnd, checksum = addressesSum, keysChecksum = addressesKeysSum}, recent = Nothing}
              }
      lift (writeDurably (manifestPath folder) (encodeManifest after) >> tell JoinCommitted)
      pure after
    -- What the join reads of the files of a kind, with their checksums:
    -- the open files and their tables in memory
    merged files pair = opened files.base pair.base <> concat (zipWith opened (toList files.recent) (toList pair.recent))
    opened :: SortedFile -> Sorted -> [(FilePath, Checksum, IO Checksum)]
    opened named' sorted =
      [ (path named'.records, named'.checksum, checksumOf sorted.file),
        (path named'.keys, named'.keysChecksum, evaluate (checksumBytes (storedKeys sorted.keys)))
      ]
    -- The names of the new base file of a kind and of its table
    named kind = do
      let base = kind <> "-base-" <> show before.height
      maybe (throwE ("no name for the new base file of " <> kind)) pure ((,) <$> fileName base <*> fileName (base <> ".keys"))

-- | The threads of a join on the cores of the program: one for each 4
-- cores, at least 1 and at most 4. The server answers on the same cores
-- meanwhile, and a join comes once in about 3 months, when questions
-- come all day: so the join takes a quarter of the cores, and the
-- questions keep the rest. At most 4, as before this rule: each thread
-- holds about three parts of 64 MiB.
--
-- Inside 4 cores and 8 GB, on mainnet, the join of 1.54 GB of recent
-- files took 104 to 126 s with 4 threads, 143 to 163 s with 2 and 213 s
-- with 1, two runs each, while the questions of a wallet of 5,000
-- addresses ran beside it. Those questions took 0.40 to 0.46 s before
-- the join, and during it a median of 1.05 to 1.07 s with 4 threads,
-- 0.54 s with 2 and 0.46 s with 1, and at most 2.4 s, 2.0 s and 0.67 s.
-- These joins decoded the records of both files whole. Since the join
-- copies their bytes, 1 thread takes 156 to 164 s, and the questions a
-- median of 0.41 to 0.45 s and 0.54 s at most.
-- The server has 4 cores by default, so a join there takes 1 thread.
joinThreads :: Int -> Int
joinThreads cores = max 1 (min 4 (cores `div` 4))

-- | Writes the joined file of ids, by the buckets of step 5 of the first
-- build, and gives its table and its checksum: see the head of the module.
joinTxids :: Int -> FilePath -> Int -> SortedPair -> IO (FirstKeys, Checksum)
joinTxids threads output transactions pair = do
  let buckets = txidBuckets transactions
      starts = [BL.toStrict (toLazyByteString (word32BE (fromIntegral (bucketStart buckets bucket)))) <> BS.replicate 4 0 | bucket <- [1 .. buckets - 1]]
      ofIds = placesOf txidKeySize (\_ _ -> txidSize)
  bases <- ofIds (Just pair.base) starts
  recents <- ofIds pair.recent starts
  let jobs = zip3 [0 :: Int ..] (spans bases) (spans recents)
  tables <- inThreads threads jobs (\_ -> pure ()) (withFd output WriteOnly) $ \descriptor (bucket, base, recent) -> do
    merged <- mergeFixed txidSize <$> readSpan (Just pair.base) base <*> readSpan pair.recent recent
    -- Evaluated now: the table of a bucket that is not would hold its
    -- records until the end, 18 GB on mainnet
    table <- evaluate =<< orDefect ("bucket " <> show bucket <> " of the joined file of ids") (txidKeys merged)
    writeBytes output descriptor (base.offset + recent.offset) merged
    pure [(bucket, table)]
  table <- orDefect "the joined file of ids" (concatKeys txidKeySize (map snd (sortOn fst tables)))
  unless (keysEnd table == txidSize * transactions) $
    throwIO (Defect "the joined file of ids does not end after the record of the last transaction")
  checksum <- checksumFile output
  syncFile output
  pure (table, checksum)

-- | Writes the joined address file, by parts, adds the entries of its
-- table to a file, and gives its size and its checksum: see the head of
-- the module.
joinAddresses :: Int -> Int -> FilePath -> SortedPair -> Handle -> IO (Int, Checksum)
joinAddresses threads partSize output pair keys = do
  let cuts = Set.toAscList (Set.fromList (map snd (concatMap (\sorted -> cutsOf sorted.keys partSize) (pair.base : toList pair.recent))))
      ofAddresses = placesOf addressKeySize recordSizeAt
  bases <- ofAddresses (Just pair.base) cuts
  recents <- ofAddresses pair.recent cuts
  turn <- newTVarIO (0 :: Int, fileStart)
  _ <- inThreads threads (zip3 [0 :: Int ..] (spans bases) (spans recents)) (\_ -> pure ()) (withFd output WriteOnly) $ \descriptor (part, base, recent) -> do
    let near key = maybe 0 (\block -> block.offset - base.offset) (blockOf pair.base.keys key)
    records <- orDefect ("part " <> show part <> " of the joined address file") =<< (joinPart near <$> readSpan (Just pair.base) base <*> readSpan pair.recent recent)
    -- The turn of the part: the parts before it are in the table
    seam <- atomically $ do
      (next, seam) <- readTVar turn
      check (next == part)
      pure seam
    (entries, after) <- orDefect ("part " <> show part <> " of the joined address file") (partKeys addressKeySize recordSizeAt seam records)
    BS.hPut keys entries
    -- Evaluated before the next part takes it, so that it holds no record
    _ <- evaluate after
    atomically (writeTVar turn (part + 1, after))
    writeBytes output descriptor (seamEnd seam) records
  end <- seamEnd . snd <$> readTVarIO turn
  setFileSize output (fromIntegral end)
  checksum <- checksumFile output
  syncFile output
  pure (end, checksum)
