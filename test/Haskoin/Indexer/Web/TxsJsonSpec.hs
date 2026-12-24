{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The bodies of the answers of whole transactions, on every
-- transaction of the regtest data of both nodes: they are what the
-- encoder in Haskell writes from the values of the same transactions,
-- whether a transaction is in the settled files or in the tip layer, and
-- with the spenders of the mempool. The kernel in C writes them, but for
-- the transactions with tokens of Bitcoin Cash, those that spend an output
-- of an uncompressed public key, and those of the mempool.
--
-- The settled files of the tests of the tip layer end at block 20.
module Haskoin.Indexer.Web.TxsJsonSpec (spec) where

import Control.Monad (forM, forM_)
import Data.ByteString.Builder (toLazyByteString)
import Data.ByteString.Lazy qualified as L
import Data.List (isInfixOf)
import Data.Maybe (isNothing)
import Data.Vector.Storable qualified as VS
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Indexer.Answers (answerByIds, foundByIds, foundInBlock)
import Haskoin.Indexer.Follow (FollowSettings (..), describeFollowFailure, followChain, withFollower, withLayers)
import Haskoin.Indexer.Hex (blockHash, txHash)
import Haskoin.Indexer.Kernel.Json (Run (..))
import Haskoin.Indexer.KernelTxs (kernelJson)
import Haskoin.Indexer.Layers (Layers (..), setMempool)
import Haskoin.Indexer.MempoolTxs (Pooled (..), child, mempoolOf, spend, sweep)
import Haskoin.Indexer.Node.BlocksFolder (openBlocksFolder)
import Haskoin.Indexer.RegtestData (Fixture (..), NodeBlock (..), NodeTx (..), bitcoinRegtest, blocksFolderOf, cashRegtest, loadChainFrom)
import Haskoin.Indexer.RegtestIndex (Regtest (..), followerSettings, withCashRegtestIndex, withIndexAt, withRegtestIndex)
import Haskoin.Indexer.Settled.FullTxs (FoundTxs (..), TxRun (..), foundTransactions)
import Haskoin.Indexer.Web.Json (transactionsJson)
import Haskoin.Indexer.Web.TxsJson (answerTxsJson, foundTxsJson)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Transaction.Common (TxHash)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  describe "on the settled files of the chain of Bitcoin Core" $
    aroundAll (\action -> withRegtestIndex (\regtest -> action regtest.layers)) $ do
      everyTransaction bitcoinRegtest ofBitcoin
      withPayments
  describe "on the tip layer of the chain of Bitcoin Core" $
    aroundAll (atTip bitcoinRegtest) $ do
      everyTransaction bitcoinRegtest ofBitcoin
      withPayments
  describe "on the settled files of the chain of Bitcoin Cash Node" $
    aroundAll (\action -> withCashRegtestIndex (\regtest -> action regtest.layers)) $
      everyTransaction cashRegtest ofCash
  describe "on the tip layer of the chain of Bitcoin Cash Node" $
    aroundAll (atTip cashRegtest) $
      everyTransaction cashRegtest ofCash
  where
    -- Coins of a block that payments of the mempool spend: see the test
    -- about the spenders
    withPayments =
      it "gives a transaction of the chain the payments of the mempool that spend its outputs, and gives those payments too, as the encoder does" $ \layers -> do
        let pooled = setMempool (mempoolOf [spend, child, sweep]) layers
            -- 'spend' spends output 1 of this transaction of block 206
            paid = txHash "831a3f856241cce39a5ee1f7c21c23692f68d158bf709066e8f56c5d1b8e8e6b"
        found <- got (foundByIds pooled [paid, spend.txid, child.txid, sweep.txid])
        body <- got (foundTxsJson bitcoinRegtest.network found)
        encoded bitcoinRegtest found >>= (body `shouldBe`)
        served bitcoinRegtest pooled [paid, spend.txid, child.txid, sweep.txid] `shouldReturn` body
        L.unpack body
          `shouldSatisfy` isInfixOf (L.unpack "\"spent\":true,\"spender\":{\"txid\":\"be28e8b9b9db41699fdda56e3dc392c52d753daea2161b61d8798022810f4f9b\",\"input\":0}")

-- | The transactions that the kernel leaves to the encoder, by the height
-- of the block and the position in it, from the nodes' accounts of the
-- chains, @chain.json@: those that spend an output that pays to an
-- uncompressed public key (blocks 123, 130 and 204 of Bitcoin Core, and
-- 112 of Bitcoin Cash Node), and those that make or spend an output whose
-- script field starts with the byte of a token prefix (blocks 111, 116
-- and 118 of Bitcoin Cash Node).
ofBitcoin, ofCash :: [(BlockHeight, Int)]
ofBitcoin = [(123, 2), (123, 3), (130, 1), (204, 1)]
ofCash = [(111, 1), (112, 1), (112, 4), (116, 1), (116, 2), (118, 1), (118, 2), (118, 3), (118, 4), (118, 5), (118, 6)]

-- | The tests of the chain of a fixture, with the transactions that the
-- kernel must leave to the encoder.
everyTransaction :: (KnownNetwork n) => Fixture n -> [(BlockHeight, Int)] -> SpecWith (Layers n)
everyTransaction fixture left = do
  it "writes the transactions of each block as the encoder does" $ \layers -> do
    chain <- loadChainFrom fixture
    forM_ chain $ \block -> do
      found <- inBlock layers block
      body <- got (foundTxsJson fixture.network found)
      encoded fixture found >>= (body `shouldBe`)
  it "writes each transaction asked alone as the encoder does" $ \layers -> do
    txids <- idsOf fixture
    forM_ txids $ \txid -> do
      found <- got (foundByIds layers [txid])
      length found `shouldBe` 1
      body <- got (foundTxsJson fixture.network found)
      encoded fixture found >>= (body `shouldBe`)
  it "writes all the transactions of the chain in one answer as the encoder does" $ \layers -> do
    found <- idsOf fixture >>= got . foundByIds layers
    body <- got (foundTxsJson fixture.network found)
    encoded fixture found >>= (body `shouldBe`)
  it "answers each transaction asked alone, and all of them in one answer, as the encoder writes them" $ \layers -> do
    txids <- idsOf fixture
    forM_ (txids : map pure txids) $ \asked -> do
      body <- served fixture layers asked
      got (foundByIds layers asked) >>= encoded fixture >>= (body `shouldBe`)
  it "has the kernel write every transaction but those with tokens and those that spend an uncompressed public key" $ \layers -> do
    chain <- loadChainFrom fixture
    leftOut <- forM (zip [0 ..] chain) $ \(height, block) -> do
      found <- inBlock layers block
      concat
        <$> forM
          [txs | OfBlock txs <- found]
          ( \txs -> do
              written <- mapM (kernelJson fixture.network txs) [0 .. VS.length txs.run.txs - 1]
              pure [(height, position) | (position, json) <- zip [0 ..] written, isNothing json]
          )
    concat leftOut `shouldBe` left
  where
    inBlock layers block = got (foundInBlock layers (blockHash block.hash)) >>= maybe (fail ("no block " <> show block.hash)) pure
    idsOf one = (\chain -> [txHash tx.txid | block <- chain, tx <- block.transactions]) <$> loadChainFrom one

-- | The body of the answer of the server for ids.
served :: (KnownNetwork n) => Fixture n -> Layers n -> [TxHash] -> IO L.ByteString
served fixture layers txids = got (answerByIds layers txids) >>= got . answerTxsJson fixture.network

-- | What the encoder in Haskell writes for the values of transactions.
encoded :: (KnownNetwork n) => Fixture n -> [FoundTxs n] -> IO L.ByteString
encoded fixture found = toLazyByteString . transactionsJson fixture.network <$> got (pure (foundTransactions found))

-- | An answer that must not be a failure.
got :: (Show failure) => IO (Either failure a) -> IO a
got answer = answer >>= either (fail . show) pure

-- | The layers of the chain of a fixture with the blocks above 20 in the
-- tip layer.
atTip :: (KnownNetwork n) => Fixture n -> (Layers n -> IO ()) -> IO ()
atTip fixture action =
  withIndexAt fixture 20 $ \regtest -> do
    node <- openBlocksFolder fixture.network (blocksFolderOf fixture)
    ran <- withFollower (followerSettings (regtest.folder </> "index")) {keep = 1000} node Nothing $ \follower -> do
      followChain follower Nothing >>= either (fail . describeFollowFailure) (const (pure ()))
      withLayers follower action
    either (fail . describeFollowFailure) pure ran
