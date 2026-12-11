{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | What a reader of the answers of wallet mode may count on while the
-- follower runs, and after a stop at any write of its index (a crash or
-- a kill) and a start again as the program starts it: the index opened
-- from its folder, brought to the node's chain, and given the node's
-- mempool: a whole list, as Bitcoin Core gives it, or a comparison with
-- the follower's, as with Bitcoin Cash Node. The node is played by the test, on made blocks and
-- transactions ("Haskoin.Indexer.Wallet.Follow.FollowerRun"). While the
-- follower is stopped, the node stays, or goes on by one step of the
-- scenario: a transaction may leave its mempool, or a block its chain,
-- then. A stop comes at a write, or between two steps, when the follower
-- writes nothing.
--
-- A reader such as @hw@ keeps the transactions that the answers showed
-- it. It forgets one only when the left ids name it, so a transaction
-- that leaves the answers must be among the left ids before.
--
-- Each scenario says what it plays in its name.
module Haskoin.Indexer.Wallet.Follow.StopsSpec (spec) where

import Control.Exception (Exception, throwIO, try)
import Control.Monad (forM, forM_, when)
import Data.ByteString (ByteString)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds, addressKinds)
import Haskoin.Indexer.Layers.Mempool (AddressPool (..), addressPool)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Wallet.Follow (closeFollower)
import Haskoin.Indexer.Wallet.Follow.FollowerRun
import Haskoin.Indexer.Wallet.Follow.Pool (Pool (..))
import Haskoin.Indexer.Wallet.Follow.Steps
import Haskoin.Indexer.Wallet.Index
import Haskoin.Indexer.Wallet.MadeChain hiding (Coin)
import Haskoin.Indexer.Wallet.Rest.Block (CheckedBlock)
import Haskoin.Indexer.Wallet.View (addressTxRefs)
import Haskoin.Indexer.Wallet.WalletRun (storeContents)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Store.Data (TxRef (..))
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxHash, txHash)
import Test.Hspec

spec :: Spec
spec = forM_ [spendLeaves, spendLeavesFar, keyEntersLate] $ \scenario -> describe scenario.name $ do
  describe "a follower that never stops" $
    it "keeps every transaction that an answer showed in the answers, or among the left ids" $ do
      lost <- withFolderOf [] $ \folder -> do
        shown <- newIORef Set.empty
        lostRef <- newIORef Set.empty
        current <- newIORef Nothing
        let look played = watch played.run shown >>= \gone -> modifyIORef' lostRef (Set.union gone)
        played <- playedIn scenario folder (\_ -> readIORef current >>= mapM_ look)
        writeIORef current (Just played)
        forM_ scenario.steps (\step -> play played step >> look played)
        closeFollower played.run.readers
        readIORef lostRef
      Set.toList lost `shouldBe` []
  forM_ [WholeList, Comparison] $ \start -> beforeAll (replays scenario start) $ describe ("a follower stopped at any write of its index, then started again " <> startName start) $ do
    it ("is stopped at each of the writes of the scenario, which are more than " <> show scenario.writes) $ \(_, stops) ->
      length [() | stop <- stops, AtWrite _ <- [stop.moment], stop.lag == 0] `shouldSatisfy` (> scenario.writes)
    it "ends with the store of a follower that never stopped" $ \(clean, stops) ->
      [(stop.moment, stop.lag) | stop <- stops, stop.store /= clean] `shouldBe` []
    it "shows again, or names as left, every transaction that an answer showed before the stop" $ \(_, stops) ->
      [(stop.moment, stop.lag, Set.toList (Set.difference stop.shown stop.known)) | stop <- stops, not (Set.isSubsetOf stop.shown stop.known)] `shouldBe` []

-- | How a start takes the node's mempool.
data Start
  = -- | a whole list ('replaceStep')
    WholeList
  | -- | a comparison with the follower's ('mendStep')
    Comparison

-- | The words of a start in the name of a case.
startName :: Start -> String
startName = \case
  WholeList -> "with the node's whole mempool"
  Comparison -> "with a comparison of the node's mempool and its own"

-- | What the node does, and every block and transaction that it gives.
data Scenario = Scenario
  { -- | what it plays
    name :: String,
    steps :: [Step],
    -- | every block that the node may give
    blocks :: [Made],
    -- | the transactions of the blocks and of the mempool: the node gives
    -- their outputs
    txs :: [Tx],
    -- | fewer writes than the scenario makes: a check of the scenario
    writes :: Int,
    -- | how the follower reads a block, at a step and at a start: as the
    -- node's best block ('follows'), or in a read up to a best block
    -- above it ('followsTo')
    follow :: Context -> CheckedBlock -> IO ()
  }

-- | What the node does at a step, and its chain and mempool after it.
data Step = Step
  { act :: Context -> IO (),
    chain :: [Made],
    mempool :: [Tx]
  }

-- | A stop of the follower.
data Stop = Stop
  deriving (Show)

instance Exception Stop

-- | When the follower stops.
data Moment
  = -- | at the point of a write, by its number from 1
    AtWrite !Int
  | -- | after a step, by its number from 1
    AfterStep !Int
  deriving (Eq, Show)

-- | A run stopped, then started again.
data Stopped = Stopped
  { moment :: !Moment,
    -- | the steps that the node went on while the follower was stopped
    lag :: !Int,
    -- | the contents of the store at the end of the scenario
    store :: ![(String, ByteString)],
    -- | the ids that the answers showed before the stop
    shown :: !(Set TxHash),
    -- | the ids that the answers show after the start, and the left ids
    known :: !(Set TxHash)
  }

-- | The store of a run that never stops, and runs stopped at each point
-- of a write of that run and after each step, with the node still and a
-- step on.
replays :: Scenario -> Start -> IO ([(String, ByteString)], [Stopped])
replays scenario start = do
  (clean, total) <- withFolderOf [] $ \folder -> do
    count <- newIORef (0 :: Int)
    played <- playedIn scenario folder (\_ -> modifyIORef' count (+ 1))
    forM_ scenario.steps (play played)
    final <- currentState played.run >>= storeContents . (\follower -> follower.wallet)
    closeFollower played.run.readers
    (final,) <$> readIORef count
  let moments = map AtWrite [1 .. total] <> map AfterStep [1 .. length scenario.steps]
  (clean,) <$> sequence [stoppedAt scenario start moment lag | moment <- moments, lag <- [0, 1]]

-- | The scenario stopped at a moment, then the follower started again on
-- the node's state after the step of the stop, or after so many steps
-- more, and the scenario played to its end.
stoppedAt :: Scenario -> Start -> Moment -> Int -> IO Stopped
stoppedAt scenario start moment lag = withFolderOf [] $ \folder -> do
  count <- newIORef (0 :: Int)
  shown <- newIORef Set.empty
  current <- newIORef Nothing
  let point _ = do
        readIORef current >>= mapM_ (\played -> watch played.run shown)
        n <- atomicModifyIORef' count (\c -> (c + 1, c + 1))
        when (AtWrite n == moment) (throwIO Stop)
  played <- playedIn scenario folder point
  writeIORef current (Just played)
  done <- newIORef (0 :: Int)
  let stepped n = writeIORef done n >> when (AfterStep n == moment) (throwIO Stop)
  stopped <- try (forM_ (zip [1 ..] scenario.steps) (\(n, step) -> play played step >> watch played.run shown >> stepped n))
  closeFollower played.run.readers
  either (\Stop -> pure ()) (\() -> expectationFailure ("no stop at " <> show moment)) stopped
  -- The node is at its state after the step of the stop, or after so
  -- many steps more
  finished <- readIORef done
  let last' = case moment of
        AtWrite _ -> finished
        AfterStep _ -> finished - 1
      at = min (length scenario.steps - 1) (last' + lag)
      node = scenario.steps !! at
  again <- playedIn scenario folder (\_ -> pure ())
  writeIORef again.nodePool node.mempool
  rejoin scenario again.run start node
  known <- withReader again.run.readers (\follower -> Set.union (walletLeft follower.wallet) <$> answered follower)
  forM_ (drop (at + 1) scenario.steps) (play again)
  store <- currentState again.run >>= storeContents . (\follower -> follower.wallet)
  closeFollower again.run.readers
  shownBefore <- readIORef shown
  pure Stopped {moment, lag, store, shown = shownBefore, known}

-- | A follower and the mempool of the node that the test plays.
data Played = Played
  { run :: Context,
    -- | the node's mempool now
    nodePool :: IORef [Tx]
  }

-- | A follower of a wallet opened in a folder, whose node gives the
-- blocks and the outputs of the transactions of a scenario, and holds
-- the mempool that the test sets.
playedIn :: Scenario -> FilePath -> (Point -> IO ()) -> IO Played
playedIn scenario folder point = do
  nodePool <- newIORef []
  let coins = coinsOf scenario.txs
      lookups =
        Lookups
          { coins = \outpoints -> pure (Right (Map.restrictKeys coins (Set.fromList outpoints))),
            stillHeld = \txids -> (\pool -> Right (Map.restrictKeys (entriesOf pool) (Set.fromList txids))) <$> readIORef nodePool
          }
  run <- followerIn folder lookups point (madeSource scenario.blocks)
  pure Played {run, nodePool}

-- | A step played: the node's mempool set, then the follower's step.
play :: Played -> Step -> IO ()
play played step = writeIORef played.nodePool step.mempool >> step.act played.run

-- | The step of a block that comes, on the node's chain after it, as the
-- follower of a scenario reads it.
blockStep :: (Context -> CheckedBlock -> IO ()) -> [Made] -> [Tx] -> Step
blockStep follow chain mempool = Step {act = \run -> follow run (last chain).checked, chain, mempool}

-- | The step of the newest block that leaves, on the node's chain after
-- it.
undoStep :: [Made] -> [Tx] -> Step
undoStep chain mempool = Step {act = undoes, chain, mempool}

-- | The step of transactions that come to the mempool.
cameStep :: [Made] -> [Tx] -> [Tx] -> Step
cameStep chain txs mempool = Step {act = \run -> currentState run >>= \follower -> () <$ takeEntries run follower (entriesOf txs), chain, mempool}

-- | The step of transactions that leave the mempool with no block.
leftStep :: [Made] -> [Tx] -> [Tx] -> Step
leftStep chain txs mempool = Step {act = \run -> currentState run >>= \follower -> () <$ leaveStep run follower (map txHash txs), chain, mempool}

-- | Brings a follower just opened to the node's chain as a start does:
-- the blocks that the node does not hold undone, the node's blocks above
-- read, then the node's mempool, as the start takes it. The mempool
-- layer of a follower just opened is empty: a comparison finds nothing
-- gone.
rejoin :: Scenario -> Context -> Start -> Step -> IO ()
rejoin scenario run start node = do
  follower <- currentState run
  let wallet = follower.wallet
      top = newestHeight wallet
  if top >= 0 && (top >= length node.chain || newestHash wallet /= Just (node.chain !! top).hash)
    then undoes run >> rejoin scenario run start node
    else do
      forM_ (drop (newestHeight wallet + 1) node.chain) (scenario.follow run . (.checked))
      now <- currentState run
      () <$ case start of
        WholeList -> replaceStep run now (entriesOf node.mempool)
        Comparison -> mendStep run now [] (entriesOf node.mempool)

-- | Reads the answers of the state given to the readers, as a reader
-- does: adds the ids that they show to those shown before, and gives
-- those shown before that are now neither in an answer nor among the
-- left ids.
watch :: Context -> IORef (Set TxHash) -> IO (Set TxHash)
watch run shown = withReader run.readers $ \follower -> do
  now <- answered follower
  earlier <- readIORef shown
  writeIORef shown (Set.union earlier now)
  pure (Set.difference earlier (Set.union now (walletLeft follower.wallet)))

-- | The ids that the answers about the wallet's addresses show: those of
-- the chain, and those of the mempool.
answered :: Follower -> IO (Set TxHash)
answered follower = do
  confirmed <- forM names $ \name -> either fail (pure . map (\ref -> ref.txid)) =<< addressTxRefs follower.wallet (addressOfName btcRegTest name)
  let pooled = [txid | name <- names, Just at <- [addressPool follower.pool.layer (keyOfName kinds name)], (_, txid) <- Set.toList at.txs]
  pure (Set.fromList (concat confirmed <> pooled))
  where
    names = ["w" <> show i | i <- [0 .. 7 :: Int]]

-- | The kinds of address of regtest.
kinds :: AddressKinds
kinds = addressKinds btcRegTest

-- * A spend that leaves the mempool

-- | Blocks 0 to 6; a mempool payment from w0 to w1 that block 7
-- confirms; a spend of it that comes to the mempool, leaves with no
-- block, and comes back in block 10; block 12; the 5 newest blocks
-- undone (block 8 is folded), which takes the spend out of the chain;
-- and a rival branch of 6 blocks whose second confirms the spend again.
spendLeaves :: Scenario
spendLeaves = spendLeavesBy "a spend that leaves the mempool, comes back in a block, and leaves the chain in an undo below the folds" 60 follows

-- | 'spendLeaves', each block read up to the node's best block at height
-- 23. More than 10 blocks below it, a fold is due at 3 + 6 = 9 blocks:
-- blocks 0 to 5 fold at block 8, and the undo of blocks 12 to 8 stays in
-- the tip layer. Block 13 of the rival branch is the first within 10 of
-- it: its fold takes every block of the 8 of the layer but the newest 3,
-- blocks 6 to 10.
spendLeavesFar :: Scenario
spendLeavesFar = spendLeavesBy "a spend that leaves the mempool, comes back in a block, and leaves the chain, read up to height 23: a fold of 6 blocks far below it, then of 5 at the first block within 10 of it" 30 (\run -> followsTo run 23)

-- | The scenario of 'spendLeaves', with its name and its check of the
-- writes, as a follower reads its blocks.
spendLeavesBy :: String -> Int -> (Context -> CheckedBlock -> IO ()) -> Scenario
spendLeavesBy name writes follow =
  Scenario
    { name,
      steps =
        [blockStep follow (take (h + 1) chainA) [] | h <- [0 .. 6]]
          <> [ cameStep (take 7 chainA) [payW1] [payW1],
               blockStep follow (take 8 chainA) [],
               cameStep (take 8 chainA) [spendW1] [spendW1],
               leftStep (take 8 chainA) [spendW1] []
             ]
          <> [blockStep follow (take (h + 1) chainA) [] | h <- [8 .. 12]]
          <> [undoStep (take h chainA) [] | h <- [12, 11 .. 8]]
          <> [blockStep follow (take 8 chainA <> take n rival) [] | n <- [1 .. 6]],
      blocks = chainA <> rival,
      txs = concat (txsA <> txsRival),
      writes,
      follow
    }
  where
    chainA = madeChain kinds mempty genesisPrev 0 0 txsA
    txsA =
      [[coinbaseOf 0 0 "w0" 5000000000]]
        <> [[coinbaseOf h 0 ("x" <> show h) 5000000000] | h <- [1 .. 6]]
        <> [[coinbaseOf 7 0 "x7" 5000000000, payW1], [coinbaseOf 8 0 "x8" 5000000000], [coinbaseOf 9 0 "x9" 5000000000], [coinbaseOf 10 0 "x10" 5000000000, spendW1]]
        <> [[coinbaseOf h 0 ("x" <> show h) 5000000000] | h <- [11, 12]]
    rival = madeChain kinds (outpointsOf [payW1]) (chainA !! 7).hash 8 9 txsRival
    txsRival = [[coinbaseOf 8 9 "x8" 5000000000], [coinbaseOf 9 9 "x9" 5000000000, spendW1]] <> [[coinbaseOf h 9 ("x" <> show h) 5000000000] | h <- [10 .. 13]]
    -- w0's 50 coins to w1, less a fee of 10,000
    payW1 = spending [OutPoint {hash = txHash (coinbaseOf 0 0 "w0" 5000000000), index = 0}] [("w1", 4999990000)]
    -- w1's coin to a stranger, less a fee of 10,000
    spendW1 = spending [OutPoint {hash = txHash payW1, index = 0}] [("x20", 4999980000)]

-- * A key that enters the window late

-- | Block 0 pays a stranger, and block 1 pays w4, which the window does
-- not hold: it holds w0 to w2. A mempool payment to w2 makes w3 to w5
-- enter, and the tip layer then finds block 1's payment to w4. Block 1
-- leaves the chain, and a rival branch of 3 blocks confirms the payment
-- to w2.
keyEntersLate :: Scenario
keyEntersLate =
  Scenario
    { name = "a key that a mempool transaction makes enter the window, paid by a block of the tip layer that then leaves the chain",
      steps =
        [ blockStep follows (take 1 chainB) [],
          blockStep follows chainB [],
          cameStep chainB [payW2] [payW2],
          undoStep (take 1 chainB) [payW2],
          blockStep follows (take 1 chainB <> take 1 rival) [payW2]
        ]
          <> [blockStep follows (take 1 chainB <> take n rival) [] | n <- [2, 3]],
      blocks = chainB <> rival,
      txs = concat (txsB <> txsRival),
      writes = 3,
      follow = follows
    }
  where
    chainB = madeChain kinds mempty genesisPrev 0 0 txsB
    txsB = [[coinbaseOf 0 0 "x0" 5000000000], [coinbaseOf 1 0 "w4" 5000000000]]
    rival = madeChain kinds (outpointsOf (concat (take 1 txsB))) (chainB !! 0).hash 1 9 txsRival
    txsRival = [[coinbaseOf 1 9 "x1" 5000000000], [coinbaseOf 2 9 "x2" 5000000000, payW2], [coinbaseOf 3 9 "x3" 5000000000]]
    -- the stranger's coin of block 0 to w2, less a fee of 10,000
    payW2 = spending [OutPoint {hash = txHash (coinbaseOf 0 0 "x0" 5000000000), index = 0}] [("w2", 4999990000)]
