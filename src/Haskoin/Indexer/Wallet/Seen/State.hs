{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Seen.State
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The runs of the seen set of wallet mode, as its manifest names them,
-- and the plan of their merges: the pure part of
-- "Haskoin.Indexer.Wallet.Seen.Writer".
--
-- == The problem
--
-- Each fold adds the fingerprints of the outputs of its blocks to the
-- seen set, about a million on Bitcoin today, and a key is never removed.
-- A set rewritten whole at each fold would write 5 GB a fold. Runs that
-- are never merged would make a check read one block per fold. And the
-- drive must hold the set while it is rewritten: on a laptop, its peak
-- matters more than its speed.
--
-- == The design
--
-- The set is runs of sorted fingerprints, as a log-structured merge
-- tree. Each fold writes a run of tier 0 for each 'foldKeys' keys, most
-- often one. Runs of one tier merge, as soon as 'fanIn' of them are
-- there, into one run of the next tier: a check reads one block of each
-- run, and the tiers keep them few. A merge takes every run of its tier,
-- but for one beside a merge of several steps: see "The small merges
-- beside a long one", below. The /base/ is the one large run; it
-- is cut in /parts/ by the first bits of the fingerprint, each part a
-- file of about 'partBytes'. When the fresh runs, those of the tiers,
-- pass a share of the base, half in 'defaultPolicy' ('flushShare'), they
-- merge with the base into a new base: a /flush/.
--
-- A merge whose output is larger than a part is written one part at a
-- time, a /step/, each committed alone: the memory of a step, the pause
-- of the follower during it, and the room that the drive needs beside
-- the set are those of one part, however large the set. An input file
-- whose range lies below the parts written so far is dropped at once,
-- so the old base leaves the drive as the new one grows: the peak on the
-- drive is the set, the fresh runs, and one part. A merge into one file
-- is done in one step. At most one merge of several steps runs at a
-- time; merges of one step go on beside it, first ('plan'), and leave
-- it as it was, at the same part and with the same inputs
-- ('afterStep'): folds and their merges can come between two steps of a
-- long merge, and it still ends after its own steps. The steps of one
-- merge write parts that do not overlap, from files that do not change:
-- the next ones may be written at once and committed together
-- ('planParts').
--
-- The rules that keep every key:
--
-- * A file is never changed: a merge writes new files.
-- * A step drops an input file only once the files written cover its
--   whole range: every fingerprint of the files that a state names is
--   in the files that the next state names.
-- * A check reads every file whose range holds the fingerprint, inputs
--   and outputs of a merge alike: a fingerprint in both is found twice.
--
-- == The small merges beside a long one
--
-- The runs of a tier that are too large for one part together merge in
-- several steps, and one such merge runs at a time. Beside a flush, they
-- would wait for its end, and each fold would only add to them. So beside
-- a merge of several steps, the oldest runs of a tier that fit in a part
-- merge in one step, when 'fanIn' of them do.
--
-- Without this rule, a first sync of Bitcoin stood still for 40 seconds at
-- block 838,179 (2026-12-24). The first step of a flush compares the
-- whole set with its checksums, some 5 seconds, and more runs of folds
-- came meanwhile than fit in a part of 64 MiB. No merge of them was due
-- any more, they passed the bound of the follower, and the thread that
-- applies the blocks did the rest of the flush itself.
--
-- == A step and the folds beside it
--
-- A step may be written while folds commit, in another thread
-- ("Haskoin.Indexer.Wallet.Follow.SeenMerges"). A step and a fold take
-- the names of their files, and the numbers of their runs, from the same
-- counters of the state. So the plan of a step takes its numbers out of
-- the counters at once ('reserve'): the folds after it take later ones,
-- and each number is given once. Between the plan and the commit of a
-- step, only folds may commit: they add runs of tier 0, and change no
-- other run, no file, and not the merge of several steps that runs
-- ('onlyFoldsSince'). The step then commits on the state of that moment
-- ('settle'), which is the state that the step, committed first, then
-- the folds, would have made:
--
-- > settle step written (afterFold f (reserve step s))
-- >   == afterFold f (afterStep step written s)
--
-- since 'afterStep' is 'reserve', then 'settle', and 'settle' reads only
-- the input runs, the output run, the merge of several steps, and the
-- order of the numbers, none of which a fold changes. The one new state
-- that a commit makes is the one between, the plan and the folds: a
-- state of today with a gap in its counters, which 'checkState' takes.
-- A step that is never committed leaves its numbers unused; its file,
-- which no state names, may be deleted once no state can give the name
-- again ('outOfReach').
--
-- Rejected: the numbers taken at the commit, as before, with every fold
-- waiting for the step in flight (a sixth of the time of a first sync of
-- Bitcoin on its late blocks); folds that wait late, with the blocks
-- kept in the tip layer meanwhile, which costs memory; and one run for
-- each fold, which costs memory too and leaves the larger merges.
--
-- == Linked files
--
-- A new first sync links the files of the set of the generation before
-- into the folder of the new generation, so that it starts with every
-- key of that set and no copy ("Haskoin.Indexer.Wallet.NewSync"). The
-- link raises the /lineage/, the first number of a name
-- ('linkedState'): the files that the new generation writes then never
-- take the name of a file of the generation before, which both folders
-- hold until the start deletes the folder before.
--
-- == The manifest
--
-- Text, in ASCII, one line for each fact, as the manifest of the whole
-- index ("Haskoin.Indexer.Files.Manifest"):
--
-- > haskoin-indexer-seen 1
-- > width 64
-- > lineage 0
-- > next-run 9
-- > next-file 12
-- > run 4 base
-- > file seen-0-5 1 0 813404 869 1f6b0c5a9e2d4478
-- > file seen-0-6 1 1 812911 868 c08e71d25b3a964f
-- > run 8 fresh 0
-- > file seen-0-11 0 0 1002 2 7d4490ab13fe6c25
-- > merge 4 1 1 2 3
-- > end
--
-- @width@ is the width of the fingerprints in bits. @next-run@ and
-- @next-file@ are the numbers that the next run and the next file take.
-- A @run@ line gives the number of a run and its tier, @base@ or
-- @fresh@ and its number, and the @file@ lines after it give its files,
-- in the order of their ranges: the name, the part as its count of
-- first bits and their value, the count of fingerprints, the count of
-- blocks, and the checksum of the file ("Sediment.Checksum"), in 16
-- hexadecimal digits. A @merge@ line names a merge of several steps
-- that has not ended: the run that it writes, the bits of its parts,
-- the part that it writes next, and the runs that it reads. The last
-- line is @end@, so that a manifest cut short is refused.
module Haskoin.Indexer.Wallet.Seen.State
  ( -- * Parts of the range of fingerprints
    Part (..),
    wholeRange,
    partLow,
    partHigh,
    valueOf,
    bytesOf,

    -- * Files and runs
    RunFile (..),
    fileBytes,
    Tier (..),
    Run (..),
    runBytes,
    Merging (..),

    -- * The state
    SeenState (..),
    emptyState,
    stateNames,
    stateBytes,
    fileCount,
    linkedState,
    nameAt,
    isFileName,

    -- * The manifest
    encodeState,
    decodeState,
    checkState,

    -- * Folds and merges
    afterFold,
    Policy (..),
    defaultPolicy,
    Step (..),
    plan,
    planParts,
    afterStep,
    pileOf,

    -- * A step and the folds beside it
    reserve,
    settle,
    settleParts,
    onlyFoldsSince,
    outOfReach,
  )
where

import Control.Applicative ((<|>))
import Control.Monad (guard, unless)
import Data.Bits (shiftL, shiftR, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Char (isDigit)
import Data.List (nub, sort)
import Data.Maybe (isNothing, listToMaybe, maybeToList)
import Haskoin.Indexer.Files.Manifest (FileName, fileName, fileNameText)
import Haskoin.Indexer.Wallet.Seen.Coder (Width, blockBytes, maxPerBlock, widthBits, widthBytes, widthOfBits)
import Sediment.Checksum (Checksum, checksumFromHex, checksumHex)
import Text.Read (readMaybe)

-- | The fingerprints whose first so many bits are this value: a range of
-- the fingerprints of a width. A part of 0 bits is the whole range.
data Part = Part
  { bits :: !Int,
    index :: !Integer
  }
  deriving (Eq, Ord, Show)

-- | Every fingerprint: the part of a fresh run.
wholeRange :: Part
wholeRange = Part {bits = 0, index = 0}

-- | The lowest fingerprint of a part.
partLow :: Width -> Part -> Integer
partLow width part = part.index `shiftL` (widthBits width - part.bits)

-- | The fingerprint after the highest of a part.
partHigh :: Width -> Part -> Integer
partHigh width part = (part.index + 1) `shiftL` (widthBits width - part.bits)

-- | A fingerprint as a number, from its bytes, the most significant
-- first.
valueOf :: ByteString -> Integer
valueOf = BS.foldl' (\n byte -> n `shiftL` 8 .|. fromIntegral byte) 0

-- | The bytes of a fingerprint of a width, from its number.
bytesOf :: Width -> Integer -> ByteString
bytesOf width value = BS.pack [fromIntegral (value `shiftR` (8 * i)) | i <- [widthBytes width - 1, widthBytes width - 2 .. 0]]

-- | A file of a run: its blocks, then the first fingerprint of each
-- block, at the end of the file. A file holds one fingerprint at least.
data RunFile = RunFile
  { name :: !FileName,
    -- | the fingerprints that it may hold
    part :: !Part,
    -- | its fingerprints, each once
    count :: !Int,
    blocks :: !Int,
    -- | the checksum of its bytes, which never change
    checksum :: !Checksum
  }
  deriving (Eq, Show)

-- | The bytes of a file: its blocks, and its table of first
-- fingerprints.
fileBytes :: Width -> RunFile -> Int
fileBytes width file = file.blocks * (blockBytes + widthBytes width)

-- | Where a run is in the tree of merges.
data Tier
  = -- | made by a fold (0), or by merges of runs of the tier before
    Fresh !Int
  | -- | the base, which a flush makes from the base before and the fresh
    -- runs
    Base
  deriving (Eq, Ord, Show)

-- | A run: sorted fingerprints, each once, in files whose ranges do not
-- overlap, in the order of their ranges. A run that a merge writes holds
-- the files of the steps so far.
data Run = Run
  { number :: !Int,
    tier :: !Tier,
    files :: ![RunFile]
  }
  deriving (Eq, Show)

-- | The bytes of the files of a run.
runBytes :: Width -> Run -> Int
runBytes width run = sum (map (fileBytes width) run.files)

-- | A merge of several steps that has not ended: it writes the parts of
-- so many bits of a run, from the runs that it reads, and has written
-- the parts below the next one.
data Merging = Merging
  { output :: !Int,
    bits :: !Int,
    next :: !Integer,
    inputs :: ![Int]
  }
  deriving (Eq, Show)

-- | The seen set as its manifest names it.
data SeenState = SeenState
  { width :: !Width,
    -- | the first number of the names of new files: see the head of the
    -- module
    lineage :: !Int,
    -- | the number of the next run; a step planned and not committed has
    -- taken its own already ('reserve'), so a number may go unused
    nextRun :: !Int,
    -- | the second number of the name of the next file, as 'nextRun'
    nextFile :: !Int,
    -- | in the order of their numbers
    runs :: ![Run],
    merging :: !(Maybe Merging)
  }
  deriving (Eq, Show)

-- | A set with no run.
emptyState :: Width -> SeenState
emptyState width = SeenState {width, lineage = 0, nextRun = 0, nextFile = 0, runs = [], merging = Nothing}

-- | The names of the files of a state.
stateNames :: SeenState -> [FileName]
stateNames state = [file.name | run <- state.runs, file <- run.files]

-- | The bytes of the files of a state.
stateBytes :: SeenState -> Int
stateBytes state = sum (map (runBytes state.width) state.runs)

-- | The count of the files of a state: the files that a snapshot holds
-- open, and that a check may read.
fileCount :: SeenState -> Int
fileCount state = length (stateNames state)

-- | The state of a folder whose files were linked from a state: the same
-- runs, and a lineage of its own for the names of its new files.
linkedState :: SeenState -> SeenState
linkedState state = state {lineage = state.lineage + 1}

-- | The name of a file: @seen-@, the lineage, @-@, and its number.
nameAt :: Int -> Int -> FileName
nameAt lineage number = case fileName ("seen-" <> show lineage <> "-" <> show number) of
  Just name -> name
  -- Never: digits, letters and dashes make a name
  Nothing -> error "a name of a file of the seen set"

-- | Whether a name of a folder is one that 'nameAt' gives: a file of a
-- seen set, which a start deletes when its manifest does not name it.
isFileName :: String -> Bool
isFileName name = case BC.split '-' (BC.pack name) of
  ["seen", lineage, number] -> all digits [lineage, number]
  _ -> False
  where
    digits part = not (BC.null part) && BC.all isDigit part

-- | The first line of the manifest.
firstLine :: ByteString
firstLine = "haskoin-indexer-seen 1"

-- | The bytes of the manifest of a state: see the head of the module.
encodeState :: SeenState -> ByteString
encodeState state =
  BC.unlines $
    [firstLine, "width " <> decimal (widthBits state.width), "lineage " <> decimal state.lineage, "next-run " <> decimal state.nextRun, "next-file " <> decimal state.nextFile]
      <> concatMap runLines state.runs
      <> maybe [] (pure . mergeLine) state.merging
      <> ["end"]
  where
    decimal :: (Show a) => a -> ByteString
    decimal = BC.pack . show
    runLines run = BC.unwords ["run", decimal run.number, tierText run.tier] : map fileLine run.files
    tierText = \case
      Base -> "base"
      Fresh t -> "fresh " <> decimal t
    fileLine file = BC.unwords ["file", BC.pack (fileNameText file.name), decimal file.part.bits, decimal file.part.index, decimal file.count, decimal file.blocks, checksumHex file.checksum]
    mergeLine merging = BC.unwords (["merge", decimal merging.output, decimal merging.bits, decimal merging.next] <> map decimal merging.inputs)

-- | A state from the bytes of its manifest. Refused, with the reason: a
-- manifest of another format, cut short, with a line that this version
-- does not know, a width that is not one, a file whose part or counts
-- cannot be, files of a run whose ranges overlap or are out of order, a
-- name or a number of a run given twice, and a merge of runs that the
-- manifest does not name.
decodeState :: ByteString -> Either String SeenState
decodeState bytes = do
  body <- case BC.lines bytes of
    first : rest | first == firstLine -> Right rest
    _ -> Left "not a manifest of a seen set of this version"
  lines' <- case reverse body of
    "end" : before | BC.last bytes == '\n' -> Right (map BC.words (reverse before))
    _ -> Left "the manifest of the seen set is cut short"
  (widthLine, lineageLine, nextRunLine, nextFileLine, rest) <- case lines' of
    a : b : c : d : more -> Right (a, b, c, d, more)
    _ -> Left "the manifest of the seen set is cut short"
  widthBitsValue <- headerValue "width" widthLine
  lineage <- headerValue "lineage" lineageLine
  nextRun <- headerValue "next-run" nextRunLine
  nextFile <- headerValue "next-file" nextFileLine
  width <- maybe (Left ("a seen set of " <> show widthBitsValue <> " bits")) Right (widthOfBits widthBitsValue)
  (runs, merging) <- bodyOf rest [] Nothing
  let state = SeenState {width, lineage, nextRun, nextFile, runs, merging}
  checkState state
  pure state
  where
    headerValue label = \case
      [l, value] | l == label, Just n <- number value -> Right n
      _ -> Left ("the manifest of the seen set has no line " <> BC.unpack label)
    -- A number as 'encodeState' writes it: digits, with no 0 before
    -- them, short enough for its type
    number :: ByteString -> Maybe Int
    number = decimalOf 18
    integer :: ByteString -> Maybe Integer
    integer = decimalOf 40
    decimalOf :: (Read a) => Int -> ByteString -> Maybe a
    decimalOf most digits = do
      guard (not (BC.null digits) && BC.all isDigit digits && BC.length digits <= most)
      guard (BC.length digits == 1 || BC.head digits /= '0')
      readMaybe (BC.unpack digits)
    -- The runs, newest last as read, and the merge
    bodyOf lines' runs merging = case lines' of
      [] -> Right (reverse (map (\run -> run {files = reverse run.files}) runs), merging)
      ["run", n, "base"] : more | Just numberValue <- number n -> bodyOf more (Run numberValue Base [] : runs) merging
      ["run", n, "fresh", t] : more | Just numberValue <- number n, Just tierValue <- number t -> bodyOf more (Run numberValue (Fresh tierValue) [] : runs) merging
      ["file", name, b, i, c, k, s] : more
        | run : older <- runs,
          Just parsed <- fileName (BC.unpack name),
          Just partBits <- number b,
          Just index <- integer i,
          Just count <- number c,
          Just blocks <- number k,
          Just checksum <- checksumFromHex s ->
            bodyOf more (run {files = RunFile parsed (Part partBits index) count blocks checksum : run.files} : older) merging
      ("merge" : o : b : n : inputs) : more
        | isNothing merging,
          Just output <- number o,
          Just partBits <- number b,
          Just next <- integer n,
          Just numbers <- traverse number inputs ->
            bodyOf more runs (Just (Merging output partBits next numbers))
      line : _ -> Left ("the manifest of the seen set has a wrong line: " <> BC.unpack (BC.unwords line))

-- | The checks of 'decodeState' on a whole state: a state that they
-- refuse is a folder that a start refuses, so the wallet store checks
-- each state too before its manifest commits it.
checkState :: SeenState -> Either String ()
checkState state = do
  let numbers = map (.number) state.runs
      names = stateNames state
      bits = widthBits state.width
  unless (length (nub numbers) == length numbers && all (< state.nextRun) numbers) $
    Left "the manifest of the seen set gives a number of a run twice, or one not below next-run"
  unless (length (nub names) == length names) (Left "the manifest of the seen set names a file twice")
  forM_' state.runs $ \run -> do
    forM_' run.files $ \file -> do
      unless (file.part.bits >= 0 && file.part.bits <= bits && file.part.index >= 0 && file.part.index < 1 `shiftL` file.part.bits) $
        Left ("the file " <> fileNameText file.name <> " of the seen set has a part that is not one")
      unless (file.blocks >= 1 && file.count >= file.blocks && file.count <= file.blocks * maxPerBlock) $
        Left ("the file " <> fileNameText file.name <> " of the seen set has counts that cannot be")
    let ranges = [(partLow state.width file.part, partHigh state.width file.part) | file <- run.files]
    unless (and (zipWith (\(_, high) (low, _) -> high <= low) ranges (drop 1 ranges))) $
      Left ("the files of run " <> show run.number <> " of the seen set overlap or are out of order")
  unless (and [not (null run.files) || Just run.number == fmap (.output) state.merging | run <- state.runs]) $
    Left "the manifest of the seen set has a run with no file that no merge writes"
  forM_' (maybeToList state.merging) $ \merging -> do
    let runs = merging.output : merging.inputs
    unless (all (`elem` numbers) runs && length (nub runs) == length runs && not (null merging.inputs)) $
      Left "the merge of the manifest of the seen set reads or writes a run that it does not name"
    unless (merging.bits >= 1 && merging.bits <= bits && merging.next >= 1 && merging.next < 1 `shiftL` merging.bits) $
      Left "the merge of the manifest of the seen set has parts that cannot be"
  where
    forM_' xs f = mapM_ f xs

-- | The state after a fold that wrote these files, each a new run of
-- tier 0, in order: none when its blocks paid no address, several when
-- they paid more keys than a run of a fold holds ('foldKeys'). The files
-- are named @'nameAt' lineage nextFile@ and the names after it.
afterFold :: [RunFile] -> SeenState -> SeenState
afterFold written state =
  state
    { nextRun = state.nextRun + length written,
      nextFile = state.nextFile + length written,
      runs = state.runs <> [Run {number = state.nextRun + i, tier = Fresh 0, files = [file]} | (i, file) <- zip [0 ..] written]
    }

-- | When runs merge, and how large a part is.
data Policy = Policy
  { -- | The count of runs of one tier that merge into one of the next
    -- tier. More runs make fewer rewrites of each fingerprint, and more
    -- reads for each check.
    fanIn :: !Int,
    -- | The fresh runs flush into the base when their bytes pass the
    -- bytes of the base divided by this. A larger divisor makes a
    -- smaller peak on the drive, and more rewrites of the base.
    flushShare :: !Int,
    -- | The most bytes of a part of a merge of several steps, and the
    -- least bytes of fresh runs that flush: the memory and the pause of a
    -- step, and the room on the drive beside the set, grow with it.
    partBytes :: !Int,
    -- | The most keys of a run of a fold: a fold of more keys writes a
    -- run for each so many. The memory of a fold grows with it, and not
    -- with the size of its blocks: about 24 bytes for each key and the
    -- width and 3.4 bytes for each fingerprint, one run at a time. Fewer
    -- make more runs of tier 0, and more merges of them.
    foldKeys :: !Int
  }
  deriving (Eq, Show)

-- | The policy of the indexer: four runs of a tier merge, the fresh runs
-- flush at half of the base, a part has 64 MiB, and a run of a fold 2^20
-- keys, which the folds of Bitcoin pass now and then. Measured on the
-- blocks of mainnet (@docs\/design\/wallet\/seen-set.md@, "The seen set"), a flush at half
-- of the base writes a third fewer bytes than at an eighth, in a fifth
-- to a quarter less time, for a peak on the drive 1% higher and the
-- same memory; a check then reads about as many runs. A policy holds for
-- one opening of a set: a set opened again under another policy goes on
-- under it.
defaultPolicy :: Policy
defaultPolicy = Policy {fanIn = 4, flushShare = 2, partBytes = 64 * 1024 * 1024, foldKeys = 1024 * 1024}

-- | One step of a merge: one file of a run, written from the files of
-- other runs.
data Step = Step
  { -- | the run that the step writes a file of
    output :: !Int,
    -- | its tier
    tier :: !Tier,
    -- | the name of the file that it writes
    name :: !FileName,
    -- | the runs that it reads
    inputs :: ![Run],
    -- | the fingerprints that the file may hold
    part :: !Part,
    -- | whether this step starts the merge, which then makes a new run
    starts :: !Bool,
    -- | whether this step ends the merge, which then drops its inputs
    ends :: !Bool
  }
  deriving (Eq, Show)

-- | The next step of a merge that is due, if any: a merge of one step
-- of 'fanIn' runs of a tier or more, smallest tier first; else the next
-- step of the merge of several steps that runs; else the first step of a flush
-- that is due, or of a merge of a tier too large for one part.
plan :: Policy -> SeenState -> Maybe Step
plan policy state = small <|> continued <|> started
  where
    width = state.width
    available run = run.number `notElem` busyRuns state
    bytesOf' = sum . map (runBytes width)
    tiers = sort (nub [t | Run {tier = Fresh t} <- state.runs])
    freshOf t = [run | run <- state.runs, run.tier == Fresh t, available run]
    due t = let runs = freshOf t in [runs | length runs >= policy.fanIn]
    small = listToMaybe [begin (Fresh (t + 1)) 0 runs | t <- tiers, let runs = inOneStep (freshOf t), length runs >= policy.fanIn]
    -- The runs of a tier that one step may merge: all of them, if they fit
    -- in a part, or the oldest that fit beside a merge of several steps
    inOneStep runs
      | bytesOf' runs <= policy.partBytes = runs
      | isNothing state.merging = []
      | otherwise = [run | (run, upTo) <- zip runs (drop 1 (scanl (+) 0 (map (runBytes width) runs))), upTo <= policy.partBytes]
    continued = do
      merging <- state.merging
      let runOf n = listToMaybe [run | run <- state.runs, run.number == n]
      output <- runOf merging.output
      inputs <- traverse runOf merging.inputs
      pure
        Step
          { output = merging.output,
            tier = output.tier,
            name = nameAt state.lineage state.nextFile,
            inputs,
            part = Part merging.bits merging.next,
            starts = False,
            ends = merging.next + 1 == 1 `shiftL` merging.bits
          }
    started = do
      guard (isNothing state.merging)
      flush <|> listToMaybe [begin (Fresh (t + 1)) (bitsFor runs) runs | t <- tiers, runs <- due t]
    flush = do
      let bases = [run | run <- state.runs, run.tier == Base]
          fresh = [run | run <- state.runs, run.tier /= Base, available run]
          freshBytes = bytesOf' fresh
      guard (all available bases && not (null fresh))
      guard (freshBytes > max (bytesOf' bases `div` policy.flushShare) policy.partBytes)
      pure (begin Base (bitsFor (bases <> fresh)) (bases <> fresh))
    -- The bits of the parts of a merge: parts of 'partBytes' at most,
    -- and no fewer than those of an input, so that no input file spans
    -- two parts but whole ones
    bitsFor runs =
      maximum (length (takeWhile (\b -> bytesOf' runs > policy.partBytes `shiftL` b) [0 .. widthBits width - 1]) : [file.part.bits | run <- runs, file <- run.files])
    begin tier bits runs =
      Step
        { output = state.nextRun,
          tier,
          name = nameAt state.lineage state.nextFile,
          inputs = runs,
          part = Part bits 0,
          starts = True,
          ends = bits == 0
        }

-- | The next step of a merge that is due ('plan'), then the steps after
-- it of the same merge, so many in all at most: none when no merge is
-- due, and one for a merge of one step. Each is the step that 'plan'
-- would give once the ones before it committed ('afterStep'), but for
-- its inputs, which may name files that those drop: files below its part,
-- which it does not read. So the steps may be written at once, from the
-- files of this state, and 'settleParts' commits them together.
planParts :: Int -> Policy -> SeenState -> [Step]
planParts most policy state = case plan policy state of
  Nothing -> []
  Just step -> step : takeWhile inside (map (after step) [1 .. most - 1])
  where
    after step i = step {name = nameAt state.lineage (state.nextFile + i), part = partOf step i, starts = False, ends = (partOf step i).index + 1 == partsOf step} :: Step
    partOf step i = Part step.part.bits (step.part.index + toInteger i)
    partsOf step = 1 `shiftL` step.part.bits
    inside step = step.part.index < partsOf step

-- | The runs that the merge of several steps that runs reads or writes:
-- none when no such merge runs.
busyRuns :: SeenState -> [Int]
busyRuns state = maybe [] (\merging -> merging.output : merging.inputs) state.merging

-- | The pile: the count of runs that the merge of several steps that
-- runs neither reads nor writes, every run when none runs. A check of a
-- key that the set does not hold reads one block of each run, so the
-- pile is what a check costs beside a long merge. Folds make it grow,
-- and the end of a merge of several steps by one, its output; a merge
-- of one step, or the start of a merge of several steps, makes it
-- smaller. The follower of wallet mode bounds it, when the merges fall
-- behind the folds ("Haskoin.Indexer.Wallet.Follow.SeenMerges"). Not the count of every
-- run: at the first step of a flush every fresh run is an input, and
-- stays one to the last step, so that count would pass any bound for
-- the whole flush.
pileOf :: SeenState -> Int
pileOf state = length [run | run <- state.runs, run.number `notElem` busyRuns state]

-- | The state after a step that wrote this file, or none when its part
-- holds no fingerprint, and the names of the files that it drops: every
-- input file when the step ends its merge, and otherwise the input files
-- whose range ends at or below the end of its part.
--
-- A merge also ends when its inputs have no file left above the parts
-- written: the parts after would be empty. A merge of one step leaves
-- the merge of several steps that runs beside it, if any, as it was: at
-- the same part, with the same inputs. A run with no file is kept only
-- as the output of the merge of several steps that the new state names,
-- whose first parts were empty: without it, that merge could never go
-- on, and 'decodeState' would refuse the manifest.
--
-- The step planned on the state and committed at once: 'reserve', then
-- 'settle'.
afterStep :: Step -> Maybe RunFile -> SeenState -> (SeenState, [FileName])
afterStep step written = settle step written . reserve step

-- | A state with the numbers of a step planned on it taken out of its
-- counters: the file of the step takes 'nextFile', and its run, when the
-- step starts a merge, 'nextRun'. The changes planned after it take later
-- numbers, so that folds may commit before the step ('settle'). Nothing
-- else changes.
reserve :: Step -> SeenState -> SeenState
reserve step state = state {nextFile = state.nextFile + 1, nextRun = if step.starts then state.nextRun + 1 else state.nextRun}

-- | 'afterStep' of a step whose numbers a state holds reserved already
-- ('reserve'), with the folds since its plan: the step's runs and merge
-- as 'afterStep' makes them, its new run at its place in the order of
-- the numbers, before the runs of those folds, and the counters as they
-- are. The caller checks first that only folds came since the plan
-- ('onlyFoldsSince'): the step names its inputs as the plan found them.
settle :: Step -> Maybe RunFile -> SeenState -> (SeenState, [FileName])
settle step written state = (state {runs, merging}, dropped)
  where
    inputNumbers = map (.number) step.inputs
    end = partHigh state.width step.part
    goes file = step.ends || partHigh state.width file.part <= end
    dropped = [file.name | run <- state.runs, run.number `elem` inputNumbers, file <- run.files, goes file]
    changed run
      | run.number `elem` inputNumbers = run {files = filter (not . goes) run.files}
      | run.number == step.output = run {files = run.files <> maybeToList written}
      | otherwise = run
    -- The runs of the folds since the plan have higher numbers than a new
    -- run of the step: it goes before them, so the runs stay in order
    newRun = [Run {number = step.output, tier = step.tier, files = maybeToList written} | step.starts]
    (lower, higher) = span (\run -> run.number < step.output) (map changed state.runs)
    everyRun = lower <> newRun <> higher
    inputsLeft = [run.number | run <- everyRun, run.number `elem` inputNumbers, not (null run.files)]
    -- The merge of several steps that runs after the step, if any
    merging
      -- A merge of one step: the merge beside it, if any, goes on
      | step.starts && step.ends = state.merging
      | step.ends || null inputsLeft = Nothing
      | step.starts = Just Merging {output = step.output, bits = step.part.bits, next = 1, inputs = inputsLeft}
      | otherwise = (\m -> m {next = m.next + 1, inputs = inputsLeft}) <$> state.merging
    writes run = Just run.number == fmap (.output) merging
    runs = filter (\run -> not (null run.files) || writes run) everyRun

-- | 'settle' of steps that were planned together ('planParts'), in their
-- order, each with the file that it wrote: the state after the last, and
-- the files that they drop. When the merge ends before the last, since
-- its inputs have no file left, the parts after are empty, and change
-- nothing.
settleParts :: [(Step, Maybe RunFile)] -> SeenState -> (SeenState, [FileName])
settleParts parts state = foldl' next (state, []) parts
  where
    next (now, dropped) (step, written) = (dropped <>) <$> settle step written now

-- | Whether a state is the state of the plan of a step, with its numbers
-- reserved ('reserve'), after folds alone: the same width, lineage and
-- merge of several steps; the runs of the plan first, as they were; after
-- them only runs of tier 0 of one file of the whole range, with numbers
-- and names that the counters gave since the plan; and counters not
-- below those of the plan. Only then may the step commit on the state
-- ('settle'): a step committed since, or a change of an input, would let
-- the step name files or keys that are gone, and a run of a fold under
-- the name of the step would be the name given twice.
onlyFoldsSince :: SeenState -> SeenState -> Bool
onlyFoldsSince planned current =
  current.width == planned.width
    && current.lineage == planned.lineage
    && current.merging == planned.merging
    && current.nextRun >= planned.nextRun
    && current.nextFile >= planned.nextFile
    && kept == planned.runs
    && all folded added
  where
    (kept, added) = splitAt (length planned.runs) current.runs
    givenNames = [nameAt planned.lineage n | n <- [planned.nextFile .. current.nextFile - 1]]
    folded run =
      run.tier == Fresh 0
        && run.number >= planned.nextRun
        && run.number < current.nextRun
        && case run.files of
          [file] -> file.part == wholeRange && file.name `elem` givenNames
          _ -> False

-- | Whether the file of a step that will never commit may be deleted
-- beside a state of the same set, given the state of its plan with its
-- numbers reserved ('reserve'): the state does not name the file, and
-- its next name is past the file's, in the same lineage, so that no
-- change from it gives that name again. A file that a state names, or
-- may name, can hold the keys of a committed run.
outOfReach :: SeenState -> Step -> SeenState -> Bool
outOfReach planned step state =
  state.lineage == planned.lineage
    && state.nextFile >= planned.nextFile
    && step.name `notElem` stateNames state
