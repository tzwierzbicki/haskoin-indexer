{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The changes of the mempool that the indexer makes from the messages
-- of the node's channel @sequence@, with the transactions that it read
-- from the node, and the mempool that it makes of a whole list of the
-- node's mempool.
module Haskoin.Indexer.Follow.NodeSpec (spec) where

import Data.ByteString.Short (fromShort, toShort)
import Data.Map.Strict qualified as Map
import Haskoin.Indexer.Follow.Node (applyChanges, loadMempool)
import Haskoin.Indexer.Hex (blockHash, txHash)
import Haskoin.Indexer.Layers.Mempool (Coin (..), Member (..), emptyMempool, hasTx, memberOf, mempoolSize)
import Haskoin.Indexer.MempoolTxs (Pooled (..), child, fan, fanA, fanB, fanC, fanD, mempoolOf, mh5cScript, rival, spend)
import Haskoin.Indexer.RegtestIndex (Regtest (..), withRegtestIndex)
import Haskoin.Indexer.Node.Sequence (Change (..))
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Transaction.Common (Tx, TxHash)
import Test.Hspec

spec :: Spec
spec = do
  changesSpec
  reloadSpec

changesSpec :: Spec
changesSpec = describe "the changes of the mempool" $ do
  it "add a transaction that came, with what the node gave of it" $
    hasTx (applyChanges (given [spend]) [Added spend.txid 5] empty) spend.txid `shouldBe` True
  it "leave out a transaction that came but that the node no longer had when it was asked" $
    mempoolSize (applyChanges (given []) [Added spend.txid 5] empty) `shouldBe` 0
  it "remove a transaction that left" $
    hasTx (applyChanges (given []) [Removed spend.txid 6] (mempoolOf [spend])) spend.txid `shouldBe` False
  it "are made in their order: a transaction that came and then left is not held" $
    mempoolSize (applyChanges (given [spend]) [Added spend.txid 5, Removed spend.txid 6] empty) `shouldBe` 0
  it "replace a transaction by fee as the node says it: the old one leaves, then the new one comes" $
    map (hasTx (applyChanges (given [rival]) [Removed spend.txid 7, Added rival.txid 8] (mempoolOf [spend]))) [spend.txid, rival.txid] `shouldBe` [False, True]
  it "add a transaction whose parent came in the same changes" $
    mempoolSize (applyChanges (given [spend, child]) [Added spend.txid 5, Added child.txid 6] empty) `shouldBe` 2
  it "leave the mempool as it is for a block that joins or leaves the chain" $
    mempoolSize (applyChanges (given []) [Connected someBlock, Disconnected someBlock] (mempoolOf [spend, child])) `shouldBe` 2
  where
    empty = emptyMempool btcRegTest
    given :: [Pooled] -> Map.Map TxHash (Tx, Member)
    given pool = Map.fromList [(one.txid, (one.tx, one.member)) | one <- pool]
    someBlock = blockHash "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206"

reloadSpec :: Spec
reloadSpec = aroundAll withRegtestIndex $ describe "a whole mempool read" $ do
  it "gives a transaction the outputs that it spends of other transactions of the list" $ \regtest -> do
    (pool, _) <- loadMempool (const (pure ())) btcRegTest regtest.layers family
    -- fanB spends output 0 of fan, 700,000,000 to mh5C, and the output of
    -- fanA, 799,990,000 to mh5C
    (.coins) <$> memberOf pool (txHash "da3657ee94f423a6668930686357dc15bc7956268bd8f4e52e21a1c865d832ee")
      `shouldBe` Just [Coin {value = 700000000, script = toShort mh5cScript}, Coin {value = 799990000, script = toShort mh5cScript}]
  it "holds none of the list when the chain has every other output that they spend" $ \regtest ->
    -- fan spends output 1 of 831a3f... of block 206
    snd <$> loadMempool (const (pure ())) btcRegTest regtest.layers family `shouldReturn` 0
  where
    family = Map.fromList [(one.txid, (fromShort one.member.raw, one.member.time)) | one <- [fan, fanA, fanB, fanC, fanD]]
