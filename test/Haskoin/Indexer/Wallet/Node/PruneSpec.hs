{-# LANGUAGE OverloadedStrings #-}

-- | How far wallet mode prunes a node, and what the node's answers mean.
module Haskoin.Indexer.Wallet.Node.PruneSpec (spec) where

import Haskoin.Indexer.Wallet.Node.Kind (NodeBlocks (..), Pruning (..))
import Haskoin.Indexer.Wallet.Node.Prune
import Test.Hspec

spec :: Spec
spec = do
  targetSpec
  answersSpec
  checkSpec

targetSpec :: Spec
targetSpec = describe "the height to prune to" $ do
  it "is the folded height once the node's blocks pass the budget" $
    -- 1001 bytes > a budget of 1000
    pruneTarget 1000 Nothing (Folded 500) (pruned 0 800 1001) `shouldBe` Just 500
  it "is none while the node's blocks are within the budget" $
    pruneTarget 1000 Nothing (Folded 500) (pruned 0 800 1000) `shouldBe` Nothing
  it "is never above the node's height" $
    pruneTarget 1000 Nothing (Folded 900) (pruned 0 800 1001) `shouldBe` Just 800
  it "is never above the height that a new first sync in the background has folded" $
    pruneTarget 1000 (Just 300) (Folded 500) (pruned 0 800 1001) `shouldBe` Just 300
  it "is the block below the bottom of the journal while the node is behind" $
    -- J = 400: 400 - 1 = 399
    pruneTarget 1000 Nothing (Behind 400) (pruned 0 800 1001) `shouldBe` Just 399
  it "is never above the node's height while it is behind" $
    pruneTarget 1000 Nothing (Behind 400) (pruned 0 250 1001) `shouldBe` Just 250
  it "is none while the node is behind and nothing was pruned before" $
    pruneTarget 1000 Nothing (Behind 0) (pruned 0 800 1001) `shouldBe` Nothing
  it "is none when the node has deleted the blocks up to it already" $
    -- the node holds its blocks from 501: those up to 500 are gone
    pruneTarget 1000 Nothing (Folded 500) (pruned 501 800 1001) `shouldBe` Nothing
  it "is the folded height when the node still holds its block" $
    pruneTarget 1000 Nothing (Folded 500) (pruned 500 800 1001) `shouldBe` Just 500
  it "is none on a node that keeps its blocks" $
    pruneTarget 1000 Nothing (Folded 500) NodeBlocks {height = 800, size = 900000000000, pruning = KeepsAll} `shouldBe` Nothing
  it "is none on a node that prunes by itself" $
    pruneTarget 1000 Nothing (Folded 500) NodeBlocks {height = 800, size = 1001, pruning = Automatic 0} `shouldBe` Nothing
  where
    pruned lowest height size = NodeBlocks {height, size, pruning = ByHand lowest}

answersSpec :: Spec
answersSpec = describe "the refusals of pruneblockchain" $ do
  it "take a chain too short for pruning as not yet" $
    notYet (-1) "Blockchain is too short for pruning." `shouldBe` True
  it "take a chain shorter than the height asked as not yet" $
    notYet (-8) "Blockchain is shorter than the attempted prune height." `shouldBe` True
  it "take a node that does not prune as a failure" $
    notYet (-1) "Cannot prune blocks because node is not in prune mode." `shouldBe` False
  it "take a negative height as a failure" $
    notYet (-8) "Negative block height." `shouldBe` False

checkSpec :: Spec
checkSpec = describe "the node after a prune" $ do
  it "gives the lowest height that it holds, which may be below the height asked, since it deletes whole files" $
    checkPruned 500 (afterCall (ByHand 451)) `shouldBe` Right 451
  it "may hold its blocks from the one above the height asked" $
    -- 500 + 1 = 501
    checkPruned 500 (afterCall (ByHand 501)) `shouldBe` Right 501
  it "is refused when it has deleted past the height asked" $
    checkPruned 500 (afterCall (ByHand 502)) `shouldBe` Left (PrunedPast 500 502)
  it "is refused when it no longer prunes by hand" $
    checkPruned 500 (afterCall KeepsAll) `shouldBe` Left (NotByHand KeepsAll)
  it "is refused with the heights that it deleted and those that it was asked to" $
    -- 502 - 1 = 501
    describePruneFailure (PrunedPast 500 502)
      `shouldBe` "The indexer asked the node to delete its blocks up to height 500, and the node has deleted them up to height 501: another program deletes its blocks, which wallet mode may still need."
  where
    afterCall pruning = NodeBlocks {height = 800, size = 1000, pruning}
