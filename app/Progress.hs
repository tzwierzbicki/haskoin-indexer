{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The lines that the program prints while the first build runs, one
-- for each event that a reader cares about. The steps are numbered in
-- the order in which they run, 1 to 4, and named by what they do: the
-- numbers of the design (2, 3, 5, 4) mean nothing to a user.
--
-- A step says how far it is at each tenth of its parts ('progressLine'),
-- but the program prints that line only when the last line is some
-- seconds old: a step of a few seconds then prints none, and a step of
-- an hour prints each tenth.
module Progress
  ( eventLine,
    progressLine,
    duration,
  )
where

import Haskoin.Indexer.Build.FirstBuild (Event (..), Rescan (..))
import Haskoin.Indexer.Build.ScanPlan (Machine (..))
import Haskoin.Indexer.Build.Step (Step (..))
import Haskoin.Indexer.Files.Manifest (Manifest (..))
import Haskoin.Indexer.Node.ChainMap (chainLength)
import Text.Printf (printf)

-- | The line of an event, if it has one.
eventLine :: Event -> Maybe String
eventLine = \case
  Mapped _ chain seconds -> Just (printf "Read the list of the node's blocks in %s: the index takes blocks 0 to %d." (duration seconds) (chainLength chain - 1))
  MachineRead machine -> Just (printf "The build may use %d cores and %.1f GiB of memory." machine.processors (fromIntegral machine.memory / 2 ^ (30 :: Int) :: Double))
  ScanAgain why -> Just ("The build reads the blocks again: " <> reason why)
  Started step _ -> Just (printf "Step %d of 4: %s." (order step) (name step))
  Progress {} -> Nothing
  Complete step seconds _ -> Just (printf "Step %d of 4 done in %s." (order step) (duration seconds))
  Released _ -> Nothing
  Finished manifest seconds -> Just (printf "The index is complete: blocks 0 to %d, in %s." manifest.height (duration seconds))
  where
    reason = \case
      ChainLeft -> "the node's files no longer hold the chain that it read."
      BlocksMoved -> "the node's files hold the blocks at other places."
      InputGone _ _ -> "a temporary file that a step needs is gone."

-- | The line of a step that did so many of its parts, when it is the
-- first part to reach a tenth of them.
progressLine :: Step -> Int -> Int -> Maybe String
progressLine step done total = printf "Step %d of 4: %d%%." (order step) <$> tenth done total

-- | The number of a step in the order of the run.
order :: Step -> Int
order step = fromEnum step + 1

-- | What a step does.
name :: Step -> String
name = \case
  ScanStep -> "reading the blocks"
  SpendersStep -> "finding the input that spends each output"
  TxidsStep -> "sorting the ids of the transactions"
  AddressesStep -> "sorting the addresses"

-- | The tenth, in percent, that the part done of so many reaches, when
-- it is the first part to reach it.
tenth :: Int -> Int -> Maybe Int
tenth done total
  | total <= 0 || done <= 0 = Nothing
  | now > before = Just (10 * now)
  | otherwise = Nothing
  where
    now = 10 * done `div` total
    before = 10 * (done - 1) `div` total

-- | A time in seconds, as a reader says it.
duration :: Double -> String
duration seconds
  | seconds < 60 = printf "%.1f s" seconds
  | seconds < 3600 = printf "%d min %d s" (whole `div` 60) (whole `mod` 60)
  | otherwise = printf "%d h %d min" (whole `div` 3600) (whole `mod` 3600 `div` 60)
  where
    whole = round seconds :: Int
