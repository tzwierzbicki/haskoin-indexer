{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Haskoin.Indexer.Wallet.Follow.CourseSpec (spec) where

import Control.Monad (forM_)
import Data.ByteString.Lazy (ByteString)
import Data.Bytewise.Json (Value (..), decode, object, (.=))
import Data.Maybe (fromJust)
import Data.Set qualified as Set
import Data.Text (Text)
import Haskoin.Indexer.Audience (Audience (..))
import Haskoin.Indexer.Follow.Node (RunBy (..))
import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Indexer.Managed.Sync (ChainState (..))
import Haskoin.Indexer.Node.Rpc (NodeFacts (..))
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Wallet.Follow (Ended (..), closeFollower, describeEnded)
import Haskoin.Indexer.Wallet.Follow.Course
import Haskoin.Indexer.Wallet.Follow.FollowerRun (chainPaying, followerIn, follows, madeSource, noLookups)
import Haskoin.Indexer.Wallet.Follow.Steps (Context (..), Follower (..), currentState)
import Haskoin.Indexer.Wallet.Index (walletStore)
import Haskoin.Indexer.Wallet.MadeChain (Made (..))
import Haskoin.Indexer.Wallet.Node.Kind (NodeBlocks (..), NodeKind (..), Pruning (..), SyncNode (..), blocksOf, programAdvice)
import Haskoin.Indexer.Wallet.Node.Network (nodeChainOf)
import Haskoin.Indexer.Wallet.Store (storeHeight)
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
      pruneNotice (RunByIndexer ProgramUser) PrunesByHand `shouldBe` Nothing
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
  describe "leftLine" $ do
    it "says nothing when no block left the index" $
      leftLine 120 120 (blockHash "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206") 125 `shouldBe` Nothing
    it "names the one block that the node replaced by another at its height" $
      leftLine 119 120 (blockHash "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206") 120
        `shouldBe` Just "1 block left the index's chain, at height 120: the node's best block is now 0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206, at height 120."
    it "names the one block that left when the node went below it" $
      leftLine 119 120 (blockHash "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206") 119
        `shouldBe` Just "1 block left the index's chain, at height 120: the node's best block is now 0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206, at height 119."
    it "counts the blocks that left and their heights, with the node's best block" $
      -- 120 - 117 = 3 blocks, from 117 + 1 = 118
      leftLine 117 120 (blockHash "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206") 121
        `shouldBe` Just "3 blocks left the index's chain, at heights 118 to 120: the node's best block is now 0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206, at height 121."
  describe "blocksGoneEnd" $
    it "says that the index needs a new first sync, the option that starts one, and what it costs on a node of the user's with prune=1" $
      blocksGoneEnd programAdvice (Just UsersPrunedNode) "The node deleted the block at height 392: not available (pruned data)."
        `shouldBe` "The node deleted the block at height 392: not available (pruned data). The index has not read it, and needs a new first sync: start the indexer again with --new-sync: then start your node again with -reindex, which downloads the whole chain again, and the index waits for it."
  describe "restarted" $ do
    -- An answer takes 0.01 s but where said otherwise. In the cases of a
    -- replaced node, the node's clock is the indexer's, and each uptime
    -- is the node's whole seconds then less those of its start.
    it "is false for a node whose uptime grew as the time between two looks" $
      -- 1030 - 1000 = 30 s of uptime, 80 - 50 = 30 s between the looks
      restarted (Uptime 1000 50 50.01) (Uptime 1030 80 80.01) `shouldBe` False
    it "is false for an uptime almost 1 s short, which the node's whole seconds explain" $
      -- 80 - 50 = 30 s of uptime, 80.99 - 50 = 30.99 s between the asks
      restarted (Uptime 50 50 50.01) (Uptime 80 80.99 81) `shouldBe` False
    it "is false for a node that never stopped and answered 8 s late" $
      -- 1030 - 1000 = 30 s of uptime, counted when asked: 80 - 50 = 30 s
      -- between the asks; the answer came at 88
      restarted (Uptime 1000 50 50.01) (Uptime 1030 80 88) `shouldBe` False
    it "is true for a node replaced 2 s after the old one started" $
      -- the old one started at 100: 0 s at 100.5; the new one at 102:
      -- 130 - 102 = 28 s at 130.2. 29.7 s between the asks, 28 s of uptime
      restarted (Uptime 0 100.5 100.51) (Uptime 28 130.2 130.21) `shouldBe` True
    it "is true for a node replaced 6 s after the old one started" $
      -- the old one started at 100: 0 s at 100.5; the new one at 106:
      -- 130 - 106 = 24 s at 130.2
      restarted (Uptime 0 100.5 100.51) (Uptime 24 130.2 130.21) `shouldBe` True
    it "is true for a node replaced 60 s after the old one started" $
      -- the old one started at 100: 0 s at 100.5; the new one at 160:
      -- 190 - 160 = 30 s at 190.2
      restarted (Uptime 0 100.5 100.51) (Uptime 30 190.2 190.21) `shouldBe` True
    it "is false for the same node back after the indexer could not reach it" $
      -- looks that failed between 50 and 140: 1090 - 1000 = 90 s of
      -- uptime, 140 - 50 = 90 s between the asks
      restarted (Uptime 1000 50 50.01) (Uptime 1090 140 140.01) `shouldBe` False
    it "is true for a node with a short uptime after the indexer could not reach it" $
      -- looks that failed between 50 and 140: 20 s of uptime at 140
      restarted (Uptime 1000 50 50.01) (Uptime 20 140 140.01) `shouldBe` True
    it "is true for another node that ran before, whose uptime grew more than the time between two looks" $
      -- 9000 - 1000 = 8000 s of uptime, 30 s between the looks
      restarted (Uptime 1000 50 50.01) (Uptime 9000 80 80.01) `shouldBe` True
  describe "the looks of the follower by itself" $ do
    let block120 = blockHash "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206"
        block121 = blockHash "11416d9e765eded4b6b56857a0a146b1e8c48574455242b62bf41a6558d834d2"
    it "go on after the first look that follows a restart" $
      afterLook (LookAgain Nothing) block120 `shouldBe` LookAgain (Just block120)
    it "go on after a look that ends at another best block than the look before" $
      afterLook (LookAgain (Just block120)) block121 `shouldBe` LookAgain (Just block121)
    it "end when two looks in a row end at the same best block" $
      afterLook (LookAgain (Just block120)) block120 `shouldBe` Heard
    it "do not start with no restart: the follower waits for the notifications" $
      afterLook Heard block120 `shouldBe` Heard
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
      goneAt (RunByIndexer ProgramUser) btcRegTest regtestGenesis "{\"chain\":\"regtest\",\"blocks\":5000,\"size_on_disk\":9000,\"pruned\":true,\"pruneheight\":2002,\"automatic_pruning\":false}"
        `shouldBe` Right Nothing
    it "does not wait for a pruned node of the user's that holds block 0" $
      goneAt RunByUser btcRegTest regtestGenesis "{\"chain\":\"regtest\",\"blocks\":5000,\"size_on_disk\":9000,\"pruned\":true,\"pruneheight\":0,\"automatic_pruning\":false}"
        `shouldBe` Right Nothing
  describe "a node of the user's that has deleted the first blocks, during a new first sync" $
    it "is waited for, with the advice to start it with -reindex" $
      describeStage (BlocksGone 2002)
        `shouldBe` "The node has deleted its blocks below height 2002, and the new first sync reads every block: start the node again with -reindex, which downloads them again. The index waits for it."
  describe "the end of the follower" $ do
    it "says that the wallet index stopped, then why, and what a new first sync costs on a node of the user's that keeps its blocks" $
      describeEnded (EndedFor (deepForkLine programAdvice (Just UsersKeptNode) 1037))
        `shouldBe` "The wallet index stopped. The node's chain parts from the index's above height 1037, below the folds that the index can undo. The index needs a new first sync: start the indexer again with --new-sync: the index reads the whole chain again from your node."
    it "after a signal says that the wallet index stopped" $
      describeEnded StoppedBySignal `shouldBe` "The wallet index stopped."
    it "after a damaged file says that the wallet index stopped, then the line of the file" $
      describeEnded (EndedDamaged "/w/wallet-1/seen-0-0 is damaged.")
        `shouldBe` "The wallet index stopped. /w/wallet-1/seen-0-0 is damaged."
  describe "the end of a new first sync" $ do
    -- The index before it had folded blocks 0 to 1040
    let carried = Just Carried {reach = 1040, ids = Set.fromList [payment]}
        level height = ChainState {blocks = height, headers = height, progress = 1, initial = False}
    it "waits while the index is below the height that the index before it had read, even at the node's best block" $
      newSyncEnd btc 1000 carried True True (level 1000)
        `shouldBe` SyncWaits SyncWait {why = BelowBefore 1040, newest = 1000, bestHeader = 1000}
    it "ends at the node's best block at the height that the index before it had read" $
      newSyncEnd btc 1040 carried True True (level 1040) `shouldBe` SyncEnds
    it "waits while the node lacks blocks of its headers" $
      newSyncEnd btc 1041 carried True True ChainState {blocks = 1041, headers = 1300, progress = 1, initial = False}
        `shouldBe` SyncWaits SyncWait {why = NodeNotWhole, newest = 1041, bestHeader = 1300}
    it "waits while the index is below the node's best block" $
      newSyncEnd btc 1041 carried True True (level 1050)
        `shouldBe` SyncWaits SyncWait {why = NodeNotWhole, newest = 1041, bestHeader = 1050}
    it "waits while the node says that its first download goes on" $
      newSyncEnd btc 1041 carried True True ChainState {blocks = 1041, headers = 1041, progress = 1, initial = True}
        `shouldBe` SyncWaits SyncWait {why = NodeNotWhole, newest = 1041, bestHeader = 1041}
    it "ends on regtest at the node's best block, where a node never leaves its first download with no peer" $
      newSyncEnd btcRegTest 1041 carried False True ChainState {blocks = 1041, headers = 1041, progress = 1, initial = True} `shouldBe` SyncEnds
    it "ends, with no carried id more, when the mode file still marks it: a stop came between the end and the clearing of the mark" $
      newSyncEnd btc 1041 Nothing True True (level 1041) `shouldBe` SyncEnds
    it "waits, with nothing to tell, until the indexer has read the node's whole mempool, where a carried id may be" $
      newSyncEnd btc 1041 carried True False (level 1041) `shouldBe` SyncWaitsForMempool
    it "is none with no carried id and no mark: it does not end twice" $
      newSyncEnd btc 1041 Nothing False True (level 1041) `shouldBe` NoNewSync
  describe "the node's download, at the node's best block" $ do
    it "goes on while a node of mainnet says that its first download goes on, also before it has a peer" $
      nodeDownloads btc NodeFacts {connections = 0, headers = 0, initial = True} 0 `shouldBe` True
    it "is over for a node past its first download with no header above the index" $
      nodeDownloads btc NodeFacts {connections = 8, headers = 1000, initial = False} 1000 `shouldBe` False
    it "goes on while the node has headers more than 3 blocks above the index" $
      -- 1004 - 1000 = 4 blocks
      nodeDownloads btc NodeFacts {connections = 8, headers = 1004, initial = False} 1000 `shouldBe` True
    it "is over with headers 3 blocks above the index, as many as /health allows" $
      nodeDownloads btc NodeFacts {connections = 8, headers = 1003, initial = False} 1000 `shouldBe` False
    it "is none on regtest for a node with no peer, which stays in its first download until a block is mined" $
      nodeDownloads btcRegTest NodeFacts {connections = 0, headers = 0, initial = True} 0 `shouldBe` False
    it "is none on regtest for a node with a peer that says that its first download goes on, as Haskoin Store judges it" $
      nodeDownloads btcRegTest NodeFacts {connections = 1, headers = 0, initial = True} 0 `shouldBe` False
    it "goes on on regtest while the node has headers more than 3 blocks above the index" $
      -- 1004 - 1000 = 4 blocks
      nodeDownloads btcRegTest NodeFacts {connections = 1, headers = 1004, initial = True} 1000 `shouldBe` True
  describe "the reason of a wait" $ do
    it "says that the node downloads the chain, and that the index has it once the download ends" $
      describeSyncWait SyncWait {why = NodeDownloads, newest = 0, bestHeader = 0}
        `shouldBe` "The node downloads the chain: the wallet index reads each block that the node gets, and has the node's chain once the download ends."
    it "says how far the index has read, every 30 seconds, while the node downloads" $
      -- 160 - 130 = 30 seconds
      syncWaitLine (Just (NodeDownloads, 130)) 160 SyncWait {why = NodeDownloads, newest = 52000, bestHeader = 900000}
        `shouldBe` (Just (NodeDownloads, 160), Just "The wallet index has read up to block 52000 of 900000.")
    it "says that the transactions of the index before wait until the chain reaches its height" $
      describeSyncWait SyncWait {why = BelowBefore 1040, newest = 1000, bestHeader = 1000}
        `shouldBe` "The new first sync has read the node's chain to height 1000, below the height 1040 that the index before it had read: the transactions of the index before it that no block read since holds are refused until the node's chain reaches that height."
    it "says that the sync ends once it has read the best block of a node that has every block" $
      describeSyncWait SyncWait {why = NodeNotWhole, newest = 1041, bestHeader = 1300}
        `shouldBe` "The new first sync has read the node's chain to height 1041, and ends once it has read the node's best block, from a node that has every block of its headers, past its first download."
  describe "the log of a new first sync that waits" $ do
    -- Seconds of a monotonic clock
    let below at = SyncWait {why = BelowBefore 1040, newest = at, bestHeader = 1300}
    it "says the reason the first time" $
      syncWaitLine Nothing 100 (below 1000)
        `shouldBe` (Just (BelowBefore 1040, 100), Just "The new first sync has read the node's chain to height 1000, below the height 1040 that the index before it had read: the transactions of the index before it that no block read since holds are refused until the node's chain reaches that height.")
    it "says nothing more within 30 seconds of its last line, while the index reads further for the same reason" $
      -- 129 - 100 = 29 seconds
      syncWaitLine (Just (BelowBefore 1040, 100)) 129 (below 1010)
        `shouldBe` (Just (BelowBefore 1040, 100), Nothing)
    it "says how far the index has read, as the first sync does, 30 seconds after its last line" $
      -- 130 - 100 = 30 seconds
      syncWaitLine (Just (BelowBefore 1040, 100)) 130 (below 1010)
        `shouldBe` (Just (BelowBefore 1040, 130), Just "The wallet index has read up to block 1010 of 1300.")
    it "says a new reason at once" $
      syncWaitLine (Just (BelowBefore 1040, 100)) 105 SyncWait {why = NodeNotWhole, newest = 1041, bestHeader = 1300}
        `shouldBe` (Just (NodeNotWhole, 105), Just "The new first sync has read the node's chain to height 1041, and ends once it has read the node's best block, from a node that has every block of its headers, past its first download.")
  describe "the lines of a sync" $ do
    it "say how far the index has read, and the node's height" $
      readingLine 1200 5000 `shouldBe` "The wallet index has read up to block 1200 of 5000."
    it "say the node's height alone before the first block" $
      readingLine (-1) 5000 `shouldBe` "The wallet index reads the node's chain, up to block 5000."
    it "say when the index has the node's chain" $
      caughtUpLine 5000 `shouldBe` "The wallet index has the node's chain, up to block 5000, and follows the node."
  where
    -- The node's answers to getblockhash 0 and getblockchaininfo, after
    -- a fold of blocks 0 to 2000, with its REST on
    atStart :: Network n -> Text -> ByteString -> Either String NodeKind
    atStart network genesis said = do
      let answer = fromJust (decode said)
      chain <- nodeChainOf (String genesis) answer
      blocks <- blocksOf answer
      nodeAtStart RunByUser programAdvice network "http://127.0.0.1:18443" (Just 2000) True chain blocks
    -- The same answers, to a new first sync that has read no block, given
    -- who runs the node
    goneAt :: RunBy -> Network n -> Text -> ByteString -> Either String (Maybe Int)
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
