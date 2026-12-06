{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | An output that holds tokens of Bitcoin Cash, from the mempool to a
-- fold: the answers about it must be those of haskoin-store at each step
-- (the address of its locking script, its whole script field, its tokens),
-- whether the mempool layer, the tip layer or the settled files hold it.
--
-- The transaction is tx 4 of block 118 of the regtest chain of Bitcoin
-- Cash Node, @3ea2cca9…@. It spends two outputs of block 116 that hold
-- tokens of the category @a74c3330…@: 1,000 fungible tokens of
-- @qputsccs…@ and an NFT of @qr9gqc9f…@ with the commitment @c0ffee@. It
-- pays 600 fungible tokens and 6,000 satoshis to @qr9gqc9f…@, 400 and
-- 6,000 to the script hash of 32 bytes @pvhz0xpp…@, and the NFT and 3,000
-- to @qputsccs…@: a fee of 20,000 - 15,000 = 5,000. Tx 2 of block 118
-- spends its output 0. The expected answers were written from the node's
-- @chain.json@ and the bytes of its block file, in the key order of
-- haskoin-store-data, apart from the indexer.
--
-- A follower of the index settled at block 116 takes block 117, and the
-- transaction joins its mempool as the follower of the node adds it
-- ('loadMempool'), at the second 1,750,150,000. Then block 118 joins the
-- chain; then a reorganisation takes block 118 out, and the transaction
-- joins the mempool again, as a node announces it again; then blocks 118
-- to 130 join the chain, and a fold settles blocks 117 to 128.
module Haskoin.Indexer.TokensSpec (spec) where

import Data.ByteString.Lazy qualified as L
import Data.ByteString.Short (fromShort)
import Data.Map.Strict qualified as Map
import Haskoin.Indexer.Build.FirstBuild qualified as FirstBuild
import Haskoin.Indexer.Build.Runs (builtIndexAs)
import Haskoin.Indexer.Files.Manifest (Manifest (..))
import Haskoin.Indexer.Follow (FollowSettings (..), Follower, changeMempool, describeFollowFailure, followChain, withFollower, withLayers)
import Haskoin.Indexer.Follow.Node (loadMempool)
import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Indexer.Layers (Layers (..))
import Haskoin.Indexer.Layers.Mempool (Member (..))
import Haskoin.Indexer.MempoolTxs (Pooled (..), fromChainOf)
import Haskoin.Indexer.Node.BlocksFolder (openBlocksFolder)
import Haskoin.Indexer.RegtestData (Fixture (..), blocksFolderOf, cashRegtest, grownToFrom, hashAt, loadChainFrom, withFolderFrom)
import Haskoin.Indexer.RegtestIndex (followerSettings, withIndexCopy)
import Haskoin.Indexer.Settled.Index (Index (..))
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Indexer.WebCalls (Reply (..), get, serveLayersOn)
import Test.Hspec

spec :: Spec
spec = beforeAll steps $ do
  describe "an unconfirmed transaction that pays tokens" $ do
    it "lists its output among the unspent outputs of the address of the locking script, newest first, with the whole script field and the tokens" $ \run ->
      run.pooled.unspent `shouldBe` pooledUnspent
    it "counts its output in the unconfirmed balance of that address" $ \run ->
      run.pooled.balance `shouldBe` pooledBalance
    it "is the newest transaction in the history of that address" $ \run ->
      run.pooled.history `shouldBe` pooledHistory
    it "gives its outputs, and the outputs that it spends, their plain addresses, their whole script fields and their tokens" $ \run ->
      run.pooled.transaction `shouldBe` pooledTransaction
  describe "the same transaction in its block at the tip" $ do
    it "lists its output among the unspent outputs of the address, with its block" $ \run ->
      run.inBlock.unspent `shouldBe` confirmedUnspent
    it "counts its output in the confirmed balance of the address" $ \run ->
      run.inBlock.balance `shouldBe` confirmedBalance
    it "gives the transaction its block, and its output 0 the spender of the same block" $ \run ->
      run.inBlock.transaction `shouldBe` confirmedTransaction
  describe "the same transaction back in the mempool, after a reorganisation took its block out of the chain" $ do
    it "lists its output among the unspent outputs as before its block" $ \run ->
      run.back.unspent `shouldBe` pooledUnspent
    it "counts its output in the unconfirmed balance as before its block" $ \run ->
      run.back.balance `shouldBe` pooledBalance
    it "is the newest transaction in the history as before its block" $ \run ->
      run.back.history `shouldBe` pooledHistory
    it "gives the transaction as before its block" $ \run ->
      run.back.transaction `shouldBe` pooledTransaction
  describe "the same transaction after a fold settled its block" $ do
    it "is in the settled files: the fold settled block 128" $ \run ->
      run.settledAt `shouldBe` 128
    it "lists its output among the unspent outputs as at the tip" $ \run ->
      run.folded.unspent `shouldBe` confirmedUnspent
    it "counts its output in the confirmed balance as at the tip" $ \run ->
      run.folded.balance `shouldBe` confirmedBalance
    it "gives the transaction as at the tip" $ \run ->
      run.folded.transaction `shouldBe` confirmedTransaction

-- | The bodies of the answers about the address @pvhz0xpp…@ and the
-- transaction, at one step.
data Answers = Answers
  { -- | its newest unspent output
    unspent :: L.ByteString,
    balance :: L.ByteString,
    -- | its newest transaction
    history :: L.ByteString,
    transaction :: L.ByteString
  }

-- | The answers at each step: see the head of the module.
data Steps = Steps
  { pooled :: Answers,
    inBlock :: Answers,
    back :: Answers,
    folded :: Answers,
    -- | the last settled block after the fold
    settledAt :: Word
  }

-- | See t'Steps'.
steps :: IO Steps
steps =
  builtIndexAs cashRegtest.network (\settings -> settings {FirstBuild.unsettledBlocks = 130 - 116}) (blocksFolderOf cashRegtest) $ \out _ ->
    withFolderFrom cashRegtest [] $ \nodeCopy -> withIndexCopy out $ \indexCopy -> do
      chain <- loadChainFrom cashRegtest
      x <- fromChainOf cashRegtest 118 4 1750150000
      let growTo height = grownToFrom cashRegtest nodeCopy (hashAt chain height) (hashAt chain height)
          follow follower to = either (fail . describeFollowFailure) pure =<< followChain follower (blockHash . hashAt chain <$> to)
          pool follower = do
            (mempool, _) <- withLayers follower (\layers -> loadMempool (const (pure ())) cashRegtest.network layers (Map.singleton x.txid (fromShort x.member.raw, x.member.time)))
            changeMempool follower (const mempool)
      growTo 117
      node <- openBlocksFolder cashRegtest.network nodeCopy
      -- Folds of 12 blocks fall due at 2 + 12 = 14 blocks above 116: at 130
      ran <- withFollower (followerSettings indexCopy) {keep = 2} node Nothing $ \follower -> do
        pool follower
        pooled <- answersOf follower
        growTo 118
        _ <- follow follower Nothing
        inBlock <- answersOf follower
        _ <- follow follower (Just 117)
        pool follower
        back <- answersOf follower
        growTo 130
        _ <- follow follower Nothing
        folded <- answersOf follower
        settledAt <- withLayers follower (\layers -> pure (fromIntegral layers.settled.manifest.height))
        pure Steps {pooled, inBlock, back, folded, settledAt}
      either (fail . describeFollowFailure) pure ran

-- | See t'Answers'.
answersOf :: Follower -> IO Answers
answersOf follower = withLayers follower $ \layers -> do
  app <- serveLayersOn cashRegtest.network defaultLimits layers
  [unspent, balance, history, transaction] <-
    mapM
      (fmap (.body) . get app)
      [ "/address/unspent?addresses=" <> pvhz <> "&limit=1",
        "/address/balances?addresses=" <> pvhz,
        "/address/" <> pvhz <> "/transactions?limit=1",
        "/transactions?txids=3ea2cca971848a9a6e37055611bc1f9c27f55cddfdce34af5829b44a5865883b"
      ]
  pure Answers {unspent, balance, history, transaction}
  where
    pvhz = "bchreg:pvhz0xpp6qawrufzawcrwtkhlgqytmlwk3rvhsfvf9e0rehax4afksyj4uqal"

-- | Output 1 of the transaction, 6,000 satoshis and 400 fungible tokens
-- (fd9001: 400 as a compact size) to @pvhz0xpp…@, as haskoin-store lists
-- it in the mempool, and in block 118 at position 4.
pooledUnspent, confirmedUnspent :: L.ByteString
pooledUnspent = "[{\"address\":\"bchreg:pvhz0xpp6qawrufzawcrwtkhlgqytmlwk3rvhsfvf9e0rehax4afksyj4uqal\",\"block\":{\"mempool\":1750150000},\"txid\":\"3ea2cca971848a9a6e37055611bc1f9c27f55cddfdce34af5829b44a5865883b\",\"index\":1,\"pkscript\":\"efcffce2e27909504017a6f7a8ca4e8e038d2b31c2a028358c39307b2330334ca710fd9001aa202e279821d03ae1f122ebb0372ed7fa0045efeeb446cbc12c4972f1e6fd357a9b87\",\"value\":6000,\"token\":{\"category\":\"a74c3330237b30398c3528a0c2312b8d038e4ecaa8f7a61740500979e2e2fccf\",\"amount\":\"400\"}}]"
confirmedUnspent = "[{\"address\":\"bchreg:pvhz0xpp6qawrufzawcrwtkhlgqytmlwk3rvhsfvf9e0rehax4afksyj4uqal\",\"block\":{\"height\":118,\"position\":4},\"txid\":\"3ea2cca971848a9a6e37055611bc1f9c27f55cddfdce34af5829b44a5865883b\",\"index\":1,\"pkscript\":\"efcffce2e27909504017a6f7a8ca4e8e038d2b31c2a028358c39307b2330334ca710fd9001aa202e279821d03ae1f122ebb0372ed7fa0045efeeb446cbc12c4972f1e6fd357a9b87\",\"value\":6000,\"token\":{\"category\":\"a74c3330237b30398c3528a0c2312b8d038e4ecaa8f7a61740500979e2e2fccf\",\"amount\":\"400\"}}]"

-- | The balance of @pvhz0xpp…@. At block 117 it has 2 unspent outputs of
-- 10,000 of block 116 (output 1 of tx 1 and output 3 of tx 2), and 3
-- transactions: the coinbase of block 12, 5,000,000,000, and tx 1 and tx
-- 2 of block 116. With the transaction in the mempool: 20,000 confirmed,
-- 6,000 unconfirmed, 3 outputs, 4 transactions, 5,000,020,000 + 6,000 =
-- 5,000,026,000 received. Block 118 spends both outputs of block 116,
-- pays 10,000 in output 0 of tx 1 and 6,000 in the transaction, and adds
-- tx 1, tx 4 and tx 6 to the history: 16,000 confirmed in 2 outputs, 6
-- transactions, 5,000,020,000 + 10,000 + 6,000 = 5,000,036,000 received.
pooledBalance, confirmedBalance :: L.ByteString
pooledBalance = "[{\"address\":\"bchreg:pvhz0xpp6qawrufzawcrwtkhlgqytmlwk3rvhsfvf9e0rehax4afksyj4uqal\",\"confirmed\":20000,\"unconfirmed\":6000,\"utxo\":3,\"txs\":4,\"received\":5000026000}]"
confirmedBalance = "[{\"address\":\"bchreg:pvhz0xpp6qawrufzawcrwtkhlgqytmlwk3rvhsfvf9e0rehax4afksyj4uqal\",\"confirmed\":16000,\"unconfirmed\":0,\"utxo\":2,\"txs\":6,\"received\":5000036000}]"

-- | The newest transaction of @pvhz0xpp…@ while the transaction is in the
-- mempool.
pooledHistory :: L.ByteString
pooledHistory = "[{\"txid\":\"3ea2cca971848a9a6e37055611bc1f9c27f55cddfdce34af5829b44a5865883b\",\"block\":{\"mempool\":1750150000}}]"

-- | The transaction, as haskoin-store gives it in the mempool and in
-- block 118, whose header has the time 1,750,073,200. It has 516 bytes,
-- so a weight of 516 × 4 = 2,064, and no signal of a replacement by fee,
-- which Bitcoin Cash does not have. In block 118, input 0 of tx 2
-- (@0c53fd0a…@) spends its output 0.
pooledTransaction, confirmedTransaction :: L.ByteString
pooledTransaction = transactionWith "{\"mempool\":1750150000}" "1750150000" "\"spent\":false,\"spender\":null"
confirmedTransaction = transactionWith "{\"height\":118,\"position\":4}" "1750073200" "\"spent\":true,\"spender\":{\"txid\":\"0c53fd0a9e00f4bc71b2657d89ba7570ddd0f2a63bf8c722a8e511a7e1f92db0\",\"input\":0}"

-- | The answer of @\/transactions@ about the transaction in a block, at
-- a time, with what spends its output 0. Its outputs 1 and 2 are not spent up to block 130.
transactionWith :: L.ByteString -> L.ByteString -> L.ByteString -> L.ByteString
transactionWith block time spender0 =
  "[{\"txid\":\"3ea2cca971848a9a6e37055611bc1f9c27f55cddfdce34af5829b44a5865883b\",\"size\":516,\"version\":2,\"locktime\":0,\"fee\":5000,\"inputs\":[{\"coinbase\":false,\"txid\":\"5978ffc3f055a296b815a9c13a7c0f140ec59c94c6858e6ef2ca8aaac947fc8a\",\"output\":0,\"sigscript\":\"4176157cc7bfc7ce094598e245c46c1692323a18ba64e3e7a506f673578db9e46a6f3ab502273b49f3706145aed1c9f2af3a508dc62b96aeb3c4ccfbe8d7d480ac412103b2f2ef026aa578fc0c73eabf043c79fdae0871b3bf7652327227159ce82693b4\",\"sequence\":4294967295,\"pkscript\":\"efcffce2e27909504017a6f7a8ca4e8e038d2b31c2a028358c39307b2330334ca710fde80376a91478b8631025b0ec39874015419cd6b2a940bfee1088ac\",\"value\":10000,\"address\":\"bchreg:qputsccsykcwcwv8gq25r8xkk255p0lwzq6qdrxf2r\",\"witness\":[],\"token\":{\"category\":\"a74c3330237b30398c3528a0c2312b8d038e4ecaa8f7a61740500979e2e2fccf\",\"amount\":\"1000\"}},{\"coinbase\":false,\"txid\":\"5978ffc3f055a296b815a9c13a7c0f140ec59c94c6858e6ef2ca8aaac947fc8a\",\"output\":1,\"sigscript\":\"41d6fcd09e19e5f61509a1123d7107d942e5e9bacabab6629a8b97841509bbb07c95c745a6468a08c31ff4a6f5993dac71bfadb0bd88d20ad01cf3258f62e9a155412103feda61a5b8076f2f94491b7eecda5e0e443bbc0a7235237af30a3c17db4c278f\",\"sequence\":4294967295,\"pkscript\":\"efcffce2e27909504017a6f7a8ca4e8e038d2b31c2a028358c39307b2330334ca76003c0ffee76a914ca8060a93f07ecedc19966fef191550c0174ec5b88ac\",\"value\":10000,\"address\":\"bchreg:qr9gqc9f8ur7emwpn9n0auv325xqza8vtvxx08zxmq\",\"witness\":[],\"token\":{\"category\":\"a74c3330237b30398c3528a0c2312b8d038e4ecaa8f7a61740500979e2e2fccf\",\"amount\":\"0\",\"nft\":{\"capability\":\"none\",\"commitment\":\"c0ffee\"}}}],\"outputs\":[{\"address\":\"bchreg:qr9gqc9f8ur7emwpn9n0auv325xqza8vtvxx08zxmq\",\"pkscript\":\"efcffce2e27909504017a6f7a8ca4e8e038d2b31c2a028358c39307b2330334ca710fd580276a914ca8060a93f07ecedc19966fef191550c0174ec5b88ac\",\"value\":6000,"
    <> spender0
    <> ",\"token\":{\"category\":\"a74c3330237b30398c3528a0c2312b8d038e4ecaa8f7a61740500979e2e2fccf\",\"amount\":\"600\"}},{\"address\":\"bchreg:pvhz0xpp6qawrufzawcrwtkhlgqytmlwk3rvhsfvf9e0rehax4afksyj4uqal\",\"pkscript\":\"efcffce2e27909504017a6f7a8ca4e8e038d2b31c2a028358c39307b2330334ca710fd9001aa202e279821d03ae1f122ebb0372ed7fa0045efeeb446cbc12c4972f1e6fd357a9b87\",\"value\":6000,\"spent\":false,\"spender\":null,\"token\":{\"category\":\"a74c3330237b30398c3528a0c2312b8d038e4ecaa8f7a61740500979e2e2fccf\",\"amount\":\"400\"}},{\"address\":\"bchreg:qputsccsykcwcwv8gq25r8xkk255p0lwzq6qdrxf2r\",\"pkscript\":\"efcffce2e27909504017a6f7a8ca4e8e038d2b31c2a028358c39307b2330334ca76003c0ffee76a91478b8631025b0ec39874015419cd6b2a940bfee1088ac\",\"value\":3000,\"spent\":false,\"spender\":null,\"token\":{\"category\":\"a74c3330237b30398c3528a0c2312b8d038e4ecaa8f7a61740500979e2e2fccf\",\"amount\":\"0\",\"nft\":{\"capability\":\"none\",\"commitment\":\"c0ffee\"}}}],\"block\":"
    <> block
    <> ",\"deleted\":false,\"time\":"
    <> time
    <> ",\"rbf\":false,\"weight\":2064}]"
