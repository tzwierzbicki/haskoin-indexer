{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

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
--    Nothing that a state names is touched. 'writeFoldUnsynced' writes
--    the runs of a fold with no sync, and leaves the syncs to its
--    caller, which must sync the files of the state before it commits
--    the state: a fold of wallet mode syncs them together with the other
--    files of its commit ("Haskoin.Indexer.Wallet.Store"). A step of a
--    merge is always synced where it is written, in the thread that
--    writes it.
-- 2. The caller commits the new state: in the manifest of its
--    generation, or with 'commitAlone' in a manifest of the seen set
--    alone, as the tests and the benchmark do.
-- 3. 'applyChange' deletes the files that the new state dropped, and does
--    not wait for the drive: a delete that a crash undoes leaves a file
--    that no state names, and no change ever takes its name again.
--
-- A crash before 2 leaves files that no manifest names, and a crash
-- after it leaves files that the new state dropped. 'openWriter' deletes
-- both: every file of the folder with a name of a seen set
-- ('Haskoin.Indexer.Wallet.Seen.State.isFileName') that the state does
-- not name. Each file is new, and none is ever written in place, so a
-- reader that holds a file open reads it whole while the writer goes on
-- ("Haskoin.Indexer.Wallet.Seen.Snapshot").
--
-- The state holds the checksum of each file, computed once the file is
-- written and closed, before its sync. A merge reads its inputs whole and
-- writes their fingerprints under a new checksum, which would hide a
-- damaged input for good: so the first step of a merge compares every
-- file of its inputs with its checksum before it writes, and a damaged
-- one throws 'Haskoin.Indexer.Files.Damage.DamagedFile', which ends the
-- program: no later merge can pass. A new sync is not enough either: it
-- links the files of the seen set of the index before it.
-- The later steps of a merge do not: they read the same files, and each
-- would read again the whole set for one part. Nor does an opening or a
-- lookup.
--
-- A step goes in three calls, so that folds may commit while its file
-- is written in another thread: 'planStep' takes its numbers out of the
-- counters of the writer's state at once
-- ('Haskoin.Indexer.Wallet.Seen.State.reserve'), and the caller keeps
-- that writer; 'writePlanned' writes the file from the writer of the
-- plan, any time later; 'settleChange' gives the change on the writer of
-- that moment, once the folds alone came between. 'writeStep' is the
-- three in turn.
--
-- A caller that waits for the steps may have the next parts of a merge of
-- several steps written at once, each in a thread of its own, and
-- committed in one change ('planStep', with the most parts at once): the
-- files are those that one step after the other writes, byte for byte.
-- The price is the memory of a step for each part, and the room of the
-- parts beside the set until the commit: a step of one part drops the
-- inputs that it covers before the next one is written.
--
-- The memory of the writer is bounded, whatever the size of the set and
-- of its blocks. A merge reads its inputs by ranges of about
-- 'chunkBlocks' blocks of its largest input: for each range, the blocks
-- of each input that overlap it, decoded, then merged
-- ('Haskoin.Indexer.Wallet.Seen.Coder.mergeFingerprints'), then coded.
-- The bound is about 1 MB read for each input, and 24 bytes for each of
-- their fingerprints in that range: some 30 MB for a flush of Bitcoin. A
-- fold takes its keys in pieces, gathers the fingerprints of a run for
-- each 'Haskoin.Indexer.Wallet.Seen.State.foldKeys' keys, and writes its
-- runs in groups of 4 at most ('runsAtOnce'), each in a thread of its
-- own. A run holds its fingerprints, 8 MB for 2^20 keys at 64 bits, 7 MB
-- at 56, and the blocks of one call of the coder (about 0.4 MB, twice
-- while they are joined): 36 to 40 MB for a group of 4 at 64 bits, with
-- the old and the new array of the last run at its last growth (computed,
-- not measured), whatever the size of the fold, where a fold of the
-- largest blocks of Bitcoin Cash pays 3.7 million keys. Beside them the writer holds the tables of first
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

    -- * Changes
    Change (..),
    SeenPoint (..),
    Pieces,
    piecesOf,
    writeFold,
    writeFoldUnsynced,
    runsAtOnce,
    stepDue,
    writeStep,
    applyChange,
    addedBytes,

    -- * A step written beside the folds
    Planned (..),
    PartFile,
    planStep,
    writePlanned,
    settleChange,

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

import Control.Concurrent.Async (forConcurrently)
import Control.Exception (IOException, bracket, onException, try)
import Control.Monad (forM, forM_, unless, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), except, runExceptT, throwE)
import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeIndex)
import Data.Either (isLeft, isRight)
import Data.Foldable (toList)
import Data.Functor ((<&>))
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (sortOn)
import Data.List.NonEmpty (NonEmpty (..), nonEmpty)
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, isJust)
import Data.Set qualified as Set
import Haskoin.Indexer.Exceptions (trySync)
import Haskoin.Indexer.Files.Damage (refuseDamaged)
import Haskoin.Indexer.Files.Manifest (FileName, fileNameText)
import Haskoin.Indexer.Node.BlockFiles (File (..))
import Haskoin.Indexer.Settled.Index (positionedFile)
import Haskoin.Indexer.Wallet.Seen.Coder (Coded (..), Width, blockBytes, decodeBlocks, encodeEnd, encodeMore, mergeFingerprints, newEncoder, widthBits, widthBytes)
import Haskoin.Indexer.Wallet.Seen.Gather (Gathered, gatherKeys, gatheredCount, gatheredFull, gathering, sortGathered)
import Haskoin.Indexer.Wallet.Seen.State
import Sediment.Checksum (checksumFile)
import Sediment.Drive (ReadFailure (..), readDecoded, removeIfThere, syncFile, syncFolder, writeDurably)
import Sediment.Run (recordsBelow)
import System.Directory (doesFileExist, listDirectory)
import System.FilePath ((</>))
import System.IO (IOMode (ReadMode, WriteMode), SeekMode (AbsoluteSeek), hSeek, withBinaryFile)
import System.Posix.Files (createLink, fileSize, getFdStatus, getFileStatus)
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)

-- | The seen set of a folder, as the state of the last change that its
-- caller committed and applied names it, with the numbers of a step
-- planned since reserved, if any ('planStep'): a state that no manifest
-- holds then. With the table of first fingerprints of each of its files
-- in memory.
data Writer = Writer
  { folder :: !FilePath,
    policy :: !Policy,
    state :: !SeenState,
    -- | for each file of the state, the first fingerprint of each of its
    -- blocks, one after the other
    tables :: !(Map FileName ByteString)
  }

-- | The folder of a writer.
writerFolder :: Writer -> FilePath
writerFolder writer = writer.folder

-- | The state that a writer holds: the last one that its caller
-- committed and applied, or, for the writer that 'planStep' gives, that
-- state with the numbers of the step reserved, which no commit wrote yet.
writerState :: Writer -> SeenState
writerState writer = writer.state

-- | The tables of first fingerprints of the files of a writer, by name:
-- what a snapshot reads its blocks by. They are most of the memory of a
-- seen set at rest: the width in bytes for each block of 4 kB.
writerTables :: Writer -> Map FileName ByteString
writerTables writer = writer.tables

-- | The seen set of a folder whose committed state is this one. Deletes
-- first the files of the folder that have the name of a file of a seen
-- set and that the state does not name: what a write that stopped
-- before its commit left, and what a commit left to delete.
--
-- Refused, with the reason: a file of the state that is not there, or
-- whose size is not that of its counts, or whose table does not rise
-- inside the range of its part.
openWriter :: Policy -> FilePath -> SeenState -> IO (Either String Writer)
openWriter policy folder state = runExceptT $ do
  lift (removeUnnamed folder state)
  tables <- forM [file | run <- state.runs, file <- run.files] $ \file -> (file.name,) <$> ExceptT (loadTable folder state.width file)
  pure Writer {folder, policy, state, tables = Map.fromList tables}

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
  = -- | a new file is written whole, and on the drive, but for a run of
    -- 'writeFoldUnsynced', whose caller syncs it before its commit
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
-- fold of more keys writes a run for each so many, in the order of the
-- keys. The runs are gathered as fingerprints
-- ("Haskoin.Indexer.Wallet.Seen.Gather"), and written in groups of so
-- many at once ('runsAtOnce'), each run sorted, coded and written in a
-- thread of its own: the sort and the coder of the 4 or 5 runs of a fold
-- of late blocks of Bitcoin take some 70 ms each, one run after the
-- other, on the thread that applies the blocks, whose readers stand still
-- while it folds. A group ends whole before
-- the next one is gathered, so the memory of a fold is that of one group,
-- and of the piece that the caller gives, whatever the size of its
-- blocks. A block of Bitcoin Cash can pay millions of keys. The runs of a
-- fold are in one change, so a crash leaves all of them or none.
--
-- The name of a run is its place in the fold, from the next file number
-- of the state, whatever thread ends first; its point is told by the
-- calling thread once its group ended, in the order of the names. A
-- refusal or an exception, a stop of the program included, removes every
-- file that a group of the fold started, and lets the exception go on: a
-- delete that fails then is let be, as the next opening of the set
-- deletes the file ('openWriter'), and must not turn a stop into a
-- failure.
--
-- Each run is on the drive, with its name, when its point is told: each
-- file is synced in its thread, and the folder once after the group. For
-- the tests and the benchmark @seen-set@, which commit each change alone
-- ('commitAlone').
writeFold :: Int -> Writer -> Pieces -> (SeenPoint -> IO ()) -> IO (Either String Change)
writeFold = foldRuns SyncedHere

-- | 'writeFold' with no sync: the caller must have the system write each
-- file that the change adds, and the names of the folder, to the drive
-- before it commits the state of the change. A fold of wallet mode syncs
-- them together with the other files of its commit, in one wait
-- ("Haskoin.Indexer.Wallet.Store"), where 'writeFold' waits for each
-- group of runs.
writeFoldUnsynced :: Int -> Writer -> Pieces -> (SeenPoint -> IO ()) -> IO (Either String Change)
writeFoldUnsynced = foldRuns SyncedByCaller

-- | The runs of a fold that a program of so many cores writes at once
-- ('writeFold'): one for each core, so that @--cores 1@ writes one run at
-- a time, and 4 at most. The sort and the coder are @safe@ calls of C,
-- which the cores of the runtime do not hold back, and each run of a
-- group holds some 8 MB of fingerprints and their coded blocks: the cap
-- keeps the memory of a fold the same on every machine. A fold of late
-- blocks of Bitcoin has 4 or 5 runs, so more would rarely help.
runsAtOnce :: Int -> Int
runsAtOnce cores = max 1 (min 4 cores)

-- | Where the files of a fold are synced: in 'writeFold', or by the
-- caller of 'writeFoldUnsynced'.
data FoldSync = SyncedHere | SyncedByCaller
  deriving (Eq)

-- | 'writeFold', synced here or by the caller, with at most so many runs
-- written at once.
foldRuns :: FoldSync -> Int -> Writer -> Pieces -> (SeenPoint -> IO ()) -> IO (Either String Change)
foldRuns sync atOnce writer pieces tell = do
  folding <- newIORef (Folding {current = gathering width writer.policy.foldKeys, waiting = [], started = 0, written = []})
  let -- Writes the runs that wait, as one group, then tells their points
      writeWaiting = do
        Folding {waiting, started} <- lift (readIORef folding)
        let runs = zip (map nameOf [started ..]) (reverse waiting)
        -- The names are counted as started before the group, so that the
        -- cleanup covers them whatever the group leaves
        lift (modifyIORef' folding (\f -> f {waiting = [], started = started + length runs}))
        files <- ExceptT (writeGroup sync writer.folder width runs)
        lift . forM_ files $ \wrote -> do
          modifyIORef' folding (\f -> f {written = wrote : f.written})
          tell (FileWritten wrote.file.name)
      -- A run that is gathered whole waits for its group, which is
      -- written once as many runs wait as may be written at once
      push run = do
        lift (modifyIORef' folding (\f -> f {current = gathering width writer.policy.foldKeys, waiting = run : f.waiting}))
        Folding {waiting} <- lift (readIORef folding)
        when (length waiting >= max 1 atOnce) writeWaiting
      -- Gathers the keys of a piece, run after run
      add piece = unless (BS.null piece) $ do
        Folding {current} <- lift (readIORef folding)
        (run, later) <- ExceptT (gatherKeys current piece)
        if gatheredFull run then push run else lift (modifyIORef' folding (\f -> f {current = run}))
        add later
      -- The last run, short, and the last group
      finish = do
        Folding {current} <- lift (readIORef folding)
        when (gatheredCount current > 0) (push current)
        Folding {waiting} <- lift (readIORef folding)
        unless (null waiting) writeWaiting
      -- Removes the files that the groups started may have written. A
      -- delete that fails is let be: thrown, it would take the place of
      -- the refusal or of the exception of the fold, a stop included
      removeStarted = do
        Folding {started} <- readIORef folding
        forM_ [0 .. started - 1] $ \i -> trySync (removeIfThere (writer.folder </> fileNameText (nameOf i)))
  outcome <- runExceptT (ExceptT (pieces (runExceptT . add)) >> finish) `onException` removeStarted
  files <- reverse . (.written) <$> readIORef folding
  case outcome of
    Left why -> removeStarted >> pure (Left why)
    Right () -> pure (Right Change {state = afterFold (map (.file) files) writer.state, added = [(wrote.file.name, wrote.table) | wrote <- files], dropped = []})
  where
    width = writer.state.width
    -- The name of the run at a place of the fold
    nameOf i = nameAt writer.state.lineage (writer.state.nextFile + i)

-- | A fold under way, on the thread that calls it. Its fields are strict,
-- so that a count is never a thunk that holds what it counts.
data Folding = Folding
  { -- | the run that the next keys go to
    current :: !Gathered,
    -- | the runs gathered whole and not written, the last first
    waiting :: ![Gathered],
    -- | the runs of the groups started so far: their names are the first
    -- ones of the fold
    started :: !Int,
    -- | the files of the groups that ended, the last first
    written :: ![Wrote]
  }

-- | A file of a run that a fold wrote, and its table. Its fields are
-- strict, as the list of them is kept from run to run of the fold.
data Wrote = Wrote {file :: !RunFile, table :: !ByteString}

-- | Writes the runs of a group under their names, each in a thread of its
-- own: their files, in the order of the runs, or the refusal of the
-- first refused in that order. Each thread gives its file back as its
-- value, and writes nothing that another reads. An exception in a thread
-- cancels the others, and is thrown once they ended
-- ('forConcurrently'), so that no thread of a failed fold still writes
-- when the caller removes its files. A group of one run, as each fold of
-- a program of one core and each fold at the tip of the chain, is
-- written by the calling thread. Synced here, each file is synced in its
-- thread, and the folder once after the group.
writeGroup :: FoldSync -> FilePath -> Width -> [(FileName, Gathered)] -> IO (Either String [Wrote])
writeGroup sync folder width runs = do
  files <-
    sequence <$> case runs of
      [run] -> pure <$> write run
      _ -> forConcurrently runs write
  when (sync == SyncedHere && isRight files) (syncFolder folder)
  pure files
  where
    write = uncurry (writeGathered sync folder width)

-- | Writes a run of a fold under a name: sorted where it was gathered,
-- then fed to the coder by chunks of 'feedFingerprints'.
writeGathered :: FoldSync -> FilePath -> Width -> FileName -> Gathered -> IO (Either String Wrote)
writeGathered sync folder width name run = runExceptT $ do
  sorted <- ExceptT (sortGathered run)
  -- The count with the duplicates, as the coder takes the parameter of
  -- the first block from it
  let count = BS.length sorted `div` widthBytes width
  written <- ExceptT (writeRunUnsynced folder width name wholeRange count (feedSlices (feedFingerprints * widthBytes width) sorted))
  -- Never: a run of one key or more gives a block
  (file, table) <- maybe (throwE "a run of a fold gave no file") pure written
  when (sync == SyncedHere) (lift (syncFile (folder </> fileNameText name)))
  pure $! Wrote {file, table}

-- | The fingerprints that a run of a fold gives the coder at each call:
-- 65,536, 512 kB at 64 bits. The coder gives back the blocks of each
-- call, which are written before the next, so that a thread does not
-- hold the coded blocks of its whole run, and twice while it joins them.
-- The blocks are those of one call for the whole run: the coder keeps its
-- state from call to call.
feedFingerprints :: Int
feedFingerprints = 65536

-- | Feeds bytes to an action by slices of so many bytes, in their order,
-- and stops at the first refusal.
feedSlices :: Int -> ByteString -> (ByteString -> IO (Either String ())) -> IO (Either String ())
feedSlices size bytes feed
  | BS.null bytes = pure (Right ())
  | otherwise =
      let (slice, rest) = BS.splitAt size bytes
       in feed slice >>= either (pure . Left) (const (feedSlices size rest feed))

-- | Whether a step of a merge is due ('plan'): whether 'writeStep' would
-- write one.
stepDue :: Writer -> Bool
stepDue writer = isJust (plan writer.policy writer.state)

-- | Writes the next step of a merge that is due, if any ('plan'), with
-- the steps after it of the same merge, so many parts at once at most, and
-- gives their change: 'Nothing' when no merge is due. 'planStep',
-- 'writePlanned' and 'settleChange' in turn, with the point of each file
-- once all are whole.
writeStep :: Int -> Writer -> (SeenPoint -> IO ()) -> IO (Either String (Maybe Change))
writeStep atOnce writer tell = case planStep atOnce writer of
  Nothing -> pure (Right Nothing)
  Just (planned, reserved) -> runExceptT $ do
    written <- ExceptT (writePlanned writer planned)
    lift (mapM_ (tell . FileWritten . (.name) . fst) (catMaybes written))
    Just <$> except (settleChange reserved planned written)

-- | The file that a step wrote with its table, or none when its part
-- holds no fingerprint.
type PartFile = Maybe (RunFile, ByteString)

-- | A step of a merge planned on the state of a writer, with the steps
-- after it that are written beside it
-- ('Haskoin.Indexer.Wallet.Seen.State.planParts'), and that state with
-- their numbers reserved ('Haskoin.Indexer.Wallet.Seen.State.reserve'),
-- which 'settleChange' compares the state of their commit with.
data Planned = Planned
  { steps :: !(NonEmpty Step),
    reserved :: !SeenState
  }

-- | The next step of a merge that is due, if any ('plan'), with those
-- after it of the same merge, so many in all at most, and the writer
-- whose state holds their numbers reserved: the caller goes on with that
-- writer, so that the changes after the plan take later numbers, and a
-- fold may commit while the steps are written.
planStep :: Int -> Writer -> Maybe (Planned, Writer)
planStep atOnce writer = do
  steps <- nonEmpty (planParts atOnce writer.policy writer.state)
  let reserved = foldl' (flip reserve) writer.state steps
  pure (Planned {steps, reserved}, Writer {folder = writer.folder, policy = writer.policy, state = reserved, tables = writer.tables})

-- | Writes the file of each planned step, all at once, from the files and
-- the tables of a writer whose state names their inputs, such as the
-- writer of the plan: the files, in the order of the steps. The first
-- step of a merge compares the inputs of the whole merge with their
-- checksums before any is written.
-- Refused (an input does not read as the state says), it leaves no
-- file; an input whose checksum differs throws
-- 'Haskoin.Indexer.Files.Damage.DamagedFile' before any write; thrown (a full drive, a read
-- that fails, a stop), neither, but for a delete that fails then, whose
-- file 'openWriter' deletes at the next opening. It reads only files that the state names until the
-- steps commit, and writes files under the names that the plan
-- reserved, which no other change takes: another thread may run it while
-- folds commit. It tells no point: its caller does.
writePlanned :: Writer -> Planned -> IO (Either String [PartFile])
writePlanned writer planned = do
  let first = NE.head planned.steps
      path name = writer.folder </> fileNameText name
      -- Thrown, a delete that fails would take the place of the refusal or
      -- of the exception, a stop included
      removeAll = forM_ planned.steps (\step -> trySync (removeIfThere (path step.name)))
  when first.starts $
    refuseDamaged [(path file.name, file.checksum, checksumFile (path file.name)) | run <- first.inputs, file <- run.files]
  written <- (sequence <$> forConcurrently (toList planned.steps) (writePart writer)) `onException` removeAll
  when (isLeft written) removeAll
  pure written

-- | Writes the file of one step, as 'writePlanned' says.
writePart :: Writer -> Step -> IO (Either String PartFile)
writePart writer step = runExceptT $ do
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
  ExceptT . withInputs writer.folder overlapping $ \files ->
    writeRunFile writer.folder width step.name step.part hint $ \feed -> runExceptT $ do
      let inputs = zip3 overlapping tables files
      forM_ (cuts width low high inputs) $ \(from, to) -> do
        pieces <- forM inputs $ \(_, table, file) -> ExceptT (fingerprintsIn width table file from to)
        merged <- except (mergeFingerprints width pieces)
        ExceptT (feed merged)

-- | The change of planned steps whose files are written, on the state of
-- a writer now: the steps settled there
-- ('Haskoin.Indexer.Wallet.Seen.State.settleParts'), with the tables of
-- their files. Refused when more than folds came since the plan
-- ('Haskoin.Indexer.Wallet.Seen.State.onlyFoldsSince'): the steps would
-- name files or keys that are gone, a defect of the caller.
settleChange :: Writer -> Planned -> [PartFile] -> Either String Change
settleChange writer planned written
  | not (onlyFoldsSince planned.reserved writer.state) = Left "the seen set changed since the step was planned, by more than folds"
  | otherwise =
      let (state, dropped) = settleParts (zip (toList planned.steps) (map (fmap fst) written)) writer.state
       in Right Change {state, added = [(file.name, table) | (file, table) <- catMaybes written], dropped}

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
      inRange <$> decodeBlocks width (BS.take ((lastBlock - firstBlock + 1) * bytes) (BS.drop (firstBlock * bytes) table)) bytes'
  where
    bytes = widthBytes width
    -- The decoded fingerprints from 'from' to before 'to'
    inRange decoded =
      let start = recordsBelow bytes (bytesOf width from) decoded
          end = if to >= 1 `shiftL` widthBits width then BS.length decoded `div` bytes else recordsBelow bytes (bytesOf width to) decoded
       in BS.take ((end - start) * bytes) (BS.drop (start * bytes) decoded)

-- | A writer of the file of a run: 'writeRunFile', or 'writeRunUnsynced'.
type RunWriter = FilePath -> Width -> FileName -> Part -> Int -> ((ByteString -> IO (Either String ())) -> IO (Either String ())) -> IO (Either String (Maybe (RunFile, ByteString)))

-- | Writes a file of a run from sorted fingerprints that an action feeds
-- in turn, of a part, of which there are about so many: the file and its
-- table, or 'Nothing' when no fingerprint came, and then no file is
-- left. The file, and the names of the folder, are on the drive when it
-- returns: a step of a merge commits its file in another thread than
-- the one that writes it, so the sync stays here. A failure of the write
-- removes the file; a failure of the sync of the file or of the folder
-- after it leaves the file, which no state names: the next opening of the
-- set deletes it ('openWriter').
writeRunFile :: RunWriter
writeRunFile folder width name part count produce = do
  written <- writeRunUnsynced folder width name part count produce
  when (either (const False) isJust written) $ do
    syncFile (folder </> fileNameText name)
    syncFolder folder
  pure written

-- | 'writeRunFile' with no sync: the file is written whole and closed
-- when it returns, and its caller has it written to the drive. Its
-- checksum is computed from the closed file, as its blocks go to the
-- drive in pieces: the system still holds them in memory.
writeRunUnsynced :: RunWriter
writeRunUnsynced folder width name part count produce = do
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
          checksum <- checksumFile path `onException` removeIfThere path
          pure (Right (Just (RunFile {name, part, count = fingerprints, blocks, checksum}, table)))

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
-- first: see the head of the module, also for why no sync follows.
applyChange :: Writer -> Change -> (SeenPoint -> IO ()) -> IO Writer
applyChange writer change tell = do
  forM_ change.dropped $ \name -> do
    removeIfThere (writer.folder </> fileNameText name)
    tell (FileDropped name)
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
    else
      readDecoded decodeState (manifestPath folder) <&> \case
        Right state -> Right state
        Left Missing -> Left (manifestPath folder <> " is not there")
        Left (Undecodable why) -> Left (manifestPath folder <> " does not decode: " <> why)

-- | Links every file of the seen set of a writer into another folder,
-- with the same names, and gives the state for that folder, whose new
-- files have names of their own ('linkedState'): the start of a new
-- first sync, which takes the set of the generation before with no copy
-- and adds the blocks that it folds after. The caller commits the state
-- in that folder. The folder must be on the same file system; a name
-- that is already there is replaced.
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
