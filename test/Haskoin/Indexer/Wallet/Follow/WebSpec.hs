{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The routes of wallet mode over the follower's readers, while the
-- follower steps on made blocks and transactions of the mempool: each
-- answer through them is the answer of the routes on the wallet and the
-- mempool that the follower holds at that step. What the follower says
-- of itself in @\/health@. And what the routes answer while the node is
-- behind the index: no mempool, whose transactions may be confirmed
-- already by blocks of the index.
--
-- The wallet watches w0, w1... with a lookahead of 3 at first
-- ("Haskoin.Indexer.Wallet.Follow.FollowerRun"). Block h pays 50 coins
-- to a name; a transaction of the mempool then spends that coin, and pays
-- 10 coins to w(h mod 6) and the rest to x.
module Haskoin.Indexer.Wallet.Follow.WebSpec (spec) where

import Control.Monad (forM, forM_, when, (>=>))
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BC
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text.Encoding qualified as T
import Data.Word (Word64)
import Haskoin.Address (addrToText)
import Haskoin.Indexer.Answers (Limits (..), Start)
import Haskoin.Indexer.Hex qualified as Hex
import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.Layers.Mempool (memberIds)
import Haskoin.Indexer.Node.Rest.Client qualified as Rest
import Haskoin.Indexer.RegtestAnswers (addressTxsFrom, unspentsFrom)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Settled.FullTxs (foundTransactions)
import Haskoin.Indexer.Settled.Index (Failure (..))
import Haskoin.Indexer.Wallet.Follow (closeFollower, followerSource, webPublishedOf)
import Haskoin.Indexer.Wallet.Follow.Course (Stage (..))
import Haskoin.Indexer.Wallet.Follow.FollowerRun (chainPaying, coinsOf, entriesOf, followerIn, follows, madeSource, noLookups)
import Haskoin.Indexer.Wallet.Follow.Pool (Pool (..), cameOf)
import Haskoin.Indexer.Wallet.Follow.Steps (Context (..), Follower (..), Lookups (..), currentState, give, sweepStep, takeEntries)
import Haskoin.Indexer.Wallet.Index (WalletSync (..), walletTip)
import Haskoin.Indexer.Wallet.MadeChain (Made (..), addressOfName, coinbaseOf, genesisPrev, madeChain, spending)
-- Without its fields, which would make the field stage of a follower ambiguous

import Haskoin.Indexer.Wallet.Node.Kind (programAdvice)
import Haskoin.Indexer.Wallet.Rest.Range (ReadFailure (..))
import Haskoin.Indexer.Wallet.Store.Small (Carried (..), writeCarried)
import Haskoin.Indexer.Wallet.Tip (TipBlock (..))
import Haskoin.Indexer.Wallet.Web.Answers (fixedWalletSource)
import Haskoin.Indexer.Wallet.Web.Published (Published (..), Serving (..), SyncRun (SyncRun))
import Haskoin.Indexer.Web.Answers (Answers (..), noNode, withAnswers)
import Haskoin.Indexer.Web.Health (Course (..), defaultHealthLimits, onCourse)
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Indexer.WebCalls (Reply (..), get, serveSource)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Network.Data (Net (..))
import Haskoin.Store.Data (Balance (..), Transaction (..), TxRef (..), Unspent (..))
import Haskoin.Store.WebCommon (StartParam (..))
import Haskoin.Transaction.Common (OutPoint (..), Satoshi (..), Tx, TxHash (..), txHash)
import Test.Hspec

spec :: Spec
spec = do
  describe "the routes over the follower's readers" $
    it "answer at every step of the follower, with success, as the routes on the wallet and the mempool that it holds then" $
      withFolderOf [] steppedAnswers `shouldReturn` []
  describe "what a value of the follower says of itself" $ do
    it "says how far the follower reads the node's chain while it reads it: the wallet's newest height, and the node's" $
      withState (\state -> (webPublishedOf state {stage = Syncing, nodeHeight = Just 9}).course) `shouldReturn` Course {reading = Just (2, 9), stopped = Nothing, poolLeftOut = False, chainApart = False, poolHeld = Just 0}
    it "warns while the node is behind the index, with the sentence of the follower" $
      withState (\state -> (webPublishedOf state {stage = NodeBehind 5 7}).warnings) `shouldReturn` ["The node is behind the index (its height 5, the index's 7). The index waits for it."]
    it "says that the answers leave the node's mempool out while the node is behind the index" $
      withState (\state -> (webPublishedOf state {stage = NodeBehind 5 7}).course) `shouldReturn` Course {reading = Nothing, stopped = Nothing, poolLeftOut = True, chainApart = False, poolHeld = Just 0}
    it "warns while the node's REST and RPC disagree, with the sentence of the follower" $
      withState (\state -> (webPublishedOf state {stage = NodeDisagrees "The node's REST and its RPC disagree. Its REST: The node has no block at height 7 yet."}).warnings)
        `shouldReturn` ["The node's REST and its RPC disagree. Its REST: The node has no block at height 7 yet. The index stays where it is, and asks the node again after a pause."]
    it "says that the answers stand on a chain that the node may have left while the node's REST and RPC disagree" $
      withState (\state -> (webPublishedOf state {stage = NodeDisagrees "The node's REST and its RPC disagree. Its REST: The node has no block at height 7 yet."}).course)
        `shouldReturn` Course {reading = Nothing, stopped = Nothing, poolLeftOut = False, chainApart = True, poolHeld = Just 0}
    it "counts the pending entries of its mempool, which the answers lack, as the transactions held" $
      -- The child of T waits for the output of T, which the node does not give
      withState (\state -> (webPublishedOf state {pool = state.pool {pending = Map.mapMaybe cameOf (entriesOf [payW2])}}).course.poolHeld)
        `shouldReturn` Just 1
    it "says why the follower ended, once it did, and gives no warning: the check of the node fails with the reason" $
      withState (\state -> let published = webPublishedOf state {stage = Ended "A failure that lasts."} in (published.course, published.warnings))
        `shouldReturn` (Course {reading = Nothing, stopped = Just "A failure that lasts.", poolLeftOut = False, chainApart = False, poolHeld = Just 0}, [])
    it "names a new first sync that carries the ids of the index before it, with the stage, and leaves its warning to /health" $
      withCarriedState (\state -> let published = webPublishedOf state {stage = Following} in (published.syncing, published.warnings))
        `shouldReturn` (Just (SyncRun NewSyncRuns Following), [])
    it "names the new first sync with the stage of a read by height" $
      withCarriedState (\state -> (webPublishedOf state {stage = Syncing, nodeHeight = Just 9}).syncing) `shouldReturn` Just (SyncRun NewSyncRuns Syncing)
    it "follows its course, with no transaction held, and warns of nothing while the follower follows the node" $
      withState (\state -> let published = webPublishedOf state {stage = Following} in (published.course, published.warnings)) `shouldReturn` (onCourse {poolHeld = Just 0}, [])
  describe "a node behind the index, whose mempool holds again T, which a folded block of the index confirms, and a child of T" $
    aroundAll (\action -> withFolderOf [] (behindRun >=> action)) $ do
      -- T pays w1 the 50 coins of w0, less 10,000: 4,999,990,000; its
      -- child pays w2 those less 10,000: 4,999,980,000
      it "counts T once in the balances while the node is behind, and its child not" $ \run ->
        run.behind.balances `shouldBe` [balanceOf "w0" 0 0 0 2 5000000000, balanceOf "w1" 4999990000 0 1 1 4999990000, balanceOf "w2" 0 0 0 0 0]
      it "lists T once among the transactions of w0 and of w1 while the node is behind" $ \run ->
        run.behind.txids `shouldBe` [[txHash payW1, txHash coinbase0], [txHash payW1], []]
      it "gives the output of T once among the unspent outputs while the node is behind" $ \run ->
        run.behind.unspent `shouldBe` [OutPoint {hash = txHash payW1, index = 0}]
      it "keeps T and its child in the mempool layer while the node is behind" $ \run ->
        run.kept `shouldBe` sort [txHash payW1, txHash payW2]
      -- hw asks for the parents of its pending transactions at each sync:
      -- a refusal says that the id is unknown, and fails the sync
      it "leaves the child of T out of the transactions asked by id while the node is behind, and does not refuse it" $ \run ->
        run.childAsked `shouldBe` Right []
      it "leaves the child of T out of the raw transactions asked by id while the node is behind, and does not refuse it" $ \run ->
        run.childRaw `shouldBe` Right []
      -- As the whole index, which has no start at a hash that it does not
      -- know: the list starts at its newest entry
      it "gives no start to a list that starts at the child of T while the node is behind, and does not refuse it" $ \run ->
        run.childStart `shouldBe` Right Nothing
      -- A transaction that came while the node was behind, or before a
      -- start while it is behind, reaches the node's list, not the layer
      it "leaves out of the transactions asked by id, while the node is behind, an id that only the node's last list of its mempool holds, and does not refuse it" $ \run ->
        run.listedAsked `shouldBe` Right []
      it "leaves out too, while the node is behind, an id that neither the index nor the node's mempool holds" $ \run ->
        run.otherAsked `shouldBe` Right []
      it "counts T once and its child again in the balances once the node is level and the sweep has run" $ \run ->
        run.level.balances `shouldBe` [balanceOf "w0" 0 0 0 2 5000000000, balanceOf "w1" 0 0 0 2 4999990000, balanceOf "w2" 0 4999980000 1 1 4999980000]
      it "lists T once and its child again among the transactions once the node is level" $ \run ->
        run.level.txids `shouldBe` [[txHash payW1, txHash coinbase0], [txHash payW2, txHash payW1], [txHash payW2]]

-- | The names that the blocks pay, by height.
names :: [String]
names = ["w0", "x1", "w1", "x3", "w2", "x5", "w3", "x7", "w4", "x9", "w5", "x11"]

-- | The blocks: block h pays 50 coins to its name.
chain :: [Made]
chain = chainPaying names

-- | The coinbase of block h, as 'chainPaying' makes it.
coinbaseAt :: Int -> Tx 'BtcRegTest
coinbaseAt height = coinbaseOf height 0 (names !! height) 5000000000

-- | The transaction of the mempool after block h: it spends the coin of
-- block h, and pays 10 coins to w(h mod 6) and the rest to x, less a fee
-- of 10,000: 5,000,000,000 - 1,000,000,000 - 10,000 = 3,999,990,000.
pooledAfter :: Int -> Tx 'BtcRegTest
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
  (joined, _) <- serveSource defaultLimits =<< followerSource serving run.readers
  differences <- newIORef []
  let ask step = do
        state <- currentState run
        (fixed, _) <- serveSource defaultLimits =<< fixedWalletSource serving Published {wallet = state.wallet, mempool = state.pool.layer, heldBack = const False, course = onCourse, syncing = Nothing, warnings = [], switched = Nothing}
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
    addresses = [T.encodeUtf8 (addrToText (addressOfName btcRegTest ("w" <> show n))) | n <- [0 .. 5 :: Int]]
    listed = BC.intercalate "," addresses

-- | What the routes ask the node: nothing that these questions need.
serving :: Serving 'BtcRegTest
serving =
  Serving
    { network = btcRegTest,
      node = noNode defaultHealthLimits btcRegTest "0.1.0",
      readBlock = \_ -> pure (Left (Failed (Rest.NotFound "not asked"))),
      nodeFacts = pure Nothing,
      advice = programAdvice
    }

-- | Something of the state of a follower after blocks 0 to 2.
withState :: (Follower 'BtcRegTest -> a) -> IO a
withState = withStateAfter (\_ -> pure ())

-- | 'withState' for a wallet whose folder carries an id of the index
-- before it, to height 7: a new first sync.
withCarriedState :: (Follower 'BtcRegTest -> a) -> IO a
withCarriedState = withStateAfter (\folder -> writeCarried folder Carried {reach = 7, ids = Set.fromList [txHash payW1]})

-- | 'withState' after an action on the folder of the wallet, before it
-- opens.
withStateAfter :: (FilePath -> IO ()) -> (Follower 'BtcRegTest -> a) -> IO a
withStateAfter prepare pick = withFolderOf [] $ \folder -> do
  prepare folder
  run <- followerIn folder noLookups (\_ -> pure ()) (madeSource chain)
  mapM_ (\one -> follows run one.checked) (take 3 chain)
  picked <- pick <$> currentState run
  closeFollower run.readers
  pure picked

-- | What the routes answered about w0, w1 and w2 at one moment.
data Answered = Answered
  { balances :: [Balance 'BtcRegTest],
    -- | the ids of the transactions of each address, newest first
    txids :: [[TxHash]],
    -- | the unspent outputs of the three
    unspent :: [OutPoint]
  }
  deriving (Eq, Show)

-- | The answers while the node is behind, the members of the mempool
-- layer then, and the answers once the node is level.
data BehindRun = BehindRun
  { behind :: Answered,
    kept :: [TxHash],
    -- | the ids that the routes answer for the child of T while the node
    -- is behind, or their refusal
    childAsked :: Either Failure [TxHash],
    -- | the raw transactions that the routes answer for the child of T,
    -- and the start of a list at the child of T, while the node is
    -- behind; or their refusal
    childRaw :: Either Failure [ByteString],
    childStart :: Either Failure (Maybe Start),
    -- | the ids answered for an id that only the node's list holds, and
    -- for an id that nothing holds, while the node is behind; or their
    -- refusal
    listedAsked :: Either Failure [TxHash],
    otherAsked :: Either Failure [TxHash],
    level :: Answered
  }

-- | Block 0 pays 50 coins to w0.
coinbase0 :: Tx 'BtcRegTest
coinbase0 = coinbaseOf 0 0 "w0" 5000000000

-- | T: it spends the coin of block 0, and pays w1.
payW1 :: Tx 'BtcRegTest
payW1 = spending [OutPoint {hash = txHash coinbase0, index = 0}] [("w1", 4999990000)]

-- | The child of T: it spends the output of T, and pays w2.
payW2 :: Tx 'BtcRegTest
payW2 = spending [OutPoint {hash = txHash payW1, index = 0}] [("w2", 4999980000)]

-- | Block 0 pays w0, block 1 holds T, blocks 2 to 5 pay x2 to x5: block
-- 5 makes the follower fold blocks 0 to 2.
behindChain :: [Made]
behindChain = madeChain (addressKinds btcRegTest) Map.empty genesisPrev 0 0 ([[coinbase0], [coinbaseOf 1 0 "x1" 5000000000, payW1]] <> [[coinbaseOf height 0 ("x" <> show height) 5000000000] | height <- [2 .. 5]])

-- | The follower reads the chain; the node falls behind, at height 0, and
-- its mempool holds T and its child, and a transaction 2222… that the
-- node listed and that never reached the layer; then the node is level
-- again: its blocks confirmed T, and its mempool holds the child. The
-- follower's steps, as its chain part runs them (the stage and the
-- node's list given, the sweep).
behindRun :: FilePath -> IO BehindRun
behindRun folder = do
  nodePool <- newIORef [payW1, payW2]
  let coins = coinsOf [coinbase0]
      lookups =
        Lookups
          { coins = \outpoints -> pure (Right (Map.restrictKeys coins (Set.fromList outpoints))),
            stillHeld = \txids -> (\pool -> Right (Map.restrictKeys (entriesOf pool) (Set.fromList txids))) <$> readIORef nodePool
          }
  run <- followerIn folder lookups (\_ -> pure ()) (madeSource behindChain)
  mapM_ (\one -> follows run one.checked) behindChain
  read' <- currentState run
  when (any (\block -> block.hash == (behindChain !! 1).hash) (walletTip read'.wallet)) (fail "block 1 is not folded")
  give run read' {stage = NodeBehind 0 2, heldIds = Set.fromList [listedOnly]}
  currentState run >>= \follower -> () <$ takeEntries run follower (entriesOf [payW1, payW2])
  behind <- answeredBy run
  childAsked <- askedById run [txHash payW2]
  childRaw <- askedOf run (\answers -> answers.rawTransactions [txHash payW2])
  childStart <- askedOf run (\answers -> answers.startOf (startAt (txHash payW2)))
  listedAsked <- askedById run [listedOnly]
  otherAsked <- askedById run [Hex.txHash "1111111111111111111111111111111111111111111111111111111111111111"]
  kept <- (\follower -> sort (memberIds follower.pool.layer)) <$> currentState run
  writeIORef nodePool [payW2]
  currentState run >>= sweepStep run >>= either fail (\swept -> give run swept {stage = Following})
  level <- answeredBy run
  closeFollower run.readers
  pure BehindRun {behind, kept, childAsked, childRaw, childStart, listedAsked, otherAsked, level}
  where
    startAt (TxHash hash) = StartParamHash {hash}
    listedOnly = Hex.txHash "2222222222222222222222222222222222222222222222222222222222222222"

-- | One question to the routes, through the follower's readers.
askedOf :: Context 'BtcRegTest -> (Answers 'BtcRegTest -> IO a) -> IO a
askedOf run question = followerSource serving run.readers >>= \source -> withAnswers source question

-- | The ids of the transactions that the routes answer for ids, through
-- the follower's readers, or their refusal.
askedById :: Context 'BtcRegTest -> [TxHash] -> IO (Either Failure [TxHash])
askedById run txids =
  followerSource serving run.readers >>= \source -> withAnswers source $ \answers ->
    fmap (map (\tx -> tx.txid)) . (>>= foundTransactions) <$> answers.transactions txids

-- | What the routes answer through the follower's readers about w0, w1
-- and w2.
answeredBy :: Context 'BtcRegTest -> IO Answered
answeredBy run =
  followerSource serving run.readers >>= \source -> withAnswers source $ \answers -> do
    balances <- answers.balances addresses >>= either (fail . show) pure
    txids <- forM addresses $ \address -> map (\ref -> ref.txid) <$> (addressTxsFrom answers address (Limits 0 0 Nothing) >>= either (fail . show) pure)
    unspent <- map (\one -> one.outpoint) <$> (unspentsFrom answers addresses (Limits 0 0 Nothing) >>= either (fail . show) pure)
    pure Answered {balances, txids, unspent}
  where
    addresses = map (addressOfName btcRegTest) ["w0", "w1", "w2"]

-- | The balance of a name: confirmed, unconfirmed, outputs, transactions
-- and received.
balanceOf :: String -> Word64 -> Word64 -> Word64 -> Word64 -> Word64 -> Balance 'BtcRegTest
balanceOf name confirmed unconfirmed utxo txs received =
  Balance
    { address = addressOfName btcRegTest name,
      confirmed = Satoshi confirmed,
      unconfirmed = Satoshi unconfirmed,
      utxo,
      txs,
      received = Satoshi received
    }
