{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | What the indexer asks the REST interface of a node, against the
-- answers that Bitcoin Core 32.1 and Bitcoin Cash Node 29.2.0 gave for the
-- regtest chains (@test\/data\/rest\/README.md@). The amounts and the
-- scripts are the node's, from the @chain.json@ of each fixture.
module Haskoin.Indexer.Node.RestSpec (spec) where

import Control.Exception (bracket)
import Data.ByteString qualified as BS
import Data.ByteString.Short (toShort)
import Data.Map.Strict qualified as Map
import Haskoin.Block.Common (BlockHeader (..))
import Haskoin.Indexer.Hex (blockHash, hex)
import Haskoin.Indexer.Hex qualified as Hex
import Haskoin.Indexer.Layers.Outputs (Coin (..))
import Haskoin.Indexer.Node.Rest
import Haskoin.Indexer.Node.Rest.Client (Failure (..), closeConnection, defaultSettings, newConnection)
import Haskoin.Indexer.RegtestData (bitcoinRegtest, cashRegtest, loadBlockAt)
import Haskoin.Indexer.RestNode
import Haskoin.Transaction.Common (OutPoint (..), txHash)
import Test.Hspec

spec :: Spec
spec = do
  describe "unspentFrom" $ do
    it "gives each output that the chain has not spent, with its amount and its script, and Nothing for the others, in the order of the outpoints" $ do
      rest <- loadRestChain bitcoinRegtest
      -- Output 286 of tx 1 of block 126, never spent; the output of the
      -- coinbase of block 1, which block 121 spends; output 0 of no
      -- transaction
      unspentFrom 3 rest.unspentAnswer `shouldBe` Right [Just (Coin 60940 (short "76a91449f6432bcd4b9ea228756810bd715be31273105688ac")), Nothing, Nothing]
    it "keeps the token prefix of Bitcoin Cash at the start of the script field" $ do
      rest <- loadRestChain cashRegtest
      -- Output 2 of tx 1 of block 111: 1,000 satoshis and 1 fungible
      -- token, on a key hash
      unspentFrom 3 rest.unspentAnswer
        `shouldBe` Right [Just (Coin 1000 (short "ef023e026eb5e18ef390f50ddf1a8da75319be418615ef7653101e24e6aa6294df100176a91478b8631025b0ec39874015419cd6b2a940bfee1088ac")), Nothing, Nothing]
    it "refuses an answer whose bitmap has not one bit for each outpoint asked" $ do
      rest <- loadRestChain bitcoinRegtest
      -- 9 outpoints need 2 bytes of bitmap: the answer has 1
      unspentFrom 9 rest.unspentAnswer `shouldBe` Left (Unreadable "the unspent outputs: Failed reading: a bitmap of 1 bytes for 9 outpoints\nEmpty call stack\n")

  describe "unspentPath" $
    it "names each outpoint by the id of its transaction, as the node prints it, and its index" $
      unspentPath [OutPoint (Hex.txHash "a029177ce27dcc35dfbe24508c736ca06003042c4c812337d6b4ac9a9cf01da9") 0, OutPoint (Hex.txHash "fd2fe5522568e58e8d0501216eb8def539846a7a7d264a7f125165738fd87402") 286]
        `shouldBe` "/rest/getutxos/a029177ce27dcc35dfbe24508c736ca06003042c4c812337d6b4ac9a9cf01da9-0/fd2fe5522568e58e8d0501216eb8def539846a7a7d264a7f125165738fd87402-286.bin"

  describe "chainInfoOf" $ do
    it "reads the height and the best block of the chain info of Bitcoin Core, which keeps every block" $
      chainInfoOf "{\"chain\":\"regtest\",\"blocks\":240,\"headers\":240,\"bestblockhash\":\"612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0\",\"pruned\":false,\"warnings\":[]}"
        `shouldBe` Right ChainInfo {blocks = 240, best = blockHash "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0", prunedBelow = Nothing}
    it "reads the height from which a pruned node has every block" $
      chainInfoOf "{\"blocks\":927000,\"bestblockhash\":\"612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0\",\"pruned\":true,\"pruneheight\":925000}"
        `shouldBe` Right ChainInfo {blocks = 927000, best = blockHash "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0", prunedBelow = Just 925000}

  describe "restIsOff" $ do
    it "says that REST is off for a 404 with no words, the answer of a node without -rest=1" $
      restIsOff (NotFound "") `shouldBe` True
    it "says that REST is on for a 404 with words" $
      restIsOff (NotFound "Block height out of range") `shouldBe` False

  describe "headerFrom" $ do
    it "gives no header for an empty answer: the node's answer for a block out of its chain" $
      headerFrom (blockHash "652400bb5650d738a99283a0a34bff664ea5eecf649f06c37813062e9dd021f8") "" `shouldBe` Right Nothing
    it "gives the header of 80 bytes whose hash is the one asked" $ do
      (_, block) <- loadBlockAt 121
      fmap (fmap (.prev)) (headerFrom (blockHash "31eaea562cc5b03e88c3affcff3496e46ac2532e026ebe5e3fa1fcc4aa7db0ac") (BS.take 80 block))
        `shouldBe` Right (Just (blockHash "258b0142eaf0daf56d1522cc3d9906b4bb65e59a1de3f75a1acdf600051e885c"))
    it "refuses a header whose hash is not the one asked" $ do
      (_, block) <- loadBlockAt 121
      headerFrom (blockHash "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0") (BS.take 80 block) `shouldBe` Left (Unreadable "a header of another block")

  describe "txFrom" $ do
    -- Tx 1 of block 121: after 80 bytes of header, 1 of count and the 87
    -- of the coinbase, 407 bytes
    let tx1Of121 = BS.take 407 . BS.drop 168 . snd <$> loadBlockAt 121
    it "gives the transaction of the bytes when they have the id asked" $ do
      bytes <- tx1Of121
      fmap txHash (txFrom (Hex.txHash "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81") bytes)
        `shouldBe` Right (Hex.txHash "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81")
    it "refuses bytes that have another id" $ do
      bytes <- tx1Of121
      fmap txHash (txFrom (Hex.txHash "a029177ce27dcc35dfbe24508c736ca06003042c4c812337d6b4ac9a9cf01da9") bytes)
        `shouldBe` Left (Unreadable "a transaction with another id")
    it "refuses bytes that are not one whole transaction" $ do
      bytes <- tx1Of121
      fmap txHash (txFrom (Hex.txHash "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81") (bytes <> "\0"))
        `shouldBe` Left (Unreadable "not a transaction: TrailingBytes at byte 407")

  describe "spentCoins" $
    it "finds an output that the chain has not spent, then one of a transaction of the mempool, and leaves out an output that neither has" $ do
      rest <- loadRestChain bitcoinRegtest
      -- Block 1 has its coinbase alone, after 80 bytes of header and 1 of
      -- count. Here the mempool holds it, and the chain has spent its
      -- output.
      (1, block1) <- loadBlockAt 1
      let coinbase1 = Hex.txHash "a029177ce27dcc35dfbe24508c736ca06003042c4c812337d6b4ac9a9cf01da9"
          view = (mainView rest) {mempool = Map.singleton coinbase1 (BS.drop 81 block1)}
      found <- withNodeOf rest (pure view) $ \server ->
        bracket (newConnection defaultSettings "127.0.0.1" server.port) closeConnection $ \connection ->
          spentCoins connection rest.unspentAsked
      found
        `shouldBe` Right
          ( Map.fromList
              [ -- Output 286 of tx 1 of block 126, from /rest/getutxos
                (OutPoint (Hex.txHash "fd2fe5522568e58e8d0501216eb8def539846a7a7d264a7f125165738fd87402") 286, Coin 60940 (short "76a91449f6432bcd4b9ea228756810bd715be31273105688ac")),
                -- The output of the coinbase of block 1, 50 coins, from
                -- /rest/tx
                (OutPoint coinbase1 0, Coin 5000000000 (short "76a91449f6432bcd4b9ea228756810bd715be31273105688ac"))
              ]
          )
  where
    short = toShort . hex
