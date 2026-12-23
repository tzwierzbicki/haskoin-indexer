{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The routes of the indexer, served in memory on the index of the
-- regtest chain: the answers in the JSON of haskoin-store, the errors
-- that haskoin-store gives for the same requests, the bounds, the forms,
-- the publication of a transaction, the failures of the files, the
-- turns, the report of @\/health@ and the search of a block by its time.
-- Then, on the chain of Bitcoin Cash Node, the forms of an address and
-- the outputs that hold tokens.
--
-- The expected answers come from the node's description of the chain
-- (@chain.json@) and from its block files, and the errors from the
-- messages of Haskoin Store 3 (@Haskoin.Store.Api.Errors@ of haskoin-core,
-- @Haskoin.Store.Web.State@ of the store), which
-- "Haskoin.Indexer.Web.StoreWireSpec" also compares with the store's own
-- record of its refusals.
-- The trial @store-compare@ (@bench\/trials@) compares every route with a
-- real haskoin-store.
module Haskoin.Indexer.WebSpec (spec) where

import Control.Concurrent (forkIO, newEmptyMVar, putMVar, takeMVar)
import Control.Monad (void)
import Data.ByteString.Builder (toLazyByteString)
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.Bytewise.Json (Value (..), decode, eitherDecode, encode)
import Data.Text qualified as T
import Haskoin.Indexer.Audience (Audience (..))
import Haskoin.Indexer.Follow.Node (BlocksFrom (..), NodeState (..), NodeWay (..), RunBy (..), Stage (..))
import Haskoin.Indexer.Layers (confirmed)
import Haskoin.Indexer.Node.Rpc (NodeFacts (..))
import Haskoin.Indexer.RegtestIndex
import Haskoin.Indexer.Settled.Index (Failure (..), IndexFile (..))
import Haskoin.Indexer.Web.Answers (Answers (..), NodeAnswers (..), Publication (..), Report (..), keptReport, lastBlockAtOrBefore, layerAnswers)
import Haskoin.Indexer.Web.Health (BlockLimit (..), Course (..), HealthLimits (..), Moment (..), Tips (..), blockTimeoutOf, defaultHealthLimits, followChecks, healthOf, onCourse, reportOf, serviceCheckOf)
import Haskoin.Indexer.Web.Json (healthJson)
import Haskoin.Indexer.Web.Limits (WebLimits (..), defaultLimits)
import Haskoin.Indexer.WebCalls
import Haskoin.Network.Constants (bch, bchRegTest, btc, btcRegTest)
import Haskoin.Network.Data (Net (..))
import Haskoin.Store.Data (Check (..), Health (..))
import Network.Wai (Application)
import Test.Hspec

spec :: Spec
spec = do
  aroundAll withRegtestIndex $ do
    answerSpec
    listSpec
    errorSpec
    methodSpec
    boundSpec
    formSpec
    publishSpec
    serverSpec
    healthSpec
    timeSpec
    script32Spec
  aroundAll withCashRegtestIndex cashSpec

answerSpec :: SpecWith (Regtest 'BtcRegTest)
answerSpec = describe "answers" $ do
  it "answers /block/best with block 240, the last block of the index, in the JSON of haskoin-store" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    -- The header of block 240 in chain.json; size and weight as the node
    -- gives them; work: 241 blocks of 2 each on regtest = 482; subsidy:
    -- 50 coins halved once at height 150 = 25 coins
    (.body) <$> get app "/block/best?notx=true"
      `shouldReturn` "{\"hash\":\"612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0\",\"height\":240,\"mainchain\":true,\"previous\":\"11416d9e765eded4b6b56857a0a146b1e8c48574455242b62bf41a6558d834d2\",\"time\":1750149400,\"version\":805306368,\"bits\":545259519,\"nonce\":0,\"size\":252,\"tx\":[\"61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0\"],\"merkle\":\"61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0\",\"subsidy\":2500000000,\"fees\":0,\"outputs\":0,\"work\":482,\"weight\":900}"
  it "gives an answer the type application/json" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    header "Content-Type" <$> get app "/block/best" `shouldReturn` Just "application/json"
  it "answers /transactions/raw with the hex of each transaction, as the block file holds it" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    (.body) <$> get app "/transactions/raw?txids=61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0"
      `shouldReturn` ("[\"" <> coinbase240 <> "\"]")
  it "answers /address/balances with the balance of each address, as the node's blocks give it" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    -- 4 unspent outputs: 2,499,990,000 + 499,999,223 + 2,000,000,000 +
    -- 1,000,000,000 = 5,999,989,223; 260 transactions; 8,549,861,723
    -- received in all
    (.body) <$> get app "/address/balances?addresses=mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx"
      `shouldReturn` "[{\"address\":\"mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx\",\"confirmed\":5999989223,\"unconfirmed\":0,\"utxo\":4,\"txs\":260,\"received\":8549861723}]"
  it "answers /block/heights with the blocks of the heights in their order, each once" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    heights . (.body) <$> get app "/block/heights?heights=2,1,2&notx=true" `shouldReturn` Just [Number 2, Number 1]
  it "answers the transactions of a block that the index does not have with 404" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    get app "/transactions/block/abababababababababababababababababababababababababababababababab" `shouldReturn` notFound

listSpec :: SpecWith (Regtest 'BtcRegTest)
listSpec = describe "lists" $ do
  it "lists the newest transactions of an address, up to the limit" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    (.body) <$> get app "/address/mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx/transactions?limit=2"
      `shouldReturn` "[{\"txid\":\"d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1\",\"block\":{\"height\":209,\"position\":1}},{\"txid\":\"831a3f856241cce39a5ee1f7c21c23692f68d158bf709066e8f56c5d1b8e8e6b\",\"block\":{\"height\":206,\"position\":1}}]"
  it "gives in a huge question, which runs on a thread of its own, the transactions of a light page of 100 first" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    light <- decode @[Value] . (.body) <$> get app "/address/mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx/transactions?limit=100"
    huge <- decode @[Value] . (.body) <$> get app "/address/mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx/transactions?limit=0"
    fmap length light `shouldBe` Just 100
    fmap (take 100) huge `shouldBe` light
  it "starts a list at the last block at or before a time" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    -- In chain.json, block 206 has the time 1,750,127,800 and block 207
    -- 1,750,128,400
    (.body) <$> get app "/address/mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx/transactions?limit=1&height=1750128000"
      `shouldReturn` "[{\"txid\":\"831a3f856241cce39a5ee1f7c21c23692f68d158bf709066e8f56c5d1b8e8e6b\",\"block\":{\"height\":206,\"position\":1}}]"
  it "starts a list at the block of a hash that is the hash of a block" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    (.body) <$> get app "/address/mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx/transactions?limit=1&height=1ce3f24ce4a3c68451f315a8ca12ad1767ead0c9463f5229807956a6f9257372"
      `shouldReturn` "[{\"txid\":\"831a3f856241cce39a5ee1f7c21c23692f68d158bf709066e8f56c5d1b8e8e6b\",\"block\":{\"height\":206,\"position\":1}}]"
  it "starts a list at its newest item for a hash that is neither a transaction nor a block, as haskoin-store does" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    (.body) <$> get app "/address/mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx/transactions?limit=1&height=abababababababababababababababababababababababababababababababab"
      `shouldReturn` "[{\"txid\":\"d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1\",\"block\":{\"height\":209,\"position\":1}}]"
  it "gives the default count of the bounds when a request gives no limit" $ \regtest -> do
    app <- serveLayers defaultLimits {defaultItems = 1} regtest.layers
    items . (.body) <$> get app "/address/mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx/transactions" `shouldReturn` Just 1
  it "gives the most items of the bounds for a limit of 0" $ \regtest -> do
    app <- serveLayers defaultLimits {maxItems = 3} regtest.layers
    items . (.body) <$> get app "/address/mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx/transactions?limit=0" `shouldReturn` Just 3
  it "gives the most items of the bounds for a limit above them" $ \regtest -> do
    app <- serveLayers defaultLimits {maxItems = 3} regtest.layers
    items . (.body) <$> get app "/address/unspent?addresses=mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx&limit=4" `shouldReturn` Just 3
  it "gives the most items of the bounds for a limit of 2^32, which 32 bits do not hold" $ \regtest -> do
    app <- serveLayers defaultLimits {maxItems = 3} regtest.layers
    items . (.body) <$> get app "/address/mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx/transactions?limit=4294967296" `shouldReturn` Just 3

errorSpec :: SpecWith (Regtest 'BtcRegTest)
errorSpec = describe "errors" $ do
  it "answers a path that no route has with 404 and the error of haskoin-store" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    get app "/nowhere" `shouldReturn` notFound
  it "answers a route of haskoin-store that the wallet does not ask with 404" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    get app "/block/612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0" `shouldReturn` notFound
  it "answers an address of the path that does not parse with 404, as haskoin-store does" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    get app "/address/1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN2/transactions" `shouldReturn` notFound
  it "refuses a parameter that the route does not take, and names it" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    get app "/block/best?foo=1" `shouldReturn` refused "Unknown parameter: foo"
  it "names only the parameters that the route does not take, as Haskoin Store 3 does" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    get app "/block/heights?heights=1&foo=2" `shouldReturn` refused "Unknown parameter: foo"
  it "refuses a parameter that the route does not take before an address of the path that does not parse" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    get app "/address/zz/transactions?foo=1" `shouldReturn` refused "Unknown parameter: foo"
  it "refuses a request without a parameter that its route needs" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    get app "/address/balances" `shouldReturn` refused "Missing parameter addresses"
  it "refuses a value that does not parse, and names the parameter and the value" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    get app "/block/best?notx=yes" `shouldReturn` refused "Invalid value for parameter notx: yes"
  it "refuses an address of another network in a parameter" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    get app "/address/balances?addresses=1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN2" `shouldReturn` refused "Invalid value for parameter addresses: 1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN2"
  it "refuses an offset above 50,000" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    get app "/address/mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx/transactions?offset=50001" `shouldReturn` refused "offset exceeded: 50001 > 50000"
  it "refuses an offset of 2^32, which 32 bits do not hold, as above 50,000" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    get app "/address/unspent?addresses=mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx&offset=4294967296" `shouldReturn` refused "offset exceeded: 4294967296 > 50000"
  it "gives no block for a height of 2^32, which haskoin-store cuts to 0" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    (.body) <$> get app "/block/heights?heights=4294967296&notx=true" `shouldReturn` "[]"
  it "names a value that does not parse before it counts the addresses" $ \regtest -> do
    app <- serveLayers defaultLimits {maxItems = 2} regtest.layers
    get app "/address/unspent?addresses=mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx,mnG2dfiJg7X23GFk2fLuwY6DN9wpijnB3X,mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx&offset=zz" `shouldReturn` refused "Invalid value for parameter offset: zz"
  it "counts the addresses before it checks the offset" $ \regtest -> do
    app <- serveLayers defaultLimits {maxItems = 2} regtest.layers
    get app "/address/unspent?addresses=mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx,mnG2dfiJg7X23GFk2fLuwY6DN9wpijnB3X,mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx&offset=50001" `shouldReturn` refused "addresses exceeded: 3 > 2"
  it "names a start that does not parse before it checks the offset" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    get app "/address/mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx/transactions?offset=50001&height=zz" `shouldReturn` refused "Invalid value for parameter height: zz"

methodSpec :: SpecWith (Regtest 'BtcRegTest)
methodSpec = describe "methods" $ do
  it "answers a method that the path does not have with 405, and names the methods of the path in Allow and in the body" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    call app "DELETE" "/block/best" [] "" `shouldReturn` notAllowed "GET, HEAD" "[\"GET\",\"HEAD\"]"
  it "names POST among the methods of a path whose route takes a list" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    call app "PUT" "/address/balances" [] "" `shouldReturn` notAllowed "GET, HEAD, POST" "[\"GET\",\"HEAD\",\"POST\"]"
  it "names the methods of /transactions in the order of Haskoin Store, the publication first" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    call app "DELETE" "/transactions" [] "" `shouldReturn` notAllowed "POST, GET, HEAD" "[\"POST\",\"GET\",\"HEAD\"]"
  it "answers OPTIONS on a path that it serves with 405 and names no OPTIONS: it answers no page of another site" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    call app "OPTIONS" "/health" [] "" `shouldReturn` notAllowed "GET, HEAD" "[\"GET\",\"HEAD\"]"
  it "answers OPTIONS on a path that no route has with 404" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    call app "OPTIONS" "/nowhere" [] "" `shouldReturn` notFound
  it "answers another method on a path whose address does not parse with 404, as Haskoin Store does" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    call app "DELETE" "/address/zz/transactions" [] "" `shouldReturn` notFound
  where
    notAllowed methods list =
      Reply 405 [("Allow", methods), ("Content-Type", "application/json")] ("{\"error\":\"method-not-allowed\",\"message\":\"Method not allowed: the path has " <> L.fromStrict methods <> "\",\"allow\":" <> list <> "}")

boundSpec :: SpecWith (Regtest 'BtcRegTest)
boundSpec = describe "bounds" $ do
  it "refuses more addresses than the bound of items" $ \regtest -> do
    app <- serveLayers defaultLimits {maxItems = 2} regtest.layers
    get app "/address/balances?addresses=mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx,mnG2dfiJg7X23GFk2fLuwY6DN9wpijnB3X,mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx"
      `shouldReturn` refused "addresses exceeded: 3 > 2"
  it "refuses more ids of transactions than the bound of full items" $ \regtest -> do
    app <- serveLayers defaultLimits {maxFullItems = 1} regtest.layers
    get app "/transactions/raw?txids=61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0,61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0"
      `shouldReturn` refused "txids exceeded: 2 > 1"
  it "bounds the heights of blocks with the ids of their transactions as full items" $ \regtest -> do
    app <- serveLayers defaultLimits {maxFullItems = 1} regtest.layers
    get app "/block/heights?heights=1,2" `shouldReturn` refused "heights exceeded: 2 > 1"
  it "bounds the heights of blocks without the ids of their transactions as items" $ \regtest -> do
    app <- serveLayers defaultLimits {maxFullItems = 1} regtest.layers
    heights . (.body) <$> get app "/block/heights?heights=1,2&notx=true" `shouldReturn` Just [Number 1, Number 2]
  it "refuses 200,001 addresses, in the words of Haskoin Store and with the bound of the indexer" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    post app "/address/balances" "application/x-www-form-urlencoded" ("addresses=" <> L.intercalate "," (replicate 200001 "mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx"))
      `shouldReturn` refused "addresses exceeded: 200001 > 200000"
  it "answers 5,001 addresses, which Haskoin Store refuses with its own bound of 5,000" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    (.status) <$> post app "/address/balances" "application/x-www-form-urlencoded" ("addresses=" <> L.intercalate "," (replicate 5001 "mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx"))
      `shouldReturn` 200
  it "refuses with 413 a form longer than 80 bytes for each item that a request may name" $ \regtest -> do
    app <- serveLayers defaultLimits {maxItems = 2} regtest.layers
    -- 80 bytes × 2 items = 160 bytes at most; this form has 10 + 151 = 161
    post app "/address/balances" "application/x-www-form-urlencoded" ("addresses=" <> L.replicate 151 0x61)
      `shouldReturn` Reply 413 [("Content-Type", "application/json")] "{\"error\":\"request-too-large\",\"message\":\"Request body too large\"}"

formSpec :: SpecWith (Regtest 'BtcRegTest)
formSpec = describe "forms and methods" $ do
  it "reads the parameters of a form in the body of a POST as those of the query" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    (.body) <$> post app "/address/balances" "application/x-www-form-urlencoded" "addresses=mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx"
      `shouldReturn` "[{\"address\":\"mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx\",\"confirmed\":5999989223,\"unconfirmed\":0,\"utxo\":4,\"txs\":260,\"received\":8549861723}]"
  it "reads no form whose type names a character set, as haskoin-store" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    post app "/address/balances" "application/x-www-form-urlencoded; charset=utf-8" "addresses=mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx"
      `shouldReturn` refused "Missing parameter addresses"
  it "does not read a body that is neither a form nor a transaction to publish, as Haskoin Store" $ \regtest -> do
    app <- serveLayers defaultLimits {maxItems = 2} regtest.layers
    -- 161 bytes, more than the 160 of a form of 2 items, which is refused
    -- with 413
    (.status) <$> call app "GET" "/block/best" [("Content-Type", "text/plain")] (L.replicate 161 0x61) `shouldReturn` 200
  it "answers HEAD as GET" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    (.status) <$> call app "HEAD" "/block/best" [] "" `shouldReturn` 200

publishSpec :: SpecWith (Regtest 'BtcRegTest)
publishSpec = describe "POST /transactions" $ do
  it "answers a transaction that a block holds with its id" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    post app "/transactions" "text/plain" coinbase240
      `shouldReturn` Reply 200 [("Content-Type", "application/json")] "{\"txid\":\"61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0\"}"
  it "refuses a body that is not a transaction in hex" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    post app "/transactions" "text/plain" "zz" `shouldReturn` refused "Failed to parse request body"
  it "refuses a transaction with bytes after it" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    post app "/transactions" "text/plain" (coinbase240 <> "00") `shouldReturn` refused "Failed to parse request body"
  it "answers a transaction that no block holds with a server error, as haskoin-store does when it has no peer" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    post app "/transactions" "text/plain" otherTx `shouldReturn` serverError
  it "answers a transaction that the node took with 202, its id and the message of haskoin-store" $ \regtest -> do
    app <- serve defaultLimits (layerAnswers withoutNode {send = \_ -> pure Published} regtest.layers)
    -- The id of otherTx, by a double SHA-256 in Python of its bytes
    -- without the witness
    post app "/transactions" "text/plain" otherTx
      `shouldReturn` Reply 202 [("Content-Type", "application/json")] "{\"txid\":\"f2a5509f8b553f8121a9c93dda4d8c30890dc0adfc275e793af30700823194e7\",\"message\":\"A full node took the transaction.\"}"
  it "answers a transaction that the node has in a block that the index has not read with 200 and its id alone, as haskoin-store does" $ \regtest -> do
    app <- serve defaultLimits (layerAnswers withoutNode {send = \_ -> pure InBlock} regtest.layers)
    -- The id of otherTx, as above
    post app "/transactions" "text/plain" otherTx
      `shouldReturn` Reply 200 [("Content-Type", "application/json")] "{\"txid\":\"f2a5509f8b553f8121a9c93dda4d8c30890dc0adfc275e793af30700823194e7\"}"
  it "answers a transaction that the node refused with a user error that gives the node's reason, as haskoin-store does" $ \regtest -> do
    app <- serve defaultLimits (layerAnswers withoutNode {send = \_ -> pure (Refused "bad-txns-inputs-missingorspent")} regtest.layers)
    post app "/transactions" "text/plain" otherTx `shouldReturn` refused "A node refused the transaction: bad-txns-inputs-missingorspent"
  it "does not hand the node a transaction that a block holds" $ \regtest -> do
    app <- serve defaultLimits (layerAnswers withoutNode {send = \_ -> pure (Refused "handed over")} regtest.layers)
    (.status) <$> post app "/transactions" "text/plain" coinbase240 `shouldReturn` 200

serverSpec :: SpecWith (Regtest 'BtcRegTest)
serverSpec = describe "the server" $ do
  it "answers a failure of the files with a server error that names no path" $ \regtest -> do
    app <- serve defaultLimits (failing regtest)
    get app "/block/best" `shouldReturn` serverError
  it "writes the request and the failure to its log" $ \regtest -> do
    (app, logged) <- serveLogged defaultLimits (failing regtest)
    void (get app "/block/best?notx=true")
    logged `shouldReturn` ["GET /block/best?notx=true: The table of blocks of the index is damaged: /secret/folder/blocks.dat ends early"]
  it "answers with a server error an answer that fails while it is encoded" $ \regtest -> do
    app <- serve defaultLimits (layerAnswers withoutNode regtest.layers) {balances = \_ -> pure (Right [error "a balance that cannot be encoded"])}
    get app "/address/balances?addresses=mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx" `shouldReturn` serverError
  it "refuses a question with 429 when every turn is taken and none frees within the wait" $ \regtest -> do
    (app, release) <- heldTurn regtest
    get app "/block/best" `shouldReturn` Reply 429 [("Content-Type", "application/json"), ("Retry-After", "1")] "{\"error\":\"server-busy\"}"
    release
  it "answers /health when every turn is taken: a health check takes no turn" $ \regtest -> do
    (app, release) <- heldTurn regtest
    (.status) <$> get app "/health" `shouldReturn` 503
    release

healthSpec :: SpecWith (Regtest 'BtcRegTest)
healthSpec = describe "health" $ do
  describe "the answer of the route" $ do
    it "answers /health with 503 and a time to come back while a check fails, as Haskoin Store does" $ \regtest -> do
      app <- serveLayers defaultLimits regtest.layers
      (\reply -> (reply.status, header "Retry-After" reply)) <$> get app "/health" `shouldReturn` (503, Just "5")
    it "answers /health with 200, no time to come back, and the report in the JSON of Haskoin Store 3, while it follows its node" $ \regtest -> do
      app <- serve defaultLimits (layerAnswers (nodeAt (seen following)) regtest.layers)
      -- Block 240 is of 1,750,149,400, and the mempool is empty:
      -- 1,750,150,000 - 1,750,149,400 = 600 seconds for both ages
      (\reply -> (reply.status, header "Retry-After" reply, reply.body)) <$> get app "/health"
        `shouldReturn` (200, Nothing, "{\"ok\":true,\"degraded\":false,\"text\":\"Healthy. The index has every block up to the best header of the node, at height 240. Its best block is 600 seconds old, with no limit.\",\"checks\":[{\"type\":\"service\",\"ok\":true,\"degraded\":false,\"text\":\"haskoin-indexer 0.1.0 on btcreg.\",\"data\":{\"version\":\"0.1.0\",\"net\":\"btcreg\",\"time\":\"2025-06-17T08:46:40Z\"}},{\"type\":\"node\",\"ok\":true,\"degraded\":false,\"text\":\"The indexer follows the node's mempool and blocks.\",\"data\":{\"rpc\":true,\"zmq\":true,\"synced\":true,\"following\":true,\"stop\":null,\"checking\":null,\"reorganising\":false}},{\"type\":\"blocks\",\"ok\":true,\"degraded\":false,\"text\":\"The index has every block up to the best header of the node, at height 240. Its best block is 600 seconds old, with no limit.\",\"data\":{\"headers\":240,\"blocks\":240,\"lag\":0,\"max-lag\":3,\"age\":600,\"max-age\":-1}},{\"type\":\"mempool\",\"ok\":true,\"degraded\":false,\"text\":\"The indexer has the node's mempool.\",\"data\":{\"synced\":true,\"primed\":true,\"restoring\":false,\"dirty\":false,\"known\":0,\"held\":0,\"pending\":0,\"max-pending\":10000,\"age\":600,\"max-age\":1800}}]}")
    it "tells a cache to keep no report, whether a check fails or not" $ \regtest -> do
      unwell <- serveLayers defaultLimits regtest.layers
      well <- serve defaultLimits (layerAnswers (nodeAt (seen following)) regtest.layers)
      mapM (fmap (header "Cache-Control") . (`get` "/health")) [unwell, well] `shouldReturn` [Just "no-store", Just "no-store"]
  describe "the report of each state of the whole index" $ do
    it "fails the check of the node, with the sentence of the log, while it cannot hear the node's notifications" $ \_ ->
      encode (healthOf (seen following {stage = NoChannel SequenceWay "tcp://127.0.0.1:28332: the node closed the connection"}) tips)
        `shouldBe` "{\"ok\":false,\"degraded\":false,\"text\":\"Not healthy (failing: node). The sequence notifications of the node cannot be heard: tcp://127.0.0.1:28332: the node closed the connection. The indexer tries again, follows the node's block files every 5 seconds meanwhile, and its mempool is not kept up to date.\",\"checks\":[{\"type\":\"service\",\"ok\":true,\"degraded\":false,\"text\":\"haskoin-indexer 0.1.0 on btcreg.\",\"data\":{\"version\":\"0.1.0\",\"net\":\"btcreg\",\"time\":\"2025-06-17T08:46:40Z\"}},{\"type\":\"node\",\"ok\":false,\"degraded\":false,\"text\":\"The sequence notifications of the node cannot be heard: tcp://127.0.0.1:28332: the node closed the connection. The indexer tries again, follows the node's block files every 5 seconds meanwhile, and its mempool is not kept up to date.\",\"data\":{\"rpc\":true,\"zmq\":false,\"synced\":true,\"following\":true,\"stop\":null,\"checking\":null,\"reorganising\":false}},{\"type\":\"blocks\",\"ok\":true,\"degraded\":false,\"text\":\"The index has every block up to the best header of the node, at height 240. Its best block is 600 seconds old, with no limit.\",\"data\":{\"headers\":240,\"blocks\":240,\"lag\":0,\"max-lag\":3,\"age\":600,\"max-age\":-1}},{\"type\":\"mempool\",\"ok\":true,\"degraded\":false,\"text\":\"The indexer does not hear the node's new transactions: see the check of the node.\",\"data\":{\"synced\":false,\"primed\":true,\"restoring\":false,\"dirty\":true,\"known\":0,\"held\":0,\"pending\":0,\"max-pending\":10000,\"age\":100,\"max-age\":1800}}]}"
    it "fails the check of the blocks while the index is 10 blocks below the node's best header, where 3 are allowed" $ \_ ->
      -- 250 - 240 = 10
      encode (healthOf (seen following {facts = Just NodeFacts {connections = 8, headers = 250, initial = False}}) tips)
        `shouldBe` "{\"ok\":false,\"degraded\":false,\"text\":\"Not healthy (failing: blocks). The index is at height 240, 10 below the best header of the node, and may be 3 below. Its best block is 600 seconds old, with no limit.\",\"checks\":[{\"type\":\"service\",\"ok\":true,\"degraded\":false,\"text\":\"haskoin-indexer 0.1.0 on btcreg.\",\"data\":{\"version\":\"0.1.0\",\"net\":\"btcreg\",\"time\":\"2025-06-17T08:46:40Z\"}},{\"type\":\"node\",\"ok\":true,\"degraded\":false,\"text\":\"The indexer follows the node's mempool and blocks.\",\"data\":{\"rpc\":true,\"zmq\":true,\"synced\":true,\"following\":true,\"stop\":null,\"checking\":null,\"reorganising\":false}},{\"type\":\"blocks\",\"ok\":false,\"degraded\":false,\"text\":\"The index is at height 240, 10 below the best header of the node, and may be 3 below. Its best block is 600 seconds old, with no limit.\",\"data\":{\"headers\":250,\"blocks\":240,\"lag\":10,\"max-lag\":3,\"age\":600,\"max-age\":-1}},{\"type\":\"mempool\",\"ok\":true,\"degraded\":false,\"text\":\"The indexer has the node's mempool.\",\"data\":{\"synced\":true,\"primed\":true,\"restoring\":false,\"dirty\":false,\"known\":0,\"held\":0,\"pending\":0,\"max-pending\":10000,\"age\":100,\"max-age\":1800}}]}"
    it "fails the check of the blocks when the best block of Bitcoin is one second older than its 4 hours" $ \_ ->
      -- 1,750,150,000 - 14,401 = 1,750,135,599; 4 hours = 14,400 seconds
      encode (healthOf (seenOn btc defaultHealthLimits following) Tips {height = 240, blockTime = 1750135599, faster = False, txTime = Just 1750149900})
        `shouldBe` "{\"ok\":false,\"degraded\":false,\"text\":\"Not healthy (failing: blocks). The index has every block up to the best header of the node, at height 240. Its best block is 14401 seconds old, and may be 14400 seconds old.\",\"checks\":[{\"type\":\"service\",\"ok\":true,\"degraded\":false,\"text\":\"haskoin-indexer 0.1.0 on btc.\",\"data\":{\"version\":\"0.1.0\",\"net\":\"btc\",\"time\":\"2025-06-17T08:46:40Z\"}},{\"type\":\"node\",\"ok\":true,\"degraded\":false,\"text\":\"The indexer follows the node's mempool and blocks.\",\"data\":{\"rpc\":true,\"zmq\":true,\"synced\":true,\"following\":true,\"stop\":null,\"checking\":null,\"reorganising\":false}},{\"type\":\"blocks\",\"ok\":false,\"degraded\":false,\"text\":\"The index has every block up to the best header of the node, at height 240. Its best block is 14401 seconds old, and may be 14400 seconds old.\",\"data\":{\"headers\":240,\"blocks\":240,\"lag\":0,\"max-lag\":3,\"age\":14401,\"max-age\":14400}},{\"type\":\"mempool\",\"ok\":true,\"degraded\":false,\"text\":\"The indexer has the node's mempool.\",\"data\":{\"synced\":true,\"primed\":true,\"restoring\":false,\"dirty\":false,\"known\":0,\"held\":0,\"pending\":0,\"max-pending\":10000,\"age\":100,\"max-age\":1800}}]}"
    it "stays healthy while it reads the node's mempool at a start, and says that the mempool is not synced and that the answers may lack transactions, with the 3,800 transactions left to read" $ \_ ->
      -- 5,000 - 1,200 = 3,800
      encode (healthOf (seen NodeState {stage = Loading 1200 5000, facts = Just NodeFacts {connections = 8, headers = 240, initial = False}, held = 0, primed = False}) tips)
        `shouldBe` "{\"ok\":true,\"degraded\":false,\"text\":\"Healthy. The index has every block up to the best header of the node, at height 240. Its best block is 600 seconds old, with no limit. The indexer is reading the node's mempool: 1200 of 5000 transactions. Until it has read them all, the answers may lack transactions of the node's mempool.\",\"checks\":[{\"type\":\"service\",\"ok\":true,\"degraded\":false,\"text\":\"haskoin-indexer 0.1.0 on btcreg.\",\"data\":{\"version\":\"0.1.0\",\"net\":\"btcreg\",\"time\":\"2025-06-17T08:46:40Z\"}},{\"type\":\"node\",\"ok\":true,\"degraded\":false,\"text\":\"The indexer is reading the node's mempool: 1200 of 5000 transactions.\",\"data\":{\"rpc\":true,\"zmq\":true,\"synced\":true,\"following\":true,\"stop\":null,\"checking\":null,\"reorganising\":false}},{\"type\":\"blocks\",\"ok\":true,\"degraded\":false,\"text\":\"The index has every block up to the best header of the node, at height 240. Its best block is 600 seconds old, with no limit.\",\"data\":{\"headers\":240,\"blocks\":240,\"lag\":0,\"max-lag\":3,\"age\":600,\"max-age\":-1}},{\"type\":\"mempool\",\"ok\":true,\"degraded\":false,\"text\":\"The indexer is reading the node's mempool: 1200 of 5000 transactions. Until it has read them all, the answers may lack transactions of the node's mempool.\",\"data\":{\"synced\":false,\"primed\":false,\"restoring\":true,\"dirty\":false,\"known\":3800,\"held\":0,\"pending\":3800,\"max-pending\":10000,\"age\":100,\"max-age\":1800}}]}"
    it "writes a report of every stage that the parser of haskoin-core reads back as the same report" $ \_ ->
      [ stage
      | stage <- everyStage,
        let report = healthOf (seen following {stage}) tips,
        eitherDecode (encode report) /= Right report
      ]
        `shouldBe` []
    it "ends its text with one period and not two, whatever the stage" $ \_ ->
      -- Starting, NoRpc, NoSequence, NoHints, the two NoChannel, Expired,
      -- Loading and Following
      [(T.takeEnd 1 report.text, ".." `T.isSuffixOf` report.text) | stage <- everyStage, let report = healthOf (seen following {stage}) tips]
        `shouldBe` [(".", False), (".", False), (".", False), (".", False), (".", False), (".", False), (".", False), (".", False), (".", False)]
  describe "the check of the node" $ do
    it "says that the indexer has not reached its node, and that the node gave no answer, before the indexer tried" $ \_ ->
      nodeJson (seen NodeState {stage = Starting, facts = Nothing, held = 0, primed = False})
        `shouldBe` "{\"type\":\"node\",\"ok\":false,\"degraded\":false,\"text\":\"The indexer has not reached its node yet.\",\"data\":{\"rpc\":false,\"zmq\":false,\"synced\":true,\"following\":true,\"stop\":null,\"checking\":null,\"reorganising\":false}}"
    it "does not say that the indexer has not reached its node once the node answered" $ \_ ->
      nodeText (seen following {stage = Starting}) `shouldBe` "The indexer does not hear the notifications of its node yet."
    it "says that the RPC does not answer, why, and what the indexer does meanwhile" $ \_ ->
      nodeJson (seen following {stage = NoRpc "The RPC at http://127.0.0.1:18443 cannot be reached: Connection refused."})
        `shouldBe` "{\"type\":\"node\",\"ok\":false,\"degraded\":false,\"text\":\"The RPC at http://127.0.0.1:18443 cannot be reached: Connection refused. Until it answers, the indexer follows the node's block files every 5 seconds, and its mempool is not kept up to date.\",\"data\":{\"rpc\":false,\"zmq\":false,\"synced\":true,\"following\":true,\"stop\":null,\"checking\":null,\"reorganising\":false}}"
    it "says that the RPC did not answer the last time, while the indexer still hears the node's notifications" $ \_ ->
      nodeJson (seen following {facts = Nothing})
        `shouldBe` "{\"type\":\"node\",\"ok\":false,\"degraded\":false,\"text\":\"The indexer follows the node's mempool and blocks. The RPC of the node did not answer the last time that the indexer asked for its peers and its best header.\",\"data\":{\"rpc\":false,\"zmq\":true,\"synced\":true,\"following\":true,\"stop\":null,\"checking\":null,\"reorganising\":false}}"
    it "fails, and says that the node downloads the chain, while a node of Bitcoin is in its first download" $ \_ ->
      nodeJson (seenOn btc defaultHealthLimits following {facts = Just NodeFacts {connections = 8, headers = 240, initial = True}})
        `shouldBe` "{\"type\":\"node\",\"ok\":false,\"degraded\":false,\"text\":\"The indexer follows the node's mempool and blocks. The node downloads the chain: its chain is behind the network's, and so is the index.\",\"data\":{\"rpc\":true,\"zmq\":true,\"synced\":false,\"following\":true,\"stop\":null,\"checking\":null,\"reorganising\":false}}"
    it "passes on a regtest node with peers that says that it downloads: its chain has no network to be behind, as in Haskoin Store" $ \_ ->
      nodeJson (seen following {facts = Just NodeFacts {connections = 8, headers = 240, initial = True}})
        `shouldBe` "{\"type\":\"node\",\"ok\":true,\"degraded\":false,\"text\":\"The indexer follows the node's mempool and blocks.\",\"data\":{\"rpc\":true,\"zmq\":true,\"synced\":true,\"following\":true,\"stop\":null,\"checking\":null,\"reorganising\":false}}"
    it "says what the node lacks when the node publishes no sequence notifications" $ \_ ->
      nodeText (seen following {stage = NoSequence})
        `shouldBe` "The node publishes no ZeroMQ sequence notifications, which bring the indexer its mempool and its new blocks: add the line zmqpubsequence=tcp://127.0.0.1:28332 to the node's bitcoin.conf, and start the node again. If the line is there, the node could not open its address because another program holds the port: give the line another port, or stop that program, and start the node again. Until then the indexer follows the node's block files every 5 seconds, and has no mempool."
    it "says which lines the node lacks when a node of Bitcoin Cash does not publish hashtx and hashblock on one address" $ \_ ->
      nodeText (seen following {stage = NoHints ["zmqpubhashtx=tcp://127.0.0.1:28342", "zmqpubhashblock=tcp://127.0.0.1:28342"]})
        `shouldBe` "The node does not publish the ZeroMQ notifications hashtx and hashblock on one address, which bring the indexer its new transactions and blocks: set the lines zmqpubhashtx=tcp://127.0.0.1:28342 and zmqpubhashblock=tcp://127.0.0.1:28342 in the node's bitcoin.conf, and start the node again. Until then the indexer follows the node's block files every 5 seconds, and compares its mempool with the node's every 30 seconds."
    it "says why the hashtx and hashblock notifications of a node of Bitcoin Cash cannot be heard" $ \_ ->
      nodeText (seen following {stage = NoChannel HintsWay "tcp://127.0.0.1:28342: the node closed the connection"})
        `shouldBe` "The hashtx and hashblock notifications of the node cannot be heard: tcp://127.0.0.1:28342: the node closed the connection. The indexer tries again, follows the node's block files every 5 seconds meanwhile, and compares its mempool with the node's every 30 seconds."
    it "fails, with no answer of the RPC, and says why, when the node is past its date of expiry and refuses every call" $ \_ ->
      nodeJson (seen following {stage = Expired RunByUser})
        `shouldBe` "{\"type\":\"node\",\"ok\":false,\"degraded\":false,\"text\":\"The node refuses every call of the indexer: its release of Bitcoin Cash Node is past its date of expiry. Update the node. Until the node answers again, the indexer follows no new block or transaction, and answers from those that it saw last.\",\"data\":{\"rpc\":false,\"zmq\":false,\"synced\":true,\"following\":true,\"stop\":null,\"checking\":null,\"reorganising\":false}}"
    it "tells to give a newer bitcoind or to update the indexer when the node that the indexer runs is past its date of expiry" $ \_ ->
      nodeText (seen following {stage = Expired (RunByIndexer ProgramUser)})
        `shouldBe` "The node refuses every call of the indexer: its release of Bitcoin Cash Node is past its date of expiry. Give the indexer the bitcoind of a newer release with --bitcoind PATH, or update the indexer, whose newer releases download a newer Bitcoin Cash Node. Until the node answers again, the indexer follows no new block or transaction, and answers from those that it saw last."
  describe "the check of the blocks" $ do
    it "fails, with no best header and no lag, while the node did not say its best header" $ \_ ->
      blocksJson (seen following {facts = Nothing}) tips
        `shouldBe` "{\"type\":\"blocks\",\"ok\":false,\"degraded\":false,\"text\":\"The index is at height 240, and the indexer does not know the best header of its node. Its best block is 600 seconds old, with no limit.\",\"data\":{\"headers\":null,\"blocks\":240,\"lag\":null,\"max-lag\":3,\"age\":600,\"max-age\":-1}}"
    it "passes 3 blocks below the node's best header, and says how far the index is" $ \_ ->
      -- 243 - 240 = 3, the most allowed
      blocksJson (seen following {facts = Just NodeFacts {connections = 8, headers = 243, initial = False}}) tips
        `shouldBe` "{\"type\":\"blocks\",\"ok\":true,\"degraded\":false,\"text\":\"The index is at height 240, 3 below the best header of the node, and may be 3 below. Its best block is 600 seconds old, with no limit.\",\"data\":{\"headers\":243,\"blocks\":240,\"lag\":3,\"max-lag\":3,\"age\":600,\"max-age\":-1}}"
    it "does not say that the index has every block of its node, in the text of a healthy report, 3 blocks below the node's best header" $ \_ ->
      (healthOf (seen following {facts = Just NodeFacts {connections = 8, headers = 243, initial = False}}) tips).text
        `shouldBe` "Healthy. The index is at height 240, 3 below the best header of the node, and may be 3 below. Its best block is 600 seconds old, with no limit."
    it "takes the best block as the best header when the node gave a lower header before that block came" $ \_ ->
      blocksJson (seen following {facts = Just NodeFacts {connections = 8, headers = 238, initial = False}}) tips
        `shouldBe` "{\"type\":\"blocks\",\"ok\":true,\"degraded\":false,\"text\":\"The index has every block up to the best header of the node, at height 240. Its best block is 600 seconds old, with no limit.\",\"data\":{\"headers\":240,\"blocks\":240,\"lag\":0,\"max-lag\":3,\"age\":600,\"max-age\":-1}}"
    it "gives a best block dated ahead of the clock the age 0, not a negative age" $ \_ ->
      -- 1,750,150,000 + 3,600: one hour ahead
      blocksJson (seen following) Tips {height = 240, blockTime = 1750153600, faster = False, txTime = Nothing}
        `shouldBe` "{\"type\":\"blocks\",\"ok\":true,\"degraded\":false,\"text\":\"The index has every block up to the best header of the node, at height 240. Its best block is 0 seconds old, with no limit.\",\"data\":{\"headers\":240,\"blocks\":240,\"lag\":0,\"max-lag\":3,\"age\":0,\"max-age\":-1}}"
    it "writes an age of one second in the singular" $ \_ ->
      -- 1,750,150,000 - 1 = 1,750,149,999
      ((healthOf (seen following) Tips {height = 240, blockTime = 1750149999, faster = False, txTime = Nothing}).checks !! 2).text
        `shouldBe` "The index has every block up to the best header of the node, at height 240. Its best block is 1 second old, with no limit."
    it "fails when the best block is older than the limit of the option --block-timeout" $ \_ ->
      -- 600 seconds since block 240, above a limit of 599
      blocksJson (seenOn btcRegTest defaultHealthLimits {blockTimeout = LimitSeconds 599} following) tips
        `shouldBe` "{\"type\":\"blocks\",\"ok\":false,\"degraded\":false,\"text\":\"The index has every block up to the best header of the node, at height 240. Its best block is 600 seconds old, and may be 599 seconds old.\",\"data\":{\"headers\":240,\"blocks\":240,\"lag\":0,\"max-lag\":3,\"age\":600,\"max-age\":599}}"
    it "allows the best block of Bitcoin Cash 8 hours" $ \_ ->
      -- 8 × 3,600 = 28,800
      blocksJson (seenOn bch defaultHealthLimits following) tips
        `shouldBe` "{\"type\":\"blocks\",\"ok\":true,\"degraded\":false,\"text\":\"The index has every block up to the best header of the node, at height 240. Its best block is 600 seconds old, and may be 28800 seconds old.\",\"data\":{\"headers\":240,\"blocks\":240,\"lag\":0,\"max-lag\":3,\"age\":600,\"max-age\":28800}}"
    it "allows the best block of Bitcoin Cash 90 minutes once its blocks are one minute apart" $ \_ ->
      -- 90 × 60 = 5,400
      blocksJson (seenOn bch defaultHealthLimits following) Tips {height = 240, blockTime = 1750149400, faster = True, txTime = Just 1750149900}
        `shouldBe` "{\"type\":\"blocks\",\"ok\":true,\"degraded\":false,\"text\":\"The index has every block up to the best header of the node, at height 240. Its best block is 600 seconds old, and may be 5400 seconds old.\",\"data\":{\"headers\":240,\"blocks\":240,\"lag\":0,\"max-lag\":3,\"age\":600,\"max-age\":5400}}"
    it "keeps the limit of the option on Bitcoin Cash, before and after its blocks are one minute apart" $ \_ ->
      map (blockTimeoutOf defaultHealthLimits {blockTimeout = LimitSeconds 7200} bch) [False, True] `shouldBe` [Just 7200, Just 7200]
    it "has no limit on regtest, where blocks come when asked for, and says -1, as Haskoin Store" $ \_ ->
      -- 1,750,150,000 - 1,000,000,000 = 750,150,000 seconds
      blocksJson (seen following) Tips {height = 240, blockTime = 1000000000, faster = False, txTime = Nothing}
        `shouldBe` "{\"type\":\"blocks\",\"ok\":true,\"degraded\":false,\"text\":\"The index has every block up to the best header of the node, at height 240. Its best block is 750150000 seconds old, with no limit.\",\"data\":{\"headers\":240,\"blocks\":240,\"lag\":0,\"max-lag\":3,\"age\":750150000,\"max-age\":-1}}"
    it "has no limit on Bitcoin with the option --block-timeout -1" $ \_ ->
      map (\faster -> blockTimeoutOf defaultHealthLimits {blockTimeout = NoLimit} btc faster) [False, True] `shouldBe` [Nothing, Nothing]
    it "keeps the limit of the option on regtest, which has none of its own" $ \_ ->
      blockTimeoutOf defaultHealthLimits {blockTimeout = LimitSeconds 600} btcRegTest False `shouldBe` Just 600
  describe "the check of the mempool" $ do
    it "counts its age from its newest transaction, 100 seconds ago, when that is newer than the best block" $ \_ ->
      -- 1,750,150,000 - 1,750,149,900 = 100
      mempoolJson (seen following) onCourse tips
        `shouldBe` "{\"type\":\"mempool\",\"ok\":true,\"degraded\":false,\"text\":\"The indexer has the node's mempool.\",\"data\":{\"synced\":true,\"primed\":true,\"restoring\":false,\"dirty\":false,\"known\":0,\"held\":0,\"pending\":0,\"max-pending\":10000,\"age\":100,\"max-age\":1800}}"
    it "is degraded, and leaves the report healthy, when no transaction or block came for one second more than 30 minutes" $ \_ -> do
      -- 1,750,150,000 - 1,801 = 1,750,148,199; 30 minutes = 1,800 seconds
      let report = healthOf (seen following) Tips {height = 240, blockTime = 1750148199, faster = False, txTime = Nothing}
      (report.ok, report.degraded, report.text, encode (report.checks !! 3))
        `shouldBe` ( True,
                     True,
                     "Healthy, degraded (mempool). The indexer has the node's mempool. No transaction or block came for 1801 seconds, more than the 1800 seconds allowed.",
                     "{\"type\":\"mempool\",\"ok\":true,\"degraded\":true,\"text\":\"The indexer has the node's mempool. No transaction or block came for 1801 seconds, more than the 1800 seconds allowed.\",\"data\":{\"synced\":true,\"primed\":true,\"restoring\":false,\"dirty\":false,\"known\":0,\"held\":0,\"pending\":0,\"max-pending\":10000,\"age\":1801,\"max-age\":1800}}"
                   )
    it "is degraded while more than 10,000 transactions of the node's mempool are left to read" $ \_ ->
      -- 30,000 - 19,999 = 10,001
      mempoolJson (seen following {stage = Loading 19999 30000}) onCourse tips
        `shouldBe` "{\"type\":\"mempool\",\"ok\":true,\"degraded\":true,\"text\":\"The indexer is reading the node's mempool: 19999 of 30000 transactions. Until it has read them all, the answers may lack transactions of the node's mempool. 10001 transactions are still to read, more than the 10000 allowed.\",\"data\":{\"synced\":false,\"primed\":true,\"restoring\":true,\"dirty\":false,\"known\":10001,\"held\":0,\"pending\":10001,\"max-pending\":10000,\"age\":100,\"max-age\":1800}}"
    it "counts the 2 transactions held, which spend outputs found nowhere, and says that they are left out and that the answers may lack transactions" $ \_ ->
      mempoolJson (seen NodeState {stage = Following, facts = Just NodeFacts {connections = 8, headers = 240, initial = False}, held = 2, primed = True}) onCourse tips
        `shouldBe` "{\"type\":\"mempool\",\"ok\":true,\"degraded\":false,\"text\":\"The indexer has the node's mempool. 2 of its transactions spend outputs that the indexer does not have, and are left out.\",\"data\":{\"synced\":true,\"primed\":true,\"restoring\":true,\"dirty\":false,\"known\":2,\"held\":2,\"pending\":0,\"max-pending\":10000,\"age\":100,\"max-age\":1800}}"
    it "says that the mempool was synced once, is not now and may lack transactions, after the indexer lost the node's notifications" $ \_ ->
      mempoolJson (seen following {stage = NoChannel SequenceWay "tcp://127.0.0.1:28332: the node closed the connection"}) onCourse tips
        `shouldBe` "{\"type\":\"mempool\",\"ok\":true,\"degraded\":false,\"text\":\"The indexer does not hear the node's new transactions: see the check of the node.\",\"data\":{\"synced\":false,\"primed\":true,\"restoring\":false,\"dirty\":true,\"known\":0,\"held\":0,\"pending\":0,\"max-pending\":10000,\"age\":100,\"max-age\":1800}}"
  describe "what wallet mode adds to the checks of the node and of the mempool" $ do
    it "fails the check of the node while the follower reads the blocks of a start, with the blocks read, 15 of 21" $ \_ ->
      -- Heights 0 to 14 are 15 blocks, of the node's 21, heights 0 to 20
      encode (followChecks (viaRest following {stage = Starting}) onCourse {reading = Just (14, 20)} tips !! 0)
        `shouldBe` "{\"type\":\"node\",\"ok\":false,\"degraded\":false,\"text\":\"The indexer does not follow its node yet: it reads the blocks that the node got while the indexer was stopped, at height 14 of 20.\",\"data\":{\"rpc\":true,\"zmq\":false,\"synced\":true,\"following\":false,\"stop\":null,\"checking\":{\"done\":15,\"total\":21},\"reorganising\":false}}"
    it "fails the check of the node once the follower ended, with its reason, and says that the indexer hears the node no longer" $ \_ ->
      encode (followChecks (viaRest following) onCourse {stopped = Just "The node at http://127.0.0.1:18443 is of another chain."} tips !! 0)
        `shouldBe` "{\"type\":\"node\",\"ok\":false,\"degraded\":false,\"text\":\"The indexer no longer follows its node. The node at http://127.0.0.1:18443 is of another chain.\",\"data\":{\"rpc\":true,\"zmq\":false,\"synced\":true,\"following\":false,\"stop\":\"The node at http://127.0.0.1:18443 is of another chain.\",\"checking\":null,\"reorganising\":false}}"
    it "says that the mempool is not synced, and may lack transactions, once the follower ended" $ \_ ->
      encode (followChecks (viaRest following) onCourse {stopped = Just "The node at http://127.0.0.1:18443 is of another chain."} tips !! 2)
        `shouldBe` "{\"type\":\"mempool\",\"ok\":true,\"degraded\":false,\"text\":\"The indexer does not hear the node's new transactions: see the check of the node.\",\"data\":{\"synced\":false,\"primed\":true,\"restoring\":false,\"dirty\":true,\"known\":0,\"held\":0,\"pending\":0,\"max-pending\":10000,\"age\":100,\"max-age\":1800}}"
    it "says that the mempool is not synced, and that the answers may lack transactions, while the answers leave the node's mempool out" $ \_ ->
      encode (followChecks (viaRest following) onCourse {poolLeftOut = True} tips !! 2)
        `shouldBe` "{\"type\":\"mempool\",\"ok\":true,\"degraded\":false,\"text\":\"The answers leave the node's mempool out: the node is behind the index.\",\"data\":{\"synced\":false,\"primed\":true,\"restoring\":true,\"dirty\":false,\"known\":0,\"held\":0,\"pending\":0,\"max-pending\":10000,\"age\":100,\"max-age\":1800}}"
    it "says that the answers may lack transactions while the index stands on a chain that the node may have left" $ \_ ->
      encode (followChecks (viaRest following) onCourse {chainApart = True} tips !! 2)
        `shouldBe` "{\"type\":\"mempool\",\"ok\":true,\"degraded\":false,\"text\":\"The index stays at its best block while the node disagrees with itself, and the node's mempool may not fit it: see the check of the wallet.\",\"data\":{\"synced\":true,\"primed\":true,\"restoring\":true,\"dirty\":false,\"known\":0,\"held\":0,\"pending\":0,\"max-pending\":10000,\"age\":100,\"max-age\":1800}}"
    it "counts the transactions that wallet mode holds, in the place of those of the follower of the node, and says that the answers may lack transactions" $ \_ ->
      -- The follower of the node held none at its last read; wallet mode holds 2 now
      encode (followChecks (viaRest following) onCourse {poolHeld = Just 2} tips !! 2)
        `shouldBe` "{\"type\":\"mempool\",\"ok\":true,\"degraded\":false,\"text\":\"The indexer has the node's mempool. 2 of its transactions spend outputs that the indexer does not have, and are left out.\",\"data\":{\"synced\":true,\"primed\":true,\"restoring\":true,\"dirty\":false,\"known\":2,\"held\":2,\"pending\":0,\"max-pending\":10000,\"age\":100,\"max-age\":1800}}"
    it "says that the mempool may lack transactions in the text of a healthy report, while every check passes" $ \_ ->
      (reportOf (serviceCheckOf (viaRest following) : followChecks (viaRest following) onCourse {chainApart = True} tips)).text
        `shouldBe` "Healthy. The index has every block up to the best header of the node, at height 240. Its best block is 600 seconds old, with no limit. The index stays at its best block while the node disagrees with itself, and the node's mempool may not fit it: see the check of the wallet."
    it "says that the indexer follows no new block while the RPC of the node does not answer" $ \_ ->
      (followChecks (viaRest following {stage = NoRpc "The RPC at http://127.0.0.1:18443 cannot be reached: Connection refused."}) onCourse tips !! 0).text
        `shouldBe` "The RPC at http://127.0.0.1:18443 cannot be reached: Connection refused. Until it answers, the indexer follows no new block, and its mempool is not kept up to date."
    it "says that the indexer asks the node for its new blocks every 5 seconds while it cannot hear the notifications" $ \_ ->
      (followChecks (viaRest following {stage = NoChannel SequenceWay "tcp://127.0.0.1:28332: the node closed the connection"}) onCourse tips !! 0).text
        `shouldBe` "The sequence notifications of the node cannot be heard: tcp://127.0.0.1:28332: the node closed the connection. The indexer tries again, asks the node for its new blocks every 5 seconds meanwhile, and its mempool is not kept up to date."
    it "names the node's block files in no text, whatever the stage" $ \_ ->
      [check.text | stage <- everyStage, check <- followChecks (viaRest following {stage}) onCourse tips, "block files" `T.isInfixOf` check.text] `shouldBe` []
  describe "the time of a report, in the check service" $ do
    it "writes the second 0 as the first second of 1970" $ \_ ->
      timeAt 0 `shouldBe` "1970-01-01T00:00:00Z"
    it "writes the hour, the minute and the second of the last second of a day" $ \_ ->
      -- 86,400 seconds a day, less 1
      timeAt 86399 `shouldBe` "1970-01-01T23:59:59Z"
    it "gives a leap year its 29 February: 2000, of a century that 400 divides, and 2024" $ \_ ->
      map timeAt [951782400, 1709251199] `shouldBe` ["2000-02-29T00:00:00Z", "2024-02-29T23:59:59Z"]
    it "passes from the last second of 2026 to the first second of 2027" $ \_ ->
      map timeAt [1798761599, 1798761600] `shouldBe` ["2026-12-31T23:59:59Z", "2027-01-01T00:00:00Z"]
    it "gives 2100, a century that 400 does not divide, no 29 February" $ \_ ->
      map timeAt [4107542399, 4107542400] `shouldBe` ["2100-02-28T23:59:59Z", "2100-03-01T00:00:00Z"]
    it "writes a year past 9999 with all its digits, as haskoin-core does" $ \_ ->
      map timeAt [253402300799, 253402300800] `shouldBe` ["9999-12-31T23:59:59Z", "10000-01-01T00:00:00Z"]
    it "writes the largest time that a report can hold" $ \_ ->
      -- 2^64 - 1 seconds
      timeAt 18446744073709551615 `shouldBe` "584554051223-11-09T07:00:15Z"
  describe "the bytes of the answer, against the encoder of haskoin-core" $ do
    it "writes the bytes of haskoin-core for the report of every stage of the whole index, at 2,011 times" $ \_ ->
      [(stage, now) | stage <- everyStage, now <- manyTimes, differs (healthOf (seen following {stage}) {now} tips)] `shouldBe` []
    it "keeps the last report only while the second, the state of the node and the tips stay as they were" $ \_ -> do
      reportFrom <- keptReport
      let moments =
            [ (seen following, tips),
              (seen following, tips),
              ((seen following) {now = 1750150001}, tips),
              (seen following {held = 1}, tips),
              (seen following {stage = Starting}, tips),
              (seen following, tips {height = 241}),
              (seen following, tips {blockTime = 1750149401}),
              (seen following, tips {faster = True}),
              (seen following, tips {txTime = Just 1750149901}),
              (seen following, tips {txTime = Nothing}),
              (seen following, tips)
            ]
      reports <- mapM (uncurry reportFrom) moments
      [(report.ok, report.json) | report <- reports] `shouldBe` [(fresh.ok, encode fresh) | (moment, at) <- moments, let fresh = healthOf moment at]
    it "writes the bytes of haskoin-core for the checks that wallet mode adds, in every stage, at 2,011 times" $ \_ ->
      [ (stage, now)
      | stage <- everyStage,
        course <- [onCourse {reading = Just (14, 20)}, onCourse {stopped = Just "The node at http://127.0.0.1:18443 is of another chain."}, onCourse {poolLeftOut = True}, onCourse {chainApart = True}, onCourse {poolHeld = Just 1}],
        now <- manyTimes,
        let moment = (viaRest following {stage}) {now},
        differs (reportOf (serviceCheckOf moment : followChecks moment course tips))
      ]
        `shouldBe` []
  where
    -- The time that the check service of a report at a second writes in
    -- its data, in the bytes of the answer, or "" when it writes none
    timeAt now = C.takeWhile (/= '"') (C.drop 8 (snd (C.breakSubstring "\"time\":\"" (L.toStrict (toLazyByteString (healthJson (reportOf [serviceCheckOf (seen following) {now}])))))))
    -- Whether the answer and the encoder of haskoin-core write a report in
    -- other bytes
    differs report = toLazyByteString (healthJson report) /= encode report
    -- The times of the specs above, then 2,000 times 7,919,471 seconds
    -- apart, about 92 days, from the moment of the reports: 500 years,
    -- with every month, 2100, 2200 and 2300, which are no leap years, and
    -- 2400, which is one
    manyTimes = [0, 86399, 951782400, 1709251199, 1798761599, 1798761600, 4107542399, 4107542400, 253402300799, 253402300800, 18446744073709551615] <> take 2000 [1750150000, 1758069471 ..]
    -- The moment of the reports, 2025-06-17 08:46:40 UTC, with a state of
    -- the node: of an indexer of the whole index, on regtest unless a
    -- network is given, and of wallet mode
    seen = seenOn btcRegTest defaultHealthLimits
    seenOn network limits node = Moment {from = FromBlockFiles, limits, network, version = "0.1.0", now = 1750150000, node}
    viaRest node = Moment {from = FromRest, limits = defaultHealthLimits, network = btcRegTest, version = "0.1.0", now = 1750150000, node}
    nodeAt moment = NodeAnswers {moment = pure moment, send = withoutNode.send}
    following = NodeState {stage = Following, facts = Just NodeFacts {connections = 8, headers = 240, initial = False}, held = 0, primed = True}
    -- Block 240 came 600 seconds before the moment, and the newest
    -- transaction 100 seconds before
    tips = Tips {height = 240, blockTime = 1750149400, faster = False, txTime = Just 1750149900}
    -- The checks of a report, in their order: service, node, blocks, mempool
    nodeJson moment = encode ((healthOf moment tips).checks !! 1)
    nodeText moment = ((healthOf moment tips).checks !! 1).text
    blocksJson moment blockTips = encode ((healthOf moment blockTips).checks !! 2)
    mempoolJson moment course poolTips = encode (followChecks moment course poolTips !! 2)
    everyStage =
      [ Starting,
        NoRpc "The RPC at http://127.0.0.1:18443 cannot be reached: Connection refused.",
        NoSequence,
        NoHints ["zmqpubhashblock=tcp://127.0.0.1:28342"],
        NoChannel SequenceWay "tcp://127.0.0.1:28332: the node closed the connection",
        NoChannel HintsWay "tcp://127.0.0.1:28342: the node closed the connection",
        Expired RunByUser,
        Loading 1200 5000,
        Following
      ]

timeSpec :: SpecWith (Regtest 'BtcRegTest)
timeSpec = describe "lastBlockAtOrBefore" $ do
  -- In chain.json, block 0 has the time 1,296,688,602, block 99
  -- 1,750,061,800, block 100 1,750,062,400 and block 240 1,750,149,400
  it "gives the block whose time is the time: 1,750,062,400 is block 100" $ \regtest ->
    lastBlockAtOrBefore (confirmed regtest.layers) 1750062400 `shouldBe` Just 100
  it "gives the block before a time between two blocks" $ \regtest ->
    lastBlockAtOrBefore (confirmed regtest.layers) 1750062399 `shouldBe` Just 99
  it "gives nothing for a time before the first block" $ \regtest ->
    lastBlockAtOrBefore (confirmed regtest.layers) 1296688601 `shouldBe` Nothing
  it "gives the last block for a time after it" $ \regtest ->
    lastBlockAtOrBefore (confirmed regtest.layers) 1800000000 `shouldBe` Just 240

-- | The Base58 form of a script hash of 32 bytes on Bitcoin, which has no
-- such address: the text that Bitcoin Cash reads as
-- bchreg:pvhz0xpp... ('cashSpec'), whose version 196 is the script
-- version of regtest on both chains.
script32Spec :: SpecWith (Regtest 'BtcRegTest)
script32Spec = describe "the Base58 form of a script hash of 32 bytes on Bitcoin" $ do
  it "refuses it in a parameter, as Bitcoin Core does" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    get app "/address/balances?addresses=7aMEY4xaMX3nUduCut7HbhQRgfuCxmupjxRgnbwV5hkRUzRdNjg"
      `shouldReturn` refused "Invalid value for parameter addresses: 7aMEY4xaMX3nUduCut7HbhQRgfuCxmupjxRgnbwV5hkRUzRdNjg"
  it "answers it in the path with 404, as an address that does not parse" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    get app "/address/7aMEY4xaMX3nUduCut7HbhQRgfuCxmupjxRgnbwV5hkRUzRdNjg/transactions" `shouldReturn` notFound

-- | The coinbase of block 240 as its block file holds it, unmasked: 171
-- bytes, the size that the node gives.
coinbase240 :: L.ByteString
coinbase240 = "020000000001010000000000000000000000000000000000000000000000000000000000000000ffffffff0302f000feffffff0200f90295000000001976a91449f6432bcd4b9ea228756810bd715be31273105688ac0000000000000000266a24aa21a9ede2f61c3f71d1defd3fa999dfa36953755c690689799962b48bebd836974e8cf901200000000000000000000000000000000000000000000000000000000000000000ef000000"

-- | The coinbase of block 240 with its lock time 239 (ef000000) made 240
-- (f0000000): a transaction that no block holds.
otherTx :: L.ByteString
otherTx = L.dropEnd 8 coinbase240 <> "f0000000"

-- | The reply of haskoin-store to what it does not have.
notFound :: Reply
notFound = Reply 404 [("Content-Type", "application/json")] "{\"error\":\"not-found-or-invalid-arg\",\"message\":\"Item not found or argument invalid\"}"

-- | The routes on the index of the chain of Bitcoin Cash Node: the forms
-- of an address that a request may give, as haskoin-store reads them
-- (@textToAddr@ of haskoin-core), and the outputs that hold tokens. The
-- addresses are those of the key hash d83055c3... and of the script hash
-- of 32 bytes 2e279821..., written by an encoder of CashAddr and of
-- Base58 apart from haskoin-core, whose plain forms are those that the
-- node gives.
cashSpec :: SpecWith (Regtest 'BchRegTest)
cashSpec = describe "on the chain of Bitcoin Cash Node" $ do
  it "answers /address/balances of a CashAddr with the balance that the node's blocks give it" $ \regtest -> do
    app <- cashApp regtest
    -- 1 unspent output of 10,000 that holds tokens, from tx 2 of block
    -- 116; 3 transactions: the coinbase of block 2, 5,000,000,000, tx 1
    -- of block 111, which spends it, and tx 2 of block 116; 5,000,000,000
    -- + 10,000 = 5,000,010,000 received
    (.body) <$> get app "/address/balances?addresses=bchreg:qrvrq4wrxfaaem5nza27h6smhw4zexms8uyu0kf8jj"
      `shouldReturn` qrvrq4Balance
  it "gives the same balance, with the address written as a CashAddr with its prefix in lowercase, to the CashAddr without its prefix, in capitals, and to the Base58 address of the network" $ \regtest -> do
    app <- cashApp regtest
    mapM (fmap (.body) . get app . ("/address/balances?addresses=" <>)) ["qrvrq4wrxfaaem5nza27h6smhw4zexms8uyu0kf8jj", "BCHREG:QRVRQ4WRXFAAEM5NZA27H6SMHW4ZEXMS8UYU0KF8JJ", "n1E49s7FVZvwo5PevGqe4DaPW2URYGiDvG"]
      `shouldReturn` [qrvrq4Balance, qrvrq4Balance, qrvrq4Balance]
  it "answers /address/unspent of a script hash of 32 bytes with its 2 outputs, newest first, each with its whole script field, its plain address and its tokens" $ \regtest -> do
    app <- cashApp regtest
    -- Output 1 of tx 4 of block 118: 400 fungible tokens (fd9001); output
    -- 0 of tx 1 of block 118: a minting NFT (flags 22), no fungible token
    (.body) <$> get app "/address/unspent?addresses=bchreg:pvhz0xpp6qawrufzawcrwtkhlgqytmlwk3rvhsfvf9e0rehax4afksyj4uqal&limit=0"
      `shouldReturn` pvhzUnspent
  it "answers a token-aware address of type 2 with no unspent output, no transaction and a zero balance that names it, with status 200, as haskoin-store does" $ \regtest -> do
    app <- cashApp regtest
    mapM (get app) ["/address/unspent?addresses=bchreg:zrvrq4wrxfaaem5nza27h6smhw4zexms8urkug8pdp", "/address/bchreg:zrvrq4wrxfaaem5nza27h6smhw4zexms8urkug8pdp/transactions", "/address/balances?addresses=zrvrq4wrxfaaem5nza27h6smhw4zexms8urkug8pdp"]
      `shouldReturn` map answered ["[]", "[]", "[{\"address\":\"bchreg:zrvrq4wrxfaaem5nza27h6smhw4zexms8urkug8pdp\",\"confirmed\":0,\"unconfirmed\":0,\"utxo\":0,\"txs\":0,\"received\":0}]"]
  it "answers a token-aware address of type 3 of a script hash of 32 bytes with no unspent output and a zero balance, with status 200" $ \regtest -> do
    app <- cashApp regtest
    mapM (get app) ["/address/unspent?addresses=bchreg:rvhz0xpp6qawrufzawcrwtkhlgqytmlwk3rvhsfvf9e0rehax4afkzhw59py5", "/address/balances?addresses=bchreg:rvhz0xpp6qawrufzawcrwtkhlgqytmlwk3rvhsfvf9e0rehax4afkzhw59py5"]
      `shouldReturn` map answered ["[]", "[{\"address\":\"bchreg:rvhz0xpp6qawrufzawcrwtkhlgqytmlwk3rvhsfvf9e0rehax4afkzhw59py5\",\"confirmed\":0,\"unconfirmed\":0,\"utxo\":0,\"txs\":0,\"received\":0}]"]
  it "answers a CashAddr of type 2 with a hash of 32 bytes, and one of type 15, with a zero balance, with status 200" $ \regtest -> do
    app <- cashApp regtest
    mapM (get app) ["/address/balances?addresses=bchreg:zvhz0xpp6qawrufzawcrwtkhlgqytmlwk3rvhsfvf9e0rehax4afkt2qqa4u9", "/address/balances?addresses=bchreg:0rvrq4wrxfaaem5nza27h6smhw4zexms8uxxs3dkxd"]
      `shouldReturn` map answered ["[{\"address\":\"bchreg:zvhz0xpp6qawrufzawcrwtkhlgqytmlwk3rvhsfvf9e0rehax4afkt2qqa4u9\",\"confirmed\":0,\"unconfirmed\":0,\"utxo\":0,\"txs\":0,\"received\":0}]", "[{\"address\":\"bchreg:0rvrq4wrxfaaem5nza27h6smhw4zexms8uxxs3dkxd\",\"confirmed\":0,\"unconfirmed\":0,\"utxo\":0,\"txs\":0,\"received\":0}]"]
  it "refuses a CashAddr in mixed case, a CashAddr of mainnet, a Base58 address of mainnet, a Bech32 address and a word in a parameter, as haskoin-store does" $ \regtest -> do
    app <- cashApp regtest
    mapM (get app . ("/address/unspent?addresses=" <>)) notAddresses
      `shouldReturn` [refused ("Invalid value for parameter addresses: " <> L.fromStrict text) | text <- notAddresses]
  it "answers the same forms in the path of /address/{address}/transactions with 404, as haskoin-store does" $ \regtest -> do
    app <- cashApp regtest
    mapM (\text -> get app ("/address/" <> text <> "/transactions")) notAddresses `shouldReturn` map (const notFound) notAddresses
  describe "the Base58 form of a script hash of 32 bytes, which Bitcoin Cash Node reads and writes" $ do
    -- 7aMEY4... is the script version of regtest, 196, and the 32 bytes
    -- 2e279821..., in Base58Check by a script of Python apart from
    -- haskoin-core; bitcoin-tx -regtest of Bitcoin Cash Node 29.2.0 reads
    -- it as the script aa20 2e279821... 87, the address bchreg:pvhz0xpp...
    it "answers /address/balances with the balance of the address, which it names in CashAddr" $ \regtest -> do
      app <- cashApp regtest
      -- From chain.json: 2 unspent outputs, 10,000 + 6,000 = 16,000; 6
      -- transactions (the test of the path below); received 5,000,000,000
      -- (block 12) + 10,000 + 10,000 (block 116) + 10,000 + 6,000 (block
      -- 118) = 5,000,036,000
      (.body) <$> get app ("/address/balances?addresses=" <> legacy32)
        `shouldReturn` "[{\"address\":\"bchreg:pvhz0xpp6qawrufzawcrwtkhlgqytmlwk3rvhsfvf9e0rehax4afksyj4uqal\",\"confirmed\":16000,\"unconfirmed\":0,\"utxo\":2,\"txs\":6,\"received\":5000036000}]"
    it "answers /address/unspent with the outputs of the address, as for the CashAddr" $ \regtest -> do
      app <- cashApp regtest
      (.body) <$> get app ("/address/unspent?addresses=" <> legacy32 <> "&limit=0") `shouldReturn` pvhzUnspent
    it "answers /address/{address}/transactions in the path with the transactions of the address" $ \regtest -> do
      app <- cashApp regtest
      -- The transactions that pay or spend bchreg:pvhz0xpp... in the
      -- node's account of the chain (chain.json), newest first
      (.body) <$> get app ("/address/" <> legacy32 <> "/transactions")
        `shouldReturn` "[{\"txid\":\"74862470b072eb491edeb5cfed6b58c53458df1e240fbc541aa64e9a246a31f3\",\"block\":{\"height\":118,\"position\":6}},{\"txid\":\"3ea2cca971848a9a6e37055611bc1f9c27f55cddfdce34af5829b44a5865883b\",\"block\":{\"height\":118,\"position\":4}},{\"txid\":\"022d73ba6f9bacdabdbc23b96ed1a6746d0d2aaa15825295f81f10e491879045\",\"block\":{\"height\":118,\"position\":1}},{\"txid\":\"5978ffc3f055a296b815a9c13a7c0f140ec59c94c6858e6ef2ca8aaac947fc8a\",\"block\":{\"height\":116,\"position\":2}},{\"txid\":\"52bd6a3a4f2ab95643bb83dca68014ef94bc289530860f49532dbd71aa39248e\",\"block\":{\"height\":116,\"position\":1}},{\"txid\":\"42e3d927743c379a6ef6c3aabc79e88561f78ae3f68d40e4b8e9f99dc5ed61ba\",\"block\":{\"height\":12,\"position\":0}}]"
    it "takes the Base58 form and the CashAddr in one list as the CashAddr twice" $ \regtest -> do
      app <- cashApp regtest
      [both, twice] <- mapM (get app . ("/address/balances?addresses=" <>)) [legacy32 <> "," <> cash32, cash32 <> "," <> cash32]
      (both.status, both) `shouldBe` (200, twice)
    it "refuses the Base58 form of 31 and of 33 bytes with the script version, and of 32 bytes with the key version" $ \regtest -> do
      app <- cashApp regtest
      mapM (get app . ("/address/balances?addresses=" <>)) wrongLength32
        `shouldReturn` [refused ("Invalid value for parameter addresses: " <> L.fromStrict text) | text <- wrongLength32]
  where
    -- Both forms of the script hash of 32 bytes 2e279821...
    legacy32 = "7aMEY4xaMX3nUduCut7HbhQRgfuCxmupjxRgnbwV5hkRUzRdNjg"
    cash32 = "bchreg:pvhz0xpp6qawrufzawcrwtkhlgqytmlwk3rvhsfvf9e0rehax4afksyj4uqal"
    -- Base58Check by the same script: version 196 with the first 31 of the
    -- 32 bytes, version 196 with the 32 bytes and a byte 00, version 111
    -- with the 32 bytes; bitcoin-tx -regtest refuses each ("invalid TX
    -- output address")
    wrongLength32 = ["2VQAQofRKhLfQ2Zfx2cQhVBkChz99ZNwKLopz1DLxSYb4Qw4E5", "W2CJk8UJDZdHiysRaQakG9LPx6hRoBE9ibdxcHDUwkrf4ErT2od8", "4j7xYMorvMZY1uWFrcMMXSSbqyZAhvHPrdQY3sUHb1BTY6JWCEV"]
    cashApp regtest = serveLayersOn bchRegTest defaultLimits regtest.layers
    answered = Reply 200 [("Content-Type", "application/json")]
    pvhzUnspent = "[{\"address\":\"bchreg:pvhz0xpp6qawrufzawcrwtkhlgqytmlwk3rvhsfvf9e0rehax4afksyj4uqal\",\"block\":{\"height\":118,\"position\":4},\"txid\":\"3ea2cca971848a9a6e37055611bc1f9c27f55cddfdce34af5829b44a5865883b\",\"index\":1,\"pkscript\":\"efcffce2e27909504017a6f7a8ca4e8e038d2b31c2a028358c39307b2330334ca710fd9001aa202e279821d03ae1f122ebb0372ed7fa0045efeeb446cbc12c4972f1e6fd357a9b87\",\"value\":6000,\"token\":{\"category\":\"a74c3330237b30398c3528a0c2312b8d038e4ecaa8f7a61740500979e2e2fccf\",\"amount\":\"400\"}},{\"address\":\"bchreg:pvhz0xpp6qawrufzawcrwtkhlgqytmlwk3rvhsfvf9e0rehax4afksyj4uqal\",\"block\":{\"height\":118,\"position\":1},\"txid\":\"022d73ba6f9bacdabdbc23b96ed1a6746d0d2aaa15825295f81f10e491879045\",\"index\":0,\"pkscript\":\"efcffce2e27909504017a6f7a8ca4e8e038d2b31c2a028358c39307b2330334ca722aa202e279821d03ae1f122ebb0372ed7fa0045efeeb446cbc12c4972f1e6fd357a9b87\",\"value\":10000,\"token\":{\"category\":\"a74c3330237b30398c3528a0c2312b8d038e4ecaa8f7a61740500979e2e2fccf\",\"amount\":\"0\",\"nft\":{\"capability\":\"minting\",\"commitment\":\"\"}}}]"
    qrvrq4Balance = "[{\"address\":\"bchreg:qrvrq4wrxfaaem5nza27h6smhw4zexms8uyu0kf8jj\",\"confirmed\":10000,\"unconfirmed\":0,\"utxo\":1,\"txs\":3,\"received\":5000010000}]"
    notAddresses = ["bchreg:qrvrq4wrxfaaem5nza27h6smhw4zexms8uyu0kf8jJ", "bitcoincash:qrvrq4wrxfaaem5nza27h6smhw4zexms8u6jasgrkg", "1Li6rp2GgYVh1xv3ChsGEJN4e2sif9eSx5", "bcrt1qf8myx27dfw02y2r4dqgt6u2muvf8xyzkwzanxj", "notanaddress"]

-- | The reply of haskoin-store to a request that is wrong.
refused :: L.ByteString -> Reply
refused message = Reply 400 [("Content-Type", "application/json")] ("{\"error\":\"user-error\",\"message\":\"" <> message <> "\"}")

-- | The reply of haskoin-store to an error of its own.
serverError :: Reply
serverError = Reply 500 [("Content-Type", "application/json")] "{\"error\":\"server-error\",\"message\":\"Server error\"}"

-- | The answers of the index, but a best block that a damaged table of
-- blocks does not give.
failing :: Regtest 'BtcRegTest -> Answers 'BtcRegTest
failing regtest = (layerAnswers withoutNode regtest.layers) {bestBlock = \_ -> pure (Left (IndexDefect TableOfBlocks "/secret/folder/blocks.dat ends early"))}

-- | The routes with one turn, which a question for the best block holds
-- until the action given back is run.
heldTurn :: Regtest 'BtcRegTest -> IO (Application, IO ())
heldTurn regtest = do
  entered <- newEmptyMVar
  released <- newEmptyMVar
  let holding = (layerAnswers withoutNode regtest.layers) {bestBlock = \_ -> putMVar entered () >> takeMVar released >> pure (Left (Unreadable "released"))}
  app <- serve defaultLimits {atOnce = 1, wait = 1000} holding
  void (forkIO (void (get app "/block/best?notx=true")))
  takeMVar entered
  pure (app, putMVar released ())

-- | The heights of the blocks of a JSON list.
heights :: L.ByteString -> Maybe [Value]
heights = fieldOf "height"

-- | The count of the items of a JSON list.
items :: L.ByteString -> Maybe Int
items body =
  decode body >>= \case
    Array list -> Just (length list)
    _ -> Nothing
