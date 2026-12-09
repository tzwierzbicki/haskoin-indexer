{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Mode.Folder
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The input and output of the folder of a wallet index at a start: what
-- the folder holds, the mode file read and written, and the test that its
-- filesystem makes hard links. The meaning of the bytes is pure, in
-- "Haskoin.Indexer.Wallet.Mode.File", and so is what a start does with
-- them, in "Haskoin.Indexer.Wallet.Mode.Start".
--
-- __One write at a time.__ Two threads of wallet mode change the mode
-- file: the one of the index that answers, and the one of a new first
-- sync beside it. Each change goes through 'changeMode': under a lock in
-- memory, it takes the fields as the last change left them, runs again
-- the check that the change depends on, changes its own fields, and
-- writes the whole file. So no change is lost to another, and none rests
-- on a state that changed while it waited, such as a hold of the node
-- written after a sync started over from the first block.
--
-- __Durable.__ The file is written under another name, synced, then
-- renamed ("Haskoin.Indexer.Build.Drive.writeDurably"): a loss of power
-- leaves the file before the change or after it, whole.
--
-- __Hard links.__ A new first sync links the files that it shares with
-- the index that answers, rather than copy gigabytes. Some filesystems,
-- such as FAT and exFAT, make no hard link. The first start of wallet
-- mode tests one in the folder, and is refused when it fails: the folder
-- would work until its first new sync. 'linksWork' takes the call that
-- makes the link, so that a test sets one that fails.
module Haskoin.Indexer.Wallet.Mode.Folder
  ( -- * What the folder holds
    readHolds,
    readModeFile,

    -- * Writes
    writeModeFile,
    ModeWriter,
    newModeWriter,
    currentMode,
    changeMode,

    -- * Generations
    removeUnnamed,

    -- * Hard links
    linksWork,
    hardLinksWork,
  )
where

import Control.Concurrent.MVar (MVar, modifyMVar, newMVar, readMVar)
import Control.Exception (IOException, finally, try)
import Control.Monad (forM_, when)
import Data.ByteString.Char8 qualified as C
import Data.List (sort)
import GHC.IO.Exception (IOException (..))
import Haskoin.Indexer.Build.Drive (removeIfThere, writeDurably)
import Haskoin.Indexer.Files.Manifest (manifestPath)
import Haskoin.Indexer.Wallet.Mode.File (Background (..), ModeFile (..), ModeFileError (..), generationNamed, modeFilePath, parseModeFile, renderModeFile)
import Haskoin.Indexer.Wallet.Mode.Start (Holds (..))
import System.Directory (doesFileExist, doesPathExist, listDirectory, removeDirectoryRecursive)
import System.FilePath ((</>))
import System.Posix.Files (createLink, deviceID, fileID, getFileStatus)

-- | What the folder of an index holds, for a start: whether it has a
-- manifest, and its mode file.
readHolds :: FilePath -> IO Holds
readHolds folder = Holds <$> doesFileExist (manifestPath folder) <*> readModeFile folder

-- | The mode file of a folder, read or refused, or 'Nothing' when the
-- folder has none. Anything at its path counts as there, a folder too:
-- what cannot be read is refused, never taken for no file.
readModeFile :: FilePath -> IO (Maybe (Either ModeFileError ModeFile))
readModeFile folder = do
  there <- doesPathExist path
  if not there
    then pure Nothing
    else Just . either (Left . Unreadable . (.ioe_description)) (parseModeFile . C.unpack) <$> try @IOException (C.readFile path)
  where
    path = modeFilePath folder

-- | Writes the mode file of a folder, whole after a loss of power: the
-- first write, at the first start, and each change of 'changeMode'.
writeModeFile :: FilePath -> ModeFile -> IO ()
writeModeFile folder mode = writeDurably (modeFilePath folder) (C.pack (renderModeFile mode))

-- | The writer of the mode file of a folder: the file as the last change
-- left it, under a lock in memory.
data ModeWriter = ModeWriter
  { folder :: !FilePath,
    current :: !(MVar ModeFile)
  }

-- | The writer of the mode file of a folder, as it is on the drive.
newModeWriter :: FilePath -> ModeFile -> IO ModeWriter
newModeWriter folder mode = ModeWriter folder <$> newMVar mode

-- | The mode file as the last change left it.
currentMode :: ModeWriter -> IO ModeFile
currentMode writer = readMVar writer.current

-- | Changes the mode file, one change at a time: see the head of the
-- module. Under the lock, the check runs on the fields as they are, and
-- reads again on the drive what the change depends on; when it holds,
-- the change gives the new fields, and the whole file is written, unless
-- it is the same. Gives whether the check held. A write that fails
-- leaves the fields in memory as they were, and throws.
changeMode :: ModeWriter -> (ModeFile -> IO Bool) -> (ModeFile -> ModeFile) -> IO Bool
changeMode writer holds change =
  modifyMVar writer.current $ \mode -> do
    ok <- holds mode
    if not ok
      then pure (mode, False)
      else do
        let changed = change mode
        when (changed /= mode) (writeModeFile writer.folder changed)
        pure (changed, True)

-- | Deletes each generation folder of the index that the mode file does
-- not name, and gives their names: what a new first sync left that a
-- stop cut short before the mode file named it, or the generation before
-- one, which a stop left after the mode file had made the new one live.
-- Only a name that is a generation exactly, as the mode file writes it;
-- nothing else of the folder. In the order of their names.
removeUnnamed :: FilePath -> ModeFile -> IO [FilePath]
removeUnnamed folder mode = do
  names <- sort <$> listDirectory folder
  let named = mode.live : maybe [] (\sync -> [sync.new]) mode.background
      unnamed = [name | name <- names, Just generation <- [generationNamed name], generation `notElem` named]
  forM_ unnamed (removeDirectoryRecursive . (folder </>))
  pure unnamed

-- | Whether the filesystem of a folder makes hard links: a file, a link
-- to it by 'createLink', and both names checked to be one file, then
-- both removed. The reason when it does not.
hardLinksWork :: FilePath -> IO (Either String ())
hardLinksWork = linksWork createLink

-- | 'hardLinksWork' with the call that makes a link, given the path of
-- the file and the new name.
linksWork :: (FilePath -> FilePath -> IO ()) -> FilePath -> IO (Either String ())
linksWork link folder = (clear >> attempt) `finally` clear
  where
    file = folder </> "link-test"
    linked = folder </> "link-test-link"
    -- Also what a test that stopped left
    clear = mapM_ removeIfThere [file, linked]
    attempt =
      try @IOException (C.writeFile file (C.pack "link test\n") >> link file linked >> (,) <$> getFileStatus file <*> getFileStatus linked) >>= \case
        Left e -> pure (Left e.ioe_description)
        Right (one, other)
          | (deviceID one, fileID one) == (deviceID other, fileID other) -> pure (Right ())
          | otherwise -> pure (Left "the second name is a copy of the file, not a link to it")
