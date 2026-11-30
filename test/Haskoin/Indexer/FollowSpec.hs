{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Haskoin.Indexer.FollowSpec (spec) where

import Control.Concurrent (yield)
import Control.Concurrent.Async (async, cancel, waitCatch)
import Control.Concurrent.MVar (newEmptyMVar, takeMVar, tryPutMVar)
import Control.Exception (IOException, throwIO, try)
import Control.Monad (forM_, unless, void, when)
import Data.ByteString qualified as BS
import Data.IORef (atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isPrefixOf, sort)
import Haskoin.Block.Common (BlockHash, headerHash)
import Haskoin.Indexer.Answers (TxList (..), bestBlock, transactions)
import Haskoin.Indexer.Build.Runs (Stopped (..), builtIndex)
import Haskoin.Indexer.Follow
import Haskoin.Indexer.Follow.Chain (ChainProblem (..))
import Haskoin.Indexer.Follow.Fold (FoldStep (..))
import Haskoin.Indexer.Hex (blockHash, txHash)
import Haskoin.Indexer.Layers (Layers (..), settledLayers)
import Haskoin.Indexer.Layers.Mempool (hasTx)
import Haskoin.Indexer.MempoolTxs (Pooled (..), doomed, doomedChild, fromChain, mempoolOf, spend)
import Haskoin.Indexer.Node.BlocksFolder (BlocksFolder, openBlocksFolder)
import Haskoin.Indexer.RegtestAnswers (differences, everyAnswer)
import Haskoin.Indexer.RegtestData
import Haskoin.Indexer.RegtestIndex (followerSettings, settledAt, withIndexCopy)
import Haskoin.Indexer.Settled.Index (describeOpenFailure, settingsFor, withIndex)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Store.Data (BlockData (..))
import System.Directory (canonicalizePath, getSymbolicLinkTarget, listDirectory)
import System.FilePath ((</>))
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec = aroundAll withBuilds $ do
  describe "a follower that starts on the whole chain" $ do
    it "answers every question as the index that the first build made at the best block" $ \builds -> do
      answers <- onWholeChain builds (\_ follower -> withLayers follower everyAnswer)
      fmap (`differences` builds.answers240) answers `shouldBe` Right []
    it "leaves settled files that answer alone as those of the first build to the height of its last fold" $ \builds -> do
      -- 40 blocks above 200, by batches of 16: a fold of 12 when the
      -- layer holds 22 blocks settles 212 at the second batch and 224 at
      -- the third, and leaves blocks 225 to 240 in the layer
      answers <- onWholeChain builds (\_ follower -> withLayers follower (\layers -> everyAnswer (settledLayers layers.settled)))
      fmap (`differences` builds.answers224) answers `shouldBe` Right []
    it "writes the flat files that the first build writes" $ \builds -> do
      written <- onWholeChain builds (\folder _ -> mapM (BS.readFile . (folder </>)) flatFiles)
      direct <- mapM (BS.readFile . ((builds.at224 </> "index") </>)) flatFiles
      written `shouldBe` Right direct
    it "leaves in the folder of the index the files of its manifest only" $ \builds -> do
      names <- onWholeChain builds (\folder _ -> sort <$> listDirectory folder)
      names `shouldBe` Right ["addresses", "addresses-recent-224", "addresses-recent-224.keys", "addresses.keys", "blocks.dat", "manifest", "spenders.dat", "txids", "txids-recent-224", "txids-recent-224.keys", "txids.keys", "txs.dat"]
    it "refuses a best block whose chain leaves the settled blocks below the last one" $ \builds -> do
      refused <- onWholeChain builds (\_ follower -> followChain follower (Just (blockHash stale212)))
      -- Stale block 212 extends block 211, and the files settle 224
      refused `shouldBe` Right (Left (ChainRefused (DeepReorganisation (blockHash stale212) 211)))
    it "keeps its layers when it refuses a best block" $ \builds -> do
      best <- onWholeChain builds $ \_ follower -> do
        _ <- followChain follower (Just (blockHash stale212))
        withLayers follower bestHash
      best `shouldBe` Right (mainHash builds 240)
    it "refuses a best block that the node's files do not hold" $ \builds -> do
      refused <- onWholeChain builds (\_ follower -> followChain follower (Just unknownBlock))
      refused `shouldBe` Right (Left (ChainRefused (UnknownBest unknownBlock)))
    it "changes nothing when the node's files hold no new block" $ \builds -> do
      again <- onWholeChain builds (\_ follower -> followChain follower Nothing)
      again `shouldBe` Right (Right Followed {disconnected = [], connected = [], folded = []})

  beforeAllWith reorganised . describe "a follower of a node that reorganises" $ do
    it "starts at the block with the most work that the node connected" $ \run ->
      run.started `shouldBe` staleHash run.builds 207
    it "finds a transaction of a block of its tip layer" $ \run ->
      run.foundBefore `shouldBe` True
    it "drops the blocks that leave the chain and adds those that join it" $ \run ->
      run.toMain `shouldBe` Right Followed {disconnected = map (staleHash run.builds) [207, 206, 205], connected = map (mainHash run.builds) [205 .. 209], folded = []}
    it "no longer finds a transaction of a block that left the chain" $ \run ->
      run.foundAfter `shouldBe` False
    it "adds a rival block that the node connected" $ \run ->
      run.toRival `shouldBe` Right Followed {disconnected = [], connected = [staleHash run.builds 210], folded = []}
    it "refuses a best block whose undo data the node's files do not hold yet" $ \run ->
      run.noUndo `shouldBe` Left (ChainRefused (NoUndoYet (mainHash run.builds 211)))
    it "folds the blocks that are deep enough on its way to the best block" $ \run ->
      -- Without stale block 210, blocks 201 to 209; with 210 to 225, 25
      -- blocks, and a fold of 12 settles 212; with 226 to 240, 28 blocks,
      -- and a fold of 12 settles 224
      run.toEnd `shouldBe` Right Followed {disconnected = [staleHash run.builds 210], connected = map (mainHash run.builds) [210 .. 240], folded = [212, 224]}
    it "ends with the answers of the index that the first build made at the best block" $ \run ->
      differences run.answers run.builds.answers240 `shouldBe` []

  beforeAllWith confirming . describe "a follower whose mempool holds transactions of new blocks" $ do
    it "holds the transactions that it is given" $ \held ->
      held.heldBefore `shouldBe` [True, True, True, True]
    it "takes out of the mempool a transaction that a block confirms" $ \held ->
      -- c10ffbc1... is tx 1 of block 215
      held.heldAfter !! 0 `shouldBe` False
    it "takes out of the mempool a transaction that spends what a block spends, and the one that spends its output" $ \held ->
      -- doomed spends what tx 1 of block 216 spends
      (held.heldAfter !! 1, held.heldAfter !! 2) `shouldBe` (False, False)
    it "keeps a transaction that no new block touches" $ \held ->
      held.heldAfter !! 3 `shouldBe` True

  describe "a fold that stops" $ do
    forM_ [minBound .. maxBound] $ \step -> do
      it ("after the step " <> show step <> " leaves an index that the next start brings to the chain") $ \builds -> do
        answers <- onCopy builds $ \indexCopy node -> do
          stopped <- try (withFollower (stopping step (followerSettings indexCopy)) node Nothing (\_ -> pure ()))
          either (\Stopped -> pure ()) (\_ -> expectationFailure "the start ended before its fold stopped") stopped
          withFollower (followerSettings indexCopy) node Nothing (\follower -> withLayers follower everyAnswer)
        fmap (`differences` builds.answers240) answers `shouldBe` Right []
      when (step < Committed) $
        it ("after the step " <> show step <> " leaves an index that answers as its manifest says") $ \builds -> do
          answers <- onCopy builds $ \indexCopy node -> do
            _ <- try @Stopped (withFollower (stopping step (followerSettings indexCopy)) node Nothing (\_ -> pure ()))
            withIndex (settingsFor indexCopy) node (everyAnswer . settledLayers) >>= either (fail . describeOpenFailure) pure
          differences answers builds.answers200 `shouldBe` []
    it "closes every file of the index when the start stops at its second fold" $ \builds -> do
      open <- onCopy builds $ \indexCopy node -> do
        journals <- newIORef (0 :: Int)
        let secondStops done = when (done == Journaled) $ do
              count <- atomicModifyIORef' journals (\n -> (n + 1, n + 1))
              when (count == 2) (throwIO Stopped)
        _ <- try @Stopped (withFollower (followerSettings indexCopy) {onFoldStep = secondStops} node Nothing (\_ -> pure ()))
        filesOpenIn indexCopy
      open `shouldBe` []

  describe "a start that another thread stops, as a signal does" $ do
    it "ends while its fold works, before the fold reaches a point where it waits" $ \builds -> do
      ended <- stoppedStart builds (\ended _ _ -> pure ended)
      ended `shouldBe` Just ()
    it "closes every file of the index" $ \builds -> do
      open <- stoppedStart builds (\_ indexCopy _ -> filesOpenIn indexCopy)
      open `shouldBe` []
    it "leaves an index that the next start brings to the chain" $ \builds -> do
      answers <- stoppedStart builds $ \_ indexCopy node ->
        withFollower (followerSettings indexCopy) node Nothing (\follower -> withLayers follower everyAnswer)
      fmap (`differences` builds.answers240) answers `shouldBe` Right []

-- | The files of a folder that the program holds open.
filesOpenIn :: FilePath -> IO [FilePath]
filesOpenIn folder = do
  inside <- canonicalizePath folder
  descriptors <- listDirectory "/proc/self/fd"
  targets <- mapM (try @IOException . getSymbolicLinkTarget . ("/proc/self/fd" </>)) descriptors
  pure [target | Right target <- targets, (inside <> "/") `isPrefixOf` target]

-- | The first builds that the specs compare a follower with, the
-- answers of each, and the node's description of its blocks.
data Builds = Builds
  { at200 :: FilePath,
    at224 :: FilePath,
    answers200 :: [(String, String)],
    answers224 :: [(String, String)],
    answers240 :: [(String, String)],
    chain :: [NodeBlock],
    stale :: [NodeBlock]
  }

-- | Builds the index of the regtest chain settled at heights 200, 224
-- and 240, and runs an action with them.
withBuilds :: (Builds -> IO a) -> IO a
withBuilds action =
  builtIndex (settledAt 200) blocksFolder $ \at200 _ ->
    builtIndex (settledAt 224) blocksFolder $ \at224 _ ->
      builtIndex (settledAt 240) blocksFolder $ \at240 _ -> do
        node <- openBlocksFolder btcRegTest blocksFolder
        let answersOf out = withIndex (settingsFor (out </> "index")) node (everyAnswer . settledLayers) >>= either (fail . describeOpenFailure) pure
        answers200 <- answersOf at200
        answers224 <- answersOf at224
        answers240 <- answersOf at240
        chain <- loadChain
        stale <- loadStale
        action Builds {at200, at224, answers200, answers224, answers240, chain, stale}

-- | The hash of the block of the main chain at a height.
mainHash :: Builds -> Int -> BlockHash
mainHash builds height = blockHash (hashAt builds.chain height)

-- | The hash of the stale block at a height.
staleHash :: Builds -> Int -> BlockHash
staleHash builds height = blockHash (hashAt builds.stale height)

-- | What a follower did while the node's files grew through the
-- reorganisations of blocks 205 to 211, from an index settled at 200:
-- the files when stale block 207 was the best block, then block 209,
-- stale block 210, block 211 without its undo data, and the whole chain.
data Reorganised = Reorganised
  { builds :: Builds,
    -- | the best block after the start
    started :: BlockHash,
    -- | whether tx 2 of stale block 206, which no block of the main chain
    -- has, is found after the start, and after the reorganisation
    foundBefore :: Bool,
    foundAfter :: Bool,
    -- | what each call of the follower changed
    toMain :: Either FollowFailure Followed,
    toRival :: Either FollowFailure Followed,
    noUndo :: Either FollowFailure Followed,
    toEnd :: Either FollowFailure Followed,
    -- | every answer at the end
    answers :: [(String, String)]
  }

-- | Follows a copy of the regtest folder as it grows: see t'Reorganised'.
reorganised :: Builds -> IO Reorganised
reorganised builds =
  withFolderOf regtestFiles $ \nodeCopy -> withIndexCopy builds.at200 $ \indexCopy -> do
    let growTo block undo = grownTo nodeCopy block undo
        staleTx = txHash (head' [tx.txid | block <- builds.stale, block.height == 206, tx <- drop 2 block.transactions])
        head' = \case
          first : _ -> first
          [] -> error "stale block 206 has no tx 2"
        found layers = either (fail . show) (pure . not . null) =<< transactions layers [staleTx]
    growTo (hashAt builds.stale 207) (hashAt builds.stale 207)
    node <- openBlocksFolder btcRegTest nodeCopy
    run <- withFollower (followerSettings indexCopy) node Nothing $ \follower -> do
      started <- withLayers follower bestHash
      foundBefore <- withLayers follower found
      growTo (hashAt builds.chain 209) (hashAt builds.chain 209)
      toMain <- followChain follower Nothing
      foundAfter <- withLayers follower found
      growTo stale210 stale210
      toRival <- followChain follower Nothing
      growTo (hashAt builds.chain 211) (hashAt builds.chain 210)
      noUndo <- followChain follower (Just (mainHash builds 211))
      growTo (hashAt builds.chain 240) (hashAt builds.chain 240)
      toEnd <- followChain follower Nothing
      answers <- withLayers follower everyAnswer
      pure Reorganised {builds, started, foundBefore, foundAfter, toMain, toRival, noUndo, toEnd, answers}
    either (fail . describeFollowFailure) pure run

-- | Whether the mempool of a follower holds tx 1 of block 215,
-- 'doomed', 'doomedChild' and 'spend', in that order, when the node's
-- files end at block 213, and after the follower took blocks 214 to 220.
data Confirming = Confirming {heldBefore :: [Bool], heldAfter :: [Bool]}

-- | See t'Confirming'.
confirming :: Builds -> IO Confirming
confirming builds =
  withFolderOf regtestFiles $ \nodeCopy -> withIndexCopy builds.at200 $ \indexCopy -> do
    let growTo height = grownTo nodeCopy (hashAt builds.chain height) (hashAt builds.chain height)
    confirmed <- fromChain 215 1 1750150400
    let pool = [confirmed, doomed, doomedChild, spend]
        held layers = pure [hasTx layers.mempool one.txid | one <- pool]
    growTo 213
    node <- openBlocksFolder btcRegTest nodeCopy
    run <- withFollower (followerSettings indexCopy) node Nothing $ \follower -> do
      changeMempool follower (const (mempoolOf pool))
      heldBefore <- withLayers follower held
      growTo 220
      _ <- either (fail . describeFollowFailure) pure =<< followChain follower Nothing
      heldAfter <- withLayers follower held
      pure Confirming {heldBefore, heldAfter}
    either (fail . describeFollowFailure) pure run

-- | The settings of a follower whose first fold stops after a step, as a
-- stop of the program would.
stopping :: FoldStep -> FollowSettings -> FollowSettings
stopping step settings = settings {onFoldStep = \done -> when (done == step) (throwIO Stopped)}

-- | Starts a follower on a copy of the index settled at 200, whose first
-- fold works after its journal without a point where a stop could wait,
-- as a fold that writes does; stops the start from another thread, as
-- the program does on a signal; then runs an action with whether the
-- stop ended the start within 10 seconds, the copy, and the node.
stoppedStart :: Builds -> (Maybe () -> FilePath -> BlocksFolder -> IO a) -> IO a
stoppedStart builds action =
  onCopy builds $ \indexCopy node -> do
    entered <- newEmptyMVar
    released <- newIORef False
    let work = readIORef released >>= \done -> unless done (yield >> work)
        held = (followerSettings indexCopy) {onFoldStep = \step -> when (step == Journaled) (void (tryPutMVar entered ()) >> work)}
    starting <- async (withFollower held node Nothing (\_ -> pure ()))
    takeMVar entered
    ended <- timeout 10000000 (cancel starting)
    -- A start that the stop did not end goes on to its end
    writeIORef released True
    _ <- waitCatch starting
    action ended indexCopy node

-- | Runs an action on a copy of the index settled at 200, with the whole
-- regtest folder.
onCopy :: Builds -> (FilePath -> BlocksFolder -> IO a) -> IO a
onCopy builds action =
  withIndexCopy builds.at200 $ \indexCopy -> do
    node <- openBlocksFolder btcRegTest blocksFolder
    action indexCopy node

-- | Runs an action with the follower of a copy of the index settled at
-- 200, on the whole regtest folder, and the folder of the copy.
onWholeChain :: Builds -> (FilePath -> Follower -> IO a) -> IO (Either FollowFailure a)
onWholeChain builds action = onCopy builds (\indexCopy node -> withFollower (followerSettings indexCopy) node Nothing (action indexCopy))

-- | The hash of the best block of the layers.
bestHash :: Layers -> IO BlockHash
bestHash layers = either (fail . show) (pure . headerHash . (.header)) =<< bestBlock layers CoinbaseOnly

-- | The flat files of an index.
flatFiles :: [FilePath]
flatFiles = ["blocks.dat", "txs.dat", "spenders.dat"]

-- | A hash of no block of the regtest files.
unknownBlock :: BlockHash
unknownBlock = blockHash "00000000000000000000000000000000000000000000000000000000000000aa"
