{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The merges of the seen set beside the steps of the follower of wallet
-- mode ("Haskoin.Indexer.Wallet.Follow.SeenMerges"): what the thread of
-- the steps decides, and a follower that reads the blocks of
-- 'mergingChain' in the ranges of 'mergingRanges', with merges of every
-- kind, under each schedule of "Haskoin.Indexer.Wallet.Follow.FollowerRun".
--
-- A merge, a fold or a step, is told by the seen set of the store before
-- and after each commit: before, as the readers hold it; after, as the
-- manifest on the drive names it.
module Haskoin.Indexer.Wallet.Follow.SeenMergesSpec (spec) where

import Control.Concurrent (ThreadId, myThreadId, throwTo)
import Control.Exception (Exception (..), IOException, asyncExceptionFromException, asyncExceptionToException, throwIO, try)
import Control.Monad (forM_, join, unless, when)
import Data.ByteString qualified as BS
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isPrefixOf, isSuffixOf)
import Data.Maybe (catMaybes, fromMaybe, isJust, listToMaybe)
import Data.Set qualified as Set
import Haskoin.Indexer.Backoff (hang)
import Haskoin.Indexer.Files.Damage (DamagedFile (..))
import Haskoin.Indexer.Files.Manifest (fileNameText)
import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Wallet.Follow (closeFollower)
import Haskoin.Indexer.Wallet.Follow.Chain (Halt (..), committing, guarded, keptFileLasts)
import Haskoin.Indexer.Wallet.Follow.FollowerRun
import Haskoin.Indexer.Wallet.Follow.SeenMerges (Action (..), Facts (..), Moment (..), StepFileKept (..), decide)
import Haskoin.Indexer.Wallet.Follow.Steps (Context (..), Follower (..), Gate (..), currentState)
import Haskoin.Indexer.Wallet.Index
import Haskoin.Indexer.Wallet.MadeChain (Made (..), addressOfName, keyOfName)
import Haskoin.Indexer.Wallet.Rest.Block (CheckedBlock)
import Haskoin.Indexer.Wallet.Seen.Snapshot (seenAmong)
import Haskoin.Indexer.Wallet.Seen.State (Merging (..), Run (..), SeenState (..), Tier (..), emptyState, isFileName, stateNames)
import Haskoin.Indexer.Wallet.Seen.Writer (writerState)
import Haskoin.Indexer.Wallet.Store (StorePoint (..), storeHeight, storeSeen)
import Haskoin.Indexer.Wallet.Store.Manifest (StoreManifest (..), decodeStoreManifest, storeManifestPath)
import Haskoin.Indexer.Wallet.View (addressTxRefs)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Network.Data (Net (..))
import Haskoin.Store.Data (BlockRef (..), TxRef (..))
import Sediment.Verify (Damaged (..))
import System.Directory (createDirectory, listDirectory, removeDirectory, removeFile)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  describe "the decision of the thread of the steps" $ do
    describe "after a block below the top of its range" $ do
      it "commits the step in flight that has ended" $
        decide (AfterBlock False) none {inFlight = True, ended = True} `shouldBe` TakeStep
      it "goes on to the next block while the step in flight is written" $
        decide (AfterBlock False) none {inFlight = True, mergeIsDue = True} `shouldBe` Rest
      it "gives the next step to the worker, when a merge is due and no step is in flight" $
        decide (AfterBlock False) none {mergeIsDue = True} `shouldBe` GiveStep
      it "gives no step after a step was refused, until the next fold" $
        decide (AfterBlock False) none {mergeIsDue = True, refused = True} `shouldBe` Rest
    describe "when a fold is due" $ do
      it "folds beside the step in flight that has not ended" $
        decide (AfterBlock False) none {inFlight = True, foldIsDue = True} `shouldBe` Fold
      it "commits the step in flight that has ended first" $
        decide (AfterBlock False) none {inFlight = True, ended = True, foldIsDue = True} `shouldBe` TakeStep
      it "folds once no step is in flight, before any merge that is due" $
        decide (AfterBlock False) none {foldIsDue = True, mergeIsDue = True} `shouldBe` Fold
    describe "when the pile is over its bound" $ do
      it "waits for the step in flight, though it has not ended, and a fold is due" $
        map (\foldIsDue -> decide (AfterBlock False) none {inFlight = True, foldIsDue, overBound = True}) [False, True] `shouldBe` [TakeStep, TakeStep]
      it "runs the next step in line, after any block" $
        map (\lastOfRange -> decide (AfterBlock lastOfRange) none {mergeIsDue = True, overBound = True}) [False, True] `shouldBe` [StepInLine, StepInLine]
      it "runs no step after a step was refused, until the next fold" $
        decide (AfterBlock False) none {mergeIsDue = True, refused = True, overBound = True} `shouldBe` Rest
    describe "after the last block of a range" $
      it "gives no step to the worker" $
        decide (AfterBlock True) none {mergeIsDue = True} `shouldBe` Rest
    describe "when the read of a range ends" $ do
      it "waits for the step in flight, though it has not ended" $
        decide (RangeEnds False) none {inFlight = True} `shouldBe` TakeStep
      it "runs the steps that are due in line, level with the node's best block" $
        decide (RangeEnds True) none {mergeIsDue = True} `shouldBe` StepInLine
      it "leaves them to the next range, below the node's best block" $
        decide (RangeEnds False) none {mergeIsDue = True} `shouldBe` Rest
      it "leaves them to the next range, below the node's best block, also when the pile is over its bound" $
        decide (RangeEnds False) none {mergeIsDue = True, overBound = True} `shouldBe` Rest
      it "runs no step level with the node's best block after a step was refused, until the next fold" $
        decide (RangeEnds True) none {mergeIsDue = True, refused = True} `shouldBe` Rest
      it "runs no step level with the node's best block after a step was refused, also when the pile is over its bound" $
        decide (RangeEnds True) none {mergeIsDue = True, refused = True, overBound = True} `shouldBe` Rest
    describe "while a step is in flight" $
      it "gives no step to the worker and runs none in line, at any moment and with any facts: 256 cases" $
        -- 4 moments, and 2^6 = 64 combinations of the facts
        let cases = [(moment, facts) | moment <- [AfterBlock False, AfterBlock True, RangeEnds False, RangeEnds True], facts <- everyFacts]
         in (length cases, [(moment, facts) | (moment, facts) <- cases, facts.inFlight, decide moment facts `elem` [GiveStep, StepInLine]]) `shouldBe` (256, [])

  describe "a follower that reads 27 blocks in three ranges, with merges of the seen set beside its steps" $ do
    beforeAll (withFolderOf [] (mergingRun (\_ -> pure ()) mergingChain mergingRanges)) $ describe "in the order that the threads take, as in the program" $ do
      it "numbers its commits 1, 2, 3...: no fold starts from a wallet older than the commit of a step beside it" $ \run ->
        run.numbers `shouldBe` [1 .. length run.numbers]
      it "ends with the answers of the fixture, the key of every folded block seen, no merge due, and one base run" $ \run ->
        run.end `shouldBe` fixtureEnd
    -- The step in flight under the late and the held schedules is taken
    -- at the end of each range: the folds beside it make the next flush
    -- take the runs of tier 0 that a merge of tier 1 takes in the first.
    -- Under the last, two folds beside the flush leave 4 runs of tier 0
    -- of one block, more than the 3 blocks of a part: the oldest 3 merge
    -- in one step beside the flush, and no merge of tier 1 needs several
    forM_ [(Early, everyKind, 16), (Late, [OneStep, SeveralSteps Base], 14), (Held, [OneStep, SeveralSteps Base], 14), (Beside, [OneStep, SeveralSteps Base], 15)] $ \(schedule, kinds, commits) ->
      beforeAll (withFolderOf [] (\folder -> scheduled schedule >>= \gate -> mergingRun gate mergingChain mergingRanges folder)) $ describe (scheduleWords schedule) $ do
        it (kindsWords kinds) $ \run ->
          Set.fromList (map kindOf (catMaybes run.commits)) `shouldBe` Set.fromList kinds
        it ("numbers its " <> show commits <> " commits 1 to " <> show commits <> ": a commit starts from the wallet of the commit before") $ \run ->
          -- 7 folds, and 9, 7 or 8 steps of merges
          run.numbers `shouldBe` [1 .. commits]
        it "ends with the answers of the fixture, the key of every folded block seen, no merge due, and one base run" $ \run ->
          run.end `shouldBe` fixtureEnd

  describe "a follower that reads 30 blocks in two ranges, each step in flight taken after one fold beside it" $
    beforeAll (withFolderOf [] (\folder -> scheduled Beside >>= \gate -> mergingRun gate besideChain besideRanges folder)) $ do
      it "commits after a fold beside it a merge of one step, and the first, a middle and the last step of a flush of the base" $ \run ->
        Set.fromList [place | (Just (place, _), True) <- zip run.commits run.beside] `shouldBe` Set.fromList [Whole, First, Middle, Last]
      it "numbers its 15 commits 1 to 15: a commit starts from the wallet of the commit before" $ \run ->
        -- 7 folds and 8 steps of merges
        run.numbers `shouldBe` [1 .. 15]
      it "ends with the answers of the fixture, the key of every folded block seen, no merge due, and one base run" $ \run ->
        run.end `shouldBe` fixtureEnd

  -- The fold at block 8 makes the first flush due, whose first step the
  -- follower gives to the worker, in seen-0-4; block 10 then comes in the
  -- place of block 9, and the read of the range fails
  describe "a read of a range that fails while a step is in flight, then the next ranges" $
    forM_ [(Held, "with the whole file of the step", ["seen-0-4"]), (Late, "before the worker writes the step", [])] $ \(schedule, words', written) ->
      beforeAll (withFolderOf [] (failedRange schedule)) $ describe words' $ do
        it "has the file of the step whole, or not written, when the read fails" $ \run ->
          run.writtenInFailure `shouldBe` written
        it "fails, and leaves no file of the seen set that the state on the drive does not name" $ \run ->
          (run.failed, run.leftAtFailure) `shouldBe` (True, [])
        it "gives the next step the next file, seen-0-5, and never names seen-0-4" $ \run ->
          (concat (take 1 [added | (Just _, added) <- run.after]), "seen-0-4" `elem` concatMap snd run.after) `shouldBe` (["seen-0-5"], False)
        it "ends with the answers of the fixture, the key of every folded block seen, no merge due, and one base run" $ \run ->
          run.end `shouldBe` fixtureEnd

  -- The delete of the file of the step reads the manifest on the drive
  -- first, which a directory in its place makes fail
  describe "a read of a range that fails while a step is in flight, with a manifest on the drive that cannot be read" $
    beforeAll (withFolderOf [] keptInFailure) $ do
      it "stops the index with a halt that lasts, which says that the file of the step was kept, and why" $ \run ->
        run.halt
          `shouldBe` Left
            ( Lasting
                ( "The wallet index kept the file of a step of a merge of the seen set that never committed, since it could not delete it safely: "
                    <> (run.folder </> "manifest")
                    <> ": withBinaryFile: inappropriate type (is a directory). The index stops; its next start deletes the file if the manifest does not name it."
                )
            )
      it "keeps the file of the step, seen-0-4" $ \run ->
        run.kept `shouldBe` ["seen-0-4"]

  describe "a file of a step kept after a halt that lasts ended the read of the range" $
    it "stops the index with that halt, whose sentence says the first cause" $
      try @Halt (keptFileLasts (throwIO (StepFileKept "seen-0-4 may be named by the manifest on the drive" (Just (toException firstHalt)))) :: IO ())
        `shouldReturn` Left firstHalt

  describe "a follower stopped while the worker writes a step, then started again" $
    forM_ [(Early, Readable), (Late, Readable), (Early, Unreadable)] $ \(schedule, manifest) -> forM_ stopsOfWorker $ \(words', at, holds, atStop) ->
      beforeAll (withFolderOf [] (stoppedWorker schedule manifest at)) $ describe (scheduleWords schedule <> ", stopped " <> words' <> manifestWords manifest) $ do
        it "stops, through the cancel of the worker, and does not take the stop for a failure to try again" $ \run ->
          run.stopped `shouldBe` True
        it holds $ \run ->
          run.atStop `shouldBe` atStop
        case manifest of
          Readable ->
            it "leaves no file of the seen set that its state does not name: the file of a step never taken is deleted" $ \run ->
              run.left `shouldBe` []
          Unreadable ->
            it "keeps the files of the seen set that no state names at the stop: the delete could not read the manifest" $ \run ->
              run.left `shouldBe` atStop
        it "finds no such file once started again" $ \run ->
          run.leftAtStart `shouldBe` []
        it "ends, once it read the rest of the blocks, as a follower that never stopped" $ \run ->
          run.end `shouldBe` fixtureEnd

  describe "a step that the worker finds refused" $ beforeAll (withFolderOf [] (refusedRun 32)) $ do
    it "is logged once, with the sentence of a merge that runs again at the next fold" $ \run ->
      run.logs `shouldBe` [refusalLine]
    -- The refused step is the second and last of a flush of the runs of
    -- the folds of blocks 0 to 5: the first compares the files with their
    -- checksums. The fold of blocks 6 to 11 writes 3 runs, whose small
    -- merge goes before the next step of the flush
    it "runs again after the next fold: the next three commits are a fold, the merge of its 3 runs, then the last step of the flush of the base" $ \run ->
      take 3 run.afterRefusal `shouldBe` [Nothing, Just (Whole, Fresh 1), Just (Last, Base)]
    it "does not stop the follower, which ends as a follower whose steps were never refused" $ \run ->
      run.end `shouldBe` fixtureEnd

  -- With a bound of 0, the pile is over it from the second fold on: the
  -- first merge, due after that fold, runs in line
  forM_ [("the worker", BeforeTheWorker, 32), ("a step in line while the pile is over its bound", AtTheSecondFold, 0)] $ \(who, at, bound) ->
    describe ("a first step of a merge whose inputs " <> who <> " finds damaged") $ beforeAll (withFolderOf [] (damagedRun at bound)) $ do
      it "ends the follower with DamagedFile, which names one of them" $ \run ->
        fmap (`elem` run.emptied) run.damaged `shouldBe` Just True
      it "commits no step: the seen set on the drive is the one before" $ \run ->
        run.sameSeen `shouldBe` True

  describe "a step whose write throws" $
    it "stops the index with a halt that lasts, which says that a write of the wallet index failed" $
      withFolderOf [] $ \folder -> do
        halt <- throwingRun folder
        halt `shouldSatisfy` \case
          Left (Lasting sentence) -> "A write of the wallet index failed: " `isPrefixOf` sentence && " The index stops; its next start goes on from its files." `isSuffixOf` sentence
          _ -> False

  describe "a worker that ends before it puts the result of its step" $ do
    it "stops the index with a halt that lasts, which says that the writer of the merges of the seen set ended" $ withFolderOf [] $ \folder ->
      endedRun beforeWrite folder `shouldReturn` Left (Lasting "A write of the wallet index failed: user error (The writer of the merges of the seen set ended: user error (A gate of the spec ends the worker.)) The index stops; its next start goes on from its files.")
    it "leaves no file of the seen set that the state on the drive does not name, when it ends once the file of its step is whole" $ withFolderOf [] $ \folder -> do
      _ <- endedRun afterWrite folder
      unnamedFiles folder `shouldReturn` []

  describe "the bound on the pile of the seen set, under the late schedule" $ do
    describe "of 2" $ beforeAll (withFolderOf [] (boundedRun 2)) $ do
      it "leaves 2 runs in the pile or fewer at each step that the follower gives to the worker" $ \run ->
        (null run.piles, filter (> 2) run.piles) `shouldBe` (False, [])
      it "ends with the answers of the fixture, the key of every folded block seen, no merge due, and one base run" $ \run ->
        run.end `shouldBe` fixtureEnd
    it "of 32 lets the follower give steps to the worker with more than 2 runs in the pile" $ withFolderOf [] $ \folder ->
      any (> 2) . (.piles) <$> boundedRun 32 folder `shouldReturn` True

-- | Facts that are all false.
none :: Facts
none = Facts {inFlight = False, ended = False, foldIsDue = False, mergeIsDue = False, refused = False, overBound = False}

-- | Every combination of the facts: 2^6 = 64.
everyFacts :: [Facts]
everyFacts =
  [ Facts {inFlight, ended, foldIsDue, mergeIsDue, refused, overBound}
  | inFlight <- [False, True],
    ended <- [False, True],
    foldIsDue <- [False, True],
    mergeIsDue <- [False, True],
    refused <- [False, True],
    overBound <- [False, True]
  ]

-- | The words of a schedule in the name of a case.
scheduleWords :: Schedule -> String
scheduleWords = \case
  Early -> "taking each step as soon as it gives it"
  Late -> "letting the worker write a step only when it waits for it"
  Held -> "letting the worker write each step at once, and put it only when it waits for it"
  Beside -> "letting the worker write each step at once, and put it once a fold committed beside it"

-- | Every kind of step of a merge of the fixture.
everyKind :: [StepKind]
everyKind = [OneStep, SeveralSteps (Fresh 1), SeveralSteps Base]

-- | The words of the kinds of step of a read.
kindsWords :: [StepKind] -> String
kindsWords kinds
  | kinds == everyKind = "commits merges of one step, a merge of several steps of tier 1, and flushes of the base in several steps"
  | otherwise = "commits merges of one step, and flushes of the base in several steps"

-- * What a read of the fixture shows

-- | A step of a merge that a commit made, by its tier when it is one of
-- several.
data StepKind = OneStep | SeveralSteps Tier
  deriving (Eq, Ord, Show)

-- | Where a step is in its merge: a merge of one step, or the first, a
-- middle or the last step of a merge of several.
data Place = Whole | First | Middle | Last
  deriving (Eq, Ord, Show)

-- | The kind of a step, from its place and the tier of the run that its
-- merge writes.
kindOf :: (Place, Tier) -> StepKind
kindOf (Whole, _) = OneStep
kindOf (_, tier) = SeveralSteps tier

-- | The step of a merge that a commit made, from the seen set on the
-- drive before and after: its place, and the tier of the run that its
-- merge writes; 'Nothing' for a fold, which adds runs of tier 0. A run
-- is new when the state before has no run of its number: a step that
-- commits after a fold has a lower number than the fold's runs.
stepOf :: SeenState -> SeenState -> Maybe (Place, Tier)
stepOf earlier later
  | any (\run -> run.tier == Fresh 0) new = Nothing
  | Just merging <- later.merging, merging.output `elem` map (.number) new = (First,) <$> tierOf merging.output
  | Just merging <- earlier.merging, later.merging /= earlier.merging = (if isJust later.merging then Middle else Last,) <$> tierOf merging.output
  | otherwise = (Whole,) <$> listToMaybe (map (.tier) new)
  where
    new = [run | run <- later.runs, run.number `notElem` map (.number) earlier.runs]
    tierOf number = listToMaybe [run.tier | run <- earlier.runs <> later.runs, run.number == number]

-- | How a read ends: the blocks of w0 and w1 in the answers, the keys of
-- the folded blocks that the seen set lacks, whether a merge is due, and
-- the count of base runs.
data End = End
  { w0 :: Either String [BlockRef],
    w1 :: Either String [BlockRef],
    unseen :: Either String Int,
    mergeDue :: Bool,
    baseRuns :: Int
  }
  deriving (Eq, Show)

-- | The end of a read of the whole fixture: w0 paid in block 0 and w1 in
-- block 25, each by the first transaction, its coinbase; every folded
-- key seen; at rest, no merge is due, and a merge of several steps of the
-- base that never ended would leave two base runs.
fixtureEnd :: End
fixtureEnd = End {w0 = Right [BlockRef 0 0], w1 = Right [BlockRef 25 0], unseen = Right 0, mergeDue = False, baseRuns = 1}

-- | How the read of a follower ends.
endOf :: Context 'BtcRegTest -> IO End
endOf followed = do
  follower <- currentState followed
  let wallet = follower.wallet
      kinds = addressKinds btcRegTest
      payees = [keyOfName kinds name | name <- "w0" : ["x" <> show h | h <- [1 .. 24 :: Int]] <> ["w1", "x26"]]
      folded = take (storeHeight (walletStore wallet) + 1) payees
      refsOf name = fmap (map (.block)) <$> addressTxRefs wallet (addressOfName btcRegTest name)
  w0 <- refsOf "w0"
  w1 <- refsOf "w1"
  seen <- seenAmong (walletSeen wallet) folded
  let state = writerState (storeSeen (walletStore wallet))
  pure End {w0, w1, unseen = (\found -> length folded - length found) <$> seen, mergeDue = walletMergeDue wallet, baseRuns = length [run | run <- state.runs, run.tier == Base]}

-- | The manifest of the store of a folder, as the drive holds it.
driveManifest :: FilePath -> IO StoreManifest
driveManifest folder = BS.readFile (storeManifestPath folder) >>= either fail pure . decodeStoreManifest

-- | The files of the seen set in a folder that the manifest on the drive
-- does not name.
unnamedFiles :: FilePath -> IO [String]
unnamedFiles folder = do
  named <- Set.fromList . map fileNameText . stateNames . (.seen) <$> driveManifest folder
  filter (\name -> isFileName name && Set.notMember name named) <$> listDirectory folder

-- | A commit of the store, as the drive shows it: its number, the step
-- of a merge that it made, if any, whether a fold committed beside that
-- step, and the files of the seen set that it names first.
data Noted = Noted
  { number :: Int,
    step :: Maybe (Place, Tier),
    beside :: Bool,
    added :: [String]
  }

-- | What 'noteCommits' keeps: the seen set of the drive at the last
-- commit, whether a fold committed beside the step in flight since, and
-- the commits so far, the newest first.
data Notes = Notes
  { previous :: IORef (Maybe SeenState),
    folded :: IORef Bool,
    noted :: IORef [Noted]
  }

-- | Empty notes.
newNotes :: IO Notes
newNotes = Notes <$> newIORef Nothing <*> newIORef False <*> newIORef []

-- | A gate that notes a fold beside the step in flight, then runs a gate.
notingFolds :: Notes -> (Gate -> IO ()) -> Gate -> IO ()
notingFolds notes gate = \case
  FoldBeside ended -> writeIORef notes.folded True >> gate (FoldBeside ended)
  other -> gate other

-- | A point that notes each commit of the store, from the manifest on the
-- drive before and after it.
noteCommits :: FilePath -> Notes -> Point -> IO ()
noteCommits folder notes = \case
  StoreAt Committed -> do
    later <- (.seen) <$> driveManifest folder
    earlier <- fromMaybe (emptyState later.width) <$> readIORef notes.previous
    number <- (.commit) <$> driveManifest folder
    let step = stepOf earlier later
        names = map fileNameText . stateNames
    beside <- if isJust step then readIORef notes.folded <* writeIORef notes.folded False else pure False
    writeIORef notes.previous (Just later)
    modifyIORef' notes.noted (Noted {number, step, beside, added = filter (`notElem` names earlier) (names later)} :)
  _ -> pure ()

-- | The commits that notes hold, in order.
notedCommits :: Notes -> IO [Noted]
notedCommits notes = reverse <$> readIORef notes.noted

-- | A follower with 'mergingSettings' in a folder, on the blocks of
-- 'besideChain', with a gate and a point, given the context once it
-- exists, and an action that logs a line.
mergingFollower ::
  FilePath ->
  (Gate -> IO ()) ->
  (String -> IO ()) ->
  (IORef (Maybe (Context 'BtcRegTest)) -> Point -> IO ()) ->
  IO (Context 'BtcRegTest)
mergingFollower = boundedFollower mergingSettings.pileBound

-- | 'mergingFollower' with a bound on the pile of the seen set.
boundedFollower ::
  Int ->
  FilePath ->
  (Gate -> IO ()) ->
  (String -> IO ()) ->
  (IORef (Maybe (Context 'BtcRegTest)) -> Point -> IO ()) ->
  IO (Context 'BtcRegTest)
boundedFollower bound folder gate logLine point = do
  current <- newIORef Nothing
  followed <- followerWith mergingSettings {pileBound = bound} gate logLine folder noLookups (point current) (madeSource besideChain)
  writeIORef current (Just followed)
  pure followed

-- | Reads the whole fixture in its ranges.
readsFixture :: Context 'BtcRegTest -> IO ()
readsFixture followed = mapM_ (readsUpTo followed mergingChain) mergingRanges

-- | What a read of the fixture under a schedule shows.
data MergingRun = MergingRun
  { -- | the step of a merge that each commit made, in order
    commits :: [Maybe (Place, Tier)],
    -- | whether a fold committed beside the step of each commit
    beside :: [Bool],
    -- | the number of each commit, in order
    numbers :: [Int],
    end :: End
  }

-- | The blocks of a chain read with a gate, in ranges up to the node's
-- best block at heights.
mergingRun :: (Gate -> IO ()) -> [Made] -> [Int] -> FilePath -> IO MergingRun
mergingRun gate chain ranges folder = do
  notes <- newNotes
  followed <- mergingFollower folder (notingFolds notes gate) (\_ -> pure ()) (\_ -> noteCommits folder notes)
  mapM_ (readsUpTo followed chain) ranges
  end <- endOf followed
  closeFollower followed.readers
  done <- notedCommits notes
  pure MergingRun {commits = map (.step) done, beside = map (.beside) done, numbers = map (.number) done, end}

-- | What a read of the fixture shows whose second range fails while a
-- step is in flight.
data FailedRange = FailedRange
  { failed :: Bool,
    -- | the files of the seen set that the manifest on the drive does not
    -- name, after the failure
    leftAtFailure :: [String],
    -- | the files of the seen set that the manifest on the drive does not
    -- name, once the worker wrote a step in the range that fails
    writtenInFailure :: [String],
    -- | the step of each commit after the failure, and the files that it
    -- names first
    after :: [(Maybe (Place, Tier), [String])],
    end :: End
  }

-- | The fixture read under a schedule up to block 5; then blocks 6 to 8,
-- with the node at 10, and block 10 in the place of block 9, which does
-- not connect; then the ranges up to 10 and 26 in the same follower.
failedRange :: Schedule -> FilePath -> IO FailedRange
failedRange schedule folder = do
  notes <- newNotes
  gate <- scheduled schedule
  gateOf <- newIORef gate
  followed <- mergingFollower folder (\at -> readIORef gateOf >>= \now -> now at) (\_ -> pure ()) (\_ -> noteCommits folder notes)
  readsUpTo followed mergingChain 5
  readBefore <- length <$> notedCommits notes
  failing <- newIORef False
  written <- newIORef []
  -- The gate of the schedule, which notes the files of a write of the
  -- worker in the range that fails
  let noted = \case
        AfterWrite -> readIORef failing >>= \now -> when now (unnamedFiles folder >>= writeIORef written)
        _ -> pure ()
  writeIORef gateOf (\at -> noted at >> gate at)
  writeIORef failing True
  failure <- try @IOException (readsTo followed 10 failingBlocks)
  writeIORef failing False
  leftAtFailure <- unnamedFiles folder
  mapM_ (readsUpTo followed mergingChain) [10, 26]
  end <- endOf followed
  closeFollower followed.readers
  done <- drop readBefore <$> notedCommits notes
  writtenInFailure <- readIORef written
  pure FailedRange {failed = either (const True) (const False) failure, leftAtFailure, writtenInFailure, after = [(one.step, one.added) | one <- done], end}

-- | Blocks 6 to 8, then block 10 in the place of block 9, which does not
-- connect: a range that fails once the fold at block 8 gave a step to
-- the worker.
failingBlocks :: [CheckedBlock]
failingBlocks = [one.checked | one <- take 3 (drop 6 mergingChain) <> take 1 (drop 10 mergingChain)]

-- | What a range that fails with a step in flight shows, when the
-- follower cannot read the manifest on the drive to delete the file of
-- the step.
data KeptRun = KeptRun
  { folder :: FilePath,
    -- | how the read of the range ends, as the follower of the program
    -- reads it ('keptFileLasts')
    halt :: Either Halt (),
    -- | the files of the seen set that the manifest on the drive does not
    -- name, after the read, once the manifest can be read again
    kept :: [String]
  }

-- | The fixture read under the held schedule up to block 5; then the
-- blocks of 'failingBlocks', the manifest made unreadable once the worker
-- wrote the file of the step, before the read fails.
keptInFailure :: FilePath -> IO KeptRun
keptInFailure folder = do
  gate <- scheduled Held
  gateOf <- newIORef gate
  followed <- mergingFollower folder (\at -> readIORef gateOf >>= \now -> now at) (\_ -> pure ()) (\_ _ -> pure ())
  readsUpTo followed mergingChain 5
  giveBack <- newIORef (pure ())
  writeIORef gateOf $ \case
    AfterWrite -> unreadableManifest folder >>= writeIORef giveBack >> gate AfterWrite
    other -> gate other
  halt <- try (keptFileLasts (readsTo followed 10 failingBlocks))
  join (readIORef giveBack)
  kept <- unnamedFiles folder
  closeFollower followed.readers
  pure KeptRun {folder, halt, kept}

-- | Puts a directory in the place of the manifest of the store of a
-- folder, which a read then refuses, whoever runs the spec; gives the
-- action that puts the manifest back.
unreadableManifest :: FilePath -> IO (IO ())
unreadableManifest folder = do
  let path = storeManifestPath folder
  bytes <- BS.readFile path
  removeFile path
  createDirectory path
  pure (removeDirectory path >> BS.writeFile path bytes)

-- | A halt that lasts which ended the read of a range: the failure of a
-- write.
firstHalt :: Halt
firstHalt = Lasting "A write of the wallet index failed: the drive is full. The index stops; its next start goes on from its files."

-- * A stop of the worker

-- | A stop of the follower, thrown to the thread of the steps from the
-- worker: asynchronous, as a stop of the program.
data GateStop = GateStop
  deriving (Show)

instance Exception GateStop where
  toException = asyncExceptionToException
  fromException = asyncExceptionFromException

-- | The places of a stop in the worker, with the files that no state
-- names at the stop: before it writes the first step that it is given,
-- and once that file is whole. The folds of blocks 0 to 2 and 3 to 5
-- wrote files 0 to 3, two runs of 2 keys at most each: the step takes
-- file 4.
stopsOfWorker :: [(String, Gate -> Bool, String, [String])]
stopsOfWorker =
  [ ("before it writes", beforeWrite, "has no file of the seen set that its state does not name at the stop", []),
    ("once the file of the step is whole", afterWrite, "has the whole file of the step at the stop, which no state names", ["seen-0-4"])
  ]

-- | Throws a stop to a thread the first time, then waits to be cancelled.
stopOnce :: IORef Bool -> ThreadId -> IO ()
stopOnce stopped steps = do
  already <- atomicModifyIORef' stopped (True,)
  unless already $ do
    throwTo steps GateStop
    within "the cancel of the worker after the stop" hang

-- | What a follower stopped in its worker, then started again, shows.
data StoppedWorker = StoppedWorker
  { stopped :: Bool,
    -- | the files of the seen set that no state names, at the stop
    atStop :: [String],
    -- | the same, after the stop
    left :: [String],
    -- | the same, once started again
    leftAtStart :: [String],
    end :: End
  }

-- | Whether the follower can read the manifest on the drive when it
-- deletes the file of a step whose result it never took.
data Manifest = Readable | Unreadable

-- | The words of a manifest in the name of a case.
manifestWords :: Manifest -> String
manifestWords = \case
  Readable -> ""
  Unreadable -> ", with a manifest on the drive that cannot be read then"

-- | The fixture read under a schedule, stopped once at a gate of the
-- worker, with the manifest unreadable from the stop to the end of the
-- read, or not; then a start in the folder, which reads the rest of the
-- blocks in one range. The stop is taken as the follower of the program
-- takes the end of a read ('guarded'): only a stop goes out of it.
stoppedWorker :: Schedule -> Manifest -> (Gate -> Bool) -> FilePath -> IO StoppedWorker
stoppedWorker schedule manifest at folder = do
  steps <- myThreadId
  holds <- scheduled schedule
  stops <- newIORef False
  atStop <- newIORef []
  giveBack <- newIORef (pure ())
  let stop = do
        already <- readIORef stops
        unless already $ do
          unnamedFiles folder >>= writeIORef atStop
          case manifest of
            Readable -> pure ()
            Unreadable -> unreadableManifest folder >>= writeIORef giveBack
        stopOnce stops steps
  followed <- mergingFollower folder (\gate -> holds gate >> when (at gate) stop) (\_ -> pure ()) (\_ _ -> pure ())
  result <- try (guarded (readsFixture followed))
  join (readIORef giveBack)
  closeFollower followed.readers
  left <- unnamedFiles folder
  again <- mergingFollower folder (\_ -> pure ()) (\_ -> pure ()) (\_ _ -> pure ())
  leftAtStart <- unnamedFiles folder
  readsUpTo again mergingChain 26
  end <- endOf again
  closeFollower again.readers
  atStop' <- readIORef atStop
  pure StoppedWorker {stopped = either (\GateStop -> True) (const False) result, atStop = atStop', left, leftAtStart, end}

-- * A step refused, a step that throws

-- | The paths of the files that the seen set on the drive names.
seenPaths :: FilePath -> IO [FilePath]
seenPaths folder = map ((folder </>) . fileNameText) . stateNames . (.seen) <$> driveManifest folder

-- | Empties the files that the seen set on the drive names, and gives
-- their bytes.
emptySeenFiles :: FilePath -> IO [(FilePath, BS.ByteString)]
emptySeenFiles folder = do
  kept <- seenPaths folder >>= mapM (\path -> (path,) <$> BS.readFile path)
  forM_ kept (\(path, _) -> BS.writeFile path BS.empty)
  pure kept

-- | Where a read of the fixture empties the files of the seen set, once.
data Emptied
  = -- | before the worker writes the first step of a merge, which finds
    -- its inputs damaged
    BeforeTheWorker
  | -- | at the commit of the second fold, of blocks 3 to 5, after which
    -- the first merge is due: for a step that runs in line
    AtTheSecondFold
  deriving (Eq)

-- | What a read of the fixture with a step refused shows.
data RefusedRun = RefusedRun
  { logs :: [String],
    -- | the step of a merge that each commit after the refusal made
    afterRefusal :: [Maybe (Place, Tier)],
    end :: End
  }

-- | The fixture read under the early schedule, with a bound on the pile
-- of the seen set. The files of the seen set are emptied before the
-- worker writes the second step of the first merge: that step, which
-- compares no checksum, finds an input cut short, and is refused. They
-- get their bytes back at the next point of a write of the store after
-- the refusal, the first of the next fold.
refusedRun :: Int -> FilePath -> IO RefusedRun
refusedRun bound folder = do
  holds <- scheduled Early
  emptied <- newIORef Nothing
  writes <- newIORef (0 :: Int)
  refusedAt <- newIORef Nothing
  notes <- newNotes
  logs <- newIORef []
  let gate = \case
        BeforeWrite -> do
          count <- atomicModifyIORef' writes (\n -> (n + 1, n + 1))
          already <- isJust <$> readIORef emptied
          when (count == 2 && not already) (emptySeenFiles folder >>= writeIORef emptied . Just)
        other -> holds other
      giveBack =
        readIORef emptied >>= \case
          Just kept@(_ : _) -> forM_ kept (uncurry BS.writeFile) >> writeIORef emptied (Just [])
          _ -> pure ()
      point _ = \case
        StoreAt storePoint -> do
          refused' <- readIORef refusedAt
          when (refused' /= Nothing) giveBack
          noteCommits folder notes (StoreAt storePoint)
        _ -> pure ()
      logLine line = modifyIORef' logs (line :) >> (length <$> readIORef notes.noted) >>= writeIORef refusedAt . Just
  followed <- boundedFollower bound folder gate logLine point
  -- A follower that runs a refused step again, and logs it again, never
  -- ends its read
  within "the follower to read the fixture with a step refused" (readsFixture followed)
  end <- endOf followed
  closeFollower followed.readers
  done <- map (.step) <$> notedCommits notes
  refusal <- readIORef refusedAt
  RefusedRun <$> (reverse <$> readIORef logs) <*> pure (maybe [] (`drop` done) refusal) <*> pure end

-- | What the follower logs for the step of 'refusedRun'.
refusalLine :: String
refusalLine = "A merge of the seen set failed, and runs again at the next fold: a file of the seen set ends before its blocks"

-- | What a read of the fixture with damaged inputs of a merge shows.
data DamagedRun = DamagedRun
  { -- | the files that were emptied
    emptied :: [FilePath],
    -- | the file that the exception that ended the follower names
    damaged :: Maybe FilePath,
    -- | whether the seen set of the manifest on the drive at the end is
    -- the one when the files were emptied
    sameSeen :: Bool
  }

-- | The fixture read under the early schedule, with a bound on the pile
-- of the seen set, whose files are emptied where it says: the first
-- step of the next merge finds that none of its inputs has its checksum,
-- and throws 'DamagedFile', which ends the follower as the program.
damagedRun :: Emptied -> Int -> FilePath -> IO DamagedRun
damagedRun at bound folder = do
  holds <- scheduled Early
  emptied <- newIORef Nothing
  notes <- newNotes
  let empty =
        readIORef emptied >>= \case
          Nothing -> do
            seen <- (.seen) <$> driveManifest folder
            kept <- emptySeenFiles folder
            writeIORef emptied (Just (map fst kept, seen))
          Just _ -> pure ()
      gate = \case
        BeforeWrite | at == BeforeTheWorker -> empty
        other -> holds other
      point _ = \case
        StoreAt storePoint -> do
          noteCommits folder notes (StoreAt storePoint)
          commits <- length <$> readIORef notes.noted
          when (at == AtTheSecondFold && storePoint == Committed && commits == 2) empty
        _ -> pure ()
  followed <- boundedFollower bound folder gate (\_ -> pure ()) point
  ended <- within "the follower to end on a damaged file" (try (committing (Right <$> readsFixture followed)))
  closeFollower followed.readers
  (paths, seen) <- readIORef emptied >>= maybe (fail "no file of the seen set was emptied") pure
  later <- (.seen) <$> driveManifest folder
  pure
    DamagedRun
      { emptied = paths,
        damaged = either (\(DamagedFile found) -> Just found.file) (const Nothing) ended,
        sameSeen = later == seen
      }

-- | Before the worker writes its first step, the files of the seen set
-- are deleted, and its write throws. The halt.
throwingRun :: FilePath -> IO (Either Halt ())
throwingRun folder = do
  deleted <- newIORef False
  haltOf beforeWrite folder $ do
    already <- atomicModifyIORef' deleted (True,)
    unless already (seenPaths folder >>= mapM_ removeFile)

-- | The worker ends at its first step, at a gate before or after its
-- write, by an exception of the gate: neither a stop nor a result. The
-- halt.
endedRun :: (Gate -> Bool) -> FilePath -> IO (Either Halt ())
endedRun at folder = haltOf at folder (throwIO (userError "A gate of the spec ends the worker."))

-- | The gates of the worker before and after its write.
beforeWrite, afterWrite :: Gate -> Bool
beforeWrite = \case BeforeWrite -> True; _ -> False
afterWrite = \case AfterWrite -> True; _ -> False

-- | The halt of the fixture read under the early schedule, as the
-- follower of the program runs a range, given what the worker does at a
-- gate of each step.
haltOf :: (Gate -> Bool) -> FilePath -> IO () -> IO (Either Halt ())
haltOf at folder action = do
  holds <- scheduled Early
  let gate other = if at other then action else holds other
  followed <- mergingFollower folder gate (\_ -> pure ()) (\_ _ -> pure ())
  halt <- within "the follower to stop with a halt" (try (committing (Right <$> readsFixture followed)))
  closeFollower followed.readers
  pure halt

-- * The bound

-- | What a read of the fixture with a bound on the pile shows.
data BoundedRun = BoundedRun
  { -- | the pile of the seen set at each step that the follower gives to
    -- the worker
    piles :: [Int],
    end :: End
  }

-- | The fixture read under the late schedule with a bound on the pile.
boundedRun :: Int -> FilePath -> IO BoundedRun
boundedRun bound folder = do
  holds <- scheduled Late
  current <- newIORef Nothing
  piles <- newIORef []
  let gate = \case
        StepGiven ended -> do
          readIORef current >>= mapM_ (\followed -> currentState followed >>= \follower -> modifyIORef' piles (walletPile follower.wallet :))
          holds (StepGiven ended)
        other -> holds other
  followed <- boundedFollower bound folder gate (\_ -> pure ()) (\_ _ -> pure ())
  writeIORef current (Just followed)
  readsFixture followed
  end <- endOf followed
  closeFollower followed.readers
  BoundedRun <$> (reverse <$> readIORef piles) <*> pure end
