{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The mempool layer, on the unconfirmed transactions of
-- "Haskoin.Indexer.MempoolTxs": what it holds after each change, the
-- spenders, and what it holds for each address, by the rules of the pool
-- of haskoin-store.
module Haskoin.Indexer.Layers.MempoolSpec (spec) where

import Data.IntMap.Strict qualified as IntMap
import Data.List (elemIndex, sort)
import Data.Ord (Down (..))
import Data.Set qualified as Set
import Haskoin.Indexer.Hex (txHash)
import Haskoin.Indexer.Layers.Mempool
import Haskoin.Indexer.MempoolTxs
import Haskoin.Indexer.Scan.AddressKey (AddressKey, addressKey)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Store.Data (BlockRef (..), Prev (..), Spender (..), TxData (..), Unspent (..))
import Haskoin.Transaction.Common (OutPoint (..), TxHash)
import Test.Hspec

spec :: Spec
spec = do
  changeSpec
  blockSpec
  spenderSpec
  addressSpec

changeSpec :: Spec
changeSpec = describe "a change of the mempool" $ do
  it "adds a transaction with the output that each of its inputs spends" $
    memberOf (mempoolOf [spend]) spendId `shouldBe` Just spend.member
  it "adds a transaction once" $
    mempoolSize (mempoolOf [spend, spend]) `shouldBe` 1
  it "does not add a transaction whose coins are not one for each input" $
    mempoolSize (mempoolOf [spend {member = (spend.member) {coins = []}}]) `shouldBe` 0
  it "removes a transaction, and keeps the one that spends its output: the node says when that one leaves" $
    map (hasTx (removeTx spendId (mempoolOf [spend, child]))) [spendId, childId] `shouldBe` [False, True]
  it "removes nothing for a transaction that it does not hold" $
    mempoolSize (removeTx rivalId (mempoolOf [spend, child])) `shouldBe` 2
  it "gives the second of its newest transaction" $
    newestTime (mempoolOf [child, spend]) `shouldBe` Just 1750150100
  it "gives no second when it is empty" $
    newestTime (removeTx spendId (mempoolOf [spend])) `shouldBe` Nothing
  it "lists a transaction and those that spend its outputs, parents first" $
    descendants [spendId] (mempoolOf [child, spend]) `shouldBe` [spendId, childId]
  it "lists every descendant once, at any depth, also one that spends the outputs of two of them" $
    -- fanB spends outputs of fan and of fanA; fanD spends the output of
    -- fanC, which spends an output of fan
    sort (descendants [fanId] fanFamily) `shouldBe` sort [fanId, fanAId, fanBId, fanCId, fanDId]
  it "lists each parent before the transactions that spend its outputs, also when a child spends the output of a sibling" $
    let listed = descendants [fanId] fanFamily
        comesFirst parent spender = elemIndex parent listed < elemIndex spender listed
     in [(parent, spender) | (parent, spender) <- fanSpends, not (comesFirst parent spender)] `shouldBe` []

blockSpec :: Spec
blockSpec = describe "the mempool after a block" $ do
  it "loses the transactions of the block, and keeps those that spend their outputs" $
    map (hasTx (afterBlock [(spendId, spend.tx)] (mempoolOf [spend, child]))) [spendId, childId] `shouldBe` [False, True]
  it "loses a transaction that spends what a transaction of the block spends, with those that spend its outputs" $
    mempoolSize (afterBlock [(rivalId, rival.tx)] (mempoolOf [spend, child])) `shouldBe` 0
  it "keeps the transactions that the block does not touch" $
    mempoolSize (afterBlock [(rivalId, rival.tx)] (mempoolOf [child])) `shouldBe` 1
  it "loses every descendant of a transaction that spends what a transaction of the block spends, at any depth" $
    -- fan spends the output that rival spends
    mempoolSize (afterBlock [(rivalId, rival.tx)] fanFamily) `shouldBe` 0

spenderSpec :: Spec
spenderSpec = describe "the spenders of the mempool" $ do
  it "give the input that spends an output of the chain" $
    -- Output 1 of 831a3f... in block 206
    spenderOf (mempoolOf [spend]) (OutPoint (txHash "831a3f856241cce39a5ee1f7c21c23692f68d158bf709066e8f56c5d1b8e8e6b") 1) `shouldBe` Just Spender {txid = spendId, index = 0}
  it "give the inputs that spend the outputs of a transaction, by output" $
    spendersOfTx (mempoolOf [spend, child]) spendId `shouldBe` IntMap.fromList [(0, Spender {txid = childId, index = 0})]
  it "forget the input of a transaction that left" $
    spenderOf (removeTx spendId (mempoolOf [spend])) (OutPoint (txHash "831a3f856241cce39a5ee1f7c21c23692f68d158bf709066e8f56c5d1b8e8e6b") 1) `shouldBe` Nothing
  it "give a transaction of the mempool as haskoin-store keeps it: in the mempool since its second, replaceable, with its coins and spenders" $
    (\data' -> (data'.block, data'.timestamp, data'.rbf, data'.deleted, data'.prevs, data'.spenders)) (memTxData (mempoolOf [spend, child]) spendId spend.tx spend.member)
      `shouldBe` ( MemRef 1750150000,
                   1750150000,
                   True,
                   False,
                   IntMap.fromList [(0, Prev {script = mqxiScript, value = 2499990000})],
                   IntMap.fromList [(0, Spender {txid = childId, index = 0})]
                 )

addressSpec :: Spec
addressSpec = describe "what the mempool holds for an address" $ do
  it "lists its transactions newest first" $
    (.txs) <$> addressPool (mempoolOf [spend, child]) mh5cKey `shouldBe` Just (Set.fromList [(Down 1750150100, childId), (Down 1750150000, spendId)])
  it "sums what the mempool pays it, spends of it, and both pays and spends, as haskoin-store does" $
    -- spend pays mqxi 1,000,000,000 and spends its 2,499,990,000; child
    -- spends the 1,000,000,000: 3,499,990,000 spent, 1,000,000,000 both
    summaryOf <$> addressPool (mempoolOf [spend, child]) mqxiKey
      `shouldBe` Just Summary {txs = 2, paid = 1000000000, paidCount = 1, spent = 3499990000, spentCount = 2, both = 1000000000, bothCount = 1}
  it "holds nothing for an address once its transactions left" $
    addressPool (removeTx childId (removeTx spendId (mempoolOf [spend, child]))) mqxiKey `shouldBe` Nothing
  it "gives the outputs that it pays to the address and does not spend, with their second, amount, script and address" $
    -- Output 0 of spend goes to mqxi, and child spends it
    (\pool -> Set.fromList [(unspent.block, unspent.outpoint, unspent.value, unspent.script, unspent.address) | unspent <- unspentOf (mempoolOf [spend, child]) pool]) <$> addressPool (mempoolOf [spend, child]) mh5cKey
      `shouldBe` Just
        ( Set.fromList
            [ (MemRef 1750150000, OutPoint spendId 1, 1499980000, mh5cScript, Just mh5c),
              (MemRef 1750150100, OutPoint childId 0, 999990000, mh5cScript, Just mh5c)
            ]
        )
  it "gives no unspent output that the mempool spends" $
    unspentOf (mempoolOf [spend, child]) <$> addressPool (mempoolOf [spend, child]) mqxiKey `shouldBe` Just []
  where
    mqxiKey = keyOf mqxiScript
    mh5cKey = keyOf mh5cScript
    keyOf script = maybe (error "no key") id (addressKey btcRegTest script) :: AddressKey

-- | The ids of the transactions, as make_txs.py gives them.
spendId, childId, rivalId, fanId, fanAId, fanBId, fanCId, fanDId :: TxHash
spendId = txHash "be28e8b9b9db41699fdda56e3dc392c52d753daea2161b61d8798022810f4f9b"
childId = txHash "8447fcdbf07a7727cbaf63d239dee490ec6c77ee6b749726390b1989a9d506e3"
rivalId = txHash "ca84df8ed2633a60d4649a3e44bfac8af6108c37a2f8765b68b374710302bedd"
fanId = txHash "382824fe754f6445094f16fe3b6b9837fde23306383f69c94a5dc0a87af29f00"
fanAId = txHash "f069d506b3b19f49cc0844ab64e6ee4ba980f0d6dde41fb52b8bd3a59c3ab259"
fanBId = txHash "da3657ee94f423a6668930686357dc15bc7956268bd8f4e52e21a1c865d832ee"
fanCId = txHash "6f0a587081102800c8c53f251eac90f1e6fd885a62e633193c135f515d164635"
fanDId = txHash "f16ee113691430a627724a1e3d2e987ff570bb4082a91ad6fe050549713cfd71"

-- | The mempool of fan and its four descendants.
fanFamily :: Mempool
fanFamily = mempoolOf [fan, fanA, fanB, fanC, fanD]

-- | Each parent of the family of fan, with a transaction that spends one
-- of its outputs.
fanSpends :: [(TxHash, TxHash)]
fanSpends = [(fanId, fanAId), (fanId, fanBId), (fanAId, fanBId), (fanId, fanCId), (fanCId, fanDId)]
