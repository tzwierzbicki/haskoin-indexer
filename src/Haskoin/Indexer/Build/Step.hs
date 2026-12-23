{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Build.Step
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What the steps of the first build after the map of the chain share:
-- what each is given, which step reads the files of which, and how a
-- step starts over.
--
-- == The problem
--
-- Each step writes its files, then a marker that says that they are
-- complete ("Sediment.Drive"). A run of a step that finds
-- its marker for the chain of the build does nothing, and any other run
-- deletes what the step wrote and starts it again. The files of a step
-- are made from the files of the steps before it. So a step that starts
-- again makes the files of the steps after it out of date, even when
-- they are complete: a marker of step 3 that a step 2 of before left
-- would name the same tip as the new marker of step 2.
--
-- == One rule for the markers
--
-- * The first line of a marker names its step and the version of its
--   layout, and a reader refuses any other: a new version of a step
--   makes it run again.
-- * A step that starts over deletes the manifest of the index and the
--   markers of the steps that read its files, before its own marker and
--   before any file ('startOver'). So a step that runs again makes each
--   step after it run again, and the index is complete again only when
--   the last one is.
-- * It also deletes the files that those later steps wrote to the index,
--   and the base files, the recent files and the fold journal of the
--   follower. So a build over an index whose manifest cannot be used
--   needs no room for the old files beside the new, and the first open
--   of the new index does not undo a fold of the old one.
-- * A step looks at each file that it reads before it deletes anything
--   of its own ('Sediment.Drive.sizesDiffer'): a step that
--   cannot run leaves the folders as they are.
--
-- The order of the steps is 2, then 3 and 5 in any order, then 4. Step
-- 1, the map of the chain, writes no file.
module Haskoin.Indexer.Build.Step
  ( -- * What a step is given
    Settings (..),

    -- * The steps
    Step (..),
    stepNumber,
    stepFolder,
    stepMarker,
    indexFiles,
    laterSteps,

    -- * The parts of step 2 that the build deletes
    readersOf,
    deletedInput,
    describeDeleted,

    -- * A step that starts over
    startOver,
  )
where

import Control.Monad (forM_)
import Data.List (find)
import Haskoin.Indexer.Build.AddressesFiles (addressKeysFile, addressesFile, addressesFolder, addressesMarkerFile)
import Haskoin.Indexer.Build.ScanFiles (Marker (..), ScanFolders (..), ScanPart (..), idTableFile, markerFile, partName, scanFolder, txsFile, undoGroupsFile)
import Haskoin.Indexer.Build.ScanPlan (Machine)
import Haskoin.Indexer.Build.SpendersFiles (blocksFile, spendersFile, spendersFolder, spendersMarkerFile)
import Haskoin.Indexer.Build.TxidsFiles (txidKeysFile, txidsFile, txidsFolder, txidsMarkerFile)
import Haskoin.Indexer.Files.Manifest (isFollowerFile, journalPath, manifestPath)
import Sediment.Drive (removeDurably, removeIfThere)
import System.Directory (createDirectoryIfMissing, listDirectory, removePathForcibly)
import System.FilePath ((</>))

-- | What each step of the first build is given besides the node's
-- files.
data Settings = Settings
  { -- | the folder of the index and the folder of the temporary files
    folders :: !ScanFolders,
    -- | the processors, the memory and the open files that the step may
    -- use
    machine :: !Machine
  }
  deriving (Eq, Show)

-- | A step of the first build that writes files.
data Step
  = -- | step 2: the scan of the blocks ("Haskoin.Indexer.Build.Scan")
    ScanStep
  | -- | step 3: the table of blocks, the spenders and the bits of the
    -- unspent outputs ("Haskoin.Indexer.Build.Spenders")
    SpendersStep
  | -- | step 5: the file of transaction ids
    -- ("Haskoin.Indexer.Build.Txids")
    TxidsStep
  | -- | step 4: the address file ("Haskoin.Indexer.Build.Addresses")
    AddressesStep
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | The number of a step in the design: 2, 3, 5 or 4.
stepNumber :: Step -> Int
stepNumber = \case
  ScanStep -> 2
  SpendersStep -> 3
  TxidsStep -> 5
  AddressesStep -> 4

-- | The folder of a step in the build folder, where its temporary files
-- and its marker are. Nothing else writes there.
stepFolder :: ScanFolders -> Step -> FilePath
stepFolder folders = \case
  ScanStep -> scanFolder folders
  SpendersStep -> spendersFolder folders
  TxidsStep -> txidsFolder folders
  AddressesStep -> addressesFolder folders

-- | The marker of a step.
stepMarker :: ScanFolders -> Step -> FilePath
stepMarker folders = \case
  ScanStep -> markerFile folders
  SpendersStep -> spendersMarkerFile folders
  TxidsStep -> txidsMarkerFile folders
  AddressesStep -> addressesMarkerFile folders

-- | The files that a step writes to the index folder.
indexFiles :: ScanFolders -> Step -> [FilePath]
indexFiles folders = \case
  ScanStep -> [txsFile folders, idTableFile folders, undoGroupsFile folders]
  SpendersStep -> [spendersFile folders, blocksFile folders]
  TxidsStep -> [txidsFile folders, txidKeysFile folders]
  AddressesStep -> [addressesFile folders, addressKeysFile folders]

-- | The steps that read the files of a step, or the files of a step
-- that reads them, in the order of the build.
laterSteps :: Step -> [Step]
laterSteps = \case
  ScanStep -> [SpendersStep, TxidsStep, AddressesStep]
  SpendersStep -> [AddressesStep]
  TxidsStep -> [AddressesStep]
  AddressesStep -> []

-- | The steps that read a part of the temporary files of step 2: the
-- build deletes it when they are all complete.
readersOf :: ScanPart -> [Step]
readersOf = \case
  SpendRecords -> [SpendersStep]
  IdStarts -> [SpendersStep, TxidsStep]

-- | The first part that a step reads and that the marker of step 2 says
-- is deleted: the step cannot run, and step 2 must run again.
deletedInput :: Step -> Marker -> Maybe ScanPart
deletedInput step scanned = find ((step `elem`) . readersOf) scanned.released

-- | The message of a step that needs a part that the build deleted.
describeDeleted :: ScanPart -> String
describeDeleted part = "The build deleted " <> partName part <> " when the steps that read them were complete. The build must start again from the scan of the blocks."

-- | Deletes all that a step wrote, with its folder, which it makes again,
-- empty; the files that the later steps wrote to the index; and the base
-- files, the recent files and the fold journal of the follower. Nothing
-- else in the folder of the index is touched: the folder of the node may
-- be there.
--
-- The manifest goes first, then the journal, which undoes a fold of that
-- manifest only; then the markers of the later steps and the marker of
-- the step, each removal on the drive before the next: a marker never
-- stands beside files that are not whole, nor beside files that were
-- made from files that are gone.
startOver :: ScanFolders -> Step -> IO ()
startOver folders step = do
  createDirectoryIfMissing True (stepFolder folders step)
  createDirectoryIfMissing True folders.index
  removeDurably (manifestPath folders.index)
  removeDurably (journalPath folders.index)
  forM_ (reverse (laterSteps step) <> [step]) (removeDurably . stepMarker folders)
  removePathForcibly (stepFolder folders step)
  mapM_ removeIfThere (concatMap (indexFiles folders) (step : laterSteps step))
  followers <- filter isFollowerFile <$> listDirectory folders.index
  mapM_ (removeIfThere . (folders.index </>)) followers
  createDirectoryIfMissing True (stepFolder folders step)
