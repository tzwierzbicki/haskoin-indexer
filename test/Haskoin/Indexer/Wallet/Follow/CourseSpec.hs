{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Haskoin.Indexer.Wallet.Follow.CourseSpec (spec) where

import Control.Monad (forM_)
import Data.Aeson (Value (..), decode, object, (.=))
import Data.ByteString.Lazy (ByteString)
import Data.Maybe (fromJust)
import Data.Set qualified as Set
import Data.Text (Text)
import Haskoin.Indexer.Follow.Node (RunBy (..))
import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Managed.Sync (ChainState (..))
import Haskoin.Indexer.Wallet.Follow (Ended (..), closeFollower, describeEnded)
import Haskoin.Indexer.Wallet.Follow.Course
import Haskoin.Indexer.Wallet.Follow.FollowerRun (chainPaying, follows, followerIn, madeSource, noLookups)
import Haskoin.Indexer.Wallet.Follow.Steps (Context (..), Follower (..), currentState)
import Haskoin.Indexer.Wallet.Index (walletStore)
import Haskoin.Indexer.Wallet.MadeChain (Made (..))
import Haskoin.Indexer.Wallet.Store (storeHeight)
import Haskoin.Indexer.Wallet.Node.Kind (NodeBlocks (..), NodeKind (..), Pruning (..), blocksOf)
import Haskoin.Indexer.Wallet.Node.Network (nodeChainOf)
import Haskoin.Indexer.Wallet.Store.Small (Carried (..))
import Haskoin.Network.Constants (btc, btcRegTest, btcTest4)
import Haskoin.Network.Data (Network)
import Haskoin.Transaction.Common (TxHash, hexToTxHash)
import Test.Hspec

spec :: Spec
spec = do
  describe "pruneNotice" $ do
    it "says at a start that the indexer prunes a node of the user's that prunes on request" $
      pruneNotice RunByUser PrunesByHand `shouldBe` Just "The node of --node prunes on request (prune=1): the indexer deletes the node's blocks that the index has read and folded."
    it "says nothing of the node that the indexer runs, which it always prunes" $
      pruneNotice RunByIndexer PrunesByHand `shouldBe` Nothing
    it "says nothing of a node of the user's that keeps its blocks" $
      pruneNotice RunByUser KeepsBlocks `shouldBe` Nothing
  describe "chainFactsOf" $ do
    it "reads the height, the size, the pruning, the best block and the chain work of the node" $
      -- 0x4b2 = 1202
      chainFactsOf (info "00000000000000000000000000000000000000000000000000000000000004b2")
        `shouldBe` Right ChainFacts {blocks = NodeBlocks {height = 600, size = 181234, pruning = KeepsAll}, best = blockHash best, work = 1202}
    it "refuses a chain work that is not hex" $
      chainFactsOf (info "zz") `shouldBe` Left "a chain work that is not hex: zz"
  describe "isBehind" $ do
    it "says behind when the node's chain has less work than the last folded block" $
      isBehind (factsOfWork 1201) (Just 1202) `shouldBe` True
    it "says not behind when the node's chain has as much work" $
      isBehind (factsOfWork 1202) (Just 1202) `shouldBe` False
    it "says not behind before the first fold" $
      isBehind (factsOfWork 0) Nothing `shouldBe` False
  describe "a node behind the index" $
    it "is told with the height of the newest block that the index holds, not the height of its last fold" $ do
      -- After blocks 0 to 5, the store holds blocks 0 to 2, folded, and
      -- the tip layer 3 to 5; the node is at height 1, below both
      told <- withFolderOf [] $ \folder -> do
        let made = chainPaying ["x" <> show height | height <- [0 .. 5 :: Int]]
        run <- followerIn folder noLookups (\_ -> pure ()) (madeSource made)
        forM_ made (follows run . (.checked))
        wallet <- (\follower -> follower.wallet) <$> currentState run
        let stage = behindStage 1 wallet
            facts = (storeHeight (walletStore wallet), stage, describeStage stage)
        facts <$ closeFollower run.readers
      told `shouldBe` (2, NodeBehind 1 5, "The node is behind the index (its height 1, the index's 5). The index waits for it.")
  describe "journalBottom" $ do
    it "is the lowest height of the journal" $
      journalBottom [1040, 1038, 1039] `shouldBe` Just 1038
    it "is none for an empty journal" $
      journalBottom [] `shouldBe` Nothing
  describe "undoable" $ do
    it "undoes folded blocks above the fork when the journal holds each" $
      -- the fork at 1037: blocks 1038 to 1040 are folded, and journaled
      undoable 1037 1040 [1038, 1039, 1040] `shouldBe` True
    it "refuses when the journal lacks a folded block above the fork" $
      -- block 1037 is folded, and the journal starts at 1038
      undoable 1036 1040 [1038, 1039, 1040] `shouldBe` False
    it "undoes blocks of the tip layer alone with no journal" $
      -- the fork at 1041 is above the folded height 1040
      undoable 1041 1040 [] `shouldBe` True
  describe "restarted" $ do
    it "is false for a node whose uptime grew as the time between two looks" $
      -- 1030 - 1000 = 30 s of uptime, 80 - 50 = 30 s between the looks
      restarted Uptime {seconds = 1000, at = 50} Uptime {seconds = 1030, at = 80} `shouldBe` False
    it "is false for an uptime 5 s short, which rounding and a slow answer explain" $
      -- 1025 - 1000 = 25 s of uptime, 30 s between the looks
      restarted Uptime {seconds = 1000, at = 50} Uptime {seconds = 1025, at = 80} `shouldBe` False
    it "is true for an uptime 6 s short" $
      -- 1024 - 1000 = 24 s of uptime, 30 s between the looks
      restarted Uptime {seconds = 1000, at = 50} Uptime {seconds = 1024, at = 80} `shouldBe` True
    it "is true for a node whose uptime fell" $
      restarted Uptime {seconds = 1000, at = 50} Uptime {seconds = 3, at = 80} `shouldBe` True
    it "is true for a node whose uptime grew less than the time between two looks" $
      -- 20 - 3 = 17 s of uptime, 30 s between the looks
      restarted Uptime {seconds = 3, at = 50} Uptime {seconds = 20, at = 80} `shouldBe` True
    it "is true for another node that ran before, whose uptime grew more than the time between two looks" $
      -- 9000 - 1000 = 8000 s of uptime, 30 s between the looks
      restarted Uptime {seconds = 1000, at = 50} Uptime {seconds = 9000, at = 80} `shouldBe` True
  describe "nodeAtStart, at a start and after a restart of the node" $ do
    it "follows a node of the network that prunes by hand, and prunes it" $
      atStart btcRegTest regtestGenesis "{\"chain\":\"regtest\",\"blocks\":5000,\"size_on_disk\":9000,\"pruned\":true,\"pruneheight\":2001,\"automatic_pruning\":false}"
        `shouldBe` Right PrunesByHand
    it "refuses a node that prunes by itself now, with the sentence of the start" $
      atStart btcRegTest regtestGenesis "{\"chain\":\"regtest\",\"blocks\":5000,\"size_on_disk\":9000,\"pruned\":true,\"pruneheight\":2001,\"automatic_pruning\":true,\"prune_target_size\":576716800}"
        `shouldBe` Left "The node deletes its old blocks by itself (prune=550 or more): wallet mode needs prune=1, or no pruning. A node that prunes by itself deletes blocks that the indexer has not read yet."
    it "refuses a node of another network, whatever its kind" $
      atStart btcTest4 regtestGenesis "{\"chain\":\"regtest\",\"blocks\":5000,\"size_on_disk\":9000,\"pruned\":false}"
        `shouldBe` Left "The node at http://127.0.0.1:18443 follows the chain \"regtest\" (block 0: 0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206), not the chain of --net btctest4, \"testnet4\" (block 0: 00000000da84f2bafbbc53dee25a72ae507ff4914b867c565be350b0da8bf043). Give the indexer a node of btctest4 (--node, --node-rpc), or give --net the network of that node."
  describe "blocksGoneAt, at the start of a new first sync that has read no block" $ do
    it "waits for a pruned node of the user's, of the network, that has deleted the first blocks: from the lowest that it holds" $
      goneAt RunByUser btcRegTest regtestGenesis "{\"chain\":\"regtest\",\"blocks\":5000,\"size_on_disk\":9000,\"pruned\":true,\"pruneheight\":2002,\"automatic_pruning\":false}"
        `shouldBe` Right (Just 2002)
    it "does not wait for a node of another network that has deleted them: the start refuses it" $
      goneAt RunByUser btcTest4 regtestGenesis "{\"chain\":\"regtest\",\"blocks\":5000,\"size_on_disk\":9000,\"pruned\":true,\"pruneheight\":2002,\"automatic_pruning\":false}"
        `shouldBe` Right Nothing
    it "does not wait for the node that the indexer runs, which it starts with -reindex" $
      goneAt RunByIndexer btcRegTest regtestGenesis "{\"chain\":\"regtest\",\"blocks\":5000,\"size_on_disk\":9000,\"pruned\":true,\"pruneheight\":2002,\"automatic_pruning\":false}"
        `shouldBe` Right Nothing
    it "does not wait for a pruned node of the user's that holds block 0" $
      goneAt RunByUser btcRegTest regtestGenesis "{\"chain\":\"regtest\",\"blocks\":5000,\"size_on_disk\":9000,\"pruned\":true,\"pruneheight\":0,\"automatic_pruning\":false}"
        `shouldBe` Right Nothing
  describe "a node of the user's that has deleted the first blocks, during a new first sync" $
    it "is waited for, with the advice to start it with -reindex" $
      describeStage (BlocksGone 2002)
        `shouldBe` "The node has deleted its blocks below height 2002, and the new first sync reads every block: start the node again with -reindex, which downloads them again. The index waits for it."
  describe "the end of the follower" $ do
    it "says that the wallet index stopped, then why" $
      describeEnded (EndedFor (deepForkLine 1037))
        `shouldBe` "The wallet index stopped. The node's chain parts from the index's above height 1037, below the folds that the index can undo. The index needs a new first sync: start the indexer again with --new-sync-in-place."
    it "after a signal says that the wallet index stopped" $
      describeEnded StoppedBySignal `shouldBe` "The wallet index stopped."
  describe "the end of a new first sync" $ do
    -- The index before it had folded blocks 0 to 1040
    let carried = Just Carried {reach = 1040, ids = Set.fromList [payment]}
        level height = ChainState {blocks = height, headers = height, progress = 1, initial = False}
    it "waits while the index is below the height that the index before it had read, even at the node's best block" $
      newSyncEnd btc 1000 carried True True (level 1000)
        `shouldBe` SyncWaits "The new first sync has read the node's chain to height 1000, below the height 1040 that the index before it had read: the transactions of the index before it that no block read since holds are refused until the node's chain reaches that height."
    it "ends at the node's best block at the height that the index before it had read" $
      newSyncEnd btc 1040 carried True True (level 1040) `shouldBe` SyncEnds
    it "waits while the node lacks blocks of its headers" $
      newSyncEnd btc 1041 carried True True (level 1041) {headers = 1300}
        `shouldBe` SyncWaits "The new first sync has read the node's chain to height 1041, and ends once it has read the node's best block, from a node that has every block of its headers, past its first download."
    it "waits while the index is below the node's best block" $
      newSyncEnd btc 1041 carried True True (level 1050)
        `shouldBe` SyncWaits "The new first sync has read the node's chain to height 1041, and ends once it has read the node's best block, from a node that has every block of its headers, past its first download."
    it "waits while the node says that its first download goes on" $
      newSyncEnd btc 1041 carried True True (level 1041) {initial = True}
        `shouldBe` SyncWaits "The new first sync has read the node's chain to height 1041, and ends once it has read the node's best block, from a node that has every block of its headers, past its first download."
    it "ends on regtest at the node's best block, where a node never leaves its first download with no peer" $
      newSyncEnd btcRegTest 1041 carried False True (level 1041) {initial = True} `shouldBe` SyncEnds
    it "ends, with no carried id more, when the mode file still marks it: a stop came between the end and the clearing of the mark" $
      newSyncEnd btc 1041 Nothing True True (level 1041) `shouldBe` SyncEnds
    it "waits, with nothing to tell, until the indexer has read the node's whole mempool, where a carried id may be" $
      newSyncEnd btc 1041 carried True False (level 1041) `shouldBe` SyncWaitsForMempool
    it "is none with no carried id and no mark: it does not end twice" $
      newSyncEnd btc 1041 Nothing False True (level 1041) `shouldBe` NoNewSync
  describe "the lines of a sync" $ do
    it "say how far the index has read, and the node's height" $
      readingLine 1200 5000 `shouldBe` "The wallet index has read blocks 0 to 1200 of 0 to 5000."
    it "say the node's height alone before the first block" $
      readingLine (-1) 5000 `shouldBe` "The wallet index reads the node's chain: blocks 0 to 5000."
    it "say when the index has the node's chain" $
      caughtUpLine 5000 `shouldBe` "The wallet index has the node's chain: blocks 0 to 5000. It follows the node."
  where
    -- The node's answers to getblockhash 0 and getblockchaininfo, after
    -- a fold of blocks 0 to 2000, with its REST on
    atStart :: Network -> Text -> ByteString -> Either String NodeKind
    atStart network genesis said = do
      let answer = fromJust (decode said)
      chain <- nodeChainOf (String genesis) answer
      blocks <- blocksOf answer
      nodeAtStart network "http://127.0.0.1:18443" (Just 2000) True chain blocks
    -- The same answers, to a new first sync that has read no block, given
    -- who runs the node
    goneAt :: RunBy -> Network -> Text -> ByteString -> Either String (Maybe Int)
    goneAt runBy network genesis said = do
      let answer = fromJust (decode said)
      chain <- nodeChainOf (String genesis) answer
      blocks <- blocksOf answer
      pure (blocksGoneAt runBy network "http://127.0.0.1:18443" Nothing True chain blocks)
    regtestGenesis :: Text
    regtestGenesis = "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206"
    best :: Text
    best = "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206"
    info :: Text -> Value
    info work = object ["blocks" .= (600 :: Int), "size_on_disk" .= (181234 :: Int), "pruned" .= False, "bestblockhash" .= best, "chainwork" .= work]
    factsOfWork work = ChainFacts {blocks = NodeBlocks {height = 600, size = 181234, pruning = KeepsAll}, best = blockHash best, work}
    payment :: TxHash
    payment = fromJust (hexToTxHash "4a5e1e4baab89f3a32518a88c31bc87f618f76673e2cc77ab2127b7afdeda33b")
