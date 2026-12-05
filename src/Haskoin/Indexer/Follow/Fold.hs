{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Follow.Fold
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- A fold: the lowest blocks of the tip layer written into the settled
-- files (@architecture.md@, "Following the chain").
--
-- == The problem
--
-- The settled files must take the blocks of a fold without a moment
-- when a reader, or the next start after a stop of the program or of the
-- machine, sees part of them. The flat files grow at their end, the file
-- of spenders also changes in place, for the outputs of older blocks that
-- the fold spends, and the recent sorted files are written again.
--
-- == The design
--
-- The manifest is the one point where a fold takes effect: it names the
-- counts of the flat files and the recent files. Everything that a fold
-- writes before it is invisible to a reader of the manifest before:
--
-- 1. The journal: the outputs of older blocks whose spender the fold
--    writes in place, and the block that the fold ends at, on the drive
--    first ('journalPath').
-- 2. @txs.dat@, @ids.dat@, @spenders.dat@, @undo-groups.dat@ and
--    @blocks.dat@ grow by the records of the fold, after the counts of
--    the manifest, where a reader of the manifest before reads nothing.
-- 3. The spenders of the older outputs, in place. A reader of the
--    manifest before reads each as no spender: its number is not below
--    the count of transactions of that manifest.
-- 4. The new recent files, under new names, with the height of the fold:
--    each is the recent file before it, read by parts of a few megabytes
--    that start at its blocks, with the records of the fold put into
--    each part ('writeRecent'). The records that the fold does not touch
--    are copied as runs of bytes, and the memory of the fold holds a few
--    parts, however large the recent files have grown.
-- 5. The manifest, replaced in one rename.
-- 6. The journal and the recent files before are deleted.
--
-- A fold that stops before step 5 leaves the manifest before, and the
-- next start ('undoStoppedFold') writes no spender again at each output
-- of the journal, cuts the flat files to the counts of the manifest, and
-- deletes the files that the manifest does not name. The tip layer then
-- holds the blocks of the fold again, from the node's files. A fold that
-- fails without a stop of the program does the same before the next
-- fold. Writing the same values again in the next fold is not enough: it
-- can take other blocks, after a change of its settings or a
-- reorganisation of blocks that the tip layer no longer keeps, and a
-- spender that it does not write would stay, and become a spender when
-- the count of transactions passes it.
--
-- A reader of the manifest before that reads a spender while the fold
-- writes it gets no spender, also from a read that sees part of the
-- write: the 4 bytes of the number were @ffffffff@, and any mix of these
-- bytes with those of the new number is at least that number, at or
-- above the count of transactions of that manifest. The 2 bytes of the
-- input of such a record are not looked at.
--
-- A reader of the index before a fold keeps it open, with its recent
-- files, until it ends: a file that is deleted while it is open stays on
-- the drive until it is closed.
module Haskoin.Indexer.Follow.Fold
  ( FoldStep (..),
    foldBlocks,
    undoStoppedFold,
    removeUnnamed,
    journalPath,
    writeRecent,
  )
where

import Control.Concurrent (getNumCapabilities)
import Control.Concurrent.Async (forConcurrently_)
import Control.Exception (IOException, evaluate, try)
import Control.Monad (forM, forM_, unless, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), except, runExceptT, throwE)
import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Builder (byteString, toLazyByteString, word32BE, word64BE)
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Short (fromShort, toShort)
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.List (isPrefixOf, partition)
import Data.Serialize (encode, runGet)
import Data.Serialize.Get (getBytes, getWord32be, getWord64be, remaining)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Foreign.Ptr (castPtr)
import Haskoin.Block.Common (BlockHash)
import Haskoin.Indexer.Build.Drive (readAhead, readDecoded, removeDurably, removeIfThere, syncFolder, withFd, writeAt, writeDurably, writeDurablyWith)
import Haskoin.Indexer.Files.Address.Fold (Changes (..), foldPart)
import Haskoin.Indexer.Files.Address.Record (Output (..), recordSizeAt)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), encodeEntry, entrySize)
import Haskoin.Indexer.Files.IdTable (idRecordSize)
import Haskoin.Indexer.Files.Manifest (FileName, GroupsFile (..), Manifest (..), SortedFile (..), SortedFiles (..), decodeManifest, encodeManifest, fileName, fileNameText, manifestPath)
import Haskoin.Indexer.Files.Sorted (FirstKeys, concatKeys, cutFixed, cutKeyed, cutsOf, fileStart, keysEnd, loadKeys, mergeFixed, partKeys, seamEnd, storedKeys)
import Haskoin.Indexer.Files.Spenders (SpendingInput, encodeSpender, spenderSize)
import Haskoin.Indexer.Files.Txids (txidKeySize, txidKeys, txidSize)
import Haskoin.Indexer.Files.Txs (encodeTxPlace, txPlaceSize)
import Haskoin.Indexer.Files.UndoGroups (encodeUndoGroup, undoGroupSize)
import Haskoin.Indexer.Layers.Packed (Packed, packedBytes, recordSize, records)
import Haskoin.Indexer.Layers.Tip (Taken (..), TipBlock (..), tipFacts)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), addressKeySize)
import Haskoin.Indexer.Scan.Summary (Spent (..), decodeSpent, decodeSpenderRecord, storedBytes)
import System.Directory (listDirectory)
import System.FilePath ((</>))
import System.IO (IOMode (ReadMode), withBinaryFile)
import System.Posix.Files (setFdSize)
import System.Posix.IO (OpenMode (ReadOnly, WriteOnly))
import System.Posix.Unistd (fileSynchronise)

-- | The steps of a fold, in their order: the fold tells each when it is
-- done. A test stops a fold after each.
data FoldStep
  = Journaled
  | Appended
  | SpentInPlace
  | TxidsWritten
  | AddressesWritten
  | Committed
  | Cleaned
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | The journal of a fold, in the folder of an index.
journalPath :: FilePath -> FilePath
journalPath folder = folder </> "fold-journal"

-- | Writes the blocks that a fold takes from the tip layer into the
-- settled files of the index in a folder, whose manifest is the one
-- given, and gives the new manifest: see the head of the module. The
-- recent files are written again by parts of about so many bytes. The
-- action is told each step when it is done. A fold whose records cannot
-- be written ends with the reason, and the manifest before stays.
foldBlocks :: FilePath -> Manifest -> Int -> Taken -> (FoldStep -> IO ()) -> IO (Either String Manifest)
foldBlocks folder before partBytes taken tell = runExceptT $ do
  top <- case reverse taken.blocks of
    block : _ -> pure block
    [] -> throwE "a fold of no block"
  let (txidRecords, spenderRecords, fundingRecords, spentRecords) = tipFacts taken.facts
      height = before.height + fromIntegral (length taken.blocks)
      txCount = top.entry.firstTx + top.entry.txCount
      outputCount = top.entry.firstOutput + fromIntegral top.entry.outputCount
      groups = [group | block <- taken.blocks, group <- VS.toList block.undoGroups]
  spenders <- except (traverse decodeSpenderRecord (records spenderRecords))
  let (older, newer) = partition ((< before.outputCount) . fst) spenders
  entries <- except (traverse (\block -> encodeEntry block.entry) taken.blocks)
  -- What a fold before this one that failed left: its blocks can differ
  ExceptT (undoStoppedFold folder before)
  -- 1
  lift (writeDurably (journalPath folder) (encodeJournal height top.hash (map fst older)))
  lift (tell Journaled)
  -- 2
  lift $ do
    replaceEnd (path before.txs) (txPlaceSize * fromIntegral before.txCount) (BS.concat [encodeTxPlace place | block <- taken.blocks, place <- VS.toList block.places])
    replaceEnd (path before.ids) (idRecordSize * fromIntegral before.txCount) (BS.concat [storedBytes block.wholeIds | block <- taken.blocks])
    replaceEnd (path before.spenders) (spenderSize * fromIntegral before.outputCount) (newSpenders before.outputCount outputCount newer)
    replaceEnd (path before.undoGroups.name) (undoGroupSize * fromIntegral before.undoGroups.groups) (BS.concat (map encodeUndoGroup groups))
    replaceEnd (path before.blocks) (entrySize * (fromIntegral before.height + 1)) (BS.concat entries)
    tell Appended
  -- 3
  lift (writeInPlace (path before.spenders) [(output, Just spender) | (output, spender) <- older] >> tell SpentInPlace)
  -- 4
  when (recordSize txidRecords /= txidSize) (throwE "the transaction ids of the tip layer are not records of the file of ids")
  txidFiles <- writeSorted "txids" height txidKeySize before.txids $ \bounds ->
    [ \part -> let merged = mergeFixed txidSize part new in (merged,) <$> txidKeys merged
    | new <- cutFixed txidKeySize txidSize bounds (packedBytes txidRecords)
    ]
  lift (tell TxidsWritten)
  -- 5
  changes <- except (changesOf fundingRecords spentRecords)
  addressFiles <- writeSorted "addresses" height addressKeySize before.addresses $ \bounds ->
    [ \part -> do
        folded <- foldPart before.txCount part mine
        (stored, seam) <- partKeys addressKeySize recordSizeAt fileStart folded
        (folded,) <$> loadKeys addressKeySize (seamEnd seam) stored
    | mine <- cutKeyed (\c -> case c.key of AddressKey key -> fromShort key) bounds changes
    ]
  lift (tell AddressesWritten)
  -- 6
  let after =
        Manifest
          { height,
            hash = top.hash,
            txCount,
            outputCount,
            blocks = before.blocks,
            txs = before.txs,
            ids = before.ids,
            spenders = before.spenders,
            undoGroups = GroupsFile {name = before.undoGroups.name, groupSize = before.undoGroups.groupSize, groups = before.undoGroups.groups + fromIntegral (length groups)},
            txids = SortedFiles {base = before.txids.base, recent = Just txidFiles},
            addresses = SortedFiles {base = before.addresses.base, recent = Just addressFiles}
          }
  lift (writeDurably (manifestPath folder) (encodeManifest after) >> tell Committed)
  -- 7
  lift $ do
    removeDurably (journalPath folder)
    removeUnnamed folder after
    tell Cleaned
  pure after
  where
    path :: FileName -> FilePath
    path name = folder </> fileNameText name
    -- The recent file of a kind and its table, with keys of a size, from
    -- the recent file before it: see 'writeRecent'
    writeSorted kind height keySize files rewrite = do
      let names = (,) <$> fileName (kind <> "-recent-" <> show height) <*> fileName (kind <> "-recent-" <> show height <> ".keys")
      (records', keys') <- maybe (throwE ("no name for the recent file of " <> kind)) pure names
      old <- traverse (ExceptT . recentTable keySize) files.recent
      written <- lift . writeDurablyWith (path records') $ \handle ->
        withBefore old $ \oldFile -> writeRecent (BS.hPut handle) keySize partBytes oldFile rewrite
      table <- either (\why -> lift (removeIfThere (path records')) >> throwE ("the recent file of " <> kind <> ": " <> why)) pure written
      lift (writeDurably (path keys') (storedKeys table))
      pure SortedFile {records = records', keys = keys', size = keysEnd table}
    -- A recent file before the fold, with its table
    recentTable :: Int -> SortedFile -> IO (Either String (FilePath, FirstKeys))
    recentTable keySize file = fmap (path file.records,) . loadKeys keySize file.size <$> BS.readFile (path file.keys)
    -- The table of the file before, and the reads of its bytes in turn
    withBefore old action = case old of
      Nothing -> action Nothing
      Just (file, table) -> withBinaryFile file ReadMode (\opened -> action (Just (table, BS.hGet opened)))

-- | The spenders of the outputs of a fold, from the first output of the
-- fold to the count of outputs after it: the spender that the fold gives
-- an output, or none. The pairs are in the order of the outputs.
newSpenders :: Word64 -> Word64 -> [(Word64, SpendingInput)] -> ByteString
newSpenders from to spent = BS.concat (go from spent)
  where
    go output pairs
      | output >= to = []
      | (number, spender) : rest <- pairs, number == output = encodeSpender (Just spender) : go (output + 1) rest
      | otherwise = encodeSpender Nothing : go (output + 1) pairs

-- | The changes of a fold for each address, in the order of the keys,
-- from its records of funded outputs (the funding records of the first
-- build) and of spent outputs ("Haskoin.Indexer.Scan.Summary").
changesOf :: Packed -> Packed -> Either String [Changes]
changesOf fundings spent = do
  funded <- traverse funding (records fundings)
  gone <- traverse spending (records spent)
  pure (merge funded gone)
  where
    funding record = case BS.length record of
      28 -> Right (keyOf record, Output {tx = numberAt 12 4 record, position = numberAt 16 4 record, amount = numberAt 20 8 record})
      _ -> Left "a funding record of the tip layer is cut short"
    spending record = (\output -> (output.key, (Output {tx = output.tx, position = output.position, amount = output.amount}, output.spender))) <$> decodeSpent record
    keyOf record = AddressKey (toShort (BS.take addressKeySize record))
    -- Both lists are in the order of the keys
    merge [] [] = []
    merge funded gone = case (funded, gone) of
      ((key, _) : _, (other, _) : _) | key > other -> changesOf' other
      ((key, _) : _, _) -> changesOf' key
      ([], (key, _) : _) -> changesOf' key
      where
        changesOf' key =
          let (mine, otherFunded) = span ((== key) . fst) funded
              (mineGone, otherGone) = span ((== key) . fst) gone
           in Changes {key, funded = map snd mine, spent = map snd mineGone} : merge otherFunded otherGone

-- | A number of so many bytes at an offset of a record, most significant
-- byte first.
numberAt :: (Num a) => Int -> Int -> ByteString -> a
numberAt at width = fromIntegral . BS.foldl' (\n byte -> n `shiftL` 8 .|. fromIntegral byte) (0 :: Word64) . BS.take width . BS.drop at

-- | Writes a recent sorted file from the one before it, if there was
-- one, and gives its table, or why it cannot. The file before is read by
-- parts of at least so many bytes that start at its blocks
-- ('Haskoin.Indexer.Files.Sorted.cutsOf'), one after the other. The
-- function is given the first key of each part but the first, and gives
-- for each part what the part becomes: its bytes, and their table. The
-- records of a key are all in one part, so the table of the file is the
-- tables of the parts, one after the other ('concatKeys'), and a block
-- starts at each part.
--
-- A fold went through the records one by one before, in lists: 2.2 s
-- and 33 GB of the heap for the 44 million records of the 531 MB recent
-- file of ids of mainnet after 69 days, with nothing to change.
writeRecent ::
  -- | writes the next bytes of the new file
  (ByteString -> IO ()) ->
  -- | the size of a key
  Int ->
  -- | the least bytes of a part
  Int ->
  -- | the table of the file before, and what reads its next bytes, as
  -- many as it is asked or as are left
  Maybe (FirstKeys, Int -> IO ByteString) ->
  -- | what each part becomes, from the first key of each part but the
  -- first
  ([ByteString] -> [ByteString -> Either String (ByteString, FirstKeys)]) ->
  IO (Either String FirstKeys)
writeRecent write keySize partBytes before rewrite = runExceptT $ do
  tables <- forM (zip sizes (rewrite (map snd cuts))) $ \(size, part) -> do
    old <- lift (maybe (pure BS.empty) (\(_, readBytes) -> readBytes size) before)
    unless (BS.length old == size) (throwE "the file before the fold ends before its table says")
    (bytes, table) <- except (part old)
    lift (write bytes)
    -- Evaluated now: a table that is not holds the bytes of its part
    lift (evaluate table)
  except (concatKeys keySize tables)
  where
    cuts = maybe [] (\(table, _) -> cutsOf table partBytes) before
    ends = map fst cuts <> [maybe 0 (keysEnd . fst) before]
    sizes = zipWith (-) ends (0 : ends)

-- | Writes bytes into a file at an offset, cuts the file where they end,
-- and has the system write it to the drive.
replaceEnd :: FilePath -> Int -> ByteString -> IO ()
replaceEnd path at bytes =
  withFd path WriteOnly $ \descriptor -> do
    unsafeUseAsCStringLen bytes $ \(pointer, size) -> writeAt path descriptor at (castPtr pointer) size
    setFdSize descriptor (fromIntegral (at + BS.length bytes))
    fileSynchronise descriptor

-- | Writes the spender of each output in place, or no spender, several
-- parts of the file at once, and has the system write the file to the
-- drive. The outputs are in their order, so that each part writes near
-- places. The system is asked first to read the pages of the writes
-- ('readAhead'): most are pages of old blocks that are not in its cache,
-- and a fold of 144 blocks writes the spenders of 330,000 to 437,000
-- outputs in place.
writeInPlace :: FilePath -> [(Word64, Maybe SpendingInput)] -> IO ()
writeInPlace path spent = do
  withFd path ReadOnly $ \descriptor ->
    readAhead descriptor spenderSize [spenderSize * fromIntegral output | (output, _) <- spent]
  parts <- getNumCapabilities
  let size = max 1 ((length spent + parts - 1) `div` max 1 parts)
  forConcurrently_ (chunks size spent) $ \part ->
    withFd path WriteOnly $ \descriptor ->
      forM_ part $ \(output, spender) ->
        unsafeUseAsCStringLen (encodeSpender spender) $ \(pointer, count) ->
          writeAt path descriptor (spenderSize * fromIntegral output) (castPtr pointer) count
  withFd path WriteOnly fileSynchronise
  where
    chunks size items = case splitAt size items of
      ([], _) -> []
      (part, rest) -> part : chunks size rest

-- | The first line of a journal: the name of the format and its version.
journalLine :: ByteString
journalLine = BC.pack "haskoin-indexer-fold-journal 1\n"

-- | The bytes of a journal: its first line, the height and the hash of
-- the block that the fold ends at, then each output whose spender it
-- writes in place, as 8 bytes, most significant first.
encodeJournal :: Word32 -> BlockHash -> [Word64] -> ByteString
encodeJournal height hash outputs =
  journalLine <> BL.toStrict (toLazyByteString (word32BE height <> byteString (encode hash) <> foldMap word64BE outputs))

-- | A journal from its bytes: the height of the fold, and the outputs.
decodeJournal :: ByteString -> Either String (Word32, [Word64])
decodeJournal bytes
  | not (journalLine `BS.isPrefixOf` bytes) = Left "the file is not a journal of a fold"
  | otherwise = runGet journal (BS.drop (BS.length journalLine) bytes)
  where
    journal = do
      height <- getWord32be
      _ <- getBytes 32
      count <- (`div` 8) <$> remaining
      outputs <- mapM (const getWord64be) [1 .. count]
      pure (height, outputs)

-- | Deletes the sorted files that a manifest does not name, and that the
-- manifest of the folder does not name either: the recent files of the
-- folds before it, the base files before a join, and what a fold or a
-- join that stopped left. A file that the manifest on the drive names is
-- never deleted, nor any file when that manifest cannot be read: a
-- follower that failed to open the index after a join or a fold has the
-- manifest before, and the files that it reads must stay until its next
-- fold names the files that it keeps.
removeUnnamed :: FilePath -> Manifest -> IO ()
removeUnnamed folder manifest =
  readDecoded decodeManifest (manifestPath folder) >>= mapM_ (\onDrive -> do
    names <- listDirectory folder
    let named = concatMap namesOf [manifest, onDrive]
    forM_ [name | name <- names, sortedFile name, name `notElem` named] (removeIfThere . (folder </>))
    syncFolder folder)
  where
    namesOf named = [fileNameText name | files <- [named.txids, named.addresses], file <- files.base : maybe [] pure files.recent, name <- [file.records, file.keys]]
    -- The names that a manifest gives a sorted file, and the temporary
    -- names of their writes
    sortedFile name = flip any ["txids", "addresses"] $ \kind ->
      name `elem` [kind, kind <> ".keys"] || any (\part -> (kind <> part) `isPrefixOf` name) ["-recent-", "-base-"]

-- | Undoes a fold that stopped before its manifest, and deletes what a
-- fold that stopped after it left: see the head of the module. The
-- manifest is the one of the folder. A journal that does not decode ends
-- with the reason, and the index stays as it is.
undoStoppedFold :: FilePath -> Manifest -> IO (Either String ())
undoStoppedFold folder manifest = runExceptT $ do
  journal <- lift (try (BS.readFile (journalPath folder)) :: IO (Either IOException ByteString))
  case journal of
    Left _ -> pure ()
    Right bytes -> do
      (height, outputs) <- except (decodeJournal bytes)
      unless (height <= manifest.height) . lift $ do
        writeInPlace (path manifest.spenders) [(output, Nothing) | output <- outputs]
        replaceEnd (path manifest.txs) (txPlaceSize * fromIntegral manifest.txCount) BS.empty
        replaceEnd (path manifest.ids) (idRecordSize * fromIntegral manifest.txCount) BS.empty
        replaceEnd (path manifest.spenders) (spenderSize * fromIntegral manifest.outputCount) BS.empty
        replaceEnd (path manifest.undoGroups.name) (undoGroupSize * fromIntegral manifest.undoGroups.groups) BS.empty
        replaceEnd (path manifest.blocks) (entrySize * (fromIntegral manifest.height + 1)) BS.empty
      lift (removeDurably (journalPath folder))
  lift (removeUnnamed folder manifest)
  where
    path name = folder </> fileNameText name
