{-# LANGUAGE OverloadedStrings #-}

-- | What wallet mode does with a node, by the node's own answers.
module Haskoin.Indexer.Wallet.Node.KindSpec (spec) where

import Data.ByteString.Lazy (ByteString)
import Data.Bytewise.Json (decode)
import Data.Maybe (fromJust)
import Haskoin.Indexer.Node.Rpc (RpcFailure (..))
import Haskoin.Indexer.Wallet.Node.Kind
import Test.Hspec

spec :: Spec
spec = do
  blocksSpec
  kindSpec
  sentencesSpec
  adviceSpec
  snapshotSpec

blocksSpec :: Spec
blocksSpec = describe "the blocks of a node, from getblockchaininfo" $ do
  it "are those of a node that keeps them all when it is not pruned" $
    blocksOf (fromJust (decode "{\"chain\":\"regtest\",\"blocks\":120,\"size_on_disk\":36000,\"pruned\":false}"))
      `shouldBe` Right NodeBlocks {height = 120, size = 36000, pruning = KeepsAll}
  it "are those of a node pruned by hand, with the lowest height that it holds" $
    blocksOf (fromJust (decode "{\"blocks\":5000,\"size_on_disk\":9000,\"pruned\":true,\"pruneheight\":3121,\"automatic_pruning\":false}"))
      `shouldBe` Right NodeBlocks {height = 5000, size = 9000, pruning = ByHand 3121}
  it "are those of a node that prunes by itself, past its target" $
    blocksOf (fromJust (decode "{\"blocks\":5000,\"size_on_disk\":9000,\"pruned\":true,\"pruneheight\":3121,\"automatic_pruning\":true,\"prune_target_size\":576716800}"))
      `shouldBe` Right NodeBlocks {height = 5000, size = 9000, pruning = Automatic 3121}
  it "are not read from an answer without the size of the files" $
    blocksOf (fromJust (decode "{\"blocks\":5000,\"pruned\":false}")) `shouldBe` Left "Error in $: key \"size_on_disk\" not found"

kindSpec :: Spec
kindSpec = describe "wallet mode" $ do
  it "reads a node that keeps its blocks, and never prunes it" $
    kindOf Nothing True (node KeepsAll) `shouldBe` Right KeepsBlocks
  it "prunes a node pruned by hand that holds every block, for a first sync" $
    kindOf Nothing True (node (ByHand 0)) `shouldBe` Right PrunesByHand
  it "refuses a node that prunes by itself" $
    kindOf Nothing True (node (Automatic 0)) `shouldBe` Left PrunesByItself
  it "refuses a node whose REST does not answer" $
    kindOf Nothing False (node KeepsAll) `shouldBe` Left NoRest
  it "refuses, for a first sync, a node that has deleted a block" $
    kindOf Nothing True (node (ByHand 1)) `shouldBe` Left (FirstBlocksGone 1)
  it "prunes, after the first sync, a node that holds the block above the folded height" $
    -- 2000 + 1 = 2001
    kindOf (Just 2000) True (node (ByHand 2001)) `shouldBe` Right PrunesByHand
  it "refuses, after the first sync, a node that has deleted the block above the folded height" $
    -- 2000 + 1 = 2001, deleted
    kindOf (Just 2000) True (node (ByHand 2002)) `shouldBe` Left (UnreadBlocksGone 2002 2000)
  where
    node pruning = NodeBlocks {height = 5000, size = 9000, pruning}

sentencesSpec :: Spec
sentencesSpec = describe "the refusals of a node" $ do
  it "say why a node that prunes by itself cannot serve" $
    describeKindRefusal programAdvice PrunesByItself
      `shouldBe` "The node deletes its old blocks by itself (prune=550 or more): wallet mode needs prune=1, or no pruning. A node that prunes by itself deletes blocks that the indexer has not read yet."
  it "say how to turn REST on" $
    describeKindRefusal programAdvice NoRest
      `shouldBe` "The node does not answer REST, through which wallet mode reads the blocks: set rest=1 in its bitcoin.conf, and start it again."
  it "say which blocks a first sync lacks, and the ways out" $
    describeKindRefusal programAdvice (FirstBlocksGone 3121)
      `shouldBe` "The node has deleted its blocks below height 3121, and the first sync of wallet mode reads every block: start the node with -reindex, which downloads them again, or give another node."
  it "say which blocks an index lacks after its first sync, and the way out that this version has" $
    describeKindRefusal programAdvice (UnreadBlocksGone 2002 2000)
      `shouldBe` "The node has deleted its blocks below height 2002, but the index has read the blocks up to height 2000 only: the blocks between are lost to it. The index needs a new first sync: start the indexer again with --new-sync. On the node that the indexer runs, the node of the indexer downloads the whole chain again; on a node of yours that keeps its blocks, the index reads the whole chain again from your node; on a node of yours with prune=1, start that node again with -reindex, which downloads the whole chain again, and the index waits for it."

-- What the user does when the index needs a new first sync, and what it
-- costs on the node of the index
adviceSpec :: Spec
adviceSpec = describe "the advice of a new first sync" $ do
  it "says that the node that the indexer runs downloads the whole chain again" $
    newSyncAdvice programAdvice (Just OwnNode)
      `shouldBe` "start the indexer again with --new-sync: the node of the indexer downloads the whole chain again"
  it "says that the index reads the whole chain again from a node of the user's that keeps its blocks" $
    newSyncAdvice programAdvice (Just UsersKeptNode)
      `shouldBe` "start the indexer again with --new-sync: the index reads the whole chain again from your node"
  it "says that the user starts a node with prune=1 again with -reindex, and that the index waits" $
    newSyncAdvice programAdvice (Just UsersPrunedNode)
      `shouldBe` "start the indexer again with --new-sync: then start your node again with -reindex, which downloads the whole chain again, and the index waits for it"
  it "says the cost on each kind of node when the sentence does not know the node" $
    newSyncAdvice programAdvice Nothing
      `shouldBe` "start the indexer again with --new-sync. On the node that the indexer runs, the node of the indexer downloads the whole chain again; on a node of yours that keeps its blocks, the index reads the whole chain again from your node; on a node of yours with prune=1, start that node again with -reindex, which downloads the whole chain again, and the index waits for it"

-- The answers of Bitcoin Core 32.1 on testnet4, loaded from a snapshot
-- of height 150,000, and of Bitcoin Cash Node 29.2.0
snapshotSpec :: Spec
snapshotSpec = describe "a node loaded from a snapshot" $ do
  it "is refused while it validates the chain below the snapshot in the background" $
    validationOf (Right (answer whileValidating)) `shouldBe` Right NotValidated
  it "is taken once it has validated the chain below the snapshot" $
    validationOf (Right (answer afterValidation)) `shouldBe` Right Validated
  it "is no case for a node that never loaded a snapshot" $
    validationOf (Right (answer neverLoaded)) `shouldBe` Right Validated
  it "is no case for Bitcoin Cash Node, which has no getchainstates" $
    validationOf (Left (NodeError (-32601) "Method not found")) `shouldBe` Right Validated
  it "stays a failure when the call fails otherwise" $
    validationOf (Left Unauthorised) `shouldBe` Left Unauthorised
  it "says why the node is refused, and what to do" $
    describeKindRefusal programAdvice InBackground
      `shouldBe` "The node started from a snapshot of the unspent outputs (loadtxoutset), and still validates the chain below the snapshot in the background: it does not hold those blocks yet, which wallet mode reads. Start the indexer again when the node has validated its whole chain (getchainstates then gives one chainstate, validated), or give another node."
  where
    answer = fromJust . decode
    -- 20 s after loadtxoutset: the background chainstate at block 4,409,
    -- then the one of the snapshot
    whileValidating :: ByteString
    whileValidating =
      "{\"headers\": 165564, \"chainstates\": [{\"blocks\": 4409, \"bestblockhash\": \"0000000005da1e3ae33c4a3188434776f7a4fb675ed2e248f18600c985960d26\", \"bits\": \"1c0ffff0\", \"target\": \"000000000ffff000000000000000000000000000000000000000000000000000\", \"difficulty\": 16, \"verificationprogress\": 0.001223520404637391, \"coins_db_cache_bytes\": 419430, \"coins_tip_cache_bytes\": 53162803, \"validated\": true}, {\"blocks\": 150000, \"bestblockhash\": \"0000000000d9877342754dea8ec1eb24631517d38e3443c370465ee53a8b7434\", \"bits\": \"1d00ffff\", \"target\": \"00000000ffff0000000000000000000000000000000000000000000000000000\", \"difficulty\": 1, \"verificationprogress\": 0.9418061669129011, \"coins_db_cache_bytes\": 7969177, \"coins_tip_cache_bytes\": 1010093260, \"snapshot_blockhash\": \"0000000000d9877342754dea8ec1eb24631517d38e3443c370465ee53a8b7434\", \"validated\": false}]}"
    -- at the end of the validation in the background, before a restart
    afterValidation :: ByteString
    afterValidation =
      "{\"headers\": 165564, \"chainstates\": [{\"blocks\": 165564, \"bestblockhash\": \"000000002cd497c7522ebd16e5f457cca650e2a680019e6c0489d86966a525b8\", \"bits\": \"1d00ffff\", \"target\": \"00000000ffff0000000000000000000000000000000000000000000000000000\", \"difficulty\": 1, \"verificationprogress\": 1, \"coins_db_cache_bytes\": 8388608, \"coins_tip_cache_bytes\": 1063256064, \"snapshot_blockhash\": \"0000000000d9877342754dea8ec1eb24631517d38e3443c370465ee53a8b7434\", \"validated\": true}]}"
    -- before loadtxoutset
    neverLoaded :: ByteString
    neverLoaded =
      "{\"headers\": 165564, \"chainstates\": [{\"blocks\": 4409, \"bestblockhash\": \"0000000005da1e3ae33c4a3188434776f7a4fb675ed2e248f18600c985960d26\", \"bits\": \"1c0ffff0\", \"target\": \"000000000ffff000000000000000000000000000000000000000000000000000\", \"difficulty\": 16, \"verificationprogress\": 0.001223520574386517, \"coins_db_cache_bytes\": 8388608, \"coins_tip_cache_bytes\": 1063256064, \"validated\": true}]}"
