{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The changes of the mempool that the indexer makes from the messages
-- of the node's channel @sequence@, with the transactions that it read
-- from the node, and the mempool that it makes of a whole list of the
-- node's mempool; and, for a node of Bitcoin Cash, what it asks the node
-- for after hints, what a comparison with the node's list changes, the
-- stage while it runs, and the warnings of the node's date of expiry.
module Haskoin.Indexer.Follow.NodeSpec (spec) where

import Data.ByteString.Short (fromShort, toShort)
import Data.Map.Strict qualified as Map
import Haskoin.Indexer.Follow.Node (Cause (..), Comparison (..), NodeWay (..), RunBy (..), Stage (..), applyChanges, compareWith, expiryNews, loadMempool, mempoolNews, showsLoading, unknownOf)
import Haskoin.Indexer.Hex (blockHash, txHash)
import Haskoin.Indexer.Layers.Mempool (Coin (..), Member (..), emptyMempool, hasTx, memberOf, mempoolSize)
import Haskoin.Indexer.MempoolTxs (Pooled (..), child, doomed, doomedChild, fan, fanA, fanB, fanC, fanD, mempoolOf, mh5cScript, rival, spend)
import Haskoin.Indexer.RegtestIndex (Regtest (..), withRegtestIndex)
import Haskoin.Indexer.Node.Sequence (Change (..))
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Transaction.Common (Tx, TxHash)
import Test.Hspec

spec :: Spec
spec = do
  changesSpec
  reloadSpec
  lookUpSpec
  comparisonSpec
  stageSpec
  expirySpec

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
  it "is told by a line that counts its transactions" $ \_ ->
    mempoolNews (mempoolOf [fan, fanA, fanB, fanC, fanD]) 0 `shouldBe` "The indexer has the node's mempool: 5 transactions."
  it "is told in the singular when it has one transaction" $ \_ ->
    mempoolNews (mempoolOf [spend]) 0 `shouldBe` "The indexer has the node's mempool: 1 transaction."
  it "is told with the count of the transactions that spend outputs that it does not have" $ \_ ->
    mempoolNews (mempoolOf [spend]) 2 `shouldBe` "The indexer has the node's mempool: 1 transaction, and 2 that spend outputs that it does not have."
  it "is told in the singular when one transaction spends outputs that it does not have" $ \_ ->
    mempoolNews (mempoolOf []) 1 `shouldBe` "The indexer has the node's mempool: 0 transactions, and 1 that spends outputs that it does not have."
  where
    family = Map.fromList [(one.txid, (fromShort one.member.raw, one.member.time)) | one <- [fan, fanA, fanB, fanC, fanD]]

lookUpSpec :: Spec
lookUpSpec = describe "the transactions that hints named" $ do
  it "are asked of the node once each, in the order of the hints" $
    unknownOf (const False) [child.txid, spend.txid, child.txid] `shouldBe` [child.txid, spend.txid]
  it "are not asked of the node when the layers have them" $
    unknownOf (== spend.txid) [spend.txid, rival.txid, spend.txid] `shouldBe` [rival.txid]

comparisonSpec :: Spec
comparisonSpec = describe "a list of the node's mempool, compared with the mempool layer" $ do
  it "reads from the node the transactions of the list that the mempool does not have, in the order of the list" $
    (compareWith none [spend.txid, child.txid, rival.txid] (mempoolOf [spend])).missing `shouldBe` [child.txid, rival.txid]
  it "reads none that the chain of the layers holds" $
    (compareWith (== spend.txid) [spend.txid, child.txid] (emptyMempool btcRegTest)).missing `shouldBe` [child.txid]
  it "leaves alone a transaction that both have: it is neither read again nor removed" $
    compareWith none [spend.txid] (mempoolOf [spend]) `shouldBe` Comparison {missing = [], gone = []}
  it "removes a transaction that the list does not have, and leaves its parent that the list has" $
    (compareWith none [spend.txid] (mempoolOf [spend, child])).gone `shouldBe` [child.txid]
  it "removes a transaction that the list does not have with each one that spends its outputs, parents first" $
    -- doomedChild spends the output of doomed, which the list lacks too
    (compareWith none [spend.txid, child.txid] (mempoolOf [spend, child, doomed, doomedChild])).gone `shouldBe` [doomed.txid, doomedChild.txid]
  it "removes every transaction of the mempool when the node's mempool is empty" $
    -- fan, fanA, fanB, fanC and fanD: 5
    length (compareWith none [] (mempoolOf [fan, fanA, fanB, fanC, fanD])).gone `shouldBe` 5
  where
    none = const False

stageSpec :: Spec
stageSpec = describe "the stage while the mempool is compared with the node's" $ do
  it "shows the mempool as being read after a connection, so that /health fails until the comparison ends" $
    showsLoading Unknown Nothing `shouldBe` True
  it "stays as it is after a lost message, so that /health stays well" $
    showsLoading Gap Nothing `shouldBe` False
  it "stays as it is at the turn of a comparison" $
    showsLoading Turn Nothing `shouldBe` False
  it "stays as it is while the notifications are not heard, which the stage says already" $
    showsLoading Unknown (Just (NoChannel HintsWay "tcp://127.0.0.1:28342: the node closed the connection")) `shouldBe` False

expirySpec :: Spec
expirySpec = describe "the warning of the node's date of expiry" $ do
  -- 1810382400, 2027-05-15 at 12:00 UTC: the date of expiry of Bitcoin
  -- Cash Node 29.2.0 on mainnet
  it "says nothing 30 days or more before the date" $
    -- 1810382400 - 30 × 86400 = 1807790400
    expiryNews RunByUser 1807790400 (Just 1810382400) Nothing `shouldBe` Nothing
  it "says, less than 30 days before, the whole days left and the date" $
    -- 1810382400 - 1807790401 = 2591999 s, 29 days and 86399 s
    expiryNews RunByUser 1807790401 (Just 1810382400) Nothing
      `shouldBe` Just ("The node's release of Bitcoin Cash Node expires in 29 days, on 2027-05-15 at 12:00 UTC: update the node before then. After that date the node refuses the calls of the indexer, which then answers from the last state that it saw, and /health fails.", 29)
  it "says it once a day" $
    -- 1810382400 - 1807794001 = 2588399 s, 29 days and 82799 s
    expiryNews RunByUser 1807794001 (Just 1810382400) (Just 29) `shouldBe` Nothing
  it "says it again the next day" $
    -- 1810382400 - 1807876801 = 2505599 s, 28 days and 86399 s
    snd <$> expiryNews RunByUser 1807876801 (Just 1810382400) (Just 29) `shouldBe` Just 28
  it "says less than a day on the last day" $
    -- 1810382400 - 1810378800 = 3600 s
    expiryNews RunByUser 1810378800 (Just 1810382400) (Just 1)
      `shouldBe` Just ("The node's release of Bitcoin Cash Node expires in less than a day, on 2027-05-15 at 12:00 UTC: update the node before then. After that date the node refuses the calls of the indexer, which then answers from the last state that it saw, and /health fails.", 0)
  it "says that the release expired once the date is past" $
    expiryNews RunByUser 1810382401 (Just 1810382400) (Just 0)
      `shouldBe` Just ("The node's release of Bitcoin Cash Node expired on 2027-05-15 at 12:00 UTC, and may be out of consensus with the network: update the node.", -1)
  it "says nothing of a node with no date of expiry, as Bitcoin Core" $
    expiryNews RunByUser 1807790401 Nothing Nothing `shouldBe` Nothing
  it "tells, for the node that the indexer runs, to give a newer bitcoind or to update the indexer, before the date" $
    -- 1810382400 - 1807790401 = 2591999 s, 29 days and 86399 s
    expiryNews RunByIndexer 1807790401 (Just 1810382400) Nothing
      `shouldBe` Just ("The node's release of Bitcoin Cash Node expires in 29 days, on 2027-05-15 at 12:00 UTC: before then, give the indexer the bitcoind of a newer release with --bitcoind PATH, or update the indexer, whose newer releases download a newer Bitcoin Cash Node. After that date the node refuses the calls of the indexer, which then answers from the last state that it saw, and /health fails.", 29)
  it "tells, for the node that the indexer runs, to give a newer bitcoind or to update the indexer, once the date is past" $
    expiryNews RunByIndexer 1810382401 (Just 1810382400) (Just 0)
      `shouldBe` Just ("The node's release of Bitcoin Cash Node expired on 2027-05-15 at 12:00 UTC, and may be out of consensus with the network. Give the indexer the bitcoind of a newer release with --bitcoind PATH, or update the indexer, whose newer releases download a newer Bitcoin Cash Node.", -1)
