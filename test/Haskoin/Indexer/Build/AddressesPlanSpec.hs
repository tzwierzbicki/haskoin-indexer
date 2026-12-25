-- | The memory of step 4 of the first build: what the step holds once,
-- what a bucket takes, a room that grows, and the bucket that does not
-- fit.
module Haskoin.Indexer.Build.AddressesPlanSpec (spec) where

import Data.Vector.Unboxed qualified as VU
import Haskoin.Indexer.Build.AddressesPlan
import Haskoin.Indexer.Build.ScanPlan (Machine (..))
import Test.Hspec

spec :: Spec
spec = do
  -- A reader of N bytes holds N + 4,095 bytes rounded up to 4,096: 8,192
  -- for the bits of these tests, and 1,445,888 for the 1,441,792 bytes of
  -- a bucket file that are read at once
  describe "heldOnce" $
    it "is 11,092 bytes for 1,343 outputs and 241 blocks" $
      -- The reader of 168 bytes of bits, 8,192, 12 × 241 for the
      -- blocks, and 8
      heldOnce 1343 241 `shouldBe` 11092

  describe "sharedMemory" $ do
    it "is the memory of the machine, less what the step holds once" $
      -- 20,000 - 11,092
      sharedMemory (Machine 4 20000 1024) 1343 241 `shouldBe` 8908
    it "is nothing when the machine has less than the step holds once" $
      sharedMemory (Machine 4 10000 1024) 1343 241 `shouldBe` 0

  describe "the memory of a bucket" $ do
    it "has 116 bytes of records for 3 funding records and 2 history records" $
      -- 3 × 28 + 2 × 16
      bucketInputs 3 2 `shouldBe` 116
    it "keeps room for address records of half the bytes of the records" $
      recordsRoom 116 `shouldBe` 58
    it "takes its records, the reader of its files and the room of the address records: 1,446,062 bytes" $
      -- 116 + 1,445,888 + 58
      bucketNeed recordsRoom 3 2 `shouldBe` 1446062
    it "takes the room that another function gives" $
      -- 116 + 1,445,888 + 1
      bucketNeed (const 1) 3 2 `shouldBe` 1446005

  describe "grownRoom" $ do
    it "is twice the room when no record is written yet" $
      grownRoom 100 0 0 10 `shouldBe` 200
    it "is what the records to come need at the size of those that are written, and a sixteenth more" $
      -- 90 bytes for 3 of 10 funding records: 300 for all, and 18 more
      grownRoom 100 90 3 10 `shouldBe` 318
    it "is a quarter above the room, and one byte, when that is more" $
      -- 10 bytes for 9 of 10 records are 12 for all: 1,000 + 250 + 1
      grownRoom 1000 10 9 10 `shouldBe` 1251
    it "is above a room of nothing" $
      grownRoom 0 0 0 10 `shouldBe` 2

  describe "leastMemory" $ do
    it "is what the step holds once and what its largest bucket takes: 1,457,574 bytes" $
      -- The third bucket: 9 × 28 + 9 × 16 = 396 bytes of records, the
      -- reader and 198 of room: 1,446,482. 11,092 + 1,446,482
      leastMemory recordsRoom 1343 241 (VU.fromList [3, 3, 9]) (VU.fromList [2, 3, 9]) `shouldBe` 1457574
    it "is what the step holds once when there is no bucket" $
      leastMemory recordsRoom 1343 241 VU.empty VU.empty `shouldBe` 11092

  describe "tooLarge" $ do
    it "names the first bucket that needs more than the shared memory, with what it needs" $
      -- The first bucket needs 1,446,062 and fits. The second: 3 × 28 + 3
      -- × 16 = 132 bytes of records, the reader and 66 of room
      tooLarge recordsRoom 1446062 (VU.fromList [3, 3, 9]) (VU.fromList [2, 3, 9]) `shouldBe` Just (1, 1446086)
    it "names no bucket when each one fits alone" $
      tooLarge recordsRoom 1446086 (VU.fromList [3, 3]) (VU.fromList [2, 3]) `shouldBe` Nothing
    it "names no bucket when there is none" $
      tooLarge recordsRoom 0 VU.empty VU.empty `shouldBe` Nothing

  describe "taskCount" $ do
    it "is the count of the processors" $
      taskCount (Machine 4 0 1024) 7 `shouldBe` 4
    it "is no more than the buckets" $
      taskCount (Machine 4 0 1024) 3 `shouldBe` 3
    it "is one at least" $
      taskCount (Machine 4 0 1024) 0 `shouldBe` 1

  describe "readersAtOnce" $ do
    it "lets a third of the tasks read at once, rounded up: 4 of 10, 6 of 16 and 8 of 24" $
      map readersAtOnce [10, 16, 24] `shouldBe` [4, 6, 8]
    it "lets three tasks at least read at once, so that no task waits when there are three or fewer" $
      map readersAtOnce [1, 2, 3, 4, 9] `shouldBe` [3, 3, 3, 3, 3]
