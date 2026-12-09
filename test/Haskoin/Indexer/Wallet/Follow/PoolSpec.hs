{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The rules of the mempool of wallet mode, on the unconfirmed
-- transactions of "Haskoin.Indexer.MempoolTxs": @spend@ spends a coin of
-- mqxi and pays mqxi and mh5C, @child@ spends its output 0 (mqxi's) and
-- pays mh5C, @rival@ spends what @spend@ spends, and @fan@ has
-- descendants at several depths.
module Haskoin.Indexer.Wallet.Follow.PoolSpec (spec) where

import Data.ByteString (ByteString)
import Data.List (sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromJust)
import Data.Set qualified as Set
import Haskoin.Indexer.Hex (txHash)
import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.Layers.Mempool (Coin, Member (..), memberIds)
import Haskoin.Indexer.MempoolTxs
import Haskoin.Indexer.Scan.AddressKey (AddressKey, addressKey)
import Haskoin.Indexer.Wallet.Follow.Pool
import Haskoin.Indexer.Wallet.MadeChain (scriptOf)
import Haskoin.Indexer.Wallet.KeyTable (packKeys)
import Haskoin.Indexer.Wallet.Window (ChainStart (..), Window, WindowSettings (..), newWindow)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxHash, TxIn (..))
import Test.Hspec

spec :: Spec
spec = do
  describe "wanted" $ do
    it "asks the node for the outputs that neither the layer nor the batch has" $
      wanted empty (batchOf [spend, child]) `shouldBe` [spentBySpend]
    it "asks nothing for a transaction whose parent is a pending entry" $
      wanted (pendingOf [spend]) (batchOf [child]) `shouldBe` []
  describe "joinCame" $ do
    it "takes a transaction whose spent output the node gives into the layer" $
      memberIds (joinCame empty (batchOf [spend]) (coinsOf spend)).pool.layer `shouldBe` [spend.txid]
    it "takes a parent and its child that came together, the parent first" $
      (joinCame empty (batchOf [child, spend]) (coinsOf spend)).joined `shouldBe` [spend.txid, child.txid]
    it "leaves out of the layer a transaction whose spent output is found nowhere" $
      let joined = joinCame empty (batchOf [spend]) Map.empty
       in (memberIds joined.pool.layer, Map.keys joined.lacking) `shouldBe` ([], [spend.txid])
    it "keeps out a child of a pending entry, even with its parent's output given" $
      Map.keys (joinCame (pendingOf [spend]) (batchOf [child]) (coinsOf child)).lacking `shouldBe` [child.txid]
  describe "pendAll" $
    it "moves the transactions of the layer that spend a new pending entry, at any depth, to the pending entries" $
      let (pool, moved) = pendAll (batchOf [fan]) (layerOf [fanA, fanB, fanC, fanD])
       in (sort moved, memberIds pool.layer, Set.toList (pendingIds pool))
            `shouldBe` (sort [fanA.txid, fanB.txid, fanC.txid, fanD.txid], [], sort [fan.txid, fanA.txid, fanB.txid, fanC.txid, fanD.txid])
  describe "afterConfirm" $ do
    it "takes the transactions of the block out of the layer, and names none gone" $
      let (pool, gone) = afterConfirm [(spend.txid, spend.tx)] (layerOf [spend, child])
       in (memberIds pool.layer, gone) `shouldBe` ([child.txid], [])
    it "names gone the transactions that spend what the block spends, and their children" $
      let (pool, gone) = afterConfirm [(rival.txid, rival.tx)] (layerOf [spend, child])
       in (memberIds pool.layer, sort gone) `shouldBe` ([], sort [spend.txid, child.txid])
    it "takes a pending entry that the block confirms out of the pending entries" $
      Set.toList (pendingIds (fst (afterConfirm [(spend.txid, spend.tx)] (pendingOf [spend])))) `shouldBe` []
  describe "leaveTxs" $ do
    it "names a pending entry that leaves as one that the pool held" $
      snd (leaveTxs [spend.txid] (pendingOf [spend])) `shouldBe` [spend.txid]
    it "names nothing for a transaction that the pool never had" $
      snd (leaveTxs [rival.txid] (layerOf [spend])) `shouldBe` []
  describe "recordIds" $ do
    it "records a transaction that pays a watched address, and one that spends its output" $
      recordIds kinds watchingMqxi (const False) (layerOf [spend, child, doomed]).layer [spend.txid, child.txid, doomed.txid]
        `shouldBe` Set.fromList [spend.txid, child.txid]
    it "records a transaction that spends an output of a wallet transaction outside the mempool" $
      -- doomed spends output 0 of 033f3d…, which the test says is a wallet
      -- transaction of a block
      recordIds kinds watchingMqxi (== doomedParent) (layerOf [doomed]).layer [doomed.txid] `shouldBe` Set.fromList [doomed.txid]
  describe "usesOf" $
    it "gives the watched keys that transactions of the layer pay" $
      (usesOf kinds watchingMqxi (layerOf [spend, child]).layer [spend.txid], usesOf kinds watchingMqxi (layerOf [spend, child]).layer [child.txid])
        `shouldBe` ([mqxiKey], [])
  describe "usesAtKeys" $
    it "gives of keys that entered the window those that the layer pays" $
      usesAtKeys kinds watchingBoth (layerOf [child]).layer [mqxiKey, mh5cKey] `shouldBe` [mh5cKey]
  -- A stranger's script with the key of a watched address: no hash makes
  -- one, so the window is told that index 0, whose script is w0's, has
  -- mqxi's key. mqxi is then the stranger
  describe "a transaction that pays a stranger's script whose key the window watches" $ do
    it "is not recorded, nor a transaction that spends its output" $
      recordIds kinds forcedMqxi (const False) (layerOf [spend, child]).layer [spend.txid, child.txid] `shouldBe` Set.empty
    it "counts no use" $
      usesOf kinds forcedMqxi (layerOf [spend]).layer [spend.txid] `shouldBe` []
    it "counts no use when the key enters the window" $
      usesAtKeys kinds forcedMqxi (layerOf [spend]).layer [mqxiKey] `shouldBe` []
  where
    kinds = addressKinds btcRegTest
    empty = emptyPool btcRegTest
    batchOf :: [Pooled] -> Map TxHash Came
    batchOf txs = Map.fromList [(one.txid, fromJust (cameOfMember one.member)) | one <- txs]
    pendingOf txs = empty {pending = batchOf txs}
    layerOf txs = empty {layer = mempoolOf txs}
    -- The outputs that a transaction spends, as the node gives them
    coinsOf :: Pooled -> Map OutPoint Coin
    coinsOf one = Map.fromList (zip [input.outpoint | input <- one.tx.inputs] one.member.coins)
    spentBySpend = OutPoint {hash = txHash "831a3f856241cce39a5ee1f7c21c23692f68d158bf709066e8f56c5d1b8e8e6b", index = 1}
    doomedParent = txHash "033f3db57cf768ff15e7876f84ab46e1670ea764a3fea0d12168aa19f2346d7a"
    mqxiKey = keyOf mqxiScript
    mh5cKey = keyOf mh5cScript
    keyOf = fromJust . addressKey btcRegTest
    watchingMqxi = watching [(mqxiKey, mqxiScript)]
    watchingBoth = watching [(mqxiKey, mqxiScript), (mh5cKey, mh5cScript)]
    forcedMqxi = watching [(mqxiKey, scriptOf "w0")]
    -- A window that watches one chain, whose indexes from 0 have these
    -- keys and scripts
    watching :: [(AddressKey, ByteString)] -> Window
    watching given =
      newWindow
        WindowSettings {lookahead = length given, gap = 1, growth = 1}
        [ChainStart {source = \_ _ -> [], scripts = \index -> snd <$> lookup index (zip [0 ..] given), used = -1, keys = packKeys (map fst given)}]
