{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The answers to the questions of the wallet, from the index of the
-- regtest chain, compared with the node's description of the chain
-- (@chain.json@) and with the rules of haskoin-store: blocks,
-- transactions, addresses, the mempool laid over them, the reads that
-- each question costs, the failures of damaged files, and questions
-- asked at once. Then the answers of the chain of Bitcoin Cash Node
-- (@test\/data\/bch-regtest@), whose outputs hold tokens.
module Haskoin.Indexer.AnswersSpec (spec) where

import Control.Concurrent.Async (mapConcurrently)
import Control.Monad (void)
import Data.ByteString qualified as BS
import Data.ByteString.Short (toShort)
import Data.Bytewise (encode, getLE, putLE, runGet, runPut)
import Data.List (sort, sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Ord (Down (..))
import Data.Text (Text)
import Data.Word (Word32, Word64)
import Haskoin.Address (Address, cashAddress)
import Haskoin.Block.Common (BlockHeight, headerHash)
import Haskoin.Crypto.Hash (doubleSHA256)
import Haskoin.Indexer.Answers
import Haskoin.Indexer.Build.Runs (overwriteAt)
import Haskoin.Indexer.Hex (blockHash, hex, txHash)
import Haskoin.Indexer.Layers (Layers (..), coinsOf, setMempool, settledLayers)
import Haskoin.Indexer.Layers.Mempool (Coin (..), emptyMempool)
import Haskoin.Indexer.MempoolTxs (Pooled (..), child, fan, fanA, fanC, mempoolOf, mh5c, mh5cScript, mqxiScript, outputsAmong, spend)
import Haskoin.Indexer.RegtestAnswers (bestData, dataAtHeights, latestData)
import Haskoin.Indexer.RegtestAddresses (NodeAddress (..), addressAs, addressOf, named, namedAs, nodeAddresses)
import Haskoin.Indexer.RegtestData (NodeBlock (..), NodeInput (..), NodeOutput (..), NodePrevout (..), NodeTx (..), changeByte, stale40)
import Haskoin.Indexer.RegtestIndex
import Haskoin.Indexer.Settled.Index (Failure (..), IndexFile (..), runLookup)
import Haskoin.Network.Constants (KnownNetwork, bchRegTest, btcRegTest)
import Haskoin.Network.Data (Net (..), Network)
import Haskoin.Store.Data (Balance (..), BlockData (..), BlockRef (..), Spender (..), StoreInput (..), StoreOutput (..), Transaction (..), TxRef (..), Unspent (..))
import Haskoin.Transaction.Common (OutPoint (..), Satoshi (..), TxHash (..))
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  aroundAll withRegtestIndex $ do
    blockSpec
    blockTxsSpec
    txSpec
    balanceSpec
    historySpec
    unspentSpec
    mempoolSpec
    coinsSpec
    readsSpec
    defectSpec
    atOnceSpec
    orderSpec
  aroundAll withCashRegtestIndex cashSpec

blockSpec :: SpecWith (Regtest 'BtcRegTest)
blockSpec = describe "blocks" $ do
  it "gives block 240, the last settled block, as the best block, with the id of its coinbase only" $ \regtest -> do
    best <- bestData regtest.layers CoinbaseOnly
    (\block -> (block.height, headerHash block.header, block.txs)) <$> best
      `shouldBe` Right (240, blockHash "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0", [txHash "61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0"])
  it "gives block 240 the work of the 241 blocks of the chain, 2 each on regtest: 482" $ \regtest ->
    fmap (.work) <$> bestData regtest.layers CoinbaseOnly `shouldReturn` Right 482
  it "gives block 240 a subsidy of 25 coins, past the halving at height 150" $ \regtest ->
    fmap (.subsidy.get) <$> bestData regtest.layers CoinbaseOnly `shouldReturn` Right 2500000000
  it "gives block 240 the size and the weight that the node gives: 252 bytes and 900" $ \regtest ->
    fmap (\block -> (block.size, block.weight)) <$> bestData regtest.layers CoinbaseOnly `shouldReturn` Right (252, 900)
  it "gives the blocks at heights in the order of the heights, each once, and none above block 240" $ \regtest -> do
    blocks <- dataAtHeights regtest.layers CoinbaseOnly [129, 1, 129, 241]
    map (\block -> headerHash block.header) <$> blocks
      `shouldBe` Right [blockHash "77cecbb66ace601489c444475e2373b25bf7b9b1d4f5dfc7459b58fe63f0772b", blockHash "2dba52008200fd5f30ad31a6ec597d0bb73ee541efab11d58ccfe543b4cc2a9d"]
  it "gives block 0, which has no undo data, with the id of its coinbase" $ \regtest ->
    fmap (map (.txs)) <$> dataAtHeights regtest.layers CoinbaseOnly [0]
      `shouldReturn` Right [[txHash "4a5e1e4baab89f3a32518a88c31bc87f618f76673e2cc77ab2127b7afdeda33b"]]
  it "gives block 132 the fees of its transactions: 117,345 satoshis, which its coinbase claims" $ \regtest ->
    fmap (map (.fee.get)) <$> dataAtHeights regtest.layers CoinbaseOnly [132] `shouldReturn` Right [117345]
  it "leaves the outputs of the coinbase out of the sum of the outputs of block 132, as haskoin-store does" $ \regtest ->
    -- 11,199,990,000 of all its outputs, less the 5,000,117,345 of its coinbase
    fmap (map (.outputs.get)) <$> dataAtHeights regtest.layers CoinbaseOnly [132] `shouldReturn` Right [6199872655]
  it "lists the ids of the 256 transactions of block 131, in their order, when it is asked for every transaction" $ \regtest ->
    fmap (map (.txs)) <$> dataAtHeights regtest.layers EveryTx [131]
      `shouldReturn` Right [[txHash tx.txid | tx <- (regtest.chain !! 131).transactions]]
  it "gives a block with every transaction as it gives it with its coinbase only, but for the list of ids" $ \regtest -> do
    every <- dataAtHeights regtest.layers EveryTx [130]
    coinbase <- dataAtHeights regtest.layers CoinbaseOnly [130]
    map withoutTxs <$> every `shouldBe` map withoutTxs <$> coinbase
  it "gives the 100 latest blocks, newest first: 240 down to 141" $ \regtest ->
    fmap (map (.height)) <$> latestData regtest.layers CoinbaseOnly `shouldReturn` Right [240, 239 .. 141]
  where
    withoutTxs (block :: BlockData 'BtcRegTest) =
      (block.height, block.header, block.work, block.size, block.weight, block.outputs, block.fee, block.subsidy)

blockTxsSpec :: SpecWith (Regtest 'BtcRegTest)
blockTxsSpec = describe "blockTransactions" $ do
  it "gives the transactions of block 127 in their order in it" $ \regtest ->
    fmap (fmap (map (.txid))) <$> blockTransactions regtest.layers (blockHash "649d7a86f77a1b73a21e530901d1d8efe9ec64bc65bab28a5263069222f7cda1")
      `shouldReturn` Right (Just (map txHash ["ca3438ab31b696e3218ccf005d8e9f3dfc64c514cadf9725431c7fbcbee22588", "d0e92b447b46592cb13618e4087e8441ad1254a31e166ea2b2d5057cc9ac97f6", "70bb11d65fec669cc21aa0a1e78a2723055035787c4276e66bae411c15048fee", "5b3b270bed0ae35a0b88e50e2c309eba48bd9326f4b0bc0998d71be1ef6dd4eb"]))
  it "gives an output the input of the same block that spends it: input 1 of tx 3 of block 127 spends output 1 of tx 1" $ \regtest -> do
    txs <- blockTransactions regtest.layers (blockHash "649d7a86f77a1b73a21e530901d1d8efe9ec64bc65bab28a5263069222f7cda1")
    fmap (fmap (\block -> ((block !! 1).outputs !! 1).spender)) txs
      `shouldBe` Right (Just (Just Spender {txid = txHash "5b3b270bed0ae35a0b88e50e2c309eba48bd9326f4b0bc0998d71be1ef6dd4eb", index = 1}))
  it "gives nothing for a block that is not in the main chain" $ \regtest ->
    fmap (fmap length) <$> blockTransactions regtest.layers (blockHash stale40) `shouldReturn` Right Nothing
  it "gives each transaction of blocks 127, 130 and 131 as the question of the transaction by its id gives it" $ \regtest -> do
    let heights = [127, 130, 131]
    byBlock <- mapM (\height -> blockTransactions regtest.layers (blockHash (regtest.chain !! height).hash)) heights
    byId <- transactions regtest.layers [txHash tx.txid | height <- heights, tx <- (regtest.chain !! height).transactions]
    fmap (fmap concat . sequence) (sequence byBlock) `shouldBe` fmap Just byId

txSpec :: SpecWith (Regtest 'BtcRegTest)
txSpec = describe "transactions" $ do
  it "gives every transaction of the chain its block, its place, its size, its weight and its fee, as the node gives them" $ \regtest -> do
    found <- transactions regtest.layers [txHash tx.txid | (_, _, tx) <- placed regtest.chain]
    map (\tx -> (tx.txid, tx.block, tx.size, Just tx.weight, tx.fee.get)) <$> found
      `shouldBe` Right [(txHash tx.txid, BlockRef height position, fromIntegral tx.size, fromIntegral <$> tx.weight, fromMaybe 0 tx.fee) | (height, position, tx) <- placed regtest.chain]
  it "gives each input of every transaction the script and the amount of the output that it spends, as the undo data of the node does" $ \regtest -> do
    found <- transactions regtest.layers [txHash tx.txid | (_, _, tx) <- placed regtest.chain]
    map (map spentOutput . (.inputs)) <$> found
      `shouldBe` Right
        [ [(\prevout -> (hex prevout.script, Satoshi prevout.amount)) <$> input.prevout | input <- tx.inputs]
        | (_, _, tx) <- placed regtest.chain
        ]
  it "gives each output of every transaction the input that spends it, as the inputs of the chain do" $ \regtest -> do
    found <- transactions regtest.layers [txHash tx.txid | (_, _, tx) <- placed regtest.chain]
    let spenders = Map.fromList [((spentTx, vout), (txHash tx.txid, index)) | (_, _, tx) <- placed regtest.chain, (index, NodeInput {txid = Just spentTx, vout = Just vout}) <- zip [0 ..] tx.inputs]
    map (map (fmap (\spender -> (spender.txid, spender.index)) . (.spender)) . (.outputs)) <$> found
      `shouldBe` Right [[Map.lookup (tx.txid, vout) spenders | vout <- [0 .. length tx.outputs - 1]] | (_, _, tx) <- placed regtest.chain]
  it "gives every transaction the time of its block" $ \regtest -> do
    found <- transactions regtest.layers [txHash tx.txid | (_, _, tx) <- placed regtest.chain]
    map (.timestamp) <$> found `shouldBe` Right [blockTime block | block <- regtest.chain, _ <- block.transactions]
  it "leaves out an id that no transaction has, and gives a repeated id once" $ \regtest -> do
    let tx = txHash "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81"
    fmap (map (.txid)) <$> transactions regtest.layers [tx, unknownTx, tx] `shouldReturn` Right [tx]
  it "gives the raw form of every transaction of the chain as the bytes that the node holds: their double SHA-256 is the node's wtxid" $ \regtest -> do
    raw <- rawTransactions regtest.layers [txHash tx.txid | (_, _, tx) <- placed regtest.chain]
    map (Just . TxHash . doubleSHA256) <$> raw `shouldBe` Right [txHash <$> tx.wtxid | (_, _, tx) <- placed regtest.chain]
  it "leaves out of the raw transactions an id that no transaction has" $ \regtest ->
    fmap length <$> rawTransactions regtest.layers [unknownTx] `shouldReturn` Right 0
  where
    spentOutput = \case
      StoreCoinbase {} -> Nothing
      StoreInput {pkscript, value} -> Just (pkscript, value)

balanceSpec :: SpecWith (Regtest 'BtcRegTest)
balanceSpec = describe "balances" $ do
  it "gives each address of the chain the balance, the counts and the amount received that the node's blocks give it" $ \regtest -> do
    let addresses = nodeAddresses regtest.chain
    balances regtest.layers (map addressOf addresses) `shouldReturn` Right (map (expectedBalance btcRegTest) addresses)
  it "gives zero to an address that no block pays" $ \regtest ->
    balances regtest.layers [unpaid]
      `shouldReturn` Right
        [ Balance
            { address = unpaid,
              confirmed = Satoshi 0,
              unconfirmed = Satoshi 0,
              utxo = 0,
              txs = 0,
              received = Satoshi 0
            }
        ]
  it "gives the balances in the order of the addresses, and an address asked twice twice" $ \regtest ->
    fmap (map (.address)) <$> balances regtest.layers [mqxi, unpaid, mqxi] `shouldReturn` Right [mqxi, unpaid, mqxi]

historySpec :: SpecWith (Regtest 'BtcRegTest)
historySpec = describe "addressTxs" $ do
  it "lists the transactions of each address of the chain, newest first, as the node's blocks give them" $ \regtest -> do
    let addresses = nodeAddresses regtest.chain
        refs = Map.fromList (zip [0 ..] [TxRef (BlockRef height position) (txHash tx.txid) | (height, position, tx) <- placed regtest.chain])
    found <- mapM (\node -> addressTxs regtest.layers (addressOf node) allOf) addresses
    sequence found `shouldBe` Right [map (refs Map.!) node.history | node <- addresses]
  it "gives the newest transactions of an address up to the limit" $ \regtest ->
    fmap (map (.txid)) <$> addressTxs regtest.layers mqxi allOf {limit = 2}
      `shouldReturn` Right (map txHash ["d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1", "831a3f856241cce39a5ee1f7c21c23692f68d158bf709066e8f56c5d1b8e8e6b"])
  it "leaves out as many of the newest transactions as the offset" $ \regtest ->
    fmap (map (.txid)) <$> addressTxs regtest.layers mqxi allOf {limit = 1, offset = 2}
      `shouldReturn` Right [txHash "cf0bc833731f55bed3c96939758c44022297f88820fb2e7db45bfd3d16a5c004"]
  it "starts at a transaction of the address, which it lists first" $ \regtest ->
    fmap (map (.block)) <$> addressTxs regtest.layers mqxi allOf {limit = 2, start = Just (AtTx (txHash "cf0bc833731f55bed3c96939758c44022297f88820fb2e7db45bfd3d16a5c004"))}
      `shouldReturn` Right [BlockRef 133 1, BlockRef 131 255]
  it "starts at a block: the newest transaction at its height or below" $ \regtest ->
    fmap (map (.block)) <$> addressTxs regtest.layers mqxi allOf {limit = 1, start = Just (AtBlock 200)} `shouldReturn` Right [BlockRef 133 1]
  it "starts at the newest transaction for a block above the chain" $ \regtest ->
    fmap (map (.block)) <$> addressTxs regtest.layers mqxi allOf {limit = 1, start = Just (AtBlock 1000)} `shouldReturn` Right [BlockRef 209 1]
  it "gives nothing for a start at a transaction that the chain does not have" $ \regtest ->
    addressTxs regtest.layers mqxi allOf {start = Just (AtTx unknownTx)} `shouldReturn` Right []
  it "gives nothing for an address that no block pays" $ \regtest ->
    addressTxs regtest.layers unpaid allOf `shouldReturn` Right []

unspentSpec :: SpecWith (Regtest 'BtcRegTest)
unspentSpec = describe "unspents" $ do
  it "gives each address of the chain its unspent outputs, with their scripts and their addresses, as the node's blocks give them" $ \regtest -> do
    let addresses = nodeAddresses regtest.chain
    found <- mapM (\node -> unspents regtest.layers [addressOf node] allOf) addresses
    sequence found `shouldBe` Right [inOrder (expectedUnspent btcRegTest regtest.chain node) | node <- addresses]
  it "gives the outputs of an address newest first: four of them for mqxi" $ \regtest ->
    fmap (map (\unspent -> (unspent.block, unspent.outpoint.index, unspent.value.get)))
      <$> unspents regtest.layers [mqxi] allOf
      `shouldReturn` Right [(BlockRef 206 1, 1, 2499990000), (BlockRef 133 1, 0, 499999223), (BlockRef 124 1, 0, 2000000000), (BlockRef 121 1, 0, 1000000000)]
  it "joins the outputs of two addresses newest first, leaves out the offset and keeps the limit" $ \regtest ->
    fmap (map (.block)) <$> unspents regtest.layers [mnG2, bcrt1qf8my, mnG2] allOf {limit = 3, offset = 1}
      `shouldReturn` Right [BlockRef 235 0, BlockRef 234 0, BlockRef 229 0]
  it "starts at a block: the outputs at its height or below" $ \regtest ->
    fmap (map (.block)) <$> unspents regtest.layers [mqxi] allOf {start = Just (AtBlock 133)} `shouldReturn` Right [BlockRef 133 1, BlockRef 124 1, BlockRef 121 1]
  it "gives nothing for an address that no block pays" $ \regtest ->
    unspents regtest.layers [unpaid] allOf `shouldReturn` Right []
  it "gives two outputs of each address of the chain at any offset: those of its whole list, as the node's blocks give it, at that offset" $ \regtest -> do
    let addresses = nodeAddresses regtest.chain
        cases = [(node, offset) | node <- addresses, offset <- [0 .. fromIntegral (length node.unspent)]]
    found <- mapM (\(node, offset) -> unspents regtest.layers [addressOf node] allOf {limit = 2, offset}) cases
    sequence found `shouldBe` Right [take 2 (drop (fromIntegral offset) (inOrder (expectedUnspent btcRegTest regtest.chain node))) | (node, offset) <- cases]
  it "gives two outputs of two addresses together at any offset: those of their joined list at that offset" $ \regtest -> do
    let both = [node | node <- nodeAddresses regtest.chain, addressOf node `elem` [mnG2, bcrt1qf8my]]
        joined = inOrder (concatMap (expectedUnspent btcRegTest regtest.chain) both)
        offsets = [0 .. fromIntegral (length joined)]
    found <- mapM (\offset -> unspents regtest.layers [mnG2, bcrt1qf8my] allOf {limit = 2, offset}) offsets
    sequence found `shouldBe` Right [take 2 (drop (fromIntegral offset) joined) | offset <- offsets]
  it "starts a page inside a transaction that pays the address twice: output 301 of tx 1 of block 126, after its output 294" $ \regtest ->
    -- 23 outputs of bcrt1qf8my are newer than tx 1 of block 126, which
    -- pays it outputs 294 and 301: offset 24 is output 301
    fmap (map (\unspent -> (unspent.block, unspent.outpoint.index, unspent.value.get)))
      <$> unspents regtest.layers [bcrt1qf8my] allOf {limit = 2, offset = 24}
      `shouldReturn` Right [(BlockRef 126 1, 301, 1670728072), (BlockRef 124 1, 1, 2999990000)]

mempoolSpec :: SpecWith (Regtest 'BtcRegTest)
mempoolSpec = describe "the mempool laid over the chain" $ do
  it "takes from the confirmed balance of an address what the mempool spends of it, and counts what it pays it as unconfirmed" $ \regtest ->
    -- 5,999,989,223 - 2,499,990,000 = 3,499,999,223 confirmed; one output
    -- spent and one paid: 4 outputs; 260 + 1 transactions; 8,549,861,723
    -- + 1,000,000,000 received
    balances (withPool regtest [spend]) [mqxi]
      `shouldReturn` Right
        [ Balance
            { address = mqxi,
              confirmed = Satoshi 3499999223,
              unconfirmed = Satoshi 1000000000,
              utxo = 4,
              txs = 261,
              received = Satoshi 9549861723
            }
        ]
  it "counts no output that the mempool both pays to an address and spends" $ \regtest ->
    -- child spends the 1,000,000,000 that spend pays back: nothing
    -- unconfirmed, 4 - 1 outputs, 260 + 2 transactions
    balances (withPool regtest [spend, child]) [mqxi]
      `shouldReturn` Right
        [ Balance
            { address = mqxi,
              confirmed = Satoshi 3499999223,
              unconfirmed = Satoshi 0,
              utxo = 3,
              txs = 262,
              received = Satoshi 9549861723
            }
        ]
  it "gives an address that only the mempool pays its unconfirmed balance" $ \regtest ->
    -- 1,499,980,000 + 999,990,000 = 2,499,970,000
    balances (withPool regtest [spend, child]) [mh5c]
      `shouldReturn` Right
        [ Balance
            { address = mh5c,
              confirmed = Satoshi 0,
              unconfirmed = Satoshi 2499970000,
              utxo = 2,
              txs = 2,
              received = Satoshi 2499970000
            }
        ]
  it "lists the unconfirmed transactions of an address first, newest first, then those of the chain" $ \regtest ->
    addressTxs (withPool regtest [spend, child]) mqxi allOf {limit = 3}
      `shouldReturn` Right
        [ TxRef (MemRef 1750150100) (txHash "8447fcdbf07a7727cbaf63d239dee490ec6c77ee6b749726390b1989a9d506e3"),
          TxRef (MemRef 1750150000) (txHash "be28e8b9b9db41699fdda56e3dc392c52d753daea2161b61d8798022810f4f9b"),
          TxRef (BlockRef 209 1) (txHash "d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1")
        ]
  it "starts a list at an unconfirmed transaction" $ \regtest ->
    fmap (map (.block)) <$> addressTxs (withPool regtest [spend, child]) mqxi allOf {limit = 2, start = Just (AtTx (txHash "be28e8b9b9db41699fdda56e3dc392c52d753daea2161b61d8798022810f4f9b"))}
      `shouldReturn` Right [MemRef 1750150000, BlockRef 209 1]
  it "starts a list at a block below the mempool, as haskoin-store does" $ \regtest ->
    fmap (map (.block)) <$> addressTxs (withPool regtest [spend, child]) mqxi allOf {limit = 1, start = Just (AtBlock 1000)} `shouldReturn` Right [BlockRef 209 1]
  it "leaves out of the unspent outputs of an address those that the mempool spends, and adds those that it pays, first" $ \regtest ->
    fmap (map (\unspent -> (unspent.block, unspent.outpoint.index, unspent.value.get)))
      <$> unspents (withPool regtest [spend]) [mqxi] allOf
      `shouldReturn` Right [(MemRef 1750150000, 0, 1000000000), (BlockRef 133 1, 0, 499999223), (BlockRef 124 1, 0, 2000000000), (BlockRef 121 1, 0, 1000000000)]
  it "leaves out the outputs that the mempool spends before it counts the offset" $ \regtest ->
    -- The mempool pays one output and spends the one of block 206: of
    -- the 4 outputs left, offset 1 is the one of block 133
    fmap (map (\unspent -> (unspent.block, unspent.outpoint.index, unspent.value.get)))
      <$> unspents (withPool regtest [spend]) [mqxi] allOf {limit = 2, offset = 1}
      `shouldReturn` Right [(BlockRef 133 1, 0, 499999223), (BlockRef 124 1, 0, 2000000000)]
  it "gives an unconfirmed transaction in the mempool since the second it came" $ \regtest ->
    fmap (map (\tx -> (tx.txid, tx.block, tx.timestamp))) <$> transactions (withPool regtest [spend]) [txHash "be28e8b9b9db41699fdda56e3dc392c52d753daea2161b61d8798022810f4f9b"]
      `shouldReturn` Right [(txHash "be28e8b9b9db41699fdda56e3dc392c52d753daea2161b61d8798022810f4f9b", MemRef 1750150000, 1750150000)]
  it "gives an output of the chain the unconfirmed input that spends it, beside the spender of the chain of another output" $ \regtest ->
    -- In chain.json, input 0 of c8cbaaea... in block 207 spends output 0
    fmap (map (map (.spender) . (.outputs))) <$> transactions (withPool regtest [spend]) [txHash "831a3f856241cce39a5ee1f7c21c23692f68d158bf709066e8f56c5d1b8e8e6b"]
      `shouldReturn` Right
        [ [ Just Spender {txid = txHash "c8cbaaeae668dfe7c7806ee16ec4f34e45b12df51c59e3cbb61f2b85e5cb0c1d", index = 0},
            Just Spender {txid = txHash "be28e8b9b9db41699fdda56e3dc392c52d753daea2161b61d8798022810f4f9b", index = 0}
          ]
        ]
  it "gives the bytes of an unconfirmed transaction as its raw form" $ \regtest ->
    rawTransactions (withPool regtest [child]) [txHash "8447fcdbf07a7727cbaf63d239dee490ec6c77ee6b749726390b1989a9d506e3"]
      `shouldReturn` Right [hex "02000000019b4f0f81228079d8611b16a2ae3d752dc592c33d6ea5dd9f6941dbb9b9e828be0000000000fdffffff01f0a29a3b000000001976a914111111111111111111111111111111111111111188ac00000000"]
  where
    withPool regtest pool = setMempool (mempoolOf pool) regtest.layers

coinsSpec :: SpecWith (Regtest 'BtcRegTest)
coinsSpec = describe "the outputs that new transactions spend" $ do
  it "are found among the transactions given, and in the chain" $ \regtest ->
    runLookup (coinsOf regtest.layers (outputsAmong [spend]) [spend.tx, child.tx])
      `shouldReturn` Right
        ( Map.fromList
            [ (OutPoint (txHash "831a3f856241cce39a5ee1f7c21c23692f68d158bf709066e8f56c5d1b8e8e6b") 1, Coin {value = 2499990000, script = toShort mqxiScript}),
              (OutPoint (txHash "be28e8b9b9db41699fdda56e3dc392c52d753daea2161b61d8798022810f4f9b") 0, Coin {value = 1000000000, script = toShort mqxiScript})
            ]
        )
  it "are found in the mempool of the layers" $ \regtest ->
    runLookup (coinsOf regtest.layers {mempool = mempoolOf [spend]} (const Nothing) [child.tx])
      `shouldReturn` Right (Map.fromList [(OutPoint (txHash "be28e8b9b9db41699fdda56e3dc392c52d753daea2161b61d8798022810f4f9b") 0, Coin {value = 1000000000, script = toShort mqxiScript})])
  it "are read from a parent in the mempool, each spent output with its own amount and script" $ \regtest ->
    -- fanA spends output 1 of fan, 800,000,000 to mqxi, and fanC its
    -- output 2, 999,980,000 to mh5C
    runLookup (coinsOf regtest.layers {mempool = mempoolOf [fan]} (const Nothing) [fanA.tx, fanC.tx])
      `shouldReturn` Right
        ( Map.fromList
            [ (OutPoint (txHash "382824fe754f6445094f16fe3b6b9837fde23306383f69c94a5dc0a87af29f00") 1, Coin {value = 800000000, script = toShort mqxiScript}),
              (OutPoint (txHash "382824fe754f6445094f16fe3b6b9837fde23306383f69c94a5dc0a87af29f00") 2, Coin {value = 999980000, script = toShort mh5cScript})
            ]
        )
  it "leave out an output that neither the chain nor the mempool has" $ \regtest ->
    runLookup (coinsOf regtest.layers {mempool = emptyMempool btcRegTest} (const Nothing) [child.tx]) `shouldReturn` Right Map.empty

readsSpec :: SpecWith (Regtest 'BtcRegTest)
readsSpec = describe "the reads of a question" $ do
  it "reads the address file once for a balance, and nothing else" $ \regtest -> do
    (index, readsSoFar) <- countedIndex regtest.index
    _ <- balances (settledLayers index) [mqxi]
    shape <$> readsSoFar `shouldReturn` (0, 0, 0, 0, 1, 0, 0, 0, 0)
  it "reads a block without its transactions with one read of the record of its coinbase in the table of ids, and nothing else" $ \regtest -> do
    (index, readsSoFar) <- countedIndex regtest.index
    _ <- blocksAtHeights (settledLayers index) CoinbaseOnly [132]
    -- The coinbase of block 132 is transaction 406: 32 bytes from byte
    -- 406 × 32
    (\noted -> (noted.ids, shape noted)) <$> readsSoFar `shouldReturn` ([(12992, 32)], (0, 1, 0, 0, 0, 0, 0, 0, 0))
  it "reads a raw transaction with one read of the file of ids, one of the file of transactions and one of a block file" $ \regtest -> do
    (index, readsSoFar) <- countedIndex regtest.index
    _ <- rawTransactions (settledLayers index) [txHash "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81"]
    shape <$> readsSoFar `shouldReturn` (1, 0, 0, 1, 0, 0, 1, 0, 0)
  it "reads a transaction whose outputs are unspent with six reads: its id, its record, its bytes, the record of its group of undo entries, the bytes of the group and its spenders" $ \regtest -> do
    (index, readsSoFar) <- countedIndex regtest.index
    _ <- transactions (settledLayers index) [txHash "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81"]
    shape <$> readsSoFar `shouldReturn` (1, 0, 1, 1, 0, 1, 1, 0, 1)
  it "reads one record of 8 bytes of the file of undo groups for a transaction whose group is the last of its block, which ends with the undo data" $ \regtest -> do
    (index, readsSoFar) <- countedIndex regtest.index
    -- Transaction 1 of block 121, the one entry of the undo data of the
    -- block
    _ <- transactions (settledLayers index) [txHash "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81"]
    (\noted -> map snd noted.undoGroups) <$> readsSoFar `shouldReturn` [8]
  it "reads the records of its group and of the next one, 16 bytes, for a transaction whose group is not the last of its block" $ \regtest -> do
    (index, readsSoFar) <- countedIndex regtest.index
    -- Transaction 1 of block 131, the first of its 255 entries
    _ <- transactions (settledLayers index) [txHash "9935900bfd268a0a01162f7034065cc754aff4c93baa669ac7f0d1cad22122b4"]
    (\noted -> map snd noted.undoGroups) <$> readsSoFar `shouldReturn` [16]
  it "reads a spent coinbase with its id, its record, its bytes, its spenders and the id of the spender in the table of ids: nothing else of the spender, and no undo data, as a coinbase spends nothing" $ \regtest -> do
    (index, readsSoFar) <- countedIndex regtest.index
    -- The coinbase of block 1, which tx 1 of block 121 spends
    _ <- transactions (settledLayers index) [txHash "a029177ce27dcc35dfbe24508c736ca06003042c4c812337d6b4ac9a9cf01da9"]
    shape <$> readsSoFar `shouldReturn` (1, 1, 1, 1, 0, 0, 1, 0, 0)
  it "reads the 260 transactions of an address, between numbers 122 and 494, with one read of 373 records of the table of ids, and no transaction" $ \regtest -> do
    (index, readsSoFar) <- countedIndex regtest.index
    _ <- addressTxs (settledLayers index) mqxi allOf
    -- Records 122 to 494: 373 × 32 bytes from byte 122 × 32
    (\noted -> (noted.ids, length noted.txs, length noted.blocks)) <$> readsSoFar `shouldReturn` ([(3904, 11936)], 0, 0)
  it "reads the unspent outputs of an address from a block with one read of the table of ids for each run of numbers near each other, and nothing of the transactions: its record gives the index of each output" $ \regtest -> do
    (index, readsSoFar) <- countedIndex regtest.index
    -- The outputs of transactions 411, 132 and 122, tx 1 of blocks 133,
    -- 124 and 121: 411 is 279 records from 132, past the gap of a run.
    -- Ids: 32 bytes from 411 × 32 = 13,152, and 132 - 122 + 1 = 11
    -- records, 352 bytes, from 122 × 32 = 3,904
    _ <- unspents (settledLayers index) [mqxi] allOf {start = Just (AtBlock 133)}
    (\noted -> (sort noted.ids, sort noted.txs, noted.blocks)) <$> readsSoFar
      `shouldReturn` ([(3904, 352), (13152, 32)], [], [])
  it "reads a block with every id with one read of the table of ids, and nothing else" $ \regtest -> do
    (index, readsSoFar) <- countedIndex regtest.index
    -- Block 132 has 4 transactions, from number 406: 4 × 32 bytes from
    -- byte 406 × 32
    _ <- blocksAtHeights (settledLayers index) EveryTx [132]
    (\noted -> (noted.ids, shape noted)) <$> readsSoFar `shouldReturn` ([(12992, 128)], (0, 1, 0, 0, 0, 0, 0, 0, 0))
  where
    -- The count of the reads of each file: transactions, the table of
    -- ids, spenders, the file of ids, addresses, undo groups, blocks,
    -- whole undo records, groups of undo entries
    shape noted = (length noted.txs, length noted.ids, length noted.spenders, length noted.txids, length noted.addresses, length noted.undoGroups, length noted.blocks, length noted.undo, length noted.undoParts)

defectSpec :: SpecWith (Regtest 'BtcRegTest)
defectSpec = describe "a damaged file" $ do
  it "ends with a defect of the node's files, and gives no answer, when the record of a transaction is one byte off" $ \regtest -> do
    -- The record of tx 1 of block 121, transaction 122, at byte 8 × 122
    answer <- damaged regtest (\index -> plusOne (index </> "txs.dat") 976) noChange (\index -> askedBoth index tx97f6)
    answer `shouldSatisfy` \case
      Right (Left (NodeDefect _ _)) -> True
      _ -> False
  it "ends with a defect of the file of ids when it gives a transaction whose id starts with other bytes" $ \regtest -> do
    answer <- damaged regtest (\index -> pointToGenesis (index </> "txids") tx97f6) noChange (\index -> askedBoth index tx97f6)
    answer `shouldSatisfy` \case
      Right (Left (IndexDefect TxidsFile _)) -> True
      _ -> False
  it "ends with a defect of the node's files when a byte of the undo entries of the transaction is not the one that the index was built from" $ \regtest -> do
    -- The undo data of block 123 is at byte 5,192 of rev00000.dat. Its
    -- count of entries is the byte at 5,192, and the entry of
    -- transaction 1 starts at 5,193.
    answer <- damaged regtest noChange (\node -> changeByte (node </> "rev00000.dat") 5193) $ \index ->
      askedBoth index tx6526
    answer `shouldSatisfy` \case
      Right (Left (NodeDefect _ _)) -> True
      _ -> False
  it "ends with a defect of the node's files when the file of undo groups gives the group of the transaction another CRC" $ \regtest -> do
    -- Blocks 121 and 122 have the groups 0 and 1, and block 123 the
    -- group 2, whose record is at byte 2 × 8 = 16, and its CRC at 20
    answer <- damaged regtest (\index -> changeByte (index </> "undo-groups.dat") 20) noChange $ \index ->
      askedBoth index tx6526
    answer `shouldSatisfy` \case
      Right (Left (NodeDefect _ _)) -> True
      _ -> False
  it "ends with a defect of the file of undo groups when the record of a group gives no place in the undo data" $ \regtest -> do
    -- The offset of group 2 is 1, at byte 16: one bit less is 0, the
    -- place of the count of entries
    answer <- damaged regtest (\index -> changeByte (index </> "undo-groups.dat") 16) noChange $ \index ->
      askedBoth index tx6526
    answer `shouldSatisfy` \case
      Right (Left (IndexDefect UndoGroupsFile _)) -> True
      _ -> False
  it "ends with a defect of the node's files when a block whose transactions are asked is not the one that the table of blocks names" $ \regtest -> do
    -- Block 129 is at byte 50,828 of blk00002.dat: files.json
    answer <- damaged regtest noChange (\node -> changeByte (node </> "blk00002.dat") 50828) $ \index ->
      blockTransactions (settledLayers index) (blockHash "77cecbb66ace601489c444475e2373b25bf7b9b1d4f5dfc7459b58fe63f0772b")
    answer `shouldSatisfy` \case
      Right (Left (NodeDefect _ _)) -> True
      _ -> False
  it "ends with a defect of the table of blocks when it gives a coinbase that pays more than all the outputs of its block" $ \regtest -> do
    -- What the coinbase of block 129 pays is at byte 172 of its record,
    -- which is at 129 × 180: its byte 7 is at 23,399, and any bit set
    -- there is more than all the coins
    answer <- damaged regtest (\index -> changeByte (index </> "blocks.dat") 23399) noChange $ \index ->
      blocksAtHeights (settledLayers index) CoinbaseOnly [129]
    answer `shouldSatisfy` \case
      Right (Left (IndexDefect TableOfBlocks _)) -> True
      _ -> False
  where
    damaged regtest = withChangedCopy regtest.folder
    noChange _ = pure ()
    -- The transaction by the readers in Haskell, once the answer of the
    -- server, which the kernel starts, ends in the same way
    askedBoth index txid = do
      answer <- transactions (settledLayers index) [txid]
      served <- answerByIds (settledLayers index) [txid]
      void served `shouldBe` void answer
      pure answer
    tx97f6 = txHash "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81"
    -- Transaction 1 of block 123, the first of its 3 undo entries
    tx6526 = txHash "6526c3211ff679e93643f066f9d42acc7d661c2b3a0378773231cc5403881d1f"
    -- Adds 1 to the number of 4 bytes, least significant first, at a place
    plusOne path at = do
      bytes <- BS.readFile path
      either
        fail
        (\value -> overwriteAt path at (runPut (putLE (value + 1))))
        (runGet (getLE @Word32) (BS.drop at bytes))
    -- Gives the record of an id in the file of ids the number 0: 12 bytes
    -- for each, the first 8 bytes of the id, then the number, most
    -- significant byte first
    pointToGenesis path txid = do
      bytes <- BS.readFile path
      case [at | at <- [0, 12 .. BS.length bytes - 12], BS.take 8 (BS.drop at bytes) == BS.take 8 (encode txid)] of
        at : _ -> overwriteAt path (at + 8) (BS.pack [0, 0, 0, 0])
        [] -> fail "the file of ids has no record of the id"

atOnceSpec :: SpecWith (Regtest 'BtcRegTest)
atOnceSpec = describe "questions at once" $
  it "answers 530 questions asked at once as it answers each alone" $ \regtest -> do
    let ids = [txHash tx.txid | (_, _, tx) <- placed regtest.chain]
    together <- mapConcurrently (\txid -> transactions regtest.layers [txid]) ids
    alone <- mapM (\txid -> transactions regtest.layers [txid]) ids
    together `shouldBe` alone

orderSpec :: SpecWith (Regtest 'BtcRegTest)
orderSpec = describe "unspentOrder" $ do
  it "puts the output of a later block first" $ \_ ->
    unspentOrder (unspentAt (BlockRef 5 0) 0) (unspentAt (BlockRef 4 9) 0) `shouldBe` LT
  it "puts output 256 of a transaction before output 1, as haskoin-store does: the bytes of an index are least significant first" $ \_ ->
    -- 256 is 00 01 00 00, and 1 is 01 00 00 00
    unspentOrder (unspentAt (BlockRef 5 1) 256) (unspentAt (BlockRef 5 1) 1) `shouldBe` LT
  where
    unspentAt block index =
      Unspent
        { block,
          outpoint = OutPoint (txHash "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81") index,
          value = Satoshi 1,
          script = "",
          address = Nothing
        }

-- | Every entry of a list.
allOf :: Limits
allOf = Limits {limit = 0, offset = 0, start = Nothing}

-- | The transactions of the chain, each with the height of its block and
-- its index in it.
placed :: [NodeBlock] -> [(BlockHeight, Word32, NodeTx)]
placed chain = [(fromIntegral block.height, position, tx) | block <- chain, (position, tx) <- zip [0 ..] block.transactions]

-- | The time of a block, from bytes 68 to 71 of its header.
blockTime :: NodeBlock -> Word64
blockTime block = either error fromIntegral (runGet (getLE @Word32) (BS.drop 68 (hex block.header)))

-- | Addresses of the chain: one paid by 260 transactions, which holds
-- four unspent outputs, and two that hold 44 each.
mqxi, mnG2, bcrt1qf8my :: Address 'BtcRegTest
mqxi = named "mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx"
mnG2 = named "mnG2dfiJg7X23GFk2fLuwY6DN9wpijnB3X"
bcrt1qf8my = named "bcrt1qf8myx27dfw02y2r4dqgt6u2muvf8xyzkwzanxj"

-- | An address of regtest that no block pays: the pay to public key hash
-- address of the hash 00…00.
unpaid :: Address 'BtcRegTest
unpaid = named "mfWxJ45yp2SFn7UciZyNpvDKrzbhyfKrY8"

-- | An id that no transaction of the chain has.
unknownTx :: TxHash
unknownTx = txHash "0000000000000000000000000000000000000000000000000000000000000001"

-- | The answers of the chain of Bitcoin Cash Node. Its outputs with
-- tokens are on key hashes, on script hashes of 20 and of 32 bytes, and
-- on scripts with no address: @test\/data\/bch-regtest\/README.md@ says
-- where each is.
cashSpec :: SpecWith (Regtest 'BchRegTest)
cashSpec = describe "on the chain of Bitcoin Cash Node" $ do
  it "gives each address of the chain its unspent outputs as the node's blocks give them, with the whole script field of each output that holds tokens: its token prefix, then its locking script" $ \regtest -> do
    let addresses = nodeAddresses regtest.chain
    found <- mapM (\node -> unspents regtest.layers [cashNode node] allOf) addresses
    sequence found `shouldBe` Right [inOrder (expectedUnspent bchRegTest regtest.chain node) | node <- addresses]
  it "gives each address of the chain the balance, the counts and the amount received that the node's blocks give it, in satoshis with no mark of the tokens" $ \regtest -> do
    let addresses = nodeAddresses regtest.chain
    balances regtest.layers (map cashNode addresses) `shouldReturn` Right (map (expectedBalance bchRegTest) addresses)
  it "lists the transactions of each address of the chain, newest first, as the node's blocks give them" $ \regtest -> do
    let addresses = nodeAddresses regtest.chain
        refs = Map.fromList (zip [0 ..] [TxRef (BlockRef height position) (txHash tx.txid) | (height, position, tx) <- placed regtest.chain])
    found <- mapM (\node -> addressTxs regtest.layers (cashNode node) allOf) addresses
    sequence found `shouldBe` Right [map (refs Map.!) node.history | node <- addresses]
  it "gives each output of every transaction its whole script field, as the block holds it" $ \regtest -> do
    found <- transactions regtest.layers [txHash tx.txid | (_, _, tx) <- placed regtest.chain]
    map (map (.script) . (.outputs)) <$> found
      `shouldBe` Right [[wholeField output.tokenPrefix output.script | output <- tx.outputs] | (_, _, tx) <- placed regtest.chain]
  it "gives each input of every transaction the whole script field and the amount of the output that it spends, as the undo data of the node does" $ \regtest -> do
    found <- transactions regtest.layers [txHash tx.txid | (_, _, tx) <- placed regtest.chain]
    map (map spentField . (.inputs)) <$> found
      `shouldBe` Right
        [ [ (\prevout -> (wholeField prevout.tokenPrefix prevout.script, Satoshi prevout.amount)) <$> input.prevout
          | input <- tx.inputs
          ]
        | (_, _, tx) <- placed regtest.chain
        ]
  it "gives a token-aware address of type 2 no unspent output, no transaction and a zero balance, as haskoin-store does, though its plain form holds 46 outputs" $ \regtest -> do
    -- The plain form is bchreg:qputsccsykcwcwv8gq25r8xkk255p0lwzq6qdrxf2r,
    -- of the key hash 78b86310...
    let tokenAware = cashAddressOf 2 "78b8631025b0ec39874015419cd6b2a940bfee10"
    unspents regtest.layers [tokenAware] allOf `shouldReturn` Right []
    addressTxs regtest.layers tokenAware allOf `shouldReturn` Right []
    balances regtest.layers [tokenAware]
      `shouldReturn` Right
        [ Balance
            { address = tokenAware,
              confirmed = Satoshi 0,
              unconfirmed = Satoshi 0,
              utxo = 0,
              txs = 0,
              received = Satoshi 0
            }
        ]
  it "gives the token-aware addresses of type 3, of a script hash of 20 bytes and of one of 32 bytes, no unspent output and a zero balance, as haskoin-store does" $ \regtest -> do
    -- The plain forms hold 26 outputs and 2 outputs with tokens
    let tokenAware = [cashAddressOf 3 "3471010f93cb0ae25f75d323415cf3862fa0a0fd", cashAddressOf 3 "2e279821d03ae1f122ebb0372ed7fa0045efeeb446cbc12c4972f1e6fd357a9b"]
    unspents regtest.layers tokenAware allOf `shouldReturn` Right []
    fmap (map (\balance -> (balance.confirmed.get, balance.utxo, balance.txs, balance.received.get)))
      <$> balances regtest.layers tokenAware
      `shouldReturn` Right [(0, 0, 0, 0), (0, 0, 0, 0)]
  it "gives a CashAddr of type 2 with a hash of 32 bytes, which no script has, a zero balance" $ \regtest -> do
    let other = cashAddressOf 2 "2e279821d03ae1f122ebb0372ed7fa0045efeeb446cbc12c4972f1e6fd357a9b"
    balances regtest.layers [other]
      `shouldReturn` Right
        [ Balance
            { address = other,
              confirmed = Satoshi 0,
              unconfirmed = Satoshi 0,
              utxo = 0,
              txs = 0,
              received = Satoshi 0
            }
        ]
  it "reads one block of the node's files for each of the 7 transactions whose outputs to bchreg:qputs... hold tokens, and no other for its 46 unspent outputs" $ \regtest -> do
    (index, readsSoFar) <- countedIndex regtest.index
    _ <- unspents (settledLayers index) [cashNamed "bchreg:qputsccsykcwcwv8gq25r8xkk255p0lwzq6qdrxf2r"] allOf
    length . (.blocks) <$> readsSoFar `shouldReturn` 7
  it "reads no block of the node's files for the 26 unspent outputs of bchreg:pq68..., which hold no tokens" $ \regtest -> do
    (index, readsSoFar) <- countedIndex regtest.index
    _ <- unspents (settledLayers index) [cashNamed "bchreg:pq68zqg0j09s4cjlwhfjxs2u7wrzlg9ql5mtk9ee45"] allOf
    (.blocks) <$> readsSoFar `shouldReturn` []
  where
    spentField = \case
      StoreCoinbase {} -> Nothing
      StoreInput {pkscript, value} -> Just (pkscript, value)
    cashAddressOf version bytes = fromMaybe (error "not a CashAddr") (cashAddress version (hex bytes))
    cashNamed = namedAs bchRegTest
    cashNode = addressAs bchRegTest

-- | The script field of an output of the node: its token prefix, if it
-- holds tokens, then its locking script.
wholeField :: Maybe Text -> Text -> BS.ByteString
wholeField prefix script = hex (fromMaybe "" prefix <> script)

-- | The balance of an address of a network as the node's blocks give it.
expectedBalance :: (KnownNetwork n) => Network n -> NodeAddress -> Balance n
expectedBalance network node =
  Balance
    { address = addressAs network node,
      confirmed = Satoshi (sum [amount | (_, _, amount) <- node.unspent]),
      unconfirmed = Satoshi 0,
      utxo = fromIntegral (length node.unspent),
      txs = fromIntegral (length node.history),
      received = Satoshi node.received
    }

-- | The unspent outputs of an address of a network as the node's blocks
-- give them.
expectedUnspent :: (KnownNetwork n) => Network n -> [NodeBlock] -> NodeAddress -> [Unspent n]
expectedUnspent network chain node = map unspent node.unspent
  where
    txs = Map.fromList (zip [0 ..] [(height, position, tx, first) | block <- chain, let firsts = scanl (+) 0 [length tx.outputs | tx <- block.transactions], (position, tx, first) <- zip3 [0 ..] block.transactions firsts, let height = fromIntegral block.height])
    unspent (number, blockPosition, _) =
      let (height, position, tx, first) = txs Map.! number
          index = fromIntegral blockPosition - first
          output = tx.outputs !! index
       in Unspent
            { block = BlockRef height position,
              outpoint = OutPoint (txHash tx.txid) (fromIntegral index),
              value = Satoshi output.amount,
              script = wholeField output.tokenPrefix output.script,
              address = Just (addressAs network node)
            }

-- | Unspent outputs in the order of haskoin-store, written here from its
-- rule: by block and place falling, then by the bytes of the output
-- point rising, the index least significant byte first.
inOrder :: [Unspent n] -> [Unspent n]
inOrder =
  sortOn (\unspent -> (Down unspent.block, encode unspent.outpoint.hash, runPut (putLE unspent.outpoint.index)))
