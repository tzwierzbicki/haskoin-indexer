{-# LANGUAGE OverloadedStrings #-}

-- | What wallet mode does with a node, by the node's own answers.
module Haskoin.Indexer.Wallet.Node.KindSpec (spec) where

import Data.Aeson (decode)
import Data.Maybe (fromJust)
import Haskoin.Indexer.Wallet.Node.Kind
import Test.Hspec

spec :: Spec
spec = do
  blocksSpec
  kindSpec
  sentencesSpec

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
    describeKindRefusal PrunesByItself
      `shouldBe` "The node deletes its old blocks by itself (prune=550 or more): wallet mode needs prune=1, or no pruning. A node that prunes by itself deletes blocks that the indexer has not read yet."
  it "say how to turn REST on" $
    describeKindRefusal NoRest
      `shouldBe` "The node does not answer REST, through which wallet mode reads the blocks: set rest=1 in its bitcoin.conf, and start it again."
  it "say which blocks a first sync lacks, and the ways out" $
    describeKindRefusal (FirstBlocksGone 3121)
      `shouldBe` "The node has deleted its blocks below height 3121, and the first sync of wallet mode reads every block: start the node with -reindex, which downloads them again, or give another node."
  it "say which blocks an index lacks after its first sync" $
    describeKindRefusal (UnreadBlocksGone 2002 2000)
      `shouldBe` "The node has deleted its blocks below height 2002, but the index has read the blocks up to height 2000 only: the blocks between are lost to it, and the index needs a new first sync."
