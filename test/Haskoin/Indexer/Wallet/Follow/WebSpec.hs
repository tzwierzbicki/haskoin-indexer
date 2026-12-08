{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The routes of wallet mode over the follower's readers, while the
-- follower steps on made blocks and transactions of the mempool: each
-- answer through them is the answer of the routes on the wallet and the
-- mempool that the follower holds at that step. And what the follower
-- says of itself in @\/health@.
--
-- The wallet watches w0, w1... with a lookahead of 3 at first
-- ("Haskoin.Indexer.Wallet.Follow.FollowerRun"). Block h pays 50 coins
-- to a name; a transaction of the mempool then spends that coin, and pays
-- 10 coins to w(h mod 6) and the rest to x.
module Haskoin.Indexer.Wallet.Follow.WebSpec (spec) where

import Control.Monad (forM, forM_)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BC
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text.Encoding qualified as T
import Haskoin.Address (addrToText)
import Haskoin.Indexer.Node.Rest.Client qualified as Rest
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Wallet.Follow (closeFollower, followerSource, webPublishedOf)
import Haskoin.Indexer.Wallet.Follow.Course (Stage (..))
import Haskoin.Indexer.Wallet.Follow.FollowerRun (chainPaying, coinsOf, entriesOf, follows, followerIn, madeSource, noLookups)
import Haskoin.Indexer.Wallet.Follow.Pool (Pool (..))
import Haskoin.Indexer.Wallet.Follow.Steps (Context (..), Follower (..), Lookups (..), currentState, takeEntries)
import Haskoin.Indexer.Wallet.MadeChain (Made (..), addressOfName, coinbaseOf, spending)
import Haskoin.Indexer.Wallet.Rest.Range (ReadFailure (..))
import Haskoin.Indexer.Wallet.Web.Answers (fixedWalletSource)
import Haskoin.Indexer.Wallet.Web.Published (FirstSync (..), Published (..), Serving (..))
import Haskoin.Indexer.Web.Answers (noNode)
import Haskoin.Indexer.Web.Health (defaultHealthLimits)
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Indexer.WebCalls (Reply (..), get, serveSource)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Transaction.Common (OutPoint (..), Tx, txHash)
import Test.Hspec

spec :: Spec
spec = do
  describe "the routes over the follower's readers" $
    it "answer at every step of the follower, with success, as the routes on the wallet and the mempool that it holds then" $
      withFolderOf [] steppedAnswers `shouldReturn` []
  describe "what a value of the follower says of itself" $ do
    it "names a first sync while the follower reads the node's chain: the wallet's newest height, and the node's" $
      withState (\state -> (webPublishedOf state {stage = Syncing, nodeHeight = Just 9}).firstSync) `shouldReturn` Just FirstSync {height = 2, nodeHeight = 9}
    it "warns while the node is behind the index, with the sentence of the follower without its last period" $
      withState (\state -> (webPublishedOf state {stage = NodeBehind 5 7}).warnings) `shouldReturn` ["The node is behind the index (its height 5, the index's 7). The index waits for it"]
    it "warns once the follower ended, with its reason" $
      withState (\state -> (webPublishedOf state {stage = Ended "A failure that lasts."}).warnings) `shouldReturn` ["The wallet index stopped. A failure that lasts"]
    it "names no first sync and warns of nothing while the follower follows the node" $
      withState (\state -> let published = webPublishedOf state {stage = Following} in (published.firstSync, published.warnings)) `shouldReturn` (Nothing, [])

-- | The names that the blocks pay, by height.
names :: [String]
names = ["w0", "x1", "w1", "x3", "w2", "x5", "w3", "x7", "w4", "x9", "w5", "x11"]

-- | The blocks: block h pays 50 coins to its name.
chain :: [Made]
chain = chainPaying names

-- | The coinbase of block h, as 'chainPaying' makes it.
coinbaseAt :: Int -> Tx
coinbaseAt height = coinbaseOf height 0 (names !! height) 5000000000

-- | The transaction of the mempool after block h: it spends the coin of
-- block h, and pays 10 coins to w(h mod 6) and the rest to x, less a fee
-- of 10,000: 5,000,000,000 - 1,000,000,000 - 10,000 = 3,999,990,000.
pooledAfter :: Int -> Tx
pooledAfter height = spending [OutPoint {hash = txHash (coinbaseAt height), index = 0}] [("w" <> show (height `mod` 6), 1000000000), ("x", 3999990000)]

-- | The follower steps through the blocks, and takes the transaction of
-- the mempool after each; at each step, the questions through its
-- readers and through routes on the wallet and the mempool of that step.
-- The questions whose answers differ, or fail through the readers, by
-- step.
steppedAnswers :: FilePath -> IO [(String, ByteString)]
steppedAnswers folder = do
  -- The node gives the coin of every block: no transaction waits for one
  let coins = coinsOf (map coinbaseAt [0 .. length names - 1])
      lookups = noLookups {coins = \outpoints -> pure (Right (Map.restrictKeys coins (Set.fromList outpoints)))}
  run <- followerIn folder lookups (\_ -> pure ()) (madeSource chain)
  (joined, _) <- serveSource defaultLimits (followerSource serving run.readers)
  differences <- newIORef []
  let ask step = do
        state <- currentState run
        (fixed, _) <- serveSource defaultLimits =<< fixedWalletSource serving Published {wallet = state.wallet, mempool = state.pool.layer, firstSync = Nothing, warnings = []}
        found <- forM questions $ \question -> do
          (mine, theirs) <- (,) <$> get joined question <*> get fixed question
          pure [(step, question) | mine /= theirs || mine.status /= 200]
        modifyIORef' differences (<> concat found)
  forM_ (zip [0 ..] chain) $ \(height, one) -> do
    follows run one.checked
    ask ("block " <> show height)
    state <- currentState run
    _ <- takeEntries run state (entriesOf [pooledAfter height])
    ask ("mempool after block " <> show height)
  closeFollower run.readers
  readIORef differences

-- | The questions of haskoin-wallet about w0 to w5, and the best block.
questions :: [ByteString]
questions =
  ["/address/balances?addresses=" <> listed, "/address/unspent?addresses=" <> listed, "/block/best?notx=true"]
    <> ["/address/" <> address <> "/transactions" | address <- addresses]
  where
    addresses = [maybe (error "an address with no text") T.encodeUtf8 (addrToText btcRegTest (addressOfName btcRegTest ("w" <> show n))) | n <- [0 .. 5 :: Int]]
    listed = BC.intercalate "," addresses

-- | What the routes ask the node: nothing that these questions need.
serving :: Serving
serving =
  Serving
    { network = btcRegTest,
      node = noNode defaultHealthLimits btcRegTest "0.1.0",
      readBlock = \_ -> pure (Left (Failed (Rest.NotFound "not asked")))
    }

-- | Something of the state of a follower after blocks 0 to 2.
withState :: (Follower -> a) -> IO a
withState pick = withFolderOf [] $ \folder -> do
  run <- followerIn folder noLookups (\_ -> pure ()) (madeSource chain)
  mapM_ (\one -> follows run one.checked) (take 3 chain)
  picked <- pick <$> currentState run
  closeFollower run.readers
  pure picked
