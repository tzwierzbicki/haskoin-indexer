{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The state of the seen set: its manifest written out as text, the
-- manifests that are refused, when runs merge, what a step of a merge
-- keeps and drops, and the pile of runs beside a merge.
module Haskoin.Indexer.Wallet.Seen.StateSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BC
import Data.Maybe (fromJust)
import Haskoin.Indexer.Files.Manifest (FileName, fileName)
import Haskoin.Indexer.Wallet.Seen.Coder (Width, widthOfBits)
import Haskoin.Indexer.Wallet.Seen.State
import Test.Hspec

spec :: Spec
spec = do
  describe "encodeState" $ do
    it "writes a base of two files and a fresh run as 11 lines of text" $
      encodeState twoRuns `shouldBe` BC.unlines twoRunsLines
    it "writes a merge that has not ended on a line of its own" $
      encodeState merging `shouldBe` BC.unlines mergingLines

  describe "decodeState" $ do
    it "reads a base of two files and a fresh run" $
      decodeState (BC.unlines twoRunsLines) `shouldBe` Right twoRuns
    it "reads a merge that has not ended" $
      decodeState (BC.unlines mergingLines) `shouldBe` Right merging
    it "refuses a manifest cut before its last line" $
      decodeState (BC.unlines (init twoRunsLines)) `shouldBe` Left "the manifest of the seen set is cut short"
    it "refuses a manifest cut inside its last line" $
      decodeState (BC.init (BC.unlines twoRunsLines)) `shouldBe` Left "the manifest of the seen set is cut short"
    it "refuses the manifest of the whole index" $
      decodeState "haskoin-indexer-manifest 1\nend\n" `shouldBe` Left "not a manifest of a seen set of this version"
    it "refuses a width that is not one" $
      decodeState (BC.unlines (replaced "width 56" "width 60" twoRunsLines)) `shouldBe` Left "a seen set of 60 bits"
    it "refuses a line that this version does not know" $
      decodeState (BC.unlines (replaced "end" "colour blue" twoRunsLines <> ["end"]))
        `shouldBe` Left "the manifest of the seen set has a wrong line: colour blue"
    it "refuses a number with a 0 before it" $
      decodeState (BC.unlines (replaced "file seen-0-3 0 0 10 1" "file seen-0-3 0 0 010 1" twoRunsLines))
        `shouldBe` Left "the manifest of the seen set has a wrong line: file seen-0-3 0 0 010 1"
    it "refuses a file with more fingerprints than its blocks can hold" $
      -- One block holds 32,745 fingerprints at most
      decodeState (BC.unlines (replaced "file seen-0-3 0 0 10 1" "file seen-0-3 0 0 32746 1" twoRunsLines))
        `shouldBe` Left "the file seen-0-3 of the seen set has counts that cannot be"
    it "refuses a part of 1 bit whose index is 2" $
      decodeState (BC.unlines (replaced "file seen-0-2 1 1 90 2" "file seen-0-2 1 2 90 2" twoRunsLines))
        `shouldBe` Left "the file seen-0-2 of the seen set has a part that is not one"
    it "refuses files of a run whose ranges are out of order" $
      decodeState (BC.unlines (replaced "file seen-0-1 1 0 100 2" "file seen-0-1 1 1 100 2" twoRunsLines))
        `shouldBe` Left "the files of run 1 of the seen set overlap or are out of order"
    it "refuses a file named twice" $
      decodeState (BC.unlines (replaced "file seen-0-3 0 0 10 1" "file seen-0-1 0 0 10 1" twoRunsLines))
        `shouldBe` Left "the manifest of the seen set names a file twice"
    it "refuses a run with no file that no merge writes" $
      decodeState (BC.unlines (replaced "file seen-0-3 0 0 10 1" "run 0 fresh 1" twoRunsLines))
        `shouldBe` Left "the manifest of the seen set has a run with no file that no merge writes"
    it "reads a flush whose first part was empty beside the run of a merge of one step" $
      decodeState (encodeState emptyFirstMerged) `shouldBe` Right emptyFirstMerged
    it "refuses a merge that reads a run that it does not name" $
      decodeState (BC.unlines (replaced "merge 3 1 1 1 2" "merge 3 1 1 1 7" mergingLines))
        `shouldBe` Left "the merge of the manifest of the seen set reads or writes a run that it does not name"

  describe "isFileName" $ do
    it "takes the name of a file of a run" $
      isFileName "seen-1-12" `shouldBe` True
    it "leaves the manifest of the seen set" $
      isFileName "seen-manifest" `shouldBe` False
    it "leaves a name with no number after its lineage" $
      isFileName "seen-1-" `shouldBe` False

  describe "plan" $ do
    it "merges four runs of tier 0 into one run of tier 1, in one step" $
      plan policy fourFresh
        `shouldBe` Just Step {output = 4, tier = Fresh 1, name = named "seen-0-4", inputs = fourFresh.runs, part = Part 0 0, starts = True, ends = True}
    it "leaves three runs of tier 0" $
      plan policy (fourFresh {runs = take 3 fourFresh.runs})
        `shouldBe` Nothing
    it "flushes the fresh runs into the base when they pass an eighth of it, in parts of at most a part's bytes" $
      -- The base has 80 blocks of 4,103 bytes, 328,240: an eighth is
      -- 41,030, the bytes of a part. The fresh runs have 11 blocks, 45,133
      -- bytes. All 91 blocks have 373,373 bytes: 2^3 parts of 41,030 hold
      -- 328,240, too few, and 2^4 parts hold them, so parts of 4 bits.
      plan policy flushDue
        `shouldBe` Just Step {output = 4, tier = Base, name = named "seen-0-5", inputs = flushDue.runs, part = Part 4 0, starts = True, ends = False}
    it "leaves fresh runs of an eighth of the base" $
      -- 10 blocks: 41,030 bytes, not above an eighth of 328,240
      plan policy (flushDue {runs = take 3 flushDue.runs <> [freshRun 3 [file "seen-0-4" wholeRange 200 2]]})
        `shouldBe` Nothing
    it "goes on with the merge that has not ended, at its next part" $
      plan policy (afterFirst flushDue)
        `shouldBe` Just Step {output = 4, tier = Base, name = named "seen-0-6", inputs = flushDue.runs, part = Part 4 1, starts = False, ends = False}

    it "merges four runs of tier 0 in one step before the next part of a flush" $
      plan policy (foldedBeside (afterFirst flushDue)) `shouldBe` Just oneStepBeside
    it "goes on with a flush whose first part was empty once no merge of one step is due" $
      plan policy emptyFirstMerged
        `shouldBe` Just Step {output = 4, tier = Base, name = named "seen-0-11", inputs = take 4 flushDue.runs, part = Part 4 1, starts = False, ends = False}

  describe "afterStep" $ do
    it "keeps every input file after the first part of a flush, and names the merge" $
      afterStep (fromJust (plan policy flushDue)) (Just firstPart) flushDue
        `shouldBe` (afterFirst flushDue, [])
    it "drops a file of the base once the parts written cover it" $
      -- The part of 4 bits 7 ends where the half of 1 bit 0 ends
      afterStep (flushStep 7 False) (Just (file "seen-0-12" (Part 4 7) 500 5)) (atPart 7)
        `shouldBe`
          ( (atPart 7)
              { nextFile = 13,
                runs = [baseRun 0 [file "seen-0-1" (Part 1 1) 4000 40]] <> drop 1 (take 4 (atPart 7).runs) <> [baseRun 4 (written 7 <> [file "seen-0-12" (Part 4 7) 500 5])],
                merging = Just Merging {output = 4, bits = 4, next = 8, inputs = [0, 1, 2, 3]}
              },
            [named "seen-0-0"]
          )
    it "drops every input file at the last part, and ends the merge" $
      afterStep (flushStep 15 True) (Just (file "seen-0-20" (Part 4 15) 500 5)) (atPart 15)
        `shouldBe`
          ( (atPart 15) {nextFile = 21, runs = [baseRun 4 (written 15 <> [file "seen-0-20" (Part 4 15) 500 5])], merging = Nothing},
            map named ["seen-0-1", "seen-0-2", "seen-0-3", "seen-0-4"]
          )
    it "ends a merge whose inputs have no file above the parts written" $
      let lowOnly = SeenState {width = width56, lineage = 0, nextRun = 2, nextFile = 3, runs = [baseRun 0 [file "seen-0-0" (Part 1 0) 4000 40], baseRun 1 [file "seen-0-1" (Part 4 0) 500 5]], merging = Just Merging {output = 1, bits = 4, next = 7, inputs = [0]}}
       in afterStep Step {output = 1, tier = Base, name = named "seen-0-2", inputs = take 1 lowOnly.runs, part = Part 4 7, starts = False, ends = False} Nothing lowOnly
            `shouldBe` (lowOnly {nextFile = 4, runs = drop 1 lowOnly.runs, merging = Nothing}, [named "seen-0-0"])
    it "leaves a flush at the same part, with the same inputs, after a merge of one step beside it" $
      afterStep oneStepBeside (Just mergedFolds) (foldedBeside (afterFirst flushDue))
        `shouldBe`
          ( (afterFirst flushDue)
              { nextRun = 10,
                nextFile = 11,
                runs = (afterFirst flushDue).runs <> [Run {number = 9, tier = Fresh 1, files = [mergedFolds]}],
                merging = Just Merging {output = 4, bits = 4, next = 1, inputs = [0, 1, 2, 3]}
              },
            map named ["seen-0-6", "seen-0-7", "seen-0-8", "seen-0-9"]
          )
    it "keeps the run of a flush whose first part was empty after a merge of one step beside it" $
      afterStep oneStepBeside (Just mergedFolds) (foldedBeside emptyFirst)
        `shouldBe` (emptyFirstMerged, map named ["seen-0-6", "seen-0-7", "seen-0-8", "seen-0-9"])
    it "adds the run of a fold as a run of tier 0" $
      afterFold [file "seen-0-4" wholeRange 10 1] fourFresh {runs = take 3 fourFresh.runs}
        `shouldBe` fourFresh {nextRun = 5, nextFile = 5, runs = take 3 fourFresh.runs <> [freshRun 4 [file "seen-0-4" wholeRange 10 1]]}
    it "adds each run of a fold that wrote two as a run of tier 0, in their order" $
      afterFold [file "seen-0-4" wholeRange 10 1, file "seen-0-5" wholeRange 3 1] fourFresh {runs = take 3 fourFresh.runs}
        `shouldBe` fourFresh {nextRun = 6, nextFile = 6, runs = take 3 fourFresh.runs <> [freshRun 4 [file "seen-0-4" wholeRange 10 1], freshRun 5 [file "seen-0-5" wholeRange 3 1]]}
    it "changes nothing after a fold of no key" $
      afterFold [] fourFresh `shouldBe` fourFresh

  describe "pileOf" $ do
    it "counts every run when no merge of several steps runs" $
      pileOf fourFresh `shouldBe` 4
    it "counts the runs that a flush neither reads nor writes: the four runs of the folds beside it" $
      -- Runs 0 to 3 are the inputs of the flush, run 4 its output, and
      -- runs 5 to 8 the folds
      pileOf (foldedBeside (afterFirst flushDue)) `shouldBe` 4

-- | Fingerprints of 56 bits.
width56 :: Width
width56 = fromJust (widthOfBits 56)

-- | A name of a file.
named :: String -> FileName
named = fromJust . fileName

-- | A file of a run.
file :: String -> Part -> Int -> Int -> RunFile
file name part count blocks = RunFile {name = named name, part, count, blocks}

-- | A run of tier 0, and a run of the base.
freshRun, baseRun :: Int -> [RunFile] -> Run
freshRun number files = Run {number, tier = Fresh 0, files}
baseRun number files = Run {number, tier = Base, files}

-- | Parts of 10 blocks of 4,103 bytes at 56 bits: 41,030 bytes.
policy :: Policy
policy = Policy {fanIn = 4, flushShare = 8, partBytes = 41030, foldKeys = 1000}

-- | A base of two files and a fresh run.
twoRuns :: SeenState
twoRuns =
  SeenState
    { width = width56,
      lineage = 0,
      nextRun = 3,
      nextFile = 4,
      runs =
        [ baseRun 1 [file "seen-0-1" (Part 1 0) 100 2, file "seen-0-2" (Part 1 1) 90 2],
          Run {number = 2, tier = Fresh 0, files = [file "seen-0-3" wholeRange 10 1]}
        ],
      merging = Nothing
    }

twoRunsLines :: [ByteString]
twoRunsLines =
  [ "haskoin-indexer-seen 1",
    "width 56",
    "lineage 0",
    "next-run 3",
    "next-file 4",
    "run 1 base",
    "file seen-0-1 1 0 100 2",
    "file seen-0-2 1 1 90 2",
    "run 2 fresh 0",
    "file seen-0-3 0 0 10 1",
    "end"
  ]

-- | A flush of 1 bit that wrote its first part.
merging :: SeenState
merging =
  twoRuns
    { nextRun = 4,
      nextFile = 5,
      runs = twoRuns.runs <> [baseRun 3 [file "seen-0-4" (Part 1 0) 105 2]],
      merging = Just Merging {output = 3, bits = 1, next = 1, inputs = [1, 2]}
    }

mergingLines :: [ByteString]
mergingLines =
  replaced "next-file 4" "next-file 5" (replaced "next-run 3" "next-run 4" (init twoRunsLines))
    <> ["run 3 base", "file seen-0-4 1 0 105 2", "merge 3 1 1 1 2", "end"]

-- | Four runs of tier 0, of one block each.
fourFresh :: SeenState
fourFresh =
  SeenState
    { width = width56,
      lineage = 0,
      nextRun = 4,
      nextFile = 4,
      runs = [freshRun n [file ("seen-0-" <> show n) wholeRange 100 1] | n <- [0 .. 3]],
      merging = Nothing
    }

-- | A base of 80 blocks in two halves, and fresh runs of 4, 4 and 3
-- blocks.
flushDue :: SeenState
flushDue =
  SeenState
    { width = width56,
      lineage = 0,
      nextRun = 4,
      nextFile = 5,
      runs =
        [ baseRun 0 [file "seen-0-0" (Part 1 0) 4000 40, file "seen-0-1" (Part 1 1) 4000 40],
          freshRun 1 [file "seen-0-2" wholeRange 400 4],
          freshRun 2 [file "seen-0-3" wholeRange 400 4],
          freshRun 3 [file "seen-0-4" wholeRange 300 3]
        ],
      merging = Nothing
    }

-- | The file of the first part of the flush.
firstPart :: RunFile
firstPart = file "seen-0-5" (Part 4 0) 500 5

-- | The state after the first part of the flush.
afterFirst :: SeenState -> SeenState
afterFirst state =
  state
    { nextRun = 5,
      nextFile = 6,
      runs = state.runs <> [baseRun 4 [firstPart]],
      merging = Just Merging {output = 4, bits = 4, next = 1, inputs = [0, 1, 2, 3]}
    }

-- | The files of the parts of the flush below a part, from file 5 on.
written :: Int -> [RunFile]
written next = [file ("seen-0-" <> show (5 + i)) (Part 4 (toInteger i)) 500 5 | i <- [0 .. next - 1]]

-- | The flush when it writes a part: the parts below are written, and the
-- base keeps its lower half until part 7 ends.
atPart :: Int -> SeenState
atPart next =
  flushDue
    { nextRun = 5,
      nextFile = 5 + next,
      runs =
        [baseRun 0 ([file "seen-0-0" (Part 1 0) 4000 40 | next <= 7] <> [file "seen-0-1" (Part 1 1) 4000 40])]
          <> drop 1 flushDue.runs
          <> [baseRun 4 (written next)],
      merging = Just Merging {output = 4, bits = 4, next = toInteger next, inputs = [0, 1, 2, 3]}
    }

-- | A step of the flush after its first: the part that it writes, and
-- whether it is the last.
flushStep :: Integer -> Bool -> Step
flushStep index ends = Step {output = 4, tier = Base, name = named "seen-0-12", inputs = take 4 flushDue.runs, part = Part 4 index, starts = False, ends}

-- | A state of runs 0 to 4 and files 0 to 5, with four runs of tier 0
-- more from four folds: runs 5 to 8, of one block each, in files 6 to 9.
foldedBeside :: SeenState -> SeenState
foldedBeside state = state {nextRun = 9, nextFile = 10, runs = state.runs <> fourFolds}

-- | The runs of the four folds of 'foldedBeside'.
fourFolds :: [Run]
fourFolds = [freshRun n [file ("seen-0-" <> show (n + 1)) wholeRange 100 1] | n <- [5 .. 8]]

-- | The merge of the four runs of 'foldedBeside' into run 9 of tier 1:
-- 4 blocks of 4,103 bytes, 16,412, fit in one part of 41,030.
oneStepBeside :: Step
oneStepBeside = Step {output = 9, tier = Fresh 1, name = named "seen-0-10", inputs = fourFolds, part = Part 0 0, starts = True, ends = True}

-- | The file of 'oneStepBeside': the 4 × 100 fingerprints of the four
-- runs, in 4 blocks.
mergedFolds :: RunFile
mergedFolds = file "seen-0-10" wholeRange 400 4

-- | The flush after a first part that held no fingerprint: its run has no
-- file yet.
emptyFirst :: SeenState
emptyFirst = (afterFirst flushDue) {runs = flushDue.runs <> [baseRun 4 []]}

-- | 'emptyFirst' after the four folds and their merge of one step: the
-- flush is still at part 1, and its run still has no file.
emptyFirstMerged :: SeenState
emptyFirstMerged =
  emptyFirst
    { nextRun = 10,
      nextFile = 11,
      runs = flushDue.runs <> [baseRun 4 [], Run {number = 9, tier = Fresh 1, files = [mergedFolds]}],
      merging = Just Merging {output = 4, bits = 4, next = 1, inputs = [0, 1, 2, 3]}
    }

-- | Lines with one line in the place of another.
replaced :: ByteString -> ByteString -> [ByteString] -> [ByteString]
replaced old new = map (\line -> if line == old then new else line)
