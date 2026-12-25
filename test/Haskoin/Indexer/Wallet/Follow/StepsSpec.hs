{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The steps of the follower of wallet mode on blocks made in the test
-- and on transactions of a mempool, with a node that the test plays: it
-- gives the outputs that the transactions spend, or not, and says which
-- transactions it still holds. Each case reads what the follower gave
-- its readers, as an answer would.
--
-- The wallet watches the names w0, w1... with a lookahead of 3: w0 to
-- w2 at first. Block 0 pays 50 coins to x0, which no chain watches.
module Haskoin.Indexer.Wallet.Follow.StepsSpec (spec) where

import Control.Exception (IOException, throwIO, try)
import Control.Monad (forM, when)
import Data.ByteString (ByteString)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Word (Word64)
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds, addressKinds)
import Haskoin.Indexer.Layers.Mempool (AddressPool (..), addressPool, memberIds)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Wallet.Follow (closeFollower)
import Haskoin.Indexer.Wallet.Follow.Course (Stage (..))
import Haskoin.Indexer.Wallet.Follow.FollowerRun (chainPaying, coinsOf, entriesOf, followerIn, follows, followsTo, madeSource, noLookups)
import Haskoin.Indexer.Wallet.Follow.Pool (Pool (..), pendingIds)
import Haskoin.Indexer.Wallet.Follow.Steps
import Haskoin.Indexer.Wallet.Index
import Haskoin.Indexer.Wallet.MadeChain
import Haskoin.Indexer.Wallet.Store (storeHeight)
import Haskoin.Indexer.Wallet.Store.Small (Carried (..), readCarried, readIds, writeCarried, writeFirstSync, writeIds)
import Haskoin.Indexer.Wallet.Tip (TipBlock (..))
import Haskoin.Indexer.Wallet.WalletRun
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Network.Data (Net (..))
import Haskoin.Transaction.Common (OutPoint (..), Tx, TxHash, txHash)
import Test.Hspec

spec :: Spec
spec = do
  describe "a transaction of the mempool" $ do
    it "that pays a watched key is in the mempool at that key, and its id is recent" $ withRun $ \run -> do
      run.came [payW0] True
      state <- peekReaders run.readers
      (txsAt state (key "w0"), Set.member (txHash payW0) (walletRecent state.wallet)) `shouldBe` ([txHash payW0], True)
    it "whose spent output the node does not give, and that the node still holds, waits as a pending entry" $ withRun $ \run -> do
      run.came [payW0] False
      state <- peekReaders run.readers
      (memberIds state.pool.layer, Set.toList (pendingIds state.pool)) `shouldBe` ([], [txHash payW0])
    it "whose spent output the node does not give, and that the node no longer holds, is dropped" $ withRun $ \run -> do
      run.cameNotHeld [payW0]
      state <- peekReaders run.readers
      (memberIds state.pool.layer, Set.toList (pendingIds state.pool)) `shouldBe` ([], [])
    it "that waited joins at the next change once the node gives its spent output" $ withRun $ \run -> do
      run.came [payW0] False
      run.came [] True
      state <- peekReaders run.readers
      (memberIds state.pool.layer, Set.toList (pendingIds state.pool)) `shouldBe` ([txHash payW0], [])
    it "that leaves with no block goes from the recent ids to the left ids" $ withRun $ \run -> do
      run.came [payW0] True
      run.leave [txHash payW0]
      state <- peekReaders run.readers
      (Set.member (txHash payW0) (walletRecent state.wallet), Set.member (txHash payW0) (walletLeft state.wallet)) `shouldBe` (False, True)
  describe "a block" $ do
    it "that confirms a transaction of the mempool takes it out of the mempool, and its id stays recent" $ withRun $ \run -> do
      run.came [payW0] True
      run.connect (block1 "x1" [payW0])
      state <- peekReaders run.readers
      (memberIds state.pool.layer, Set.member (txHash payW0) (walletRecent state.wallet)) `shouldBe` ([], True)
    it "that spends what a transaction of the mempool spends sends that transaction to the left ids" $ withRun $ \run -> do
      run.came [payW0] True
      run.connect (block1 "x1" [rivalOfPayW0])
      state <- peekReaders run.readers
      (memberIds state.pool.layer, Set.member (txHash payW0) (walletLeft state.wallet)) `shouldBe` ([], True)
    it "that moves the window finds a payment of the mempool to a key that enters" $ withRun $ \run -> do
      -- w5 is past the window w0 to w2 until a use of w2 makes it end at
      -- 2 + 3 = 5
      run.came [payW5] True
      earlier <- peekReaders run.readers
      run.connect (block1 "w2" [])
      later <- peekReaders run.readers
      (Set.member (txHash payW5) (walletRecent earlier.wallet), txsAt later (key "w5"), Set.member (txHash payW5) (walletRecent later.wallet))
        `shouldBe` (False, [txHash payW5], True)
    it "that makes a transaction of the mempool a wallet transaction records the mempool transaction that spends it" $ withRun $ \run -> do
      -- payW5 pays w5 and x5, and spendX5 spends its x5: once w5 enters,
      -- spendX5 spends an output of a wallet transaction
      run.came [payW5, spendX5] True
      run.connect (block1 "w2" [])
      state <- peekReaders run.readers
      Set.member (txHash spendX5) (walletRecent state.wallet) `shouldBe` True
  describe "a read up to the node's best block at height 30" $
    it "folds the 6 oldest of 9 blocks at block 8, 22 below it, and none at block 11: blocks 0 to 5 are folded, 6 to 11 are in the tip layer" $
      withFolderOf [] $ \folder -> do
        -- The small settings: far behind, more than 10 blocks below the
        -- node's best block, a fold is due at 3 + 6 = 9 blocks, not 3 + 3
        let made = chainPaying ["x" <> show h | h <- [0 .. 11 :: Int]]
        steps <- followerIn folder noLookups (\_ -> pure ()) (madeSource made)
        mapM_ (\one -> followsTo steps 30 one.checked) made
        state <- currentState steps
        closeFollower steps.readers
        (storeHeight (walletStore state.wallet), [block.height | block <- walletTip state.wallet]) `shouldBe` (5, [6, 7, 8, 9, 10, 11])
  describe "the ids that a new first sync carries" $ do
    -- The sync carries the id of the coinbase of block 1, which pays w1,
    -- and payW0, which no block holds, to height 5
    it "stay apart, never named gone, at each whole read of the mempool before the end" $ withCarried $ \steps -> do
      replaced <- currentState steps >>= \follower -> fst <$> replaceStep steps follower Map.empty
      mended <- fst <$> mendStep steps replaced [] Map.empty
      (walletCarried mended.wallet, Set.toList (walletLeft mended.wallet), Set.toList (walletRecent mended.wallet))
        `shouldBe` (Just Carried {reach = 5, ids = carriedIds}, [], [])
    it "go at the end to the recent ids when the index holds them, and to the left ids when nothing holds them" $ withCarried $ \steps -> do
      mapM_ (\one -> currentState steps >>= \follower -> connectStep steps follower one.checked >>= orFail) [block0, paysW1]
      ended <- currentState steps >>= carryStep steps
      (walletCarried ended.wallet, Set.toList (walletLeft ended.wallet), Set.member (txHash coinbaseW1) (walletRecent ended.wallet))
        `shouldBe` (Nothing, [txHash payW0], True)
    it "leave no file of carried ids after the end" $ withFolderOf [] $ \folder -> do
      writeCarried folder Carried {reach = 5, ids = carriedIds}
      steps <- followerIn folder noLookups (\_ -> pure ()) (\_ -> pure (Left "no read again"))
      _ <- currentState steps >>= carryStep steps
      closeFollower steps.readers
      readCarried folder `shouldReturn` Right Nothing
    it "are carried again after a stop between the write of the recent ids and the deletion of the file" $ withFolderOf [] $ \folder -> do
      writeCarried folder Carried {reach = 5, ids = carriedIds}
      writeIds folder "recent-ids" carriedIds
      steps <- followerIn folder noLookups (\_ -> pure ()) (\_ -> pure (Left "no read again"))
      state <- currentState steps
      closeFollower steps.readers
      (walletCarried state.wallet, Set.toList (walletRecent state.wallet)) `shouldBe` (Just Carried {reach = 5, ids = carriedIds}, [])
  describe "the mark of the first sync of the index" $ do
    it "names the first sync of a wallet whose folder has the mark that a first start writes" $ withFolderOf [] $ \folder -> do
      writeFirstSync folder
      steps <- followerIn folder noLookups (\_ -> pure ()) (\_ -> pure (Left "no read again"))
      state <- currentState steps
      closeFollower steps.readers
      walletSync state.wallet `shouldBe` Just FirstSyncRuns
    it "names a new first sync for a wallet that carries the ids of the generation before" $ withCarried $ \steps -> do
      state <- currentState steps
      walletSync state.wallet `shouldBe` Just NewSyncRuns
    it "names no sync for a folder with no mark, as the index of a version that wrote none" $ withFolderOf [] $ \folder -> do
      steps <- followerIn folder noLookups (\_ -> pure ()) (\_ -> pure (Left "no read again"))
      state <- currentState steps
      closeFollower steps.readers
      walletSync state.wallet `shouldBe` Nothing
    it "is gone after the end of the first sync, also for a later open of the folder" $ withFolderOf [] $ \folder -> do
      writeFirstSync folder
      steps <- followerIn folder noLookups (\_ -> pure ()) (\_ -> pure (Left "no read again"))
      ended <- currentState steps >>= firstSyncStep steps
      given <- currentState steps
      closeFollower steps.readers
      later <- followerIn folder noLookups (\_ -> pure ()) (\_ -> pure (Left "no read again"))
      reopened <- currentState later
      closeFollower later.readers
      (walletSync ended.wallet, walletSync given.wallet, walletSync reopened.wallet) `shouldBe` (Nothing, Nothing, Nothing)
  describe "the recent ids of a first sync" $ do
    -- Block 1 pays w1, block 3 pays w2, a fold takes blocks 0 to 2 at
    -- block 5, and a transaction of the mempool pays w0
    it "are written once in the whole sync, at its end" $ withFirstSync $ \sync -> do
      during <- readIORef sync.writes
      sync.end
      (during,) <$> readIORef sync.writes `shouldReturn` (0, 1)
    it "are in the file at the end: the transaction of the tip layer and that of the mempool, not the folded one" $ withFirstSync $ \sync -> do
      sync.end
      readIds sync.folder "recent-ids" `shouldReturn` Right (Set.fromList [coinbaseOfBlock 3 "w2", txHash payW0])
    it "are written again after the end, at the block of a new wallet transaction" $ withFirstSync $ \sync -> do
      sync.end
      mapM_ (\one -> follows sync.steps one.checked) (drop 6 syncedChain)
      count <- readIORef sync.writes
      saved <- readIds sync.folder "recent-ids"
      (count, Set.member (coinbaseOfBlock 6 "w3") <$> saved) `shouldBe` (2, Right True)
    it "are known to a start that finds the mark back, which a loss of power may do, and named left when their block left the chain" $ withFolderOf [] $ \folder -> do
      firstSyncIn folder (\sync -> sync.end)
      writeFirstSync folder
      -- The node now has blocks 0 to 2 only, and no mempool
      later <- followerIn folder noLookups (\_ -> pure ()) (madeSource syncedChain)
      state <- currentState later >>= \follower -> fst <$> replaceStep later follower Map.empty >>= firstSyncStep later
      closeFollower later.readers
      walletLeft state.wallet `shouldBe` Set.fromList [coinbaseOfBlock 3 "w2", txHash payW0]
  describe "the recent ids of a new first sync that carries no id" $ do
    -- The same blocks and mempool as the first sync above
    it "are in the file at the end: the transaction of the tip layer and that of the mempool" $ withFolderOf [] $ \folder -> do
      newSyncEndedIn folder
      readIds folder "recent-ids" `shouldReturn` Right (Set.fromList [coinbaseOfBlock 3 "w2", txHash payW0])
    it "are known to a start that finds the file of the carried ids back, which a loss of power may do, and named left when their block left the chain" $ withFolderOf [] $ \folder -> do
      newSyncEndedIn folder
      writeCarried folder noneCarried
      -- The node now has blocks 0 to 2 only, and no mempool
      later <- followerIn folder noLookups (\_ -> pure ()) (madeSource syncedChain)
      state <- currentState later >>= \follower -> fst <$> replaceStep later follower Map.empty >>= carryStep later
      closeFollower later.readers
      walletLeft state.wallet `shouldBe` Set.fromList [coinbaseOfBlock 3 "w2", txHash payW0]
  describe "the end of a new first sync that a write stops, run again by the same follower" $ do
    -- The sync carries the id of payW5, which nothing holds. Its end makes
    -- four writes: the recent ids, the deletion of the carried ids, the
    -- left ids, the recent ids again
    it "ends as an end that no write stopped, wherever the first try failed" $ do
      ends <- forM [1 .. 4 :: Int] $ \failing -> withFolderOf [] $ \folder -> do
        writeCarried folder Carried {reach = 2, ids = Set.fromList [txHash payW5]}
        armed <- newIORef False
        count <- newIORef (0 :: Int)
        let failsOnce _ = do
              on <- readIORef armed
              when on $ do
                modifyIORef' count (+ 1)
                n <- readIORef count
                when (n == failing) (throwIO (userError "the drive is full"))
        steps <- followerIn folder (noLookups {coins = \_ -> pure (Right (coinsOf [coinbase0]))}) failsOnce (madeSource syncedChain)
        mapM_ (\one -> follows steps one.checked) (take 6 syncedChain)
        _ <- currentState steps >>= \follower -> replaceStep steps follower (entriesOf [payW0])
        writeIORef armed True
        first <- try (currentState steps >>= carryStep steps)
        ended <- currentState steps >>= carryStep steps
        closeFollower steps.readers
        saved <- readIds folder "recent-ids"
        file <- readCarried folder
        pure (either (\(_ :: IOException) -> True) (const False) first, walletCarried ended.wallet, Set.toList (walletLeft ended.wallet), saved, file)
      ends `shouldBe` replicate 4 (True, Nothing, [txHash payW5], Right (Set.fromList [coinbaseOfBlock 3 "w2", txHash payW0]), Right Nothing)
  describe "a node that was behind the index" $ do
    it "makes the follower hold no block while it is behind, so that each block that it connects wakes the follower" $ withRun $ \run -> do
      state <- peekReaders run.readers
      (holdsBlock state block0.hash, holdsBlock state {stage = NodeBehind 0 0} block0.hash) `shouldBe` (True, False)
    it "takes out of the mempool, once level, a transaction that its mempool no longer holds, and names it left" $ withRun $ \run -> do
      run.came [payW0] True
      run.forget [txHash payW0]
      run.sweep
      state <- peekReaders run.readers
      (memberIds state.pool.layer, Set.member (txHash payW0) (walletLeft state.wallet)) `shouldBe` ([], True)
    it "keeps in the mempool, once level, a transaction that its mempool still holds" $ withRun $ \run -> do
      run.came [payW0] True
      run.sweep
      state <- peekReaders run.readers
      memberIds state.pool.layer `shouldBe` [txHash payW0]
    it "takes out of the mempool, once level, a transaction that a block of the tip layer holds, and does not name it left" $ withRun $ \run -> do
      -- Block 1 confirms payW0, and the node, behind, still had it in its
      -- mempool
      run.connect (block1 "x1" [payW0])
      run.came [payW0] True
      run.forget [txHash payW0]
      run.sweep
      state <- peekReaders run.readers
      (memberIds state.pool.layer, Set.member (txHash payW0) (walletLeft state.wallet)) `shouldBe` ([], False)
  where
    key = keyOfName kinds
    -- 5,000,000,000 less a fee of 10,000
    payW0 = spending [coinOfBlock0] [("w0", 4999990000)]
    rivalOfPayW0 = spending [coinOfBlock0] [("x1", 4999990000)]
    -- 2,000,000,000 + 2,999,990,000 = 5,000,000,000 less 10,000
    payW5 = spending [coinOfBlock0] [("w5", 2000000000), ("x5", 2999990000)]
    spendX5 = spending [OutPoint {hash = txHash payW5, index = 1}] [("x6", 2999980000)]
    -- Blocks 0 to 5 are the first sync, and block 6 comes after its end
    syncedChain = chainPaying ["x0", "w1", "x2", "w2", "x4", "x5", "w3"]
    coinbaseOfBlock height payee = txHash (coinbaseOf height 0 payee 5000000000 :: Tx 'BtcRegTest)
    withFirstSync action = withFolderOf [] (`firstSyncIn` action)
    -- A follower in a first sync that read blocks 0 to 5, then the node's
    -- mempool, which holds payW0
    firstSyncIn :: FilePath -> (FirstSync -> IO ()) -> IO ()
    firstSyncIn folder action = do
      writeFirstSync folder
      writes <- newIORef 0
      let lookups = noLookups {coins = \_ -> pure (Right (coinsOf [coinbase0]))}
          counted at = when (at == WroteFile "recent-ids") (modifyIORef' writes (+ 1))
      steps <- followerIn folder lookups counted (madeSource syncedChain)
      mapM_ (\one -> follows steps one.checked) (take 6 syncedChain)
      _ <- currentState steps >>= \follower -> replaceStep steps follower (entriesOf [payW0])
      action FirstSync {folder, steps, writes, end = () <$ (currentState steps >>= firstSyncStep steps)}
      closeFollower steps.readers
    noneCarried = Carried {reach = 2, ids = Set.empty}
    -- A new first sync that carries no id, read to block 5 with the node's
    -- mempool, which holds payW0, then ended
    newSyncEndedIn :: FilePath -> IO ()
    newSyncEndedIn folder = do
      writeCarried folder noneCarried
      steps <- followerIn folder (noLookups {coins = \_ -> pure (Right (coinsOf [coinbase0]))}) (\_ -> pure ()) (madeSource syncedChain)
      mapM_ (\one -> follows steps one.checked) (take 6 syncedChain)
      _ <- currentState steps >>= \follower -> replaceStep steps follower (entriesOf [payW0])
      _ <- currentState steps >>= carryStep steps
      closeFollower steps.readers
    paysW1 = block1 "w1" []
    coinbaseW1 = coinbaseOf 1 0 "w1" 5000000000
    carriedIds = Set.fromList [txHash coinbaseW1, txHash payW0]
    -- A follower whose wallet carries the ids, in a new folder
    withCarried :: (Context 'BtcRegTest -> IO ()) -> IO ()
    withCarried action = withFolderOf [] $ \folder -> do
      writeCarried folder Carried {reach = 5, ids = carriedIds}
      steps <- followerIn folder noLookups (\_ -> pure ()) (madeSource [block0, paysW1])
      action steps
      closeFollower steps.readers

-- | A follower in a first sync, and what the test sees of it.
data FirstSync = FirstSync
  { folder :: FilePath,
    steps :: Context 'BtcRegTest,
    -- | the writes of the file of the recent ids so far
    writes :: IORef Int,
    -- | the end of the sync, as the follower runs it
    end :: IO ()
  }

-- | The kinds of address of regtest.
kinds :: AddressKinds
kinds = addressKinds btcRegTest

-- | The coinbase of block 0, and its output.
coinbase0 :: Tx 'BtcRegTest
coinbase0 = coinbaseOf 0 0 "x0" 5000000000

coinOfBlock0 :: OutPoint
coinOfBlock0 = OutPoint {hash = txHash coinbase0, index = 0}

-- | Block 0.
block0 :: Made
block0 = madeBlock kinds mempty genesisPrev 0 [coinbase0]

-- | Block 1, on block 0, whose coinbase pays a name, with transactions.
block1 :: String -> [Tx 'BtcRegTest] -> Made
block1 payee txs = madeBlock kinds (outpointsOf [coinbase0]) block0.hash 1 (coinbaseOf 1 0 payee 5000000000 : txs)

-- | The ids of the transactions of the mempool at a key.
txsAt :: Follower 'BtcRegTest -> AddressKey -> [TxHash]
txsAt follower at = maybe [] (map snd . Set.toList . (\pool -> pool.txs)) (addressPool follower.pool.layer at)

-- | What the test plays of the node, and the follower.
data Run = Run
  { readers :: Readers 'BtcRegTest (Follower 'BtcRegTest),
    -- | Transactions come; whether the node gives the outputs that they
    -- spend. The node still holds them.
    came :: [Tx 'BtcRegTest] -> Bool -> IO (),
    -- | transactions come that the node no longer holds, and whose
    -- outputs it does not give
    cameNotHeld :: [Tx 'BtcRegTest] -> IO (),
    leave :: [TxHash] -> IO (),
    connect :: Made -> IO (),
    -- | the node's mempool no longer holds these transactions
    forget :: [TxHash] -> IO (),
    -- | the sweep of the mempool once a node that was behind is level
    sweep :: IO ()
  }

-- | Runs a case on a wallet that followed block 0, in a new folder.
withRun :: (Run -> IO ()) -> IO ()
withRun action = withFolderOf [] $ \folder -> do
  given <- newIORef False
  held <- newIORef (Map.empty :: Map TxHash (ByteString, Word64))
  made <- newIORef (Map.singleton block0.hash block0.checked)
  let lookups =
        Lookups
          { coins = \outpoints -> do
              giving <- readIORef given
              pure (Right (if giving then Map.restrictKeys knownCoins (Set.fromList outpoints) else Map.empty)),
            stillHeld = \txids -> Right . (`Map.restrictKeys` Set.fromList txids) <$> readIORef held
          }
  steps <- followerIn folder lookups (\_ -> pure ()) (\hash -> readIORef made >>= \blocks -> sourceOf blocks hash)
  let take' txs = currentState steps >>= \follower -> () <$ takeEntries steps follower (entriesOf txs)
      connect one = do
        modifyIORef' made (Map.insert one.hash one.checked)
        currentState steps >>= \follower -> connectStep steps follower one.checked >>= orFail >>= \_ -> pure ()
  connect block0
  action
    Run
      { readers = steps.readers,
        came = \txs giving -> writeIORef given giving >> modifyIORef' held (Map.union (entriesOf txs)) >> take' txs,
        cameNotHeld = \txs -> writeIORef given False >> take' txs,
        leave = \txids -> currentState steps >>= \follower -> () <$ leaveStep steps follower txids,
        connect,
        forget = \txids -> modifyIORef' held (`Map.withoutKeys` Set.fromList txids),
        sweep = currentState steps >>= sweepStep steps >>= orFail >>= \_ -> pure ()
      }
  closeFollower steps.readers
  where
    -- The outputs that the node gives: those of block 0
    knownCoins = coinsOf [coinbase0]
