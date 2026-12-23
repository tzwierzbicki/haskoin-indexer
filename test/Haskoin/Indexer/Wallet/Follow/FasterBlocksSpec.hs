{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The follower of wallet mode on a chain of Bitcoin Cash that switches
-- to one-minute blocks (CHIP-2025-03 \"Faster Blocks\"): the height of
-- the switch that it keeps as blocks join and leave, also across a
-- reorganisation that moves it, and the subsidy that the routes over its
-- readers then answer.
--
-- The blocks are made in the test
-- ("Haskoin.Indexer.Wallet.Follow.FollowerRun"), on the regtest of
-- Bitcoin Cash with the switch at the median time 1,700,013,500. Block h
-- of the first chain is dated 1,700,000,000 + 1,000 h, and its median
-- time is the time of block h - 5: block 19, with the median time
-- 1,700,014,000, switches the chain. The rival branch has other blocks
-- from height 13 on, each dated 600 seconds later than the block of the
-- first chain at its height: the median time of its block 18, the sixth
-- of the times of blocks 8 to 18 in order, is the time of its block 13,
-- 1,700,013,600, and that of its block 17 the time of block 12,
-- 1,700,012,000: block 18 switches the branch.
--
-- The wallet has the small settings: a fold of the 3 oldest blocks when
-- its tip layer holds 6, and a journal of the 7 newest blocks.
module Haskoin.Indexer.Wallet.Follow.FasterBlocksSpec (spec) where

import Data.ByteString (ByteString)
import Data.Bytewise.Json (Value (..))
import Data.Map.Strict qualified as Map
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.Node.Rest.Client qualified as Rest
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Wallet.Follow (closeFollower, followerSource)
import Haskoin.Indexer.Wallet.Follow.FollowerRun (followerOn, follows, madeSource, noLookups, undoes)
import Haskoin.Indexer.Wallet.Follow.Steps (Context (..), Follower (..), currentState)
import Haskoin.Indexer.Wallet.Index (walletStore)
import Haskoin.Indexer.Wallet.MadeChain (Made (..), coinbaseOf, genesisPrev, madeChain)
import Haskoin.Indexer.Wallet.Node.Kind (programAdvice)
import Haskoin.Indexer.Wallet.Rest.Range (ReadFailure (..))
import Haskoin.Indexer.Wallet.Store (storeHeight)
import Haskoin.Indexer.Wallet.WalletRun (smallSettings)
import Haskoin.Indexer.Wallet.Web.Published (Serving (..))
import Haskoin.Indexer.Web.Answers (noNode)
import Haskoin.Indexer.Web.Health (defaultHealthLimits)
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Indexer.WebCalls (Reply (..), fieldOf, get, serveSource)
import Haskoin.Network.Constants (bchRegTest)
import Haskoin.Network.Data (Net (..), Network, setFasterBlocksTime)
import Test.Hspec

spec :: Spec
spec = describe "the follower of wallet mode on a chain of Bitcoin Cash whose block 19 is the first with a median time at or after the switch" $ do
  it "has not switched at block 18" $
    once (follow (take 19 first)) switchOf `shouldReturn` Nothing
  it "switches when block 19 joins" $
    once (follow (take 20 first)) switchOf `shouldReturn` Just 19
  it "keeps the switch at block 19 as later blocks join" $
    once (follow first) switchOf `shouldReturn` Just 19
  it "has not switched any more once block 19 left the chain" $
    once (\run -> follow (take 20 first) run >> undoes run) switchOf `shouldReturn` Nothing
  it "finds the switch again when the wallet opens again" $
    withFolderOf
      []
      ( \folder -> do
          started folder >>= \run -> follow first run >> closeFollower run.readers
          started folder >>= \run -> switchOf run <* closeFollower run.readers
      )
      `shouldReturn` Just 19
  -- Block 20 is the first one-minute block: 600 × 19 + 60 = 11,460 ticks;
  -- chunk 12,059 / 600 = 20, below the 150 of the first halving of
  -- regtest; 5,000,000,000 × 60 / 600 = 500,000,000
  it "pays block 19 50 coins and block 20 5 coins in /block/heights, while both are in the tip layer" $
    once (follow (take 21 first)) (\run -> (,) <$> foldedHeight run <*> subsidies run "/block/heights?heights=19,20&notx=true")
      `shouldReturn` (17, Just [Number 5000000000, Number 500000000])
  it "pays block 19 50 coins and block 20 5 coins in /block/heights, once a fold wrote both to the store" $
    once (follow first) (\run -> (,) <$> foldedHeight run <*> subsidies run "/block/heights?heights=19,20&notx=true")
      `shouldReturn` (20, Just [Number 5000000000, Number 500000000])
  it "pays the best block, block 23, 5 coins in /block/best" $
    once (follow first) (\run -> subsidies run "/block/best?notx=true") `shouldReturn` Just [Number 500000000]
  it "pays each block of /block/latest above block 19 5 coins, and blocks 19 to 1 50 coins" $
    once (follow first) (\run -> subsidies run "/block/latest?notx=true")
      `shouldReturn` Just (replicate 4 (Number 500000000) <> replicate 19 (Number 5000000000))
  describe "after a reorganisation that takes blocks 19 to 13 out and brings the rival branch, whose block 18 switches" $ do
    it "holds the switch at block 18" $
      once reorganised switchOf `shouldReturn` Just 18
    it "pays block 18 50 coins and block 19, a one-minute block of the branch, 5 coins" $
      once reorganised (\run -> subsidies run "/block/heights?heights=18,19&notx=true") `shouldReturn` Just [Number 5000000000, Number 500000000]

-- | The regtest of Bitcoin Cash with the switch at the median time
-- 1,700,013,500.
network :: Network 'BchRegTest
network = setFasterBlocksTime 1700013500 bchRegTest

-- | The first chain, blocks 0 to 23, and the rival branch, blocks 13 to
-- 19 on block 12 of the first chain: see the head of the module. Each
-- block pays a name that the wallet does not watch.
first, rival :: [Made]
first = madeChain (addressKinds network) Map.empty genesisPrev 0 0 [[coinbaseOf height 0 "x" 5000000000] | height <- [0 .. 23]]
rival = madeChain (addressKinds network) Map.empty (first !! 12).hash 13 600 [[coinbaseOf height 600 "x" 5000000000] | height <- [13 .. 19]]

-- | A follower of a wallet in a folder, on the network, which reads the
-- blocks of both chains again.
started :: FilePath -> IO (Context 'BchRegTest)
started folder = followerOn network (smallSettings network) (\_ -> pure ()) (\_ -> pure ()) folder noLookups (\_ -> pure ()) (madeSource (first <> rival))

-- | Something of a follower of a new wallet after steps.
once :: (Context 'BchRegTest -> IO ()) -> (Context 'BchRegTest -> IO a) -> IO a
once steps asked = withFolderOf [] $ \folder -> do
  run <- started folder
  steps run
  asked run <* closeFollower run.readers

-- | The follower reads blocks, each the node's best block then.
follow :: [Made] -> Context 'BchRegTest -> IO ()
follow blocks run = mapM_ (\one -> follows run one.checked) blocks

-- | The follower reads the first chain up to block 19; then the node
-- leaves blocks 19 to 13, 7 blocks, and the follower reads the rival
-- branch.
reorganised :: Context 'BchRegTest -> IO ()
reorganised run = do
  follow (take 20 first) run
  mapM_ (\_ -> undoes run) [13 .. 19 :: Int]
  follow rival run

-- | The height at which the follower says that its chain switched.
switchOf :: Context 'BchRegTest -> IO (Maybe BlockHeight)
switchOf run = (.switched) <$> currentState run

-- | The height of the newest block that the folds wrote to the store.
foldedHeight :: Context 'BchRegTest -> IO Int
foldedHeight run = (\follower -> storeHeight (walletStore follower.wallet)) <$> currentState run

-- | The subsidies of the blocks that a route over the follower's readers
-- answers.
subsidies :: Context 'BchRegTest -> ByteString -> IO (Maybe [Value])
subsidies run target = do
  (app, _) <- serveSource defaultLimits =<< followerSource serving run.readers
  fieldOf "subsidy" . (.body) <$> get app target
  where
    serving =
      Serving
        { network,
          node = noNode defaultHealthLimits network "0.1.0",
          readBlock = \_ -> pure (Left (Failed (Rest.NotFound "not asked"))),
          nodeFacts = pure Nothing,
          advice = programAdvice
        }
