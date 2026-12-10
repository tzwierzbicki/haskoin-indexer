{-# LANGUAGE OverloadedStrings #-}

-- | The chain that the node's RPC names for a step of the follower of
-- wallet mode: the heights that a step asks, the hashes that hold, the
-- fork, and what a disagreement of REST, or of the RPC with itself,
-- does. The hashes are those of blocks 236 to 239 of @chain.json@ of
-- @test\/data\/regtest@.
module Haskoin.Indexer.Wallet.Follow.StatementSpec (spec) where

import Data.IntMap.Strict qualified as IntMap
import Haskoin.Block.Common (BlockHash)
import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Indexer.Wallet.Follow.Statement
import Test.Hspec

block236, block237, block238, block239 :: BlockHash
block236 = blockHash "2bebf07d16bde31343e7cb5dd634bdc82188611ce904962add6dfae36a21bb8a"
block237 = blockHash "4506d7bf8daf50a5655567001ce8f85859e27e9630fbe65958d907ca76692418"
block238 = blockHash "6295a55cc615e472ba40ee0d5cbaa122139414873c944e35b4f0059fc6f6c5ed"
block239 = blockHash "11416d9e765eded4b6b56857a0a146b1e8c48574455242b62bf41a6558d834d2"

spec :: Spec
spec = describe "the chain that the node's RPC names for a step" $ do
  heightsSpec
  hashesSpec
  forkSpec
  disagreementSpec

heightsSpec :: Spec
heightsSpec = describe "the heights asked" $ do
  it "are the blocks that a step reads, from a height up, a batch at a time" $
    namedWindow 3 1000 236 `shouldBe` [236, 237, 238]
  it "are none above the best height" $
    namedWindow 500 237 236 `shouldBe` [236, 237]
  it "are the heights of the fork, from a height down, a batch at a time, none below 0" $
    (forkWindow 3 237, forkWindow 32 1) `shouldBe` ([237, 236, 235], [1, 0])

hashesSpec :: Spec
hashesSpec = describe "the hashes of a batch" $ do
  it "hold while the RPC names the best block at its height" $
    namedOf block238 238 [(236, block236), (237, block237), (238, block238)]
      `shouldBe` Just (IntMap.fromList [(236, block236), (237, block237), (238, block238)])
  it "do not hold when the RPC names another block at the best height: the node moved" $
    namedOf block238 238 [(236, block236), (238, block239)] `shouldBe` Nothing

forkSpec :: Spec
forkSpec = describe "the fork" $ do
  let named = IntMap.fromList [(236, block236), (237, block237), (238, block238)]
  it "is the highest height where the index and the RPC name the same block" $
    -- The index holds another block at 238
    forkIn [(238, Just block239), (237, Just block237), (236, Just block236)] named `shouldBe` Just 237
  it "is not in a batch where they name no same block, nor where the index holds no block" $
    forkIn [(238, Nothing), (237, Just block239)] named `shouldBe` Nothing

disagreementSpec :: Spec
disagreementSpec = describe "a disagreement of REST, or of the RPC with itself" $ do
  it "is read again at once the first time under a best block" $
    respond Nothing block238 `shouldBe` ReadAgain
  it "is read again at once under another best block than the time before: the node moved" $
    respond (Just block237) block238 `shouldBe` ReadAgain
  it "persists under the same best block as the time before" $
    respond (Just block238) block238 `shouldBe` Persists
  it "names the height, the block of REST, the block of the RPC and the best block" $
    describeDisagreement block238 238 (OtherBlock 237 block239 block237)
      `shouldBe` "Its REST gives block 11416d9e765eded4b6b56857a0a146b1e8c48574455242b62bf41a6558d834d2 at height 237; its RPC names block 4506d7bf8daf50a5655567001ce8f85859e27e9630fbe65958d907ca76692418 there, on its chain to its best block 6295a55cc615e472ba40ee0d5cbaa122139414873c944e35b4f0059fc6f6c5ed at height 238."
  it "gives the sentence of the reader when REST's chain ends or turns below the best block" $
    describeDisagreement block238 238 (RestSays "The node has no block at height 237 yet.")
      `shouldBe` "Its REST: The node has no block at height 237 yet. Its RPC: the best block is 6295a55cc615e472ba40ee0d5cbaa122139414873c944e35b4f0059fc6f6c5ed at height 238."
  it "names, for an RPC that contradicts itself, its best block and the other block that it names at the best height" $
    describeDisagreement block238 238 (RpcNames 238 (Just block239))
      `shouldBe` "It names block 6295a55cc615e472ba40ee0d5cbaa122139414873c944e35b4f0059fc6f6c5ed as its best block, at height 238, and block 11416d9e765eded4b6b56857a0a146b1e8c48574455242b62bf41a6558d834d2 at height 238."
  it "says in its line that the RPC contradicts itself when it names no block below its best height" $
    disagreementLine block238 238 (RpcNames 237 Nothing)
      `shouldBe` "The node's RPC contradicts itself. It names block 6295a55cc615e472ba40ee0d5cbaa122139414873c944e35b4f0059fc6f6c5ed as its best block, at height 238, and no block at height 237."
  it "says in its line that REST and the RPC disagree when REST departs" $
    disagreementLine block238 238 (RestSays "The node has no block at height 237 yet.")
      `shouldBe` "The node's REST and its RPC disagree. Its REST: The node has no block at height 237 yet. Its RPC: the best block is 6295a55cc615e472ba40ee0d5cbaa122139414873c944e35b4f0059fc6f6c5ed at height 238."
