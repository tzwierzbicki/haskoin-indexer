{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The switch of Bitcoin Cash to one-minute blocks (CHIP-2025-03
-- \"Faster Blocks\" 1.3.1): where a chain switches, how the indexer keeps
-- that height from one chain to the next, and the subsidy that the routes
-- of the whole index then answer.
--
-- A chain switches at its first block whose median time is at or after
-- the time of its network: the median of the times of that block and of
-- the 10 below it, the sixth of the 11 in order. That block is still a
-- ten-minute block; the blocks above it are one-minute blocks, each with
-- a tenth of the subsidy.
--
-- The chains of times are those of the tests of Haskoin Store
-- (@Haskoin.Store.WebSpec@, \"the height of the switch to faster
-- blocks\"), with the heights that they expect: two chains that part
-- after block 20, and a time of 1,015,000.
--
-- The blocks are those of the regtest chain of Bitcoin Cash Node, read
-- on a network whose time is inside their times
-- ('cashRegtestFasterAt'): no released node switches, and the data hold
-- no block made by one.
module Haskoin.Indexer.FasterBlocksSpec (spec) where

import Control.Monad.Trans.State.Strict (State, modify', runState)
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as L
import Data.Bytewise.Json (Value (..), encode)
import Data.Functor.Identity (Identity (..))
import Data.Word (Word32)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Indexer.Build.FirstBuild qualified as FirstBuild
import Haskoin.Indexer.Build.Runs (builtIndexAs)
import Haskoin.Indexer.FasterBlocks (chainSwitch, switchAfter)
import Haskoin.Indexer.Files.Manifest (Manifest (..))
import Haskoin.Indexer.Follow (FollowSettings (..), Follower, describeFollowFailure, followChain, withFollower, withLayers)
import Haskoin.Indexer.Follow.Node (BlocksFrom (..), NodeState (..), Stage (..))
import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Indexer.Layers (Layers (..))
import Haskoin.Indexer.Node.BlocksFolder (openBlocksFolder)
import Haskoin.Indexer.Node.Rpc (NodeFacts (..))
import Haskoin.Indexer.RegtestData (Fixture (..), blocksFolderOf, cashRegtestFasterAt, grownToFrom, hashAt, loadChainFrom, withFolderFrom)
import Haskoin.Indexer.RegtestIndex (Regtest (..), followerSettings, withCashRegtestIndex, withIndexAt, withIndexCopy, withRegtestIndex)
import Haskoin.Indexer.Settled.Index (Index (..))
import Haskoin.Indexer.Web.Answers (layerTips)
import Haskoin.Indexer.Web.Health (Moment (..), defaultHealthLimits, healthOf)
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Indexer.WebCalls (Reply (..), fieldOf, get, serveLayers, serveLayersOn)
import Haskoin.Network.Constants (bch, btc)
import Haskoin.Network.Data (Net (..), Network, setFasterBlocksTime)
import Haskoin.Store.Data (Health (..))
import Network.Wai (Application)
import Test.Hspec

spec :: Spec
spec = do
  searchSpec
  keptSpec
  aroundAll (withIndexAt (cashRegtestFasterAt 1750012000) 130) settledSpec
  aroundAll withCashRegtestIndex notSwitchedSpec
  aroundAll withRegtestIndex bitcoinSpec
  beforeAll followed followedSpec

-- | Where a chain switches, from the times of its blocks.
searchSpec :: Spec
searchSpec = describe "the block that switches a chain to one-minute blocks" $ do
  -- The median time of block h of the slow chain is the time of block
  -- h - 5: 1,000,000 + 600 × 25 = 1,015,000, at block 30
  it "is block 30 of a chain of blocks 600 seconds apart whose block 25 is dated at the time" $
    found (chainSwitch at1015000 slow 40) `shouldBe` Just 30
  it "is not there yet while the best block is block 29" $
    found (chainSwitch at1015000 slow 29) `shouldBe` Nothing
  -- Block 22 of the quick chain is dated 1,014,400 and block 23
  -- 1,015,600: the median time of block 28 is the time of block 23
  it "is block 28 of the chain whose blocks are 1,200 seconds apart after block 20" $
    found (chainSwitch at1015000 quick 40) `shouldBe` Just 28
  it "is nowhere in a chain whose blocks are all dated before the time" $
    found (chainSwitch bch slow 40) `shouldBe` Nothing
  -- Mainnet switches at the median time 1,810,382,400: 15 May 2027, 12:00
  -- UTC. Block 15 of this chain is dated then, and the blocks are one
  -- second apart
  it "is the first block of mainnet with 6 of the newest 11 blocks dated at or after 15 May 2027, 12:00 UTC" $
    found (chainSwitch bch (dated 1810382385 1) 20) `shouldBe` Just 20
  it "is not there while only 5 of the newest 11 blocks are dated at or after that time" $
    found (chainSwitch bch (dated 1810382385 1) 19) `shouldBe` Nothing
  it "does not count a block dated after the time that is below the newest 11 blocks" $
    found (chainSwitch at1015000 (\height -> if height == 3 then pure 2000000 else slow height) 20) `shouldBe` Nothing
  it "is nowhere on Bitcoin, whose block times are not read" $
    runState (chainSwitch btc (counted (dated 1810382385 1)) 40) 0 `shouldBe` (Nothing, 0)
  it "costs the times of the newest 11 blocks, and no more, on a chain that has not switched" $
    runState (chainSwitch at1015000 (counted slow) 29) 0 `shouldBe` (Nothing, 11)

-- | The switch of a chain, from the switch of the chain before it.
keptSpec :: Spec
keptSpec = describe "the switch of a chain, given the switch of the chain before it and the height up to which both are the same" $ do
  it "is the same, with no block time read, when both hold the block that switched: block 30, on chains the same up to block 35" $
    runState (switchAfter at1015000 (counted slow) (Just 30) 35 40) 0 `shouldBe` (Just 30, 0)
  it "is the same when the chains part just above the block that switched" $
    runState (switchAfter at1015000 (counted slow) (Just 30) 30 31) 0 `shouldBe` (Just 30, 0)
  it "is searched again when the chains part below the block that switched: block 28 on the quick chain, which parts after block 20" $
    found (switchAfter at1015000 quick (Just 30) 20 40) `shouldBe` Just 28
  it "is gone when the new chain ends below the block that switched" $
    found (switchAfter at1015000 slow (Just 30) 29 29) `shouldBe` Nothing
  it "is found when a new block switches a chain that had not switched" $
    found (switchAfter at1015000 slow Nothing 29 30) `shouldBe` Just 30
  it "is nowhere on Bitcoin, whose block times are not read" $
    runState (switchAfter btc (counted slow) Nothing 39 40) 0 `shouldBe` (Nothing, 0)

-- | The routes of the whole index on the 131 blocks of the chain of
-- Bitcoin Cash Node, all settled, on a network that switches the chain at
-- block 25.
settledSpec :: SpecWith (Regtest 'BchRegTest)
settledSpec = describe "the whole index of a chain of Bitcoin Cash that switched at block 25, all its blocks settled" $ do
  it "pays blocks 24 and 25, ten-minute blocks, 50 coins, and block 26, the first one-minute block, 5 coins, in /block/heights" $ \regtest -> do
    app <- serveLayersOn regtest.index.network defaultLimits regtest.layers
    -- 5,000,000,000 × 60 / 600 = 500,000,000
    subsidies app "/block/heights?heights=24,25,26&notx=true" `shouldReturn` Just [Number 5000000000, Number 5000000000, Number 500000000]
  it "pays the best block, block 130, 5 coins in /block/best" $ \regtest -> do
    app <- serveLayersOn regtest.index.network defaultLimits regtest.layers
    -- 600 × 25 + 60 × 105 = 21,300 ticks; chunk 21,899 / 600 = 36, below
    -- the 150 of the first halving of regtest
    subsidies app "/block/best?notx=true" `shouldReturn` Just [Number 500000000]
  it "pays the best block the same when the answer lists the ids of its transactions" $ \regtest -> do
    app <- serveLayersOn regtest.index.network defaultLimits regtest.layers
    subsidies app "/block/best" `shouldReturn` Just [Number 500000000]
  it "pays each of the 100 blocks of /block/latest, blocks 130 to 31, 5 coins" $ \regtest -> do
    app <- serveLayersOn regtest.index.network defaultLimits regtest.layers
    subsidies app "/block/latest?notx=true" `shouldReturn` Just (replicate 100 (Number 500000000))
  it "lets the best block be 90 minutes old in /health, as a chain of one-minute blocks" $ \regtest ->
    -- 90 × 60 = 5,400
    blocksCheck regtest `shouldReturn` "{\"type\":\"blocks\",\"ok\":true,\"degraded\":false,\"text\":\"The index has every block up to the best header of the node, at height 130. Its best block is 600 seconds old, and may be 5400 seconds old.\",\"data\":{\"headers\":130,\"blocks\":130,\"lag\":0,\"max-lag\":3,\"age\":600,\"max-age\":5400}}"

-- | The same chain on the regtest network of Bitcoin Cash, whose time of
-- the switch, in May 2027, is after every block of the chain.
notSwitchedSpec :: SpecWith (Regtest 'BchRegTest)
notSwitchedSpec = describe "the whole index of a chain of Bitcoin Cash that has not switched" $ do
  it "pays blocks 25, 26 and 130 the 50 coins that their heights give" $ \regtest -> do
    app <- serveLayersOn regtest.index.network defaultLimits regtest.layers
    subsidies app "/block/heights?heights=25,26,130&notx=true" `shouldReturn` Just [Number 5000000000, Number 5000000000, Number 5000000000]
  it "lets the best block be 8 hours old in /health, as a chain of ten-minute blocks" $ \regtest ->
    -- 8 × 3,600 = 28,800
    blocksCheck regtest `shouldReturn` "{\"type\":\"blocks\",\"ok\":true,\"degraded\":false,\"text\":\"The index has every block up to the best header of the node, at height 130. Its best block is 600 seconds old, and may be 28800 seconds old.\",\"data\":{\"headers\":130,\"blocks\":130,\"lag\":0,\"max-lag\":3,\"age\":600,\"max-age\":28800}}"

-- | The routes on the regtest chain of Bitcoin Core, whose subsidy halves
-- every 150 blocks.
bitcoinSpec :: SpecWith (Regtest 'BtcRegTest)
bitcoinSpec = describe "the whole index of a chain of Bitcoin" $
  it "pays block 149 50 coins and block 150, the first after the halving of regtest, 25 coins" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    subsidies app "/block/heights?heights=149,150&notx=true" `shouldReturn` Just [Number 5000000000, Number 2500000000]

-- | The follower of the whole index, on a network that switches the chain
-- at block 125, above the last settled block.
followedSpec :: SpecWith Steps
followedSpec = describe "the follower of an index settled at block 116, on a chain of Bitcoin Cash that switches at block 125" $ do
  it "has not switched at block 124, and pays it 50 coins" $ \steps ->
    steps.at124 `shouldBe` Asked {switched = Nothing, best = Just [Number 5000000000], near = Just [Number 5000000000]}
  it "switches when block 125 joins the tip layer: block 125 is paid 50 coins and block 126 5 coins" $ \steps ->
    steps.at126 `shouldBe` Asked {switched = Just 125, best = Just [Number 500000000], near = Just [Number 5000000000, Number 5000000000, Number 500000000]}
  it "has not switched any more once a reorganisation took blocks 125 and 126 out of the chain" $ \steps ->
    steps.back `shouldBe` Asked {switched = Nothing, best = Just [Number 5000000000], near = Just [Number 5000000000]}
  it "switches again at block 125 when the blocks join again, and keeps the switch when a fold settles block 125" $ \steps ->
    (steps.settledAt, steps.folded) `shouldBe` (128, Asked {switched = Just 125, best = Just [Number 500000000], near = Just [Number 5000000000, Number 5000000000, Number 500000000]})

-- | The network of Bitcoin Cash with the switch at the median time
-- 1,015,000: the time of the chains of Haskoin Store's tests.
at1015000 :: Network 'Bch
at1015000 = setFasterBlocksTime 1015000 bch

-- | The time of each block of a chain whose block 0 is dated a second,
-- and whose blocks are so many seconds apart.
dated :: (Monad m) => Word32 -> Word32 -> BlockHeight -> m Word32
dated first apart height = pure (first + apart * height)

-- | The slow chain of Haskoin Store's tests: block h is dated 1,000,000 +
-- 600 h. The quick chain: the same up to block 20, dated 1,012,000, then
-- blocks 1,200 seconds apart.
slow, quick :: (Monad m) => BlockHeight -> m Word32
slow = dated 1000000 600
quick height
  | height <= 20 = slow height
  | otherwise = pure (1012000 + 1200 * (height - 20))

-- | The times of a chain, each read counted.
counted :: (BlockHeight -> Identity Word32) -> BlockHeight -> State Int Word32
counted timeAt height = runIdentity (timeAt height) <$ modify' (+ 1)

-- | The answer of a search that reads the times of a chain in memory.
found :: Identity a -> a
found = runIdentity

-- | The subsidies of the blocks of an answer.
subsidies :: Application -> ByteString -> IO (Maybe [Value])
subsidies app target = fieldOf "subsidy" . (.body) <$> get app target

-- | The check of the blocks of @\/health@ for the layers of an index of a
-- network whose node follows, level with the index, 600 seconds after
-- block 130 of the chain of Bitcoin Cash Node, dated 1,750,081,600. The
-- limits are those of the main network of Bitcoin Cash: regtest has no
-- limit of its own, and the layers say whether the chain switched.
--
-- The moment is of the main network and the layers are of regtest, so no
-- value of the answers holds both: the check is made from the tips of the
-- layers, which @layerAnswers@ reads with the same 'layerTips'.
blocksCheck :: Regtest 'BchRegTest -> IO L.ByteString
blocksCheck regtest = pure (encode ((healthOf moment (layerTips regtest.layers)).checks !! 2))
  where
    moment =
      Moment
        { from = FromBlockFiles,
          limits = defaultHealthLimits,
          network = bch,
          version = "0.1.0",
          now = 1750082200,
          node = following
        }
    following = NodeState {stage = Following, facts = Just NodeFacts {connections = 8, headers = 130, initial = False}, held = 0, primed = True}

-- | What an index says of its chain at one moment.
data Asked = Asked
  { -- | the height at which its layers say that the chain switched
    switched :: Maybe BlockHeight,
    -- | the subsidy of @\/block\/best@
    best :: Maybe [Value],
    -- | the subsidies of blocks 124, 125 and 126, for those in the chain
    near :: Maybe [Value]
  }
  deriving (Eq, Show)

-- | What the follower's index says at each step: see 'followed'.
data Steps = Steps
  { at124 :: Asked,
    at126 :: Asked,
    back :: Asked,
    folded :: Asked,
    -- | the last settled block after the fold
    settledAt :: Word
  }

-- | A follower of the index settled at block 116 takes the blocks up to
-- 124, then blocks 125 and 126; a reorganisation takes them out; then
-- the blocks up to 130 join, and a fold settles blocks 117 to 128.
--
-- The node wrote blocks 123 to 126 in its block file in the order 126,
-- 124, 125, 123, and their undo records in the order of the chain: its
-- folder at the best block 124 or 126 holds the block file up to block
-- 123, and the undo file up to the best block.
followed :: IO Steps
followed =
  builtIndexAs fixture.network (\settings -> settings {FirstBuild.unsettledBlocks = 130 - 116}) (blocksFolderOf fixture) $ \out _ ->
    withFolderFrom fixture [] $ \nodeCopy -> withIndexCopy out $ \indexCopy -> do
      chain <- loadChainFrom fixture
      let grown lastBlock lastUndo = grownToFrom fixture nodeCopy (hashAt chain lastBlock) (hashAt chain lastUndo)
          follow follower to = either (fail . describeFollowFailure) pure =<< followChain follower (Just (blockHash (hashAt chain to)))
      grown 123 124
      node <- openBlocksFolder fixture.network nodeCopy
      -- Folds of 12 blocks fall due at 2 + 12 = 14 blocks above 116: at 130
      ran <- withFollower (followerSettings indexCopy) {keep = 2} node Nothing $ \follower -> do
        _ <- follow follower 124
        at124 <- askedOf follower
        grown 123 126
        _ <- follow follower 126
        at126 <- askedOf follower
        _ <- follow follower 124
        back <- askedOf follower
        grown 130 130
        _ <- follow follower 130
        folded <- askedOf follower
        settledAt <- withLayers follower (\layers -> pure (fromIntegral layers.settled.manifest.height))
        pure Steps {at124, at126, back, folded, settledAt}
      either (fail . describeFollowFailure) pure ran
  where
    fixture = cashRegtestFasterAt 1750075000

-- | See t'Asked'.
askedOf :: Follower 'BchRegTest -> IO Asked
askedOf follower = withLayers follower $ \layers -> do
  app <- serveLayersOn layers.settled.network defaultLimits layers
  best <- subsidies app "/block/best?notx=true"
  near <- subsidies app "/block/heights?heights=124,125,126&notx=true"
  pure Asked {switched = layers.switched, best, near}
