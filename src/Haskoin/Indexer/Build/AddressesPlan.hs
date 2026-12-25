{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Build.AddressesPlan
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The memory of step 4 of the first build, the address file: what the
-- step holds once, what the task of a bucket takes, how many tasks run
-- at once, and how many of them read at once.
--
-- == The problem
--
-- Step 4 sorts each bucket of funding records and of history records in
-- memory and writes the address records of the bucket into memory too
-- ("Haskoin.Indexer.Build.Addresses"). Step 2 made the buckets, for the
-- machine that it ran on, and its marker has the count of the records
-- of each. The buckets are not of one size, and the machine of this run
-- can have less memory than the one of the scan.
--
-- == The design
--
-- Nothing is planned ahead but the memory. The step holds once the bits
-- of the unspent outputs of the chain and two numbers for each block
-- ('heldOnce'). The rest of the budget is shared by the tasks
-- ('sharedMemory'). The task of a bucket takes the bytes of its two
-- files as records in memory, whose count the marker of step 2 gives,
-- the reader of the files, which holds a part of one at a time
-- ("Haskoin.Indexer.Build.BucketRecords", 1.4 MB), and room for its
-- address records ('bucketNeed'). So as many buckets run at once as fit
-- by their true sizes, up to the processors. A bucket that needs more
-- than an even share of the memory runs with fewer others beside it,
-- and one that needs nearly all of it runs alone.
--
-- The size of the address records of a bucket is known only when they
-- are written. 'recordsRoom' is what a task takes for them: half of the
-- bytes that it reads. On mainnet the records are 0.30 of the bytes
-- read, 48.8 GB from 161.9 GB, and those of no bucket are more than
-- half. A bucket whose records need more gets a larger array
-- ('grownRoom'), and its task borrows the bytes
-- ("Sediment.Tasks"): the estimate costs time when it is
-- wrong, and nothing else.
--
-- == The limit
--
-- A bucket is sorted whole, so its two files and its address records
-- must fit in the shared memory. 'tooLarge' names the first bucket that
-- does not, and the step refuses it before it writes anything. This is
-- the limit that the design puts on one address: its records are in one
-- bucket, whatever the count of the buckets. The first build gives the
-- step 'leastMemory' at least when its budget holds that, so a bucket is
-- refused for the budget of the build, and not for what the steps
-- before left in the process.
--
-- Mainnet at height 978,169. The address with the most records has
-- 7,882,275 funding records and as many history records, 347 MB, in
-- 8,342,584 transactions. The largest address record is 28.4 MB:
-- 5,179,486 funding records, 3,646,302 history records and 1,533,184
-- unspent outputs. The largest bucket has 698 MB of files and takes
-- 1,047 MB. With a budget of 5 GB the tasks share 4.3 GB, so a bucket
-- can have 2.9 GB of files: 4 times the largest bucket, and 8 times
-- the largest address, alone in its bucket.
--
-- Rejected: a bucket that does not fit read in several passes, each
-- with a part of its keys. It moves the limit from the bucket to the
-- one address, for a second way to read a bucket, and the largest
-- bucket of mainnet is far below the limit. Rejected too: room for the
-- largest records that the files of a bucket can give, 51 bytes for an
-- address with one unspent output, whose funding record has 28. Half
-- as many buckets would run at once, for a size that no chain has.
module Haskoin.Indexer.Build.AddressesPlan
  ( -- * The memory of the step
    heldOnce,
    sharedMemory,

    -- * The memory of a bucket
    bucketInputs,
    recordsRoom,
    bucketNeed,
    grownRoom,
    leastMemory,
    tooLarge,

    -- * The tasks
    taskCount,
    readersAtOnce,
  )
where

import Data.Vector.Unboxed qualified as VU
import Haskoin.Indexer.Build.BucketRecords (partBytes)
import Haskoin.Indexer.Build.ScanPlan (Machine (..))
import Haskoin.Indexer.Build.SpendersFiles (unspentBytes)
import Haskoin.Indexer.Files.Address.Build (fundingSize, historySize)
import Sediment.Drive (partReaderMemory)

-- | The memory, in bytes, that the step holds for all its time: the
-- bits of the unspent outputs of the chain, in the memory of their
-- reader, and for each block the number of its first transaction, 4
-- bytes, and of its first output, 8 bytes, with one more number of 8
-- bytes for the end.
heldOnce ::
  -- | the outputs of the chain
  Int ->
  -- | the blocks of the chain
  Int ->
  Int
heldOnce outputs chainBlocks = partReaderMemory (unspentBytes outputs) + 12 * chainBlocks + 8

-- | The memory, in bytes, that the tasks of the step share: what the
-- machine gives the build, less what the step holds once, and not below
-- nothing.
sharedMemory :: Machine -> Int -> Int -> Int
sharedMemory machine outputs chainBlocks = max 0 (machine.memory - heldOnce outputs chainBlocks)

-- | The bytes that the records of the two files of a bucket have in
-- memory, from the counts of its funding records and of its history
-- records.
bucketInputs :: Int -> Int -> Int
bucketInputs fundings histories = fundingSize * fundings + historySize * histories

-- | The room, in bytes, that a task takes for the address records of a
-- bucket whose records have this count of bytes: half of them.
recordsRoom :: Int -> Int
recordsRoom inputs = inputs `div` 2

-- | What the task of a bucket takes of the shared memory, from the
-- counts of its funding records and of its history records: these
-- records, the reader of its files, and the room of its address records,
-- which the function gives from the bytes of the records. The step gives
-- 'recordsRoom', and a test another room.
bucketNeed :: (Int -> Int) -> Int -> Int -> Int
bucketNeed room fundings histories = inputs + partReaderMemory partBytes + room inputs
  where
    inputs = bucketInputs fundings histories

-- | The room for the address records of a bucket whose room was too
-- small: from the room that it had, the bytes that are written, and the
-- funding records that are in a record, of the count of the bucket.
--
-- It is what the records would take if those to come were as large as
-- those that are written, and a sixteenth more. It is a quarter above
-- the room before at least, so that a record that is larger than all
-- the room gets its room after a few calls. Twice the room before, when
-- no record is written yet.
grownRoom :: Int -> Int -> Int -> Int -> Int
grownRoom room written done fundings
  | done <= 0 = 2 * max 1 room
  | otherwise = max (room + room `div` 4 + 1) (expected + expected `div` 16)
  where
    expected = ceiling (fromIntegral written * fromIntegral fundings / fromIntegral done :: Double) :: Int

-- | The least memory, in bytes, that the step runs with: what it holds
-- once and what its largest bucket takes, which then runs alone. From
-- the room of the address records ('bucketNeed'), the outputs and the
-- blocks of the chain, and the counts of the funding records and of the
-- history records of each bucket. The first build gives the step no
-- less, when its budget holds it, whatever the steps before left in
-- the process ("Haskoin.Indexer.Build.FirstBuild").
leastMemory :: (Int -> Int) -> Int -> Int -> VU.Vector Int -> VU.Vector Int -> Int
leastMemory room outputs chainBlocks fundings histories =
  heldOnce outputs chainBlocks + VU.maximum (VU.cons 0 (VU.zipWith (bucketNeed room) fundings histories))

-- | The first bucket that needs more than the shared memory, with what
-- it needs: from the room of the address records ('bucketNeed'), the
-- shared memory, and the counts of the funding records and of the
-- history records of each bucket.
tooLarge :: (Int -> Int) -> Int -> VU.Vector Int -> VU.Vector Int -> Maybe (Int, Int)
tooLarge room shared fundings histories =
  (\bucket -> (bucket, needs VU.! bucket)) <$> VU.findIndex (> shared) needs
  where
    needs = VU.zipWith (bucketNeed room) fundings histories

-- | How many threads run the buckets: one for each processor, no more
-- than the buckets, and one at least. The shared memory decides how
-- many of them have a bucket at once.
taskCount :: Machine -> Int -> Int
taskCount machine buckets = max 1 (min machine.processors buckets)

-- | How many of this count of tasks read their files at once: a third of
-- them, rounded up, and three at least. The others have their records and
-- work on them, or wait
-- ("Haskoin.Indexer.Build.Addresses", "Reads beside the work").
--
-- Too many readers bring back the waves, in which all the tasks read and
-- then all of them work. Too few leave the drive idle while a reader
-- decodes its records, and tasks without records. The work on a bucket
-- takes the time of a processor several times as long as its reads take
-- when the drive is not the limit: the reads were a fifth of the time
-- of the threads inside 4 cores. So a third of the tasks bring records
-- faster than the others use them, and the gate holds a task back only
-- when the drive is the limit. A slower drive is busy with fewer
-- readers, and no reader more would make it faster.
--
-- Three at least. With 4 cores the processors are the limit, and the gate
-- has nothing to win. A gate of two there took as long as no gate, 159 s
-- on mainnet, but 0.5 GB more of memory at the peak; one of three took
-- neither more time nor more memory. So with three tasks or fewer the
-- gate is always open.
readersAtOnce :: Int -> Int
readersAtOnce tasks = max 3 ((tasks + 2) `div` 3)
