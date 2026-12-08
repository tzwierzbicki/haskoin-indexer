{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Seen.Writer
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The files of the seen set of wallet mode on the drive: the run of a
-- fold, the steps of the merges, the deletion of the files that a new
-- state no longer names, and the links of a new first sync. The runs and
-- the plan of the merges are in "Haskoin.Indexer.Wallet.Seen.State".
--
-- == The problem
--
-- The seen set changes with the folds of the wallet index, and a fold
-- commits the files of the wallet index and the seen set together, in
-- one rename of one manifest, so that the set always holds the keys of
-- the blocks that the index folded, no fewer and no more. A crash at any
-- point must leave the old state or the new one,
-- with every key that the state holds, and no file that a state names
-- may be deleted before a state that does not name it is on the drive.
--
-- == The design
--
-- Every change is in three parts, so that the caller decides where the
-- state is committed:
--
-- 1. 'writeFold' or 'writeStep' writes new files under new names, has
--    the system write them and the names of the folder to the drive,
--    and gives a t'Change': the new state, and the files that it drops.
--    Nothing that a state names is touched.
-- 2. The caller commits the new state: in the manifest of its
--    generation, or with 'commitAlone' in a manifest of the seen set
--    alone, as the tests and the benchmark do.
-- 3. 'applyChange' deletes the files that the new state dropped.
--
-- A crash before 2 leaves files that no manifest names, and a crash
-- after it leaves files that the new state dropped. 'openWriter' deletes
-- both: every file of the folder with a name of a seen set
-- ('Haskoin.Indexer.Wallet.Seen.State.isFileName') that the state does
-- not name. Each file is new, and none is ever written in place, so a
-- reader that holds a file open reads it whole while the writer goes on
-- ("Haskoin.Indexer.Wallet.Seen.Snapshot").
--
-- The memory of the writer is bounded, whatever the size of the set and
-- of its blocks. A merge reads its inputs by ranges of about
-- 'chunkBlocks' blocks of its largest input: for each range, the blocks
-- of each input that overlap it, decoded, then merged
-- ('Haskoin.Indexer.Wallet.Seen.Coder.mergeFingerprints'), then coded.
-- The bound is about 1 MB read for each input, and 24 bytes for each of
-- their fingerprints in that range: some 30 MB for a flush of Bitcoin. A
-- fold takes its keys in pieces and writes a run for each
-- 'Haskoin.Indexer.Wallet.Seen.State.foldKeys' keys: about 37 MB for
-- 2^20 keys at 64 bits (35.4 bytes a key: 24, the width and 3.4), 36 MB
-- at 56, where a fold of the largest blocks of Bitcoin Cash pays 3.7
-- million keys. Beside them the writer holds the tables of first
-- fingerprints, the width in bytes for each block of 4 kB of the set:
-- 14.0 MB on Bitcoin at 64 bits, 9.3 MB at 56 (measured, 2026-12-08 and
-- 2026-12-07).
module Haskoin.Indexer.Wallet.Seen.Writer
  ( -- * The writer
    Writer,
    writerFolder,
    writerState,
    writerTables,
    openWriter,
    setFrozen,

    -- * Changes
    Change (..),
    SeenPoint (..),
    Pieces,
    piecesOf,
    writeFold,
    writeStep,
    applyChange,
    addedBytes,

    -- * A manifest of the seen set alone
    manifestPath,
    commitAlone,
    readAlone,

    -- * A new first sync
    linkInto,

    -- * Reads of a file
    chunkBlocks,
    blocksOver,
    fingerprintsIn,
  )
where

import Control.Exception (IOException, bracket, onException, try)
import Control.Monad (forM, forM_, unless)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), except, runExceptT, throwE)
import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeIndex)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Haskoin.Indexer.Build.Drive (readDecoded, removeIfThere, syncFile, syncFolder, writeDurably)
import Haskoin.Indexer.Files.Manifest (FileName, fileNameText)
import Haskoin.Indexer.Files.Sorted (recordsBelow)
import Haskoin.Indexer.Node.BlockFiles (File (..))
import Haskoin.Indexer.Scan.AddressKey (addressKeySize)
import Haskoin.Indexer.Settled.Index (positionedFile)
import Haskoin.Indexer.Wallet.Seen.Coder (Coded (..), Width, blockBytes, decodeBlock, encodeEnd, encodeMore, fingerprintsOf, mergeFingerprints, newEncoder, widthBits, widthBytes)
import Haskoin.Indexer.Wallet.Seen.State
import System.Directory (doesFileExist, listDirectory)
import System.FilePath ((</>))
import System.IO (IOMode (ReadMode, WriteMode), SeekMode (AbsoluteSeek), hSeek, withBinaryFile)
import System.Posix.Files (createLink, fileSize, getFdStatus, getFileStatus)
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)

-- | The seen set of a folder, as its last committed state names it, with
-- the table of first fingerprints of each of its files in memory.
data Writer = Writer
  { folder :: !FilePath,
    policy :: !Policy,
    state :: !SeenState,
    -- | for each file of the state, the first fingerprint of each of its
    -- blocks, one after the other
    tables :: !(Map FileName ByteString),
    -- | the names that no merge reads or writes ('plan')
    frozen :: !(Set FileName)
  }

-- | The folder of a writer.
writerFolder :: Writer -> FilePath
writerFolder writer = writer.folder

-- | The state that a writer holds: the last one that its caller
-- committed and applied.
writerState :: Writer -> SeenState
writerState writer = writer.state

-- | The tables of first fingerprints of the files of a writer, by name:
-- what a snapshot reads its blocks by. They are most of the memory of a
-- seen set at rest: the width in bytes for each block of 4 kB.
writerTables :: Writer -> Map FileName ByteString
writerTables writer = writer.tables

-- | The seen set of a folder whose committed state is this one, with the
-- names that no merge may read or write (see
-- "Haskoin.Indexer.Wallet.Seen.State": empty unless a new first sync
-- runs). Deletes first the files of the folder that have the name of a
-- file of a seen set and that the state does not name: what a write
-- that stopped before its commit left, and what a commit left to delete.
--
-- Refused, with the reason: a file of the state that is not there, or
-- whose size is not that of its counts, or whose table does not rise
-- inside the range of its part.
openWriter :: Policy -> FilePath -> SeenState -> Set FileName -> IO (Either String Writer)
openWriter policy folder state frozen = runExceptT $ do
  lift (removeUnnamed folder state)
  tables <- forM [file | run <- state.runs, file <- run.files] $ \file -> (file.name,) <$> ExceptT (loadTable folder state.width file)
  pure Writer {folder, policy, state, tables = Map.fromList tables, frozen}

-- | A writer whose frozen names are these: when a new first sync links
-- the files, and when its switch or its abandon lets them merge again.
setFrozen :: Set FileName -> Writer -> Writer
setFrozen frozen writer = writer {frozen}
-- | Deletes the files of a folder that have the name of a file of a seen
-- set and that a state does not name.
removeUnnamed :: FilePath -> SeenState -> IO ()
removeUnnamed folder state = do
  names <- listDirectory folder
  let named = Set.fromList (map fileNameText (stateNames state))
      unnamed = [name | name <- names, isFileName name, not (Set.member name named)]
  forM_ unnamed (removeIfThere . (folder </>))
  unless (null unnamed) (syncFolder folder)

-- | The table of a file of a state, checked against the state: the
-- file has the size of its counts, and its first fingerprints rise
-- inside its part.
loadTable :: FilePath -> Width -> RunFile -> IO (Either String ByteString)
loadTable folder width file = do
  let path = folder </> fileNameText file.name
      bytes = widthBytes width
  read' <- try $ do
    size <- fromIntegral . fileSize <$> getFileStatus path
    if size /= fileBytes width file
      then pure (Left (path <> " has " <> show size <> " bytes, and the seen set says " <> show (fileBytes width file)))
      else withBinaryFile path ReadMode $ \handle -> do
        hSeek handle AbsoluteSeek (fromIntegral (file.blocks * blockBytes))
        Right <$> BS.hGet handle (file.blocks * bytes)
  pure $ case read' :: Either IOException (Either String ByteString) of
    Left problem -> Left (show problem)
    Right (Left why) -> Left why
    Right (Right table)
      | BS.length table /= file.blocks * bytes -> Left (path <> " ends before its table")
      | not (tableFits width file table) -> Left (path <> " has a table of first fingerprints that does not rise inside its part")
      | otherwise -> Right table

-- | Whether the first fingerprints of a file rise, inside its part.
-- Fingerprints of one width order as their bytes do.
tableFits :: Width -> RunFile -> ByteString -> Bool
tableFits width file table = all rises [1 .. file.blocks - 1] && inside (entry 0) && inside (entry (file.blocks - 1))
  where
    entry = tableEntry width table
    rises i = entry (i - 1) < entry i
    inside fp = let value = valueOf fp in value >= partLow width file.part && value < partHigh width file.part

-- | The first fingerprint of a block of a file, from its table.
tableEntry :: Width -> ByteString -> Int -> ByteString
tableEntry width table i = let bytes = widthBytes width in BS.take bytes (BS.drop (i * bytes) table)

-- | A change of the seen set that is written and not committed: see the
-- head of the module.
data Change = Change
  { -- | the state to commit
    state :: !SeenState,
    -- | the tables of the files that the change wrote
    added :: ![(FileName, ByteString)],
    -- | the files that the new state no longer names, to delete once it
    -- is committed
    dropped :: ![FileName]
  }

-- | The bytes of the files that a change wrote.
addedBytes :: Change -> Int
addedBytes change = sum [fileBytes change.state.width file | run <- change.state.runs, file <- run.files, file.name `elem` map fst change.added]

-- | The points of a change, which a test stops at to play a crash there.
data SeenPoint
  = -- | a new file is whole on the drive
    FileWritten !FileName
  | -- | a file that a committed state dropped is deleted
    FileDropped !FileName
  deriving (Eq, Show)

-- | Keys given in pieces: an action that hands each piece, of whole
-- address keys of 12 bytes one after the other, to the action that it
-- is given, in turn, and stops at the first refusal. The caller of
-- 'writeFold' need not hold the keys of a whole fold at once.
type Pieces = (ByteString -> IO (Either String ())) -> IO (Either String ())

-- | Keys that the caller holds, in these pieces.
piecesOf :: [ByteString] -> Pieces
piecesOf pieces feed = runExceptT (mapM_ (ExceptT . feed) pieces)

-- | Writes the runs of a fold: the fingerprints of the address keys of
-- the outputs of its blocks, which the caller gives in pieces of any
-- size, such as the keys of each block. The caller gives the keys of the
-- blocks that add theirs, and leaves out the blocks whose keys the set
-- holds already, such as those that a new first sync finds in the files
-- that it linked ('linkInto'). A fold of no key changes nothing: its
-- change writes no file. Nothing is ever removed from the set, not even
-- when a fold is undone: a key of a block that left the chain stays
-- "seen", which can refuse an address for nothing
-- ("Haskoin.Indexer.Wallet.Index"), where a removed key that another
-- block paid too would be a wrong answer.
--
-- A run holds the keys of the fold up to 'foldKeys' of the policy, and a
-- fold of more keys writes a run for each so many: the memory of a fold
-- is that of one run, and of the piece that the caller gives, whatever
-- the size of its blocks. A block of Bitcoin Cash can pay millions of
-- keys. The runs of a fold are in one change, so a crash leaves all of
-- them or none.
writeFold :: Writer -> Pieces -> (SeenPoint -> IO ()) -> IO (Either String Change)
writeFold writer pieces tell = do
  held <- newIORef noneHeld
  written <- newIORef []
  let width = writer.state.width
      most = max 1 writer.policy.foldKeys
      -- Writes the keys held as the next run of the fold
      writeHeld = do
        Held {keys} <- lift (readIORef held)
        lift (writeIORef held noneHeld)
        unless (null keys) $ do
          fingerprints <- except (fingerprintsOf width (BS.concat (reverse keys)))
          before <- lift (readIORef written)
          let name = nameAt writer.state.lineage (writer.state.nextFile + length before)
              count = BS.length fingerprints `div` widthBytes width
          file <- ExceptT (writeRunFile writer.folder width name wholeRange count (\feed -> feed fingerprints))
          lift . forM_ file $ \(runFile, table) -> do
            writeIORef written (Wrote {file = runFile, table} : before)
            tell (FileWritten runFile.name)
      -- Holds the keys of a piece, and writes a run each time that the
      -- keys held reach the most of a run. A piece is held as a copy, so
      -- that the caller's piece is not kept once this returns.
      add piece = unless (BS.null piece) $ do
        Held {count} <- lift (readIORef held)
        let (now, later) = BS.splitAt ((most - count) * addressKeySize) piece
        lift (modifyIORef' held (holding (BS.copy now)))
        unless (BS.null later && count + BS.length now `div` addressKeySize < most) writeHeld
        add later
      given piece
        | BS.length piece `mod` addressKeySize /= 0 = pure (Left "the address keys of a fold are not whole keys")
        | otherwise = runExceptT (add piece)
      removeWritten = readIORef written >>= mapM_ (\wrote -> removeIfThere (writer.folder </> fileNameText wrote.file.name))
  outcome <- runExceptT (ExceptT (pieces given) >> writeHeld) `onException` removeWritten
  files <- reverse <$> readIORef written
  case outcome of
    Left why -> removeWritten >> pure (Left why)
    Right () -> pure (Right Change {state = afterFold (map (.file) files) writer.state, added = [(wrote.file.name, wrote.table) | wrote <- files], dropped = []})

-- | A file of a run that a fold wrote, and its table. Its fields are
-- strict, as the list of them is kept from run to run of the fold.
data Wrote = Wrote {file :: !RunFile, table :: !ByteString}

-- | The keys of a fold held for its next run, the last piece first. Its
-- fields are strict, so that a count is never a thunk that holds the
-- pieces it counts.
data Held = Held {count :: !Int, keys :: ![ByteString]}

-- | No key held.
noneHeld :: Held
noneHeld = Held {count = 0, keys = []}

-- | The keys held, and a piece more.
holding :: ByteString -> Held -> Held
holding piece Held {count, keys} = Held {count = count + BS.length piece `div` addressKeySize, keys = piece : keys}

-- | Writes the next step of a merge that is due, if any ('plan'): the
-- change, or 'Nothing' when no merge is due.
writeStep :: Writer -> (SeenPoint -> IO ()) -> IO (Either String (Maybe Change))
writeStep writer tell = case plan writer.policy writer.frozen writer.state of
  Nothing -> pure (Right Nothing)
  Just step -> runExceptT $ do
    let width = writer.state.width
        low = partLow width step.part
        high = partHigh width step.part
        overlapping = [file | run <- step.inputs, file <- run.files, partLow width file.part < high, partHigh width file.part > low]
        -- The count of each input that falls in the part, for the
        -- parameter of the first block
        hint = fromIntegral (sum [toInteger file.count * overlap file `div` partSize file | file <- overlapping])
        partSize file = partHigh width file.part - partLow width file.part
        overlap file = min high (partHigh width file.part) - max low (partLow width file.part)
    tables <- forM overlapping $ \file -> maybe (throwE ("the seen set has no table of " <> fileNameText file.name)) pure (Map.lookup file.name writer.tables)
    written <- ExceptT . withInputs writer.folder overlapping $ \files ->
      writeRunFile writer.folder width step.name step.part hint $ \feed -> runExceptT $ do
        let inputs = zip3 overlapping tables files
        forM_ (cuts width low high inputs) $ \(from, to) -> do
          pieces <- forM inputs $ \(_, table, file) -> ExceptT (fingerprintsIn width table file from to)
          merged <- except (mergeFingerprints width pieces)
          ExceptT (feed merged)
    lift (mapM_ (tell . FileWritten . (.name) . fst) written)
    let (state, dropped) = afterStep step (fst <$> written) writer.state
    pure (Just Change {state, added = [(file.name, table) | (file, table) <- maybe [] pure written], dropped})

-- | Runs an action with each of these files open, to be read at a
-- place, and closes them.
withInputs :: FilePath -> [RunFile] -> ([File IO] -> IO a) -> IO a
withInputs folder files action = go files []
  where
    go [] opened = action (reverse opened)
    go (file : rest) opened =
      let path = folder </> fileNameText file.name
       in bracket (openFd path ReadOnly defaultFileFlags) closeFd $ \fd -> do
            size <- fromIntegral . fileSize <$> getFdStatus fd
            go rest (positionedFile path size fd : opened)

-- | The most blocks of the largest input that a merge reads and decodes
-- at once: 256, 1 MB, which bounds the memory of a merge.
chunkBlocks :: Int
chunkBlocks = 256

-- | The ranges that a merge reads its inputs by, from the lowest
-- fingerprint of a part to the one after the highest: cut at every
-- 'chunkBlocks'-th first fingerprint of the input that has the most
-- blocks in the part.
cuts :: Width -> Integer -> Integer -> [(RunFile, ByteString, File IO)] -> [(Integer, Integer)]
cuts width low high inputs = zip bounds (drop 1 bounds)
  where
    spans = [(table, first, final) | (_, table, _) <- inputs, Just (first, final) <- [blocksOver width table low high]]
    widest = take 1 (sortOn (\(_, first, final) -> first - final) spans)
    inner = [value | (table, first, final) <- widest, i <- [first + chunkBlocks, first + 2 * chunkBlocks .. final], let value = valueOf (tableEntry width table i), value > low]
    bounds = low : inner <> [high]

-- | The blocks of a file whose fingerprints may lie in a range, from its
-- table: the first and the last, or 'Nothing' when none may. The block
-- of a fingerprint is the last block whose first fingerprint is not
-- above it.
blocksOver :: Width -> ByteString -> Integer -> Integer -> Maybe (Int, Int)
blocksOver width table from to
  | lastBlock < firstBlock = Nothing
  | otherwise = Just (firstBlock, lastBlock)
  where
    bytes = widthBytes width
    count = BS.length table `div` bytes
    below value
      | value >= 1 `shiftL` widthBits width = count
      | otherwise = recordsBelow bytes (bytesOf width value) table
    entry i = valueOf (BS.take bytes (BS.drop (i * bytes) table))
    atFrom = below from
    firstBlock = if atFrom < count && entry atFrom == from then atFrom else max 0 (atFrom - 1)
    lastBlock = below to - 1

-- | The fingerprints of a file from a fingerprint to before another, in
-- order: its blocks that may hold them, read and decoded.
fingerprintsIn :: Width -> ByteString -> File IO -> Integer -> Integer -> IO (Either String ByteString)
fingerprintsIn width table file from to = case blocksOver width table from to of
  Nothing -> pure (Right BS.empty)
  Just (firstBlock, lastBlock) -> do
    bytes' <- file.range (firstBlock * blockBytes) ((lastBlock - firstBlock + 1) * blockBytes)
    pure $ do
      unless (BS.length bytes' == (lastBlock - firstBlock + 1) * blockBytes) (Left "a file of the seen set ends before its blocks")
      decoded <- BS.concat <$> traverse (decodeAt bytes' firstBlock) [firstBlock .. lastBlock]
      pure (inRange decoded)
  where
    bytes = widthBytes width
    decodeAt blocks firstBlock i = decodeBlock width (BS.take bytes (BS.drop (i * bytes) table)) (BS.take blockBytes (BS.drop ((i - firstBlock) * blockBytes) blocks))
    -- The decoded fingerprints from 'from' to before 'to'
    inRange decoded =
      let start = recordsBelow bytes (bytesOf width from) decoded
          end = if to >= 1 `shiftL` widthBits width then BS.length decoded `div` bytes else recordsBelow bytes (bytesOf width to) decoded
       in BS.take ((end - start) * bytes) (BS.drop (start * bytes) decoded)

-- | Writes a file of a run from sorted fingerprints that an action feeds
-- in turn, of a part, of which there are about so many: the file and its
-- table, or 'Nothing' when no fingerprint came, and then no file is
-- left. The file, and the names of the folder, are on the drive when it
-- returns. A failure removes the file.
writeRunFile ::
  FilePath ->
  Width ->
  FileName ->
  Part ->
  Int ->
  ((ByteString -> IO (Either String ())) -> IO (Either String ())) ->
  IO (Either String (Maybe (RunFile, ByteString)))
writeRunFile folder width name part count produce = do
  encoder <- newEncoder width part.bits count
  filled <- newIORef noneFilled
  let path = folder </> fileNameText name
      put handle coded = do
        BS.hPut handle coded.blocks
        modifyIORef' filled (fillMore coded)
  written <-
    ( withBinaryFile path WriteMode $ \handle -> runExceptT $ do
        ExceptT (produce (\chunk -> encodeMore encoder chunk >>= traverse (put handle)))
        lift (put handle =<< encodeEnd encoder)
        table <- lift (BS.concat . reverse . (.firsts) <$> readIORef filled)
        lift (BS.hPut handle table)
        pure table
    )
      `onException` removeIfThere path
  Filled {blocks, fingerprints} <- readIORef filled
  case written of
    Left why -> removeIfThere path >> pure (Left why)
    Right table
      | blocks == 0 -> removeIfThere path >> pure (Right Nothing)
      | otherwise -> do
          syncFile path
          syncFolder folder
          pure (Right (Just (RunFile {name, part, count = fingerprints, blocks}, table)))

-- | What a file of a run holds so far, while it is written. Its fields
-- are strict, and 'fillMore' forces the first fingerprints that it
-- keeps: a count or a first fingerprint left lazy would hold the bytes
-- of the blocks that it comes from, every block of the file, until the
-- file ends.
data Filled = Filled
  { blocks :: !Int,
    fingerprints :: !Int,
    -- | the first fingerprints of the blocks, a piece for each call of
    -- the coder, the last piece first
    firsts :: ![ByteString]
  }

-- | A file of no block.
noneFilled :: Filled
noneFilled = Filled {blocks = 0, fingerprints = 0, firsts = []}

-- | A file with the blocks of one more call of the coder.
fillMore :: Coded -> Filled -> Filled
fillMore coded filled =
  let !first = coded.firsts
   in Filled
        { blocks = filled.blocks + BS.length coded.blocks `div` blockBytes,
          fingerprints = filled.fingerprints + countsOf coded.blocks,
          firsts = first : filled.firsts
        }
  where
    -- The counts in the headers of blocks
    countsOf blocks = sum [fromIntegral (unsafeIndex blocks (i * blockBytes)) `shiftL` 8 .|. fromIntegral (unsafeIndex blocks (i * blockBytes + 1)) | i <- [0 .. BS.length blocks `div` blockBytes - 1]]

-- | Deletes the files that a committed change dropped, and gives the
-- writer at its state. The caller commits the state of the change
-- first: see the head of the module.
applyChange :: Writer -> Change -> (SeenPoint -> IO ()) -> IO Writer
applyChange writer change tell = do
  forM_ change.dropped $ \name -> do
    removeIfThere (writer.folder </> fileNameText name)
    tell (FileDropped name)
  unless (null change.dropped) (syncFolder writer.folder)
  pure
    writer
      { state = change.state,
        tables = Map.union (Map.fromList change.added) (foldr Map.delete writer.tables change.dropped)
      }

-- | The manifest of a seen set that is committed alone, in its folder.
manifestPath :: FilePath -> FilePath
manifestPath folder = folder </> "seen-manifest"

-- | Commits a state in the manifest of a seen set alone, durably: for the
-- tests and the benchmark. Wallet mode commits the state in the manifest
-- of its generation instead.
commitAlone :: FilePath -> SeenState -> IO ()
commitAlone folder state = writeDurably (manifestPath folder) (encodeState state)

-- | The state that the manifest of a seen set alone holds: an empty set
-- of this width when there is no manifest. A manifest that does not
-- decode is refused.
readAlone :: Width -> FilePath -> IO (Either String SeenState)
readAlone width folder = do
  there <- doesFileExist (manifestPath folder)
  if not there
    then pure (Right (emptyState width))
    else maybe (Left (manifestPath folder <> " does not decode")) Right <$> readDecoded decodeState (manifestPath folder)

-- | Links every file of the seen set of a writer into another folder,
-- with the same names, and gives the state for that folder, whose new
-- files have names of their own ('linkedState'): the start of a new
-- first sync, which takes the set of the live index with no copy and
-- adds the blocks that it folds after. The caller commits the
-- state in that folder, and gives both writers the names that both
-- states share as frozen ('sharedNames'). The folder must be on the same
-- file system; a name that is already there is replaced.
linkInto :: Writer -> FilePath -> IO (Either String SeenState)
linkInto writer target = do
  linked <- try $ do
    forM_ (stateNames writer.state) $ \name -> do
      removeIfThere (target </> fileNameText name)
      createLink (writer.folder </> fileNameText name) (target </> fileNameText name)
    syncFolder target
  pure $ case linked of
    Left problem -> Left ("the files of the seen set cannot be linked into " <> target <> ": " <> show (problem :: IOException))
    Right () -> Right (linkedState writer.state)
