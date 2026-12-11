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

import Control.Concurrent (ThreadId, myThreadId, threadDelay, throwTo)
import Control.Exception (Exception (..), asyncExceptionFromException, asyncExceptionToException, throwIO, try)
import Control.Monad (forM_, forever, unless, when)
import Data.ByteString qualified as BS
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isPrefixOf, isSuffixOf)
import Data.Maybe (catMaybes)
import Data.Set qualified as Set
import Haskoin.Indexer.Files.Manifest (fileNameText)
import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Wallet.Follow (closeFollower)
import Haskoin.Indexer.Wallet.Follow.Chain (Halt (..), committing)
import Haskoin.Indexer.Wallet.Follow.FollowerRun
import Haskoin.Indexer.Wallet.Follow.SeenMerges (Action (..), Facts (..), Moment (..), decide)
import Haskoin.Indexer.Wallet.Follow.Steps (Context (..), Follower (..), Gate (..), currentState)
import Haskoin.Indexer.Wallet.Index
import Haskoin.Indexer.Wallet.MadeChain (addressOfName, keyOfName)
import Haskoin.Indexer.Wallet.Seen.Snapshot (seenAmong)
import Haskoin.Indexer.Wallet.Seen.State (Merging (..), Run (..), SeenState (..), Tier (..), isFileName, stateNames)
import Haskoin.Indexer.Wallet.Seen.Writer (writerState)
import Haskoin.Indexer.Wallet.Store (StorePoint (..), storeHeight, storeSeen)
import Haskoin.Indexer.Wallet.Store.Manifest (StoreManifest (..), decodeStoreManifest, storeManifestPath)
import Haskoin.Indexer.Wallet.View (addressTxRefs)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Store.Data (BlockRef (..), TxRef (..))
import System.Directory (listDirectory, removeFile)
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
      it "waits for the step in flight first, though it has not ended" $
        decide (AfterBlock False) none {inFlight = True, foldIsDue = True} `shouldBe` TakeStep
      it "folds once no step is in flight, before any merge that is due" $
        decide (AfterBlock False) none {foldIsDue = True, mergeIsDue = True} `shouldBe` Fold
    describe "when the pile is over its bound" $ do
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

  describe "a follower that reads 27 blocks in three ranges, with merges of the seen set beside its steps" $ do
    beforeAll (withFolderOf [] (mergingRun (\_ -> pure ()))) $ describe "in the order that the threads take, as in the program" $ do
      it "numbers its commits 1, 2, 3...: no fold starts from a wallet older than the commit of a step beside it" $ \run ->
        run.numbers `shouldBe` [1 .. length run.numbers]
      it "ends with the answers of the fixture, the key of every folded block seen, no merge due, and one base run" $ \run ->
        run.end `shouldBe` fixtureEnd
    forM_ [Early, Late, Held] $ \schedule -> beforeAll (withFolderOf [] (\folder -> scheduled schedule >>= (`mergingRun` folder))) $ describe (scheduleWords schedule) $ do
      it "commits merges of one step, a merge of several steps of tier 1, and flushes of the base in several steps" $ \run ->
        Set.fromList (catMaybes run.commits) `shouldBe` Set.fromList [OneStep, SeveralSteps (Fresh 1), SeveralSteps Base]
      it "numbers its 16 commits 1 to 16: no fold starts from a wallet older than the commit of a step beside it" $ \run ->
        -- 7 folds and 9 steps of merges
        run.numbers `shouldBe` [1 .. 16]
      it "ends with the answers of the fixture, the key of every folded block seen, no merge due, and one base run" $ \run ->
        run.end `shouldBe` fixtureEnd

  describe "a follower stopped while the worker writes a step, then started again" $
    forM_ [Early, Late] $ \schedule -> forM_ stopsOfWorker $ \(words', at, leaves, left) ->
      beforeAll (withFolderOf [] (stoppedWorker schedule at)) $ describe (scheduleWords schedule <> ", stopped " <> words') $ do
        it "stops, through the cancel of the worker" $ \run ->
          run.stopped `shouldBe` True
        it leaves $ \run ->
          run.left `shouldBe` left
        it "finds no such file once started again" $ \run ->
          run.leftAtStart `shouldBe` []
        it "ends, once it read the rest of the blocks, as a follower that never stopped" $ \run ->
          run.end `shouldBe` fixtureEnd

  describe "a step that the worker finds refused" $ beforeAll (withFolderOf [] (refusedRun BeforeTheWorker 32)) $ do
    it "is logged once, with the sentence of a merge that runs again at the next fold" $ \run ->
      run.logs `shouldBe` ["A merge of the seen set failed, and runs again at the next fold: a file of the seen set ends before its blocks"]
    -- The refused step is the first of a flush of the runs of the folds
    -- of blocks 0 to 5; after the fold of blocks 6 to 11, the flush is
    -- still the merge that is due
    it "runs again after the next fold: the next two commits are a fold, then a step of a flush of the base" $ \run ->
      take 2 run.afterRefusal `shouldBe` [Nothing, Just (SeveralSteps Base)]
    it "does not stop the follower, which ends as a follower whose steps were never refused" $ \run ->
      run.end `shouldBe` fixtureEnd

  -- With a bound of 0, the pile is over it from the second fold on: the
  -- first merge, due after that fold, runs in line and is refused; the
  -- blocks after it, and the end of the range level with the node, then
  -- find a step refused while the pile is over its bound
  describe "a step refused in line while the pile is over its bound" $ beforeAll (withFolderOf [] (refusedRun AtTheSecondFold 0)) $ do
    it "is logged once, and not run again before the next fold" $ \run ->
      run.logs `shouldBe` ["A merge of the seen set failed, and runs again at the next fold: a file of the seen set ends before its blocks"]
    it "does not stop the follower, which ends as a follower whose steps were never refused" $ \run ->
      run.end `shouldBe` fixtureEnd

  describe "a step whose write throws" $
    it "stops the index with a halt that lasts, which says that a write of the wallet index failed" $ withFolderOf [] $ \folder -> do
      halt <- throwingRun folder
      halt `shouldSatisfy` \case
        Left (Lasting sentence) -> "A write of the wallet index failed: " `isPrefixOf` sentence && " The index stops; its next start goes on from its files." `isSuffixOf` sentence
        _ -> False

  describe "a worker that ends before it puts the result of its step" $
    it "stops the index with a halt that lasts, which says that the writer of the merges of the seen set ended" $ withFolderOf [] $ \folder ->
      endedRun folder `shouldReturn` Left (Lasting "A write of the wallet index failed: user error (The writer of the merges of the seen set ended: user error (A gate of the spec ends the worker.)) The index stops; its next start goes on from its files.")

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

-- | The words of a schedule in the name of a case.
scheduleWords :: Schedule -> String
scheduleWords = \case
  Early -> "taking each step as soon as it gives it"
  Late -> "letting the worker write a step only when it waits for it"
  Held -> "letting the worker write each step at once, and put it only when it waits for it"

-- * What a read of the fixture shows

-- | A step of a merge that a commit made, by its tier when it is one of
-- several.
data StepKind = OneStep | SeveralSteps Tier
  deriving (Eq, Ord, Show)

-- | The step of a merge that a commit made, from the seen set before and
-- after: 'Nothing' for a fold, which adds runs of tier 0.
stepKind :: SeenState -> SeenState -> Maybe StepKind
stepKind earlier later
  | any (\run -> run.tier == Fresh 0) new = Nothing
  | Just merging <- later.merging, merging.output `elem` map (.number) new = SeveralSteps <$> tierOf merging.output
  | Just merging <- earlier.merging, filesOf later merging.output > filesOf earlier merging.output = SeveralSteps <$> tierOf merging.output
  | otherwise = Just OneStep
  where
    new = [run | run <- later.runs, run.number >= earlier.nextRun]
    tierOf number = case [run.tier | run <- later.runs, run.number == number] of
      tier : _ -> Just tier
      [] -> Nothing
    filesOf state number = sum [length run.files | run <- state.runs, run.number == number]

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
endOf :: Context -> IO End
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

-- | A point that notes, at each commit of the store, its number and the
-- step of a merge that it made, if any, given the context of the
-- follower once it exists.
noteCommits :: FilePath -> IORef (Maybe Context) -> IORef [(Int, Maybe StepKind)] -> Point -> IO ()
noteCommits folder current noted = \case
  StoreAt Committed -> readIORef current >>= mapM_ (\followed -> do
    earlier <- writerState . storeSeen . walletStore . (.wallet) <$> currentState followed
    later <- driveManifest folder
    modifyIORef' noted ((later.commit, stepKind earlier later.seen) :))
  _ -> pure ()

-- | A follower with 'mergingSettings' in a folder, on the blocks of
-- 'mergingChain', with a gate and a point, given the context once it
-- exists, and an action that logs a line.
mergingFollower :: FilePath -> (Gate -> IO ()) -> (String -> IO ()) -> (IORef (Maybe Context) -> Point -> IO ()) -> IO Context
mergingFollower = boundedFollower mergingSettings.pileBound

-- | 'mergingFollower' with a bound on the pile of the seen set.
boundedFollower :: Int -> FilePath -> (Gate -> IO ()) -> (String -> IO ()) -> (IORef (Maybe Context) -> Point -> IO ()) -> IO Context
boundedFollower bound folder gate logLine point = do
  current <- newIORef Nothing
  followed <- followerWith mergingSettings {pileBound = bound} gate logLine folder noLookups (point current) (madeSource mergingChain)
  writeIORef current (Just followed)
  pure followed

-- | Reads the whole fixture in its ranges.
readsFixture :: Context -> IO ()
readsFixture followed = mapM_ (readsUpTo followed mergingChain) mergingRanges

-- | What a read of the fixture under a schedule shows.
data MergingRun = MergingRun
  { -- | the step of a merge that each commit made, in order
    commits :: [Maybe StepKind],
    -- | the number of each commit, in order
    numbers :: [Int],
    end :: End
  }

-- | The fixture read with a gate.
mergingRun :: (Gate -> IO ()) -> FilePath -> IO MergingRun
mergingRun gate folder = do
  noted <- newIORef []
  followed <- mergingFollower folder gate (\_ -> pure ()) (\current -> noteCommits folder current noted)
  readsFixture followed
  end <- endOf followed
  closeFollower followed.readers
  done <- reverse <$> readIORef noted
  pure MergingRun {commits = map snd done, numbers = map fst done, end}

-- * A stop of the worker

-- | A stop of the follower, thrown to the thread of the steps from the
-- worker: asynchronous, as a stop of the program.
data GateStop = GateStop
  deriving (Show)

instance Exception GateStop where
  toException = asyncExceptionToException
  fromException = asyncExceptionFromException

-- | The places of a stop in the worker, with what it leaves: before it
-- writes the first step that it is given, and once that file is whole.
-- The folds of blocks 0 to 2 and 3 to 5 wrote files 0 to 3, two runs of
-- 2 keys at most each: the step takes file 4.
stopsOfWorker :: [(String, Gate -> Bool, String, [String])]
stopsOfWorker =
  [ ("before it writes", \case BeforeWrite -> True; _ -> False, "leaves no file of the seen set that its state does not name", []),
    ("once the file of the step is whole", \case AfterWrite -> True; _ -> False, "leaves the file of the step, which its state does not name", ["seen-0-4"])
  ]

-- | Throws a stop to a thread the first time, then waits to be cancelled.
stopOnce :: IORef Bool -> ThreadId -> IO ()
stopOnce stopped steps = do
  already <- atomicModifyIORef' stopped (True,)
  unless already $ do
    throwTo steps GateStop
    within "the cancel of the worker after the stop" (forever (threadDelay 1000000))

-- | What a follower stopped in its worker, then started again, shows.
data StoppedWorker = StoppedWorker
  { stopped :: Bool,
    -- | the files of the seen set that no state names, after the stop
    left :: [String],
    -- | the same, once started again
    leftAtStart :: [String],
    end :: End
  }

-- | The fixture read under a schedule, stopped once at a gate of the
-- worker; then a start in the folder, which reads the rest of the
-- blocks in one range.
stoppedWorker :: Schedule -> (Gate -> Bool) -> FilePath -> IO StoppedWorker
stoppedWorker schedule at folder = do
  steps <- myThreadId
  holds <- scheduled schedule
  stops <- newIORef False
  followed <- mergingFollower folder (\gate -> holds gate >> when (at gate) (stopOnce stops steps)) (\_ -> pure ()) (\_ _ -> pure ())
  result <- try (readsFixture followed)
  closeFollower followed.readers
  left <- unnamedFiles folder
  again <- mergingFollower folder (\_ -> pure ()) (\_ -> pure ()) (\_ _ -> pure ())
  leftAtStart <- unnamedFiles folder
  readsUpTo again mergingChain 26
  end <- endOf again
  closeFollower again.readers
  pure StoppedWorker {stopped = either (\GateStop -> True) (const False) result, left, leftAtStart, end}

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

-- | Where a read of the fixture empties the files of the seen set, once,
-- so that the next step of a merge reads none of its inputs whole.
data Emptied
  = -- | before the worker writes its first step
    BeforeTheWorker
  | -- | at the commit of the second fold, of blocks 3 to 5, after which
    -- the first merge is due: for a step that runs in line
    AtTheSecondFold
  deriving (Eq)

-- | What a read of the fixture with a step refused shows.
data RefusedRun = RefusedRun
  { logs :: [String],
    -- | the step of a merge that each commit after the refusal made
    afterRefusal :: [Maybe StepKind],
    end :: End
  }

-- | The fixture read under the early schedule, with a bound on the pile
-- of the seen set. Where the files of the seen set are emptied, the next
-- step reads none of its inputs whole, and is refused. They get their
-- bytes back at the next point of a write of the store after the
-- refusal, the first of the next fold.
refusedRun :: Emptied -> Int -> FilePath -> IO RefusedRun
refusedRun at bound folder = do
  holds <- scheduled Early
  emptied <- newIORef Nothing
  refusedAt <- newIORef Nothing
  noted <- newIORef []
  logs <- newIORef []
  let empty =
        readIORef emptied >>= \case
          Nothing -> emptySeenFiles folder >>= writeIORef emptied . Just
          Just _ -> pure ()
      gate = \case
        BeforeWrite | at == BeforeTheWorker -> empty
        other -> holds other
      giveBack =
        readIORef emptied >>= \case
          Just kept@(_ : _) -> forM_ kept (uncurry BS.writeFile) >> writeIORef emptied (Just [])
          _ -> pure ()
      point current = \case
        StoreAt storePoint -> do
          refused' <- readIORef refusedAt
          when (refused' /= Nothing) giveBack
          noteCommits folder current noted (StoreAt storePoint)
          commits <- length <$> readIORef noted
          when (at == AtTheSecondFold && storePoint == Committed && commits == 2) empty
        _ -> pure ()
      logLine line = modifyIORef' logs (line :) >> (length <$> readIORef noted) >>= writeIORef refusedAt . Just
  followed <- boundedFollower bound folder gate logLine point
  -- A follower that runs a refused step again, and logs it again, never
  -- ends its read
  within "the follower to read the fixture with a step refused" (readsFixture followed)
  end <- endOf followed
  closeFollower followed.readers
  done <- reverse . map snd <$> readIORef noted
  refusal <- readIORef refusedAt
  RefusedRun <$> (reverse <$> readIORef logs) <*> pure (maybe [] (`drop` done) refusal) <*> pure end

-- | Before the worker writes its first step, the files of the seen set
-- are deleted, and its write throws. The halt.
throwingRun :: FilePath -> IO (Either Halt ())
throwingRun folder = do
  deleted <- newIORef False
  haltOf folder $ do
    already <- atomicModifyIORef' deleted (True,)
    unless already (seenPaths folder >>= mapM_ removeFile)

-- | The worker ends at its first step, before it writes it, by an
-- exception of the gate: neither a stop nor a result. The halt.
endedRun :: FilePath -> IO (Either Halt ())
endedRun folder = haltOf folder (throwIO (userError "A gate of the spec ends the worker."))

-- | The halt of the fixture read under the early schedule, as the
-- follower of the program runs a range, given what the worker does
-- before it writes each step.
haltOf :: FilePath -> IO () -> IO (Either Halt ())
haltOf folder beforeWrite = do
  holds <- scheduled Early
  let gate = \case
        BeforeWrite -> beforeWrite
        other -> holds other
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
