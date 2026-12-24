{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The JSON of the answers: an example of each case that the JSON writes
-- apart, written out, and the bytes of the encoders of haskoin-client,
-- which give the JSON of haskoin-store, on generated values of each
-- network; for the report of @\/health@, on generated reports with
-- checks of every type.
--
-- The examples take the coinbase of block 240 and the block itself from
-- the regtest chain (@test\/data\/regtest\/chain.json@), with inputs and
-- outputs of their own, and the address of the tests of haskoin-core:
-- the hash 76a04053bda0a88bda5177b86a15c3b29f559873 is
-- 1BpEi6DfDAUFd7GtittLSdBeYJvcoaVggu on mainnet.
module Haskoin.Indexer.Web.JsonSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString.Builder (Builder, toLazyByteString)
import Data.ByteString.Lazy qualified as L
import Data.Bytewise (decode)
import Data.Bytewise.Json (Encoding, encodingToLazyByteString, list, toEncoding)
import Data.Word (Word32)
import Haskoin.Address (Address, addrToText, pubKeyAddress)
import Haskoin.Block.Common (BlockHeader (..))
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Hex (blockHash, hex, txHash)
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.Settled.Blocks (ChainBlock (..), storeBlock)
import Haskoin.Indexer.RegtestAddresses (namedAs)
import Haskoin.Indexer.StoreValues
import Haskoin.Indexer.Web.Json
import Haskoin.Network.Constants (KnownNetwork, SomeNetwork (..), bch, bchRegTest, btc, btcRegTest)
import Haskoin.Network.Data (Net (..), Network)
import Haskoin.Store.Data (Balance (..), BlockRef (..), BlocksHealth (..), Check (..), CheckStatus (..), Detail (..), Health (..), ServiceHealth (..), Spender (..), StoreInput (..), StoreOutput (..), Transaction (..), TxRef (..), Unspent (..))
import Haskoin.Transaction.Common (LockTime (..), OutPoint (..), Satoshi (..), Sequence (..), TxHash (..))
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck (Gen, Property, elements, forAll, (===))

spec :: Spec
spec = do
  describe "transactionsJson" $ do
    it "writes a coinbase input with null for the script, the amount and the address of the output it spends" $
      json (transactionsJson btc [coinbase240 [coinbase] []])
        `shouldBe` "[{\"txid\":\"61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0\",\"size\":171,\"version\":2,\"locktime\":239,\"fee\":0,\"inputs\":[{\"coinbase\":true,\"txid\":\"0000000000000000000000000000000000000000000000000000000000000000\",\"output\":4294967295,\"sigscript\":\"02f000\",\"sequence\":4294967294,\"pkscript\":null,\"value\":null,\"address\":null,\"witness\":[\"00\"]}],\"outputs\":[],\"block\":{\"height\":240,\"position\":0},\"deleted\":false,\"time\":1750149400,\"rbf\":false,\"weight\":576}]"
    it "writes an input with the output that it spends, its address and each item of its witness" $
      json (transactionsJson btc [coinbase240 [spending] []])
        `shouldBe` "[{\"txid\":\"61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0\",\"size\":171,\"version\":2,\"locktime\":239,\"fee\":0,\"inputs\":[{\"coinbase\":false,\"txid\":\"d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1\",\"output\":1,\"sigscript\":\"\",\"sequence\":4294967295,\"pkscript\":\"76a91476a04053bda0a88bda5177b86a15c3b29f55987388ac\",\"value\":5000,\"address\":\"1BpEi6DfDAUFd7GtittLSdBeYJvcoaVggu\",\"witness\":[\"3044\",\"\"]}],\"outputs\":[],\"block\":{\"height\":240,\"position\":0},\"deleted\":false,\"time\":1750149400,\"rbf\":false,\"weight\":576}]"
    it "writes an output that an input spends with that input" $
      json (transactionsJson btc [coinbase240 [] [spent]])
        `shouldBe` "[{\"txid\":\"61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0\",\"size\":171,\"version\":2,\"locktime\":239,\"fee\":0,\"inputs\":[],\"outputs\":[{\"address\":\"1BpEi6DfDAUFd7GtittLSdBeYJvcoaVggu\",\"pkscript\":\"76a91476a04053bda0a88bda5177b86a15c3b29f55987388ac\",\"value\":5000,\"spent\":true,\"spender\":{\"txid\":\"831a3f856241cce39a5ee1f7c21c23692f68d158bf709066e8f56c5d1b8e8e6b\",\"input\":3}}],\"block\":{\"height\":240,\"position\":0},\"deleted\":false,\"time\":1750149400,\"rbf\":false,\"weight\":576}]"
    it "writes an output of OP_RETURN, which has no address, with null for its address and its spender" $
      json (transactionsJson btc [coinbase240 [] [opReturn]])
        `shouldBe` "[{\"txid\":\"61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0\",\"size\":171,\"version\":2,\"locktime\":239,\"fee\":0,\"inputs\":[],\"outputs\":[{\"address\":null,\"pkscript\":\"6a0161\",\"value\":0,\"spent\":false,\"spender\":null}],\"block\":{\"height\":240,\"position\":0},\"deleted\":false,\"time\":1750149400,\"rbf\":false,\"weight\":576}]"
    it "writes a transaction of the mempool with the second it came, and its flag of replacement" $
      json (transactionsJson btc [inMempool])
        `shouldBe` "[{\"txid\":\"61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0\",\"size\":171,\"version\":2,\"locktime\":239,\"fee\":0,\"inputs\":[],\"outputs\":[],\"block\":{\"mempool\":1750149401},\"deleted\":false,\"time\":1750149400,\"rbf\":true,\"weight\":576}]"
    it "writes a field of tokens on a network of Bitcoin Cash: null for an output without them" $
      json (transactionsJson bch [coinbase240 [] [opReturn]])
        `shouldBe` "[{\"txid\":\"61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0\",\"size\":171,\"version\":2,\"locktime\":239,\"fee\":0,\"inputs\":[],\"outputs\":[{\"address\":null,\"pkscript\":\"6a0161\",\"value\":0,\"spent\":false,\"spender\":null,\"token\":null}],\"block\":{\"height\":240,\"position\":0},\"deleted\":false,\"time\":1750149400,\"rbf\":false,\"weight\":576}]"
    it "writes an output that holds tokens on Bitcoin Cash with its whole script field, the plain CashAddr of its locking script and its tokens" $
      json (transactionsJson bchRegTest [coinbase240 [] [withTokens]])
        `shouldBe` "[{\"txid\":\"61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0\",\"size\":171,\"version\":2,\"locktime\":239,\"fee\":0,\"inputs\":[],\"outputs\":[{\"address\":\"bchreg:qrvrq4wrxfaaem5nza27h6smhw4zexms8uyu0kf8jj\",\"pkscript\":\"efcffce2e27909504017a6f7a8ca4e8e038d2b31c2a028358c39307b2330334ca7300176a914d83055c3327bdcee931755ebea1bbbaa2c9b703f88ac\",\"value\":10000,\"spent\":false,\"spender\":null,\"token\":{\"category\":\"a74c3330237b30398c3528a0c2312b8d038e4ecaa8f7a61740500979e2e2fccf\",\"amount\":\"1\",\"nft\":{\"capability\":\"none\",\"commitment\":\"\"}}}],\"block\":{\"height\":240,\"position\":0},\"deleted\":false,\"time\":1750149400,\"rbf\":false,\"weight\":576}]"
    it "writes no transaction as an empty list" $
      json (transactionsJson btc []) `shouldBe` "[]"
    sameAsStore
      "list toEncoding"
      ( \network ->
          sameBytes (transactionOf network) (transactionsJson network) (list toEncoding)
      )

  describe "unspentsJson" $ do
    it "writes an unspent output with its address, its place and its amount" $
      -- 21,000,000 coins of 100,000,000 satoshis = 2,100,000,000,000,000
      json
        ( unspentsJson
            btc
            [ Unspent
                { block = BlockRef 209 1,
                  outpoint = OutPoint (txHash "d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1") 256,
                  value = Satoshi 2100000000000000,
                  script = p2pkhScript,
                  address = Just p2pkh
                }
            ]
        )
        `shouldBe` "[{\"address\":\"1BpEi6DfDAUFd7GtittLSdBeYJvcoaVggu\",\"block\":{\"height\":209,\"position\":1},\"txid\":\"d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1\",\"index\":256,\"pkscript\":\"76a91476a04053bda0a88bda5177b86a15c3b29f55987388ac\",\"value\":2100000000000000}]"
    it "writes the largest amount, 2^64 - 1, in full, and null for a script without an address" $
      json
        ( unspentsJson
            btc
            [ Unspent
                { block = MemRef 0,
                  outpoint = OutPoint (txHash "d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1") 0,
                  value = Satoshi maxBound,
                  script = "",
                  address = Nothing
                }
            ]
        )
        `shouldBe` "[{\"address\":null,\"block\":{\"mempool\":0},\"txid\":\"d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1\",\"index\":0,\"pkscript\":\"\",\"value\":18446744073709551615}]"
    it "writes the address in each of several outputs of one address in a row" $
      json (unspentsJson btc [toP2pkh 0, toP2pkh 1])
        `shouldBe` "[{\"address\":\"1BpEi6DfDAUFd7GtittLSdBeYJvcoaVggu\",\"block\":{\"height\":209,\"position\":1},\"txid\":\"d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1\",\"index\":0,\"pkscript\":\"76a91476a04053bda0a88bda5177b86a15c3b29f55987388ac\",\"value\":5000},{\"address\":\"1BpEi6DfDAUFd7GtittLSdBeYJvcoaVggu\",\"block\":{\"height\":209,\"position\":1},\"txid\":\"d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1\",\"index\":1,\"pkscript\":\"76a91476a04053bda0a88bda5177b86a15c3b29f55987388ac\",\"value\":5000}]"
    it "writes null in each of several outputs without an address in a row" $
      json (unspentsJson btc [withoutAddress 0, withoutAddress 1])
        `shouldBe` "[{\"address\":null,\"block\":{\"height\":209,\"position\":1},\"txid\":\"d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1\",\"index\":0,\"pkscript\":\"6a0161\",\"value\":5000},{\"address\":null,\"block\":{\"height\":209,\"position\":1},\"txid\":\"d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1\",\"index\":1,\"pkscript\":\"6a0161\",\"value\":5000}]"
    it "writes the address of each output when the address changes from one output to the next" $
      json (unspentsJson btc [toP2pkh 0, withoutAddress 1, toP2pkh 2])
        `shouldBe` "[{\"address\":\"1BpEi6DfDAUFd7GtittLSdBeYJvcoaVggu\",\"block\":{\"height\":209,\"position\":1},\"txid\":\"d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1\",\"index\":0,\"pkscript\":\"76a91476a04053bda0a88bda5177b86a15c3b29f55987388ac\",\"value\":5000},{\"address\":null,\"block\":{\"height\":209,\"position\":1},\"txid\":\"d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1\",\"index\":1,\"pkscript\":\"6a0161\",\"value\":5000},{\"address\":\"1BpEi6DfDAUFd7GtittLSdBeYJvcoaVggu\",\"block\":{\"height\":209,\"position\":1},\"txid\":\"d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1\",\"index\":2,\"pkscript\":\"76a91476a04053bda0a88bda5177b86a15c3b29f55987388ac\",\"value\":5000}]"
    it "writes null for an output without an address after a row of outputs of one address" $
      json (unspentsJson btc [toP2pkh 0, toP2pkh 1, withoutAddress 2])
        `shouldBe` "[{\"address\":\"1BpEi6DfDAUFd7GtittLSdBeYJvcoaVggu\",\"block\":{\"height\":209,\"position\":1},\"txid\":\"d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1\",\"index\":0,\"pkscript\":\"76a91476a04053bda0a88bda5177b86a15c3b29f55987388ac\",\"value\":5000},{\"address\":\"1BpEi6DfDAUFd7GtittLSdBeYJvcoaVggu\",\"block\":{\"height\":209,\"position\":1},\"txid\":\"d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1\",\"index\":1,\"pkscript\":\"76a91476a04053bda0a88bda5177b86a15c3b29f55987388ac\",\"value\":5000},{\"address\":null,\"block\":{\"height\":209,\"position\":1},\"txid\":\"d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1\",\"index\":2,\"pkscript\":\"6a0161\",\"value\":5000}]"
    it "writes an unspent output that holds tokens on Bitcoin Cash with its whole script field, the plain CashAddr of its locking script and its tokens" $
      json
        ( unspentsJson
            bchRegTest
            [ Unspent
                { block = BlockRef 116 2,
                  outpoint = OutPoint (txHash "5978ffc3f055a296b815a9c13a7c0f140ec59c94c6858e6ef2ca8aaac947fc8a") 4,
                  value = Satoshi 10000,
                  script = withTokens.script,
                  address = withTokens.address
                }
            ]
        )
        `shouldBe` "[{\"address\":\"bchreg:qrvrq4wrxfaaem5nza27h6smhw4zexms8uyu0kf8jj\",\"block\":{\"height\":116,\"position\":2},\"txid\":\"5978ffc3f055a296b815a9c13a7c0f140ec59c94c6858e6ef2ca8aaac947fc8a\",\"index\":4,\"pkscript\":\"efcffce2e27909504017a6f7a8ca4e8e038d2b31c2a028358c39307b2330334ca7300176a914d83055c3327bdcee931755ebea1bbbaa2c9b703f88ac\",\"value\":10000,\"token\":{\"category\":\"a74c3330237b30398c3528a0c2312b8d038e4ecaa8f7a61740500979e2e2fccf\",\"amount\":\"1\",\"nft\":{\"capability\":\"none\",\"commitment\":\"\"}}}]"
    it "writes null for the tokens of an unspent output on Bitcoin Cash whose field starts with the byte of a prefix but holds none" $
      -- Output 0 of tx 1 of block 111 of the Bitcoin Cash regtest node:
      -- ef 00, a prefix cut inside its category
      json
        ( unspentsJson
            bchRegTest
            [ Unspent
                { block = BlockRef 111 1,
                  outpoint = OutPoint (txHash "d2061a30efd116a8ba185f9cadc92ded88aa277e919fc2a0322eeb379c3f2810") 0,
                  value = Satoshi 1000,
                  script = hex "ef00",
                  address = Nothing
                }
            ]
        )
        `shouldBe` "[{\"address\":null,\"block\":{\"height\":111,\"position\":1},\"txid\":\"d2061a30efd116a8ba185f9cadc92ded88aa277e919fc2a0322eeb379c3f2810\",\"index\":0,\"pkscript\":\"ef00\",\"value\":1000,\"token\":null}]"
    sameAsStore "list toEncoding" (\network -> sameBytes (unspentOf network) (unspentsJson network) (list toEncoding))

  describe "txRefsJson" $ do
    it "writes each transaction with its place" $
      json (txRefsJson [TxRef (BlockRef 209 1) (txHash "d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1"), TxRef (MemRef 7) (txHash "831a3f856241cce39a5ee1f7c21c23692f68d158bf709066e8f56c5d1b8e8e6b")])
        `shouldBe` "[{\"txid\":\"d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1\",\"block\":{\"height\":209,\"position\":1}},{\"txid\":\"831a3f856241cce39a5ee1f7c21c23692f68d158bf709066e8f56c5d1b8e8e6b\",\"block\":{\"mempool\":7}}]"
    sameAsStore "toEncoding" (\_ -> sameBytes txRefOf txRefsJson toEncoding)

  describe "balancesJson" $ do
    it "writes the address and the amounts of a balance" $
      json
        ( balancesJson @'Btc
            [ ( "1BpEi6DfDAUFd7GtittLSdBeYJvcoaVggu",
                Balance
                  { address = p2pkh,
                    confirmed = Satoshi 1,
                    unconfirmed = Satoshi 2,
                    utxo = 3,
                    txs = 4,
                    received = Satoshi 5
                  }
              )
            ]
        )
        `shouldBe` "[{\"address\":\"1BpEi6DfDAUFd7GtittLSdBeYJvcoaVggu\",\"confirmed\":1,\"unconfirmed\":2,\"utxo\":3,\"txs\":4,\"received\":5}]"
    sameAsStore "list toEncoding" (\network -> sameBytes (balanceOf network) (balancesJson . map (\balance -> (addrToText balance.address, balance))) (list toEncoding))

  describe "blockJson" $ do
    it "writes a block with its weight on a network with SegWit" $
      -- The answer of /block/best that WebSpec checks: 241 blocks of
      -- work 2 = 482, and a subsidy of 50 coins halved once = 25 coins
      json (blockJson btcRegTest block240)
        `shouldBe` "{\"hash\":\"612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0\",\"height\":240,\"mainchain\":true,\"previous\":\"11416d9e765eded4b6b56857a0a146b1e8c48574455242b62bf41a6558d834d2\",\"time\":1750149400,\"version\":805306368,\"bits\":545259519,\"nonce\":0,\"size\":252,\"tx\":[\"61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0\"],\"merkle\":\"61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0\",\"subsidy\":2500000000,\"fees\":0,\"outputs\":0,\"work\":482,\"weight\":900}"
    it "leaves the weight of a block out on a network without SegWit" $
      json (blockJson bch block240)
        `shouldBe` "{\"hash\":\"612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0\",\"height\":240,\"mainchain\":true,\"previous\":\"11416d9e765eded4b6b56857a0a146b1e8c48574455242b62bf41a6558d834d2\",\"time\":1750149400,\"version\":805306368,\"bits\":545259519,\"nonce\":0,\"size\":252,\"tx\":[\"61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0\"],\"merkle\":\"61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0\",\"subsidy\":2500000000,\"fees\":0,\"outputs\":0,\"work\":482}"
    modifyMaxSuccess (const 300) . prop "gives the bytes of toEncoding of haskoin-client, for any block on any network" $
      forAll (elements networks) $ \(SomeNetwork network) ->
        forAll chainBlockOf $ \b ->
          json (blockJson network b) === encodingToLazyByteString (toEncoding (storeBlock network b))

  describe "blocksJson" $
    sameAsStore "list toEncoding" (\network -> sameBytes chainBlockOf (blocksJson network) (list (toEncoding . storeBlock network)))

  describe "healthJson" $ do
    it "escapes a quote, a backslash, a new line and a control character in a text, as bytewise does" $
      json (healthJson Health {text = "a \"b\" c\\d\ne\1", checks = []})
        `shouldBe` "{\"ok\":true,\"degraded\":false,\"text\":\"a \\\"b\\\" c\\\\d\\ne\\u0001\",\"checks\":[]}"
    it "writes characters outside ASCII as they are, in UTF-8" $
      -- é is c3 a9, € is e2 82 ac, 😀 is f0 9f 98 80
      json (healthJson Health {text = "é€😀", checks = []})
        `shouldBe` "{\"ok\":true,\"degraded\":false,\"text\":\"\xc3\xa9\xe2\x82\xac\xf0\x9f\x98\x80\",\"checks\":[]}"
    it "writes -1 for the max-age of a check of the blocks with no limit, and null for an unknown best header and its lag" $
      json (healthJson Health {text = "", checks = [Check Failing "" (BlocksDetail BlocksHealth {headers = Nothing, blocks = 240, maxLag = 3, age = 600, maxAge = Nothing})]})
        `shouldBe` "{\"ok\":false,\"degraded\":false,\"text\":\"\",\"checks\":[{\"type\":\"blocks\",\"ok\":false,\"degraded\":false,\"text\":\"\",\"data\":{\"headers\":null,\"blocks\":240,\"lag\":null,\"max-lag\":3,\"age\":600,\"max-age\":-1}}]}"
    it "writes the max-age of a check of the blocks with a limit, and a negative lag for a best block above the best header" $
      -- 238 - 240 = -2
      json (healthJson Health {text = "", checks = [Check Passing "" (BlocksDetail BlocksHealth {headers = Just 238, blocks = 240, maxLag = 3, age = 600, maxAge = Just 14400})]})
        `shouldBe` "{\"ok\":true,\"degraded\":false,\"text\":\"\",\"checks\":[{\"type\":\"blocks\",\"ok\":true,\"degraded\":false,\"text\":\"\",\"data\":{\"headers\":238,\"blocks\":240,\"lag\":-2,\"max-lag\":3,\"age\":600,\"max-age\":14400}}]}"
    it "writes a report degraded, not failing, when one check is degraded and none fails" $
      json (healthJson Health {text = "", checks = [Check Passing "" (ServiceDetail ServiceHealth {version = "0.1.0", net = "btc", time = 0}), Check Degraded "" (ServiceDetail ServiceHealth {version = "0.1.0", net = "btc", time = 0})]})
        `shouldBe` "{\"ok\":true,\"degraded\":true,\"text\":\"\",\"checks\":[{\"type\":\"service\",\"ok\":true,\"degraded\":false,\"text\":\"\",\"data\":{\"version\":\"0.1.0\",\"net\":\"btc\",\"time\":\"1970-01-01T00:00:00Z\"}},{\"type\":\"service\",\"ok\":true,\"degraded\":true,\"text\":\"\",\"data\":{\"version\":\"0.1.0\",\"net\":\"btc\",\"time\":\"1970-01-01T00:00:00Z\"}}]}"
    sameAsCore "service" serviceOf
    sameAsCore "preparation" preparationOf
    sameAsCore "node" nodeOf
    sameAsCore "blocks" blocksOf
    sameAsCore "mempool" mempoolOf
    sameAsCore "of a type that haskoin-client does not know, as the check wallet of wallet mode," walletOf
    sameAsCore "fleet, which the indexer never makes," fleetOf
    sameAsCore "prices, which the indexer never makes," pricesOf
    modifyMaxSuccess (const 300) . prop "gives the bytes of toEncoding of haskoin-client, for any report of none to 6 checks of any type" $
      forAll healthReportOf $ \report ->
        json (healthJson report) === encodingToLazyByteString (toEncoding report)

-- | The bytes of a builder.
json :: Builder -> L.ByteString
json = toLazyByteString

-- | The property that an encoder gives the bytes of the encoder of
-- haskoin-client, on lists of generated values of each network: what
-- 'sameBytes' gives of the network.
sameAsStore :: String -> (forall n. (KnownNetwork n) => Network n -> Property) -> Spec
sameAsStore name same =
  modifyMaxSuccess (const 300) . prop ("gives the bytes of " <> name <> " of haskoin-client, for any list on any network") $
    forAll (elements networks) $
      \(SomeNetwork network) -> same network

-- | That our encoder and theirs give the same bytes on a list of
-- generated values.
sameBytes :: (Show a) => Gen a -> ([a] -> Builder) -> ([a] -> Encoding) -> Property
sameBytes values ours theirs =
  forAll (fewOf values) $ \items ->
    json (ours items) === encodingToLazyByteString (theirs items)

-- | The property that 'healthJson' gives the bytes of @toEncoding@ of
-- haskoin-client for a report of one check of a type, passing, degraded or
-- failing.
sameAsCore :: String -> Gen Detail -> Spec
sameAsCore name detail =
  modifyMaxSuccess (const 300) . prop ("gives the bytes of toEncoding of haskoin-client, for a report of a check " <> name <> " in any state") $
    forAll (checkOf detail) $ \check ->
      let report = Health {text = "", checks = [check]}
       in json (healthJson report) === encodingToLazyByteString (toEncoding report)

-- | The coinbase of block 240 of the regtest chain, with the inputs and
-- the outputs of an example.
coinbase240 :: [StoreInput n] -> [StoreOutput n] -> Transaction n
coinbase240 inputs outputs =
  Transaction
    { block = BlockRef 240 0,
      version = 2,
      locktime = LockTime 239,
      inputs,
      outputs,
      deleted = False,
      rbf = False,
      timestamp = 1750149400,
      txid = txHash "61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0",
      size = 171,
      weight = 576,
      fee = Satoshi 0
    }

-- | The same transaction, without inputs and outputs, in the mempool and
-- replaceable.
inMempool :: Transaction n
inMempool =
  Transaction
    { block = MemRef 1750149401,
      version = 2,
      locktime = LockTime 239,
      inputs = [],
      outputs = [],
      deleted = False,
      rbf = True,
      timestamp = 1750149400,
      txid = txHash "61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0",
      size = 171,
      weight = 576,
      fee = Satoshi 0
    }

-- | The input of a coinbase: it spends the null output point.
coinbase :: StoreInput n
coinbase =
  StoreCoinbase
    { outpoint = OutPoint (txHash "0000000000000000000000000000000000000000000000000000000000000000") 4294967295,
      sequence = Sequence 4294967294,
      script = hex "02f000",
      witness = [hex "00"]
    }

-- | An input that spends an output of 'p2pkh', with a witness of two
-- items, the second one empty.
spending :: StoreInput n
spending =
  StoreInput
    { outpoint = OutPoint (txHash "d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1") 1,
      sequence = Sequence 4294967295,
      script = "",
      pkscript = p2pkhScript,
      value = Satoshi 5000,
      witness = [hex "3044", ""],
      address = Just p2pkh
    }

-- | An output to 'p2pkh' that input 3 of a transaction spends.
spent :: StoreOutput n
spent =
  StoreOutput
    { value = Satoshi 5000,
      script = p2pkhScript,
      spender = Just (Spender (txHash "831a3f856241cce39a5ee1f7c21c23692f68d158bf709066e8f56c5d1b8e8e6b") 3),
      address = Just p2pkh
    }

-- | Output 4 of tx 2 of block 116 of the Bitcoin Cash regtest node:
-- 10,000 satoshis, 1 fungible token and an NFT with no capability and no
-- commitment, of the category a74c3330..., on the key hash d83055c3....
-- Its prefix: ef, the category of 32 bytes, the flags 30 (an NFT and an
-- amount, capability 0), the amount 01.
withTokens :: StoreOutput 'BchRegTest
withTokens =
  StoreOutput
    { value = Satoshi 10000,
      script = hex "efcffce2e27909504017a6f7a8ca4e8e038d2b31c2a028358c39307b2330334ca7300176a914d83055c3327bdcee931755ebea1bbbaa2c9b703f88ac",
      spender = Nothing,
      address = Just (namedAs bchRegTest "bchreg:qrvrq4wrxfaaem5nza27h6smhw4zexms8uyu0kf8jj")
    }

-- | An output of OP_RETURN with the byte 61.
opReturn :: StoreOutput n
opReturn = StoreOutput {value = Satoshi 0, script = hex "6a0161", spender = Nothing, address = Nothing}

-- | An output of 5,000 satoshis to 'p2pkh', at an index of a transaction
-- of block 209.
toP2pkh :: Word32 -> Unspent n
toP2pkh index =
  Unspent
    { block = BlockRef 209 1,
      outpoint = OutPoint (txHash "d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1") index,
      value = Satoshi 5000,
      script = p2pkhScript,
      address = Just p2pkh
    }

-- | An output of 5,000 satoshis of OP_RETURN, which has no address, at an
-- index of the same transaction.
withoutAddress :: Word32 -> Unspent n
withoutAddress index =
  Unspent
    { block = BlockRef 209 1,
      outpoint = OutPoint (txHash "d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1") index,
      value = Satoshi 5000,
      script = hex "6a0161",
      address = Nothing
    }

-- | The address of the tests of haskoin-core, and its script.
p2pkh :: Address n
p2pkh = pubKeyAddress (either error id (decode (hex "76a04053bda0a88bda5177b86a15c3b29f559873")))

p2pkhScript :: ByteString
p2pkhScript = hex "76a91476a04053bda0a88bda5177b86a15c3b29f55987388ac"

-- | Block 240 of the regtest chain: its header in @chain.json@, and the
-- answer of @\/block\/best@ that WebSpec checks.
block240 :: ChainBlock
block240 =
  ChainBlock
    { height = 240,
      hash = blockHash "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0",
      entry =
        BlockEntry
          { header =
              BlockHeader
                { version = 805306368,
                  prev = blockHash "11416d9e765eded4b6b56857a0a146b1e8c48574455242b62bf41a6558d834d2",
                  merkle = (txHash "61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0").get,
                  timestamp = 1750149400,
                  bits = 545259519,
                  nonce = 0
                },
            block = Place 3 13571 252,
            undo = Nothing,
            firstTx = 529,
            txCount = 1,
            outputCount = 2,
            inputCount = 1,
            firstOutput = 1341,
            fees = 0,
            outputValue = 2500000000,
            minted = 2500000000,
            weight = 900,
            work = 482
          },
      -- The id of its coinbase, in the byte order of the hash
      ids = hex "c0431d7f69cc95e54e1f388895405060640dca006caed66fe6c93c4f2ce7cb61",
      outputs = 0,
      subsidy = 2500000000
    }
