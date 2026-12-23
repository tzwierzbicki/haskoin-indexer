{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Files.Damage
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- A file of an index whose bytes no longer have the checksum that the
-- manifest gives them.
--
-- == Why it ends the program
--
-- A fold, a join, an undo or a merge writes new files from the files
-- before, with new checksums: from a damaged file, it would write the
-- damage under a good checksum, and hide it for good. So each compares
-- what it reads first ('refuseDamaged'), before it writes anything.
--
-- A damaged file does not mend, and nothing here repairs one: a later try
-- would read up to 70 GB again to find the same. So the damage is an
-- exception, t'DamagedFile', and not one more reason to try again later:
-- the followers of both kinds of index end with it, and the program ends
-- with a code of its own ("Haskoin.Indexer.Run.Failure").
module Haskoin.Indexer.Files.Damage
  ( DamagedFile (..),
    describeDamage,
    refuseDamaged,
  )
where

import Control.Exception (Exception (..), throwIO)
import Data.ByteString.Char8 qualified as BC
import Data.Foldable (for_)
import Sediment.Checksum (Checksum, checksumHex)
import Sediment.Verify (Damaged (..), compared)

-- | The exception of a damaged file: see the head of the module.
newtype DamagedFile = DamagedFile Damaged
  deriving (Show)

instance Exception DamagedFile where
  displayException (DamagedFile damaged) = describeDamage damaged

-- | The sentence of a damaged file: its path and the two checksums. What
-- the user must do depends on the kind of index: the follower of each
-- adds it.
describeDamage :: Damaged -> String
describeDamage damaged =
  damaged.file
    <> " is damaged: its checksum is "
    <> hex damaged.found
    <> ", and the manifest says "
    <> hex damaged.wanted
    <> "."
  where
    hex = BC.unpack . checksumHex

-- | Compares files with the checksums that a manifest gives them, one
-- after the other: the path of each, its checksum, and the action that
-- computes the checksum of what the caller reads of it. A file that the
-- caller holds open must be read through what it holds, not by its path:
-- another file may have taken the name since. Throws t'DamagedFile' at
-- the first that differs. A file that cannot be read throws its
-- 'IOError'.
refuseDamaged :: [(FilePath, Checksum, IO Checksum)] -> IO ()
refuseDamaged files = for_ files $ \(path, checksum, compute) ->
  compared path checksum compute >>= mapM_ (throwIO . DamagedFile)
