{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.CheckDatabase
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The command @--check-database@: reads the files of the index that never
-- change once written, and compares each with its checksum in the manifest
-- ("Haskoin.Indexer.Files.Manifest"). It starts nothing else and needs no
-- node, and it only reads, so it also runs beside an indexer that is
-- running. A fold or a join that ends meanwhile deletes files that the
-- check may not have opened yet: it then starts again from the new
-- manifest ('Sediment.Verify.verifyNamed').
--
-- It prints one line for each damaged file, then one last line with the
-- result, and the program ends with the code 0 when every file is sound
-- and 1 otherwise. A damaged file is not repaired: the index is built
-- again.
--
-- __What it does not cover.__ The sorted files and their tables of first
-- keys have a checksum. The flat files (blocks, transactions, ids,
-- spenders and undo groups) have none, because they change at each fold:
-- of these, the check only says that they are not shorter than the counts
-- of the manifest, and a flipped bit in one goes unseen. A check reads the
-- files as they are now: it finds damage that is already there, not damage
-- that comes later, and it does not say that an answer of the server is
-- right.
--
-- __A wallet index__ has other files, and a manifest of its own in the
-- folder of its live generation: the check is that of its store
-- ('Haskoin.Indexer.Wallet.Store.checkStore'), with the same lines. A
-- generation that a new first sync is writing is not checked: it does not
-- answer yet.
module Haskoin.Indexer.CheckDatabase
  ( checkDatabase,
    checkFiles,
    reportOf,
  )
where

import Data.ByteString.Char8 qualified as BC
import Haskoin.Indexer.Files.Blocks (entrySize)
import Haskoin.Indexer.Files.IdTable (idRecordSize)
import Haskoin.Indexer.Files.Manifest (GroupsFile (..), Manifest (..), checksums, decodeManifest, fileNameText, manifestPath, sortedFiles)
import Haskoin.Indexer.Files.Spenders (spenderSize)
import Haskoin.Indexer.Files.Txs (txPlaceSize)
import Haskoin.Indexer.Files.UndoGroups (undoGroupSize)
import Haskoin.Indexer.Wallet.Mode.File (ModeFile (..), describeModeFileError, generationFolder)
import Haskoin.Indexer.Wallet.Mode.Folder (readModeFile)
import Haskoin.Indexer.Wallet.Store (checkStore)
import Sediment.Checksum (checksumHex)
import Sediment.File (Expected (..))
import Sediment.Verify (Damaged (..), Named (..), Verified (..), VerifyFailure (..), verifyNamed)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))

-- | Checks the files of the index in a folder, prints the lines of
-- 'reportOf' on standard output, and gives the exit code of the program.
checkDatabase :: FilePath -> IO ExitCode
checkDatabase folder = do
  (output, code) <- reportOf folder <$> checkFiles folder
  mapM_ putStrLn output
  pure code

-- | Compares the files of the index in a folder with their checksums. A
-- folder with a mode file holds a wallet index, whose store has a check of
-- its own, in the folder of the live generation.
checkFiles :: FilePath -> IO (Either VerifyFailure Verified)
checkFiles folder =
  readModeFile folder >>= \case
    Nothing -> verifyNamed (manifestPath folder) (fmap (filesOf folder) . decodeManifest)
    Just (Right mode) -> checkStore (folder </> generationFolder mode.live)
    Just (Left failure) -> pure (Left (CannotVerify ("its file wallet, of a wallet index, is refused: " <> describeModeFileError failure)))

-- | The files of a manifest: the sorted files and their tables, with their
-- checksums, and the flat files, with the least size of each by the
-- counts. A fold that did not complete may have left more.
filesOf :: FilePath -> Manifest -> Named
filesOf folder manifest =
  Named
    { summed = [(path name, checksum) | file <- sortedFiles manifest, (name, checksum) <- checksums file],
      plain =
        [ (path manifest.blocks, AtLeast (entrySize * (fromIntegral manifest.height + 1))),
          (path manifest.txs, AtLeast (txPlaceSize * fromIntegral manifest.txCount)),
          (path manifest.ids, AtLeast (idRecordSize * fromIntegral manifest.txCount)),
          (path manifest.spenders, AtLeast (spenderSize * fromIntegral manifest.outputCount)),
          (path manifest.undoGroups.name, AtLeast (undoGroupSize * fromIntegral manifest.undoGroups.groups))
        ]
    }
  where
    path name = folder </> fileNameText name

-- | The lines to print, and the exit code, for the result of a check of
-- the folder: a line for each damaged file, then the line of the result.
reportOf :: FilePath -> Either VerifyFailure Verified -> ([String], ExitCode)
reportOf folder = \case
  Right Verified {files, bytes} ->
    ( ["All " <> show files <> " files checked (" <> show bytes <> " bytes) are sound."],
      ExitSuccess
    )
  -- Not always a reason to build again: the folder may be the wrong one,
  -- or its files another user's. One reason on the line, or several below
  -- it: the files that cannot be read, then the damaged ones
  Left (CannotVerify why) ->
    ( case lines why of
        [one] -> [cannot <> " " <> one]
        several -> cannot : several,
      ExitFailure 1
    )
  Left (DamagedFiles damaged) ->
    ( map damagedLine damaged
        <> [show (length damaged) <> " damaged " <> noun (length damaged) <> " in " <> folder <> ". The index must be built again."],
      ExitFailure 1
    )
  where
    cannot = "The files of " <> folder <> " cannot be checked:"
    damagedLine Damaged {file, wanted, found} =
      "Damaged: " <> file <> " (the manifest says " <> hex wanted <> ", the file has " <> hex found <> ")"
    hex = BC.unpack . checksumHex
    noun 1 = "file"
    noun _ = "files"
