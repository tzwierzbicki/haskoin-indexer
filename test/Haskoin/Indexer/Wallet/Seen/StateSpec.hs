{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The state of the seen set: its manifest written out as text, the
-- manifests that are refused, when runs merge, what a step of a merge
-- keeps and drops, the pile of runs beside a merge, and a step that
-- commits after the folds planned after it.
module Haskoin.Indexer.Wallet.Seen.StateSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BC
import Data.List (intercalate)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromJust, isJust, isNothing, listToMaybe, maybeToList)
import Data.Set (Set)
import Data.Set qualified as Set
import Haskoin.Indexer.Files.Manifest (FileName, fileName, fileNameText)
import Haskoin.Indexer.Wallet.Seen.Coder (Width, widthOfBits)
import Haskoin.Indexer.Wallet.Seen.State
import Sediment.Checksum (Checksum (..))
import Test.Hspec
import Test.QuickCheck (Gen, chooseInt, chooseInteger, frequency, vectorOf)
import Test.QuickCheck.Gen (unGen)
import Test.QuickCheck.Random (mkQCGen)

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
      decodeState (BC.unlines (replaced "file seen-0-3 0 0 10 1 c00000000000000a" "file seen-0-3 0 0 010 1 c00000000000000a" twoRunsLines))
        `shouldBe` Left "the manifest of the seen set has a wrong line: file seen-0-3 0 0 010 1 c00000000000000a"
    it "refuses a file with no checksum" $
      decodeState (BC.unlines (replaced "file seen-0-3 0 0 10 1 c00000000000000a" "file seen-0-3 0 0 10 1" twoRunsLines))
        `shouldBe` Left "the manifest of the seen set has a wrong line: file seen-0-3 0 0 10 1"
    it "refuses a checksum that is not 16 hexadecimal digits" $
      decodeState (BC.unlines (replaced "file seen-0-3 0 0 10 1 c00000000000000a" "file seen-0-3 0 0 10 1 c0000000000000a" twoRunsLines))
        `shouldBe` Left "the manifest of the seen set has a wrong line: file seen-0-3 0 0 10 1 c0000000000000a"
    it "refuses a file with more fingerprints than its blocks can hold" $
      -- One block holds 32,745 fingerprints at most
      decodeState (BC.unlines (replaced "file seen-0-3 0 0 10 1 c00000000000000a" "file seen-0-3 0 0 32746 1 c00000000000000a" twoRunsLines))
        `shouldBe` Left "the file seen-0-3 of the seen set has counts that cannot be"
    it "refuses a part of 1 bit whose index is 2" $
      decodeState (BC.unlines (replaced "file seen-0-2 1 1 90 2 c00000000000005a" "file seen-0-2 1 2 90 2 c00000000000005a" twoRunsLines))
        `shouldBe` Left "the file seen-0-2 of the seen set has a part that is not one"
    it "refuses files of a run whose ranges are out of order" $
      decodeState (BC.unlines (replaced "file seen-0-1 1 0 100 2 c000000000000064" "file seen-0-1 1 1 100 2 c000000000000064" twoRunsLines))
        `shouldBe` Left "the files of run 1 of the seen set overlap or are out of order"
    it "refuses a file named twice" $
      decodeState (BC.unlines (replaced "file seen-0-3 0 0 10 1 c00000000000000a" "file seen-0-1 0 0 10 1 c00000000000000a" twoRunsLines))
        `shouldBe` Left "the manifest of the seen set names a file twice"
    it "refuses a run with no file that no merge writes" $
      decodeState (BC.unlines (replaced "file seen-0-3 0 0 10 1 c00000000000000a" "run 0 fresh 1" twoRunsLines))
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
    it "merges the oldest five of six runs of tier 0 beside a flush, as many as fit in a part, in one step" $
      -- Six runs of 2 blocks of 4,103 bytes: five hold 41,030 bytes, a
      -- part, and all six 49,236
      plan policy sixFoldsBeside
        `shouldBe` Just Step {output = 11, tier = Fresh 1, name = named "seen-0-12", inputs = take 5 sixFolds, part = Part 0 0, starts = True, ends = True}
    it "goes on with a flush whose first part was empty once no merge of one step is due" $
      plan policy emptyFirstMerged
        `shouldBe` Just Step {output = 4, tier = Base, name = named "seen-0-11", inputs = take 4 flushDue.runs, part = Part 4 1, starts = False, ends = False}

  describe "planParts" $ do
    it "gives the first four parts of a flush, in files 5 to 8, of which the first starts the merge" $
      planParts 4 policy flushDue
        `shouldBe` [ Step {output = 4, tier = Base, name = named name, inputs = flushDue.runs, part = Part 4 index, starts, ends = False}
                   | (name, index, starts) <- [("seen-0-5", 0, True), ("seen-0-6", 1, False), ("seen-0-7", 2, False), ("seen-0-8", 3, False)]
                   ]
    it "gives the two parts that are left of a flush of 16, of which the last ends the merge" $
      -- Parts 0 to 13 are written: 14 and 15 are left
      [(step.part, step.ends) | step <- planParts 4 policy (atPart 14)] `shouldBe` [(Part 4 14, False), (Part 4 15, True)]
    it "gives one step for a merge of one step" $
      [step.inputs | step <- planParts 4 policy fourFresh] `shouldBe` [fourFresh.runs]
    it "gives no step when no merge is due" $
      planParts 4 policy (fourFresh {runs = take 3 fourFresh.runs}) `shouldBe` []

  describe "afterStep" $ do
    it "keeps every input file after the first part of a flush, and names the merge" $
      afterStep (fromJust (plan policy flushDue)) (Just firstPart) flushDue
        `shouldBe` (afterFirst flushDue, [])
    it "drops a file of the base once the parts written cover it" $
      -- The part of 4 bits 7 ends where the half of 1 bit 0 ends
      afterStep (flushStep 7 False) (Just (file "seen-0-12" (Part 4 7) 500 5)) (atPart 7)
        `shouldBe` ( (atPart 7)
                       { nextFile = 13,
                         runs = [baseRun 0 [file "seen-0-1" (Part 1 1) 4000 40]] <> drop 1 (take 4 (atPart 7).runs) <> [baseRun 4 (written 7 <> [file "seen-0-12" (Part 4 7) 500 5])],
                         merging = Just Merging {output = 4, bits = 4, next = 8, inputs = [0, 1, 2, 3]}
                       },
                     [named "seen-0-0"]
                   )
    it "drops every input file at the last part, and ends the merge" $
      afterStep (flushStep 15 True) (Just (file "seen-0-20" (Part 4 15) 500 5)) (atPart 15)
        `shouldBe` ( (atPart 15) {nextFile = 21, runs = [baseRun 4 (written 15 <> [file "seen-0-20" (Part 4 15) 500 5])], merging = Nothing},
                     map named ["seen-0-1", "seen-0-2", "seen-0-3", "seen-0-4"]
                   )
    it "ends a merge whose inputs have no file above the parts written" $
      let lowOnly = SeenState {width = width56, lineage = 0, nextRun = 2, nextFile = 3, runs = [baseRun 0 [file "seen-0-0" (Part 1 0) 4000 40], baseRun 1 [file "seen-0-1" (Part 4 0) 500 5]], merging = Just Merging {output = 1, bits = 4, next = 7, inputs = [0]}}
       in afterStep Step {output = 1, tier = Base, name = named "seen-0-2", inputs = take 1 lowOnly.runs, part = Part 4 7, starts = False, ends = False} Nothing lowOnly
            `shouldBe` (lowOnly {nextFile = 4, runs = drop 1 lowOnly.runs, merging = Nothing}, [named "seen-0-0"])
    it "leaves a flush at the same part, with the same inputs, after a merge of one step beside it" $
      afterStep oneStepBeside (Just mergedFolds) (foldedBeside (afterFirst flushDue))
        `shouldBe` ( (afterFirst flushDue)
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

  describe "reserve" $ do
    it "takes the file of a step and the run of the merge that it starts, and changes nothing else" $
      -- flushDue is at run 4 and file 5, which the first step of its flush takes
      countersAfterReserve flushDue `shouldBe` (5, 6, True)
    it "takes only the file of a step that goes on with a merge, and changes nothing else" $
      -- After the first part, the flush is at run 5 and file 6: the second
      -- part takes file 6, and the run of the flush is already 4
      countersAfterReserve (afterFirst flushDue) `shouldBe` (5, 7, True)

  describe "settle" $ do
    it "commits the merge of four runs of tier 0 after a fold beside it: its run comes before the fold's, which took the next name" $
      -- The plan takes run 4 and seen-0-4; the fold takes run 5 and seen-0-5
      settle fourStep (Just (file "seen-0-4" wholeRange 400 4)) (afterFold [file "seen-0-5" wholeRange 10 1] reservedFour)
        `shouldBe` ( fourFresh {nextRun = 6, nextFile = 6, runs = [Run {number = 4, tier = Fresh 1, files = [file "seen-0-4" wholeRange 400 4]}, freshRun 5 [file "seen-0-5" wholeRange 10 1]]},
                     map named ["seen-0-0", "seen-0-1", "seen-0-2", "seen-0-3"]
                   )
    it "commits the first part of a flush after a fold beside it, and names the merge" $
      -- The plan takes run 4 and seen-0-5; the fold takes run 5 and seen-0-6
      settle (fromJust (plan policy flushDue)) (Just firstPart) (afterFold [file "seen-0-6" wholeRange 10 1] (flushDue {nextRun = 5, nextFile = 6}))
        `shouldBe` ( flushDue
                       { nextRun = 6,
                         nextFile = 7,
                         runs = flushDue.runs <> [baseRun 4 [firstPart], freshRun 5 [file "seen-0-6" wholeRange 10 1]],
                         merging = Just Merging {output = 4, bits = 4, next = 1, inputs = [0, 1, 2, 3]}
                       },
                     []
                   )
    it "commits the last part of a flush after a fold beside it: drops every input file, ends the merge, and keeps the fold's run after the flush's" $
      -- The plan takes seen-0-20, and run 5 stays the next run, as the
      -- step starts no run; the fold takes run 5 and seen-0-21
      settle lastStep (Just (file "seen-0-20" (Part 4 15) 500 5)) (afterFold [file "seen-0-21" wholeRange 10 1] (atPart 15) {nextFile = 21})
        `shouldBe` ( (atPart 15)
                       { nextRun = 6,
                         nextFile = 22,
                         runs = [baseRun 4 (written 15 <> [file "seen-0-20" (Part 4 15) 500 5]), freshRun 5 [file "seen-0-21" wholeRange 10 1]],
                         merging = Nothing
                       },
                     map named ["seen-0-1", "seen-0-2", "seen-0-3", "seen-0-4"]
                   )
    -- Each of these names the first step where it fails, in a few words
    it "gives the state of the step committed first, then the folds, at every step of 100 trajectories" $
      firstFailure commutes `shouldBe` Nothing
    it "keeps every fingerprint of the state and of the folds, at every step of 100 trajectories" $
      firstFailure keepsKeys `shouldBe` Nothing
    it "makes states that a start takes, at every step of 100 trajectories" $
      firstFailure startTakes `shouldBe` Nothing
    it "meets every kind of step in the 100 trajectories" $
      Set.fromList [kind | seed <- modelSeeds, one <- modelCases seed, kind <- kindsOf one] `shouldBe` Set.fromList [minBound .. maxBound]

  describe "settleParts" $
    it "gives the runs, the merge and the dropped files of the same steps committed one after the other, at every step of 100 trajectories" $
      firstFailure asInTurn `shouldBe` Nothing

  describe "onlyFoldsSince" $ do
    it "accepts the state of the plan" $
      onlyFoldsSince reservedFour reservedFour `shouldBe` True
    it "accepts a fold of no run" $
      onlyFoldsSince reservedFour (afterFold [] reservedFour) `shouldBe` True
    it "accepts a fold of two runs" $
      onlyFoldsSince reservedFour (afterFold [file "seen-0-5" wholeRange 10 1, file "seen-0-6" wholeRange 3 1] reservedFour) `shouldBe` True
    it "refuses a state where another step committed" $
      -- The same merge planned again on the state of the plan, in seen-0-5
      onlyFoldsSince reservedFour (fst (afterStep (fromJust (plan policy reservedFour)) (Just (file "seen-0-5" wholeRange 400 4)) reservedFour)) `shouldBe` False
    it "refuses a state where a file of an input changed" $
      onlyFoldsSince reservedFour reservedFour {runs = freshRun 0 [file "seen-0-0" wholeRange 99 1] : drop 1 reservedFour.runs} `shouldBe` False
    it "refuses a run of tier 1 added since" $
      onlyFoldsSince reservedFour reservedFour {nextRun = 6, nextFile = 6, runs = reservedFour.runs <> [Run {number = 5, tier = Fresh 1, files = [file "seen-0-5" wholeRange 10 1]}]} `shouldBe` False
    it "refuses another lineage" $
      onlyFoldsSince reservedFour reservedFour {lineage = 1} `shouldBe` False
    it "refuses a changed merge of several steps" $
      onlyFoldsSince reservedFlush reservedFlush {merging = Just Merging {output = 4, bits = 4, next = 2, inputs = [0, 1, 2, 3]}} `shouldBe` False
    it "refuses a run of tier 0 in a file of the step's name" $
      onlyFoldsSince reservedFour reservedFour {nextRun = 6, nextFile = 6, runs = reservedFour.runs <> [freshRun 5 [file "seen-0-4" wholeRange 10 1]]} `shouldBe` False
    it "refuses a state whose next run is below the plan's" $
      -- The plan is at run 5: the step took run 4
      onlyFoldsSince reservedFour reservedFour {nextRun = 4} `shouldBe` False
    it "refuses a state whose next file is below the plan's" $
      -- The plan is at file 5: the step took seen-0-4
      onlyFoldsSince reservedFour reservedFour {nextFile = 4} `shouldBe` False
    it "refuses a run of tier 0 under the number of the step's run" $
      -- A fold in a new file, seen-0-5, but in run 4, which the step took
      onlyFoldsSince reservedFour reservedFour {nextRun = 6, nextFile = 6, runs = reservedFour.runs <> [freshRun 4 [file "seen-0-5" wholeRange 10 1]]} `shouldBe` False
    it "accepts a fold on a state linked from another folder, in a file of the new lineage" $
      -- The runs keep the names of lineage 0; the step took seen-1-4, and
      -- the fold takes seen-1-5
      onlyFoldsSince linkedFour (afterFold [file "seen-1-5" wholeRange 10 1] linkedFour) `shouldBe` True

  describe "outOfReach" $ do
    it "holds for the file of a step that a state past its name does not name" $
      outOfReach reservedFour fourStep (afterFold [file "seen-0-5" wholeRange 10 1] reservedFour) `shouldBe` True
    it "fails for a state that names the file of the step" $
      outOfReach reservedFour fourStep (fst (settle fourStep (Just (file "seen-0-4" wholeRange 400 4)) reservedFour)) `shouldBe` False
    it "fails for a state from before the plan, whose next file is the step's" $
      outOfReach reservedFour fourStep fourFresh `shouldBe` False
    it "fails for a state of another lineage" $
      outOfReach reservedFour fourStep reservedFour {lineage = 1, nextFile = 0, runs = []} `shouldBe` False

  describe "checkState" $
    it "takes a state whose counters passed a planned step, with a fold after it" $
      checkState (afterFold [file "seen-0-5" wholeRange 10 1] reservedFour) `shouldBe` Right ()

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

-- | A file of a run. No test reads it: its checksum is any, and tells its
-- count.
file :: String -> Part -> Int -> Int -> RunFile
file name part count blocks = RunFile {name = named name, part, count, blocks, checksum = anyChecksum count}

-- | A checksum for a file of so many fingerprints.
anyChecksum :: Int -> Checksum
anyChecksum count = Checksum (0xc000000000000000 + fromIntegral count)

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
    "file seen-0-1 1 0 100 2 c000000000000064",
    "file seen-0-2 1 1 90 2 c00000000000005a",
    "run 2 fresh 0",
    "file seen-0-3 0 0 10 1 c00000000000000a",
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
    <> ["run 3 base", "file seen-0-4 1 0 105 2 c000000000000069", "merge 3 1 1 1 2", "end"]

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

-- | The last step of the flush, planned on 'atPart' 15: it writes part
-- 15 in seen-0-20, from the inputs that the plan found there.
lastStep :: Step
lastStep = Step {output = 4, tier = Base, name = named "seen-0-20", inputs = take 4 (atPart 15).runs, part = Part 4 15, starts = False, ends = True}

-- | A state of runs 0 to 4 and files 0 to 5, with four runs of tier 0
-- more from four folds: runs 5 to 8, of one block each, in files 6 to 9.
foldedBeside :: SeenState -> SeenState
foldedBeside state = state {nextRun = 9, nextFile = 10, runs = state.runs <> fourFolds}

-- | The runs of the four folds of 'foldedBeside'.
fourFolds :: [Run]
fourFolds = [freshRun n [file ("seen-0-" <> show (n + 1)) wholeRange 100 1] | n <- [5 .. 8]]

-- | A flush after its first part, with six runs of tier 0 more: runs 5 to
-- 10, of two blocks each, in files 6 to 11.
sixFoldsBeside :: SeenState
sixFoldsBeside = begun {nextRun = 11, nextFile = 12, runs = begun.runs <> sixFolds}
  where
    begun = afterFirst flushDue

-- | The runs of the six folds of 'sixFoldsBeside'.
sixFolds :: [Run]
sixFolds = [freshRun n [file ("seen-0-" <> show (n + 1)) wholeRange 200 2] | n <- [5 .. 10]]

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

-- | 'fourFresh' with the merge of its four runs planned: run 4 and the
-- file seen-0-4 taken.
reservedFour :: SeenState
reservedFour = fourFresh {nextRun = 5, nextFile = 5}

-- | 'fourFresh' linked into a folder of lineage 1, with the merge of its
-- four runs planned: run 4 and the file seen-1-4 taken.
linkedFour :: SeenState
linkedFour = (linkedState fourFresh) {nextRun = 5, nextFile = 5}

-- | The merge of the four runs of 'fourFresh'.
fourStep :: Step
fourStep = Step {output = 4, tier = Fresh 1, name = named "seen-0-4", inputs = fourFresh.runs, part = wholeRange, starts = True, ends = True}

-- | The flush after its first part, with its second part planned: the
-- file seen-0-6 taken.
reservedFlush :: SeenState
reservedFlush = (afterFirst flushDue) {nextFile = 7}

-- | The counters of a state after 'reserve' of the step planned on it,
-- and whether the rest of the state stayed as it was.
countersAfterReserve :: SeenState -> (Int, Int, Bool)
countersAfterReserve state = (reserved.nextRun, reserved.nextFile, reserved {nextRun = state.nextRun, nextFile = state.nextFile} == state)
  where
    reserved = reserve (fromJust (plan policy state)) state

-- | A step of a trajectory of the model: the state, the step planned on
-- it, the file that it writes, a fold that commits beside it, and the
-- fingerprints of every file named so far.
data Beside = Beside
  { -- | the seed of the trajectory, and the number of the change in it,
    -- from 1: where a failure is
    seed :: Int,
    change :: Int,
    state :: SeenState,
    step :: Step,
    stepFile :: Maybe RunFile,
    fold :: [RunFile],
    keys :: Map FileName (Set Integer)
  }

-- | The kinds of step that the property must meet.
data Kind
  = OneStepAlone
  | OneStepBesideAMerge
  | FirstStep
  | MiddleStep
  | LastStep
  | StepWithNoFile
  | EarlyEnd
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | The kinds of a step of the model.
kindsOf :: Beside -> [Kind]
kindsOf one =
  [OneStepAlone | one.step.starts, one.step.ends, isNothing one.state.merging]
    <> [OneStepBesideAMerge | one.step.starts, one.step.ends, isJust one.state.merging]
    <> [FirstStep | one.step.starts, not one.step.ends]
    <> [MiddleStep | not one.step.starts, not one.step.ends]
    <> [LastStep | not one.step.starts, one.step.ends]
    <> [StepWithNoFile | isNothing one.stepFile]
    -- A merge of several steps that ends before its last part
    <> [EarlyEnd | not one.step.ends, isNothing (fst (besideCommit one)).merging]

-- | The step committed after its fold, on the state of its plan.
besideCommit :: Beside -> (SeenState, [FileName])
besideCommit one = settle one.step one.stepFile (afterFold one.fold (reserve one.step one.state))

-- | Whether the step committed after its fold makes the state that the
-- step committed first, then the fold, makes, and drops the same files;
-- and whether the fold alone came after the plan. Else why not.
commutes :: Beside -> Maybe String
commutes one
  | not (onlyFoldsSince reserved folded) = Just "the state after the fold is not one that only folds changed since the plan"
  | beside /= first = Just ("committed after the fold: " <> outline beside <> "; committed first, then the fold: " <> outline first)
  | otherwise = Nothing
  where
    reserved = reserve one.step one.state
    folded = afterFold one.fold reserved
    beside = besideCommit one
    first = let (state, dropped) = afterStep one.step one.stepFile one.state in (afterFold one.fold state, dropped)

-- | Whether up to three parts of the merge of the step, planned together
-- on the state and committed together, leave the state of the same steps
-- planned and committed one after the other, and drop the same files. Else
-- both. The count of the names given may differ: a merge whose last parts
-- are empty ends early in turn, where its parts together took a name each.
asInTurn :: Beside -> Maybe String
asInTurn one
  | unnumbered together == unnumbered inTurn = Nothing
  | otherwise = Just ("together " <> outline together <> ", in turn " <> outline inTurn)
  where
    fileOfStep step = fst <$> writtenBy one.keys step
    steps = planParts 3 modelPolicy one.state
    together = settleParts [(step, fileOfStep step) | step <- steps] (foldl' (flip reserve) one.state steps)
    inTurn = turns (length steps) (one.state, [])
    turns n (state, dropped)
      | n == 0 = (state, dropped)
      | n < length steps && isNothing state.merging = (state, dropped)
      | Just step <- plan modelPolicy state = turns (n - 1) ((dropped <>) <$> afterStep step (fileOfStep step) state)
      | otherwise = (state, dropped)
    unnumbered (state, dropped) = (state {nextFile = 0}, dropped)

-- | Whether the files that the commit names hold every fingerprint of
-- the files of the state and of the fold. Else how many they miss.
keepsKeys :: Beside -> Maybe String
keepsKeys one
  | Set.null missing = Nothing
  | otherwise = Just (show (Set.size missing) <> " of " <> show (Set.size held) <> " fingerprints are in no file that the commit names")
  where
    held = keysOf (stateNames one.state <> map (.name) one.fold)
    missing = held `Set.difference` keysOf (stateNames (fst (besideCommit one)))
    keysOf names = Set.unions [Map.findWithDefault Set.empty name one.keys | name <- names]

-- | Whether a start takes the state of the commit. Else why not.
startTakes :: Beside -> Maybe String
startTakes one = either (Just . ("a start refuses the commit: " <>)) (const Nothing) (checkState (fst (besideCommit one)))

-- | The first step of the trajectories where a property fails, with where
-- it is and why, or nothing. It stops at that step, and holds one
-- trajectory at a time: a failure prints a line, never the fingerprints.
firstFailure :: (Beside -> Maybe String) -> Maybe String
firstFailure property = listToMaybe [whereIs one <> ": " <> why | seed <- modelSeeds, one <- modelCases seed, Just why <- [property one]]

-- | Where a step of the model is, and what it is, in a few words.
whereIs :: Beside -> String
whereIs one =
  "trajectory "
    <> show one.seed
    <> ", change "
    <> show one.change
    <> ", "
    <> show (kindsOf one)
    <> " to run "
    <> show one.step.output
    <> " in "
    <> fileNameText one.step.name
    <> ", planned on "
    <> outline (one.state, [])
    <> ", a fold of "
    <> show (length one.fold)
    <> " runs beside it"

-- | A state and the files that its change drops, in a few words: the
-- counters, each run with its files and their counts, and the merge.
outline :: (SeenState, [FileName]) -> String
outline (state, dropped) =
  "next run "
    <> show state.nextRun
    <> ", next file "
    <> show state.nextFile
    <> ", runs ["
    <> intercalate "; " [show run.number <> " " <> show run.tier <> ": " <> unwords [fileNameText one.name <> " (" <> show one.count <> ")" | one <- run.files] | run <- state.runs]
    <> "], merging "
    <> maybe "none" (\merge -> "to run " <> show merge.output <> " at part " <> show merge.next) state.merging
    <> ", drops ["
    <> unwords (map fileNameText dropped)
    <> "]"

-- | The seeds of the 100 trajectories: half with fingerprints all in the
-- lowest 64th of the range, so that the high parts of merges are empty
-- and some merges end early.
modelSeeds :: [Int]
modelSeeds = [1 .. 100]

-- | The steps of the trajectory of 60 changes from the empty state of a
-- seed. A function of the seed, so that no list of every step stays in
-- memory across the specs.
modelCases :: Int -> [Beside]
modelCases seed = unGen (trajectory seed) (mkQCGen seed) 30

-- | Parts of 4 blocks of 4,103 bytes at 56 bits, merges of 3 runs, and a
-- flush once the other runs hold more bytes than the base: merges of
-- tier 1 in several steps come between two flushes, which some ends early.
modelPolicy :: Policy
modelPolicy = Policy {fanIn = 3, flushShare = 1, partBytes = 4 * 4103, foldKeys = 1000}

-- | The steps of a trajectory of folds and steps: each step planned, with
-- a fold of 0 to 2 runs beside it. The trajectory goes on with the step
-- committed alone, which the property makes the same: folds beside each
-- step would flush the base so often that no merge ends early.
trajectory :: Int -> Gen [Beside]
trajectory seed = go (60 :: Int) (emptyState width56) Map.empty
  where
    go 0 _ _ = pure []
    go n state keys = do
      folding <- frequency [(2, pure True), (3, pure False)]
      case plan modelPolicy state of
        Just step | not folding -> do
          let stepped = writtenBy keys step
              keys' = namedKeys (maybeToList stepped) <> keys
          fold <- chooseInt (0, 2) >>= foldOf (reserve step state)
          let one = Beside {seed, change = 61 - n, state, step, stepFile = fst <$> stepped, fold = map fst fold, keys = namedKeys fold <> keys'}
          (one :) <$> go (n - 1) (fst (afterStep step one.stepFile state)) keys'
        _ -> do
          fold <- chooseInt (1, 2) >>= foldOf state
          go (n - 1) (afterFold (map fst fold) state) (namedKeys fold <> keys)
    -- Runs of 20 to 250 fingerprints, named from the next file on
    foldOf state runs = mapM (\i -> fileOf (nameAt state.lineage (state.nextFile + i)) wholeRange <$> fingerprints) [0 .. runs - 1]
    fingerprints = do
      count <- chooseInt (20, 250)
      Set.fromList <$> vectorOf count (chooseInteger (0, top - 1))
    top = if even seed then 2 ^ (56 :: Int) `div` 64 else 2 ^ (56 :: Int)

-- | The file that a step writes from the fingerprints of its inputs in
-- its part, if any, with them.
writtenBy :: Map FileName (Set Integer) -> Step -> Maybe (RunFile, Set Integer)
writtenBy keys step
  | Set.null inPart = Nothing
  | otherwise = Just (fileOf step.name step.part inPart)
  where
    low = partLow width56 step.part
    high = partHigh width56 step.part
    inPart = Set.unions [Set.filter (\key -> key >= low && key < high) (Map.findWithDefault Set.empty input.name keys) | run <- step.inputs, input <- run.files]

-- | A file of the model of a part, with its fingerprints: 100 in a
-- block.
fileOf :: FileName -> Part -> Set Integer -> (RunFile, Set Integer)
fileOf name part keys = (RunFile {name, part, count = Set.size keys, blocks = (Set.size keys + 99) `div` 100, checksum = anyChecksum (Set.size keys)}, keys)

-- | The fingerprints of files of the model, by their names.
namedKeys :: [(RunFile, Set Integer)] -> Map FileName (Set Integer)
namedKeys files = Map.fromList [(one.name, keys) | (one, keys) <- files]
