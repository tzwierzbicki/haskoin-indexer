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
-- messages of haskoin-store (@Haskoin.Store.Web@).
-- @bench\/check\/store_compare.py@ compares every route with a real
-- haskoin-store.
module Haskoin.Indexer.WebSpec (spec) where

import Control.Concurrent (forkIO, newEmptyMVar, putMVar, takeMVar)
import Control.Monad (void)
import Data.Aeson (Value (..), decode)
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as L
import Data.Foldable (toList)
import Data.Text qualified as T
import Haskoin.Indexer.RegtestIndex
import Haskoin.Indexer.Layers (confirmed)
import Haskoin.Indexer.Settled.Index (Failure (..), IndexFile (..))
import Haskoin.Indexer.Follow.Node (BlocksFrom (..), NodeState (..), NodeWay (..), RunBy (..), Stage (..))
import Haskoin.Indexer.Node.Rpc (NodeFacts (..))
import Haskoin.Indexer.Web.Answers (Answers (..), NodeAnswers (..), Publication (..), lastBlockAtOrBefore, layerAnswers)
import Haskoin.Indexer.Web.Health (HealthLimits (..), Tips (..), beforeFollowing, defaultHealthLimits, healthOf)
import Haskoin.Indexer.Web.Limits (WebLimits (..), defaultLimits)
import Haskoin.Indexer.WebCalls
import Haskoin.Network.Constants (bchRegTest, btcRegTest)
import Haskoin.Store.Data (BlockHealth (..), CountHealth (..), HealthCheck (..), Healthy (..), MaxHealth (..), MempoolHealth (..), MempoolSync (..), TimeHealth (..), healthText)
import Network.Wai (Application)
import Test.Hspec

spec :: Spec
spec = do
  aroundAll withRegtestIndex $ do
    answerSpec
    listSpec
    errorSpec
    boundSpec
    formSpec
    publishSpec
    serverSpec
    healthSpec
    timeSpec
  aroundAll withCashRegtestIndex cashSpec

answerSpec :: SpecWith Regtest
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

listSpec :: SpecWith Regtest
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
  it "gives the most items of the bounds for a limit of 2^32, which haskoin-store cuts to 0 and takes for no limit" $ \regtest -> do
    app <- serveLayers defaultLimits {maxItems = 3} regtest.layers
    items . (.body) <$> get app "/address/mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx/transactions?limit=4294967296" `shouldReturn` Just 3

errorSpec :: SpecWith Regtest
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
  it "names the parameters of the first route passed over, so that /block/heights names heights too, as haskoin-store does" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    get app "/block/heights?heights=1&foo=2" `shouldReturn` refused "Unknown parameter: heights, foo"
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
  it "refuses an offset of 2^32, which haskoin-store cuts to 0" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    get app "/address/unspent?addresses=mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx&offset=4294967296" `shouldReturn` refused "offset exceeded: 4294967296 > 50000"
  it "gives no block for a height of 2^32, which haskoin-store cuts to 0" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    (.body) <$> get app "/block/heights?heights=4294967296&notx=true" `shouldReturn` "[]"

boundSpec :: SpecWith Regtest
boundSpec = describe "bounds" $ do
  it "refuses more addresses than the bound of items" $ \regtest -> do
    app <- serveLayers defaultLimits {maxItems = 2} regtest.layers
    get app "/address/balances?addresses=mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx,mnG2dfiJg7X23GFk2fLuwY6DN9wpijnB3X,mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx"
      `shouldReturn` refused "Too many values for parameter addresses: 3 > 2"
  it "refuses more ids of transactions than the bound of full items" $ \regtest -> do
    app <- serveLayers defaultLimits {maxFullItems = 1} regtest.layers
    get app "/transactions/raw?txids=61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0,61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0"
      `shouldReturn` refused "Too many values for parameter txids: 2 > 1"
  it "bounds the heights of blocks with the ids of their transactions as full items" $ \regtest -> do
    app <- serveLayers defaultLimits {maxFullItems = 1} regtest.layers
    get app "/block/heights?heights=1,2" `shouldReturn` refused "Too many values for parameter heights: 2 > 1"
  it "bounds the heights of blocks without the ids of their transactions as items" $ \regtest -> do
    app <- serveLayers defaultLimits {maxFullItems = 1} regtest.layers
    heights . (.body) <$> get app "/block/heights?heights=1,2&notx=true" `shouldReturn` Just [Number 1, Number 2]
  it "refuses with 413 a form longer than 80 bytes for each item that a request may name" $ \regtest -> do
    app <- serveLayers defaultLimits {maxItems = 2} regtest.layers
    -- 80 bytes × 2 items = 160 bytes at most; this form has 10 + 151 = 161
    post app "/address/balances" "application/x-www-form-urlencoded" ("addresses=" <> L.replicate 151 0x61)
      `shouldReturn` Reply 413 [("Content-Type", "application/json")] "{\"error\":\"request-too-large\",\"message\":\"Request body too large\"}"

formSpec :: SpecWith Regtest
formSpec = describe "forms and methods" $ do
  it "reads the parameters of a form in the body of a POST as those of the query" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    (.body) <$> post app "/address/balances" "application/x-www-form-urlencoded" "addresses=mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx"
      `shouldReturn` "[{\"address\":\"mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx\",\"confirmed\":5999989223,\"unconfirmed\":0,\"utxo\":4,\"txs\":260,\"received\":8549861723}]"
  it "reads no form whose type names a character set, as haskoin-store" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    post app "/address/balances" "application/x-www-form-urlencoded; charset=utf-8" "addresses=mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx"
      `shouldReturn` refused "Missing parameter addresses"
  it "answers HEAD as GET" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    (.status) <$> call app "HEAD" "/block/best" [] "" `shouldReturn` 200

publishSpec :: SpecWith Regtest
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
  it "answers a transaction that the node refused with a user error that gives the node's reason, as haskoin-store does" $ \regtest -> do
    app <- serve defaultLimits (layerAnswers withoutNode {send = \_ -> pure (Refused "bad-txns-inputs-missingorspent")} regtest.layers)
    post app "/transactions" "text/plain" otherTx `shouldReturn` refused "A node refused the transaction: bad-txns-inputs-missingorspent"
  it "does not hand the node a transaction that a block holds" $ \regtest -> do
    app <- serve defaultLimits (layerAnswers withoutNode {send = \_ -> pure (Refused "handed over")} regtest.layers)
    (.status) <$> post app "/transactions" "text/plain" coinbase240 `shouldReturn` 200

serverSpec :: SpecWith Regtest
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

healthSpec :: SpecWith Regtest
healthSpec = describe "health" $ do
  it "answers /health with 503 and a time to come back, as haskoin-store does when it is not well" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    (\reply -> (reply.status, header "Retry-After" reply)) <$> get app "/health" `shouldReturn` (503, Just "5")
  it "reports the node's best header and peers, the best block, and the ages of the last block and transaction, while it follows the node" $ \_ ->
    -- 1,750,150,000 - 1,750,149,400 = 600 seconds since the block, and
    -- 1,750,150,000 - 1,750,149,900 = 100 since the transaction
    healthOf FromBlockFiles defaultHealthLimits btcRegTest "0.1.0" 1750150000 following tips
      `shouldBe` HealthCheck
        { blocks = BlockHealth {headers = 241, blocks = 240, max = 3},
          lastBlock = TimeHealth {age = 600, max = 14400},
          lastTx = TimeHealth {age = 100, max = 1800},
          pendingTxs = MaxHealth {count = 0, max = 10000},
          peers = CountHealth {count = 8, min = 1},
          network = "btcreg",
          version = "0.1.0",
          time = 1750150000,
          redis = Nothing,
          database = Nothing,
          mempool = Just MempoolHealth {sources = 1, dirty = False, known = 0, held = 0, sync = MempoolSynced},
          warnings = []
        }
  it "is well while it follows a node with a peer, and its last block is new" $ \_ ->
    isOK (healthOf FromBlockFiles defaultHealthLimits btcRegTest "0.1.0" 1750150000 following tips) `shouldBe` True
  it "takes the age of the best block for the last transaction when the mempool is empty" $ \_ ->
    -- 1,750,150,000 - 1,750,149,400 = 600
    (healthOf FromBlockFiles defaultHealthLimits btcRegTest "0.1.0" 1750150000 following tips {txTime = Nothing}).lastTx `shouldBe` TimeHealth {age = 600, max = 1800}
  it "counts the transactions left to read as waiting, and no peer, while the mempool is read" $ \_ -> do
    -- 5,000 - 1,200 = 3,800 left
    let health = healthOf FromBlockFiles defaultHealthLimits btcRegTest "0.1.0" 1750150000 following {stage = Loading 1200 5000} tips
    (health.pendingTxs, health.peers, health.mempool, health.warnings)
      `shouldBe` ( MaxHealth {count = 3800, max = 10000},
                   CountHealth {count = 0, min = 1},
                   Just MempoolHealth {sources = 0, dirty = True, known = 3800, held = 0, sync = MempoolSyncing},
                   ["The indexer is reading the node's mempool: 1200 of 5000 transactions"]
                 )
  it "is not well while the mempool is read" $ \_ ->
    isOK (healthOf FromBlockFiles defaultHealthLimits btcRegTest "0.1.0" 1750150000 following {stage = Loading 1200 5000} tips) `shouldBe` False
  it "gives in wallet mode the node's 8 peers while the mempool is read, and says that it is read, and is well" $ \_ -> do
    let health = walletReport following {stage = Loading 1200 5000}
    (health.peers, (.sync) <$> health.mempool, health.warnings, isOK health)
      `shouldBe` (CountHealth {count = 8, min = 1}, Just MempoolSyncing, ["The indexer is reading the node's mempool: 1200 of 5000 transactions"], True)
  it "gives in wallet mode the node's 8 peers while it reads the node's blocks before the node's messages, says that the mempool is read, and does not say that it has not reached the node" $ \_ -> do
    let health = walletReport following {stage = Starting}
    (health.peers, health.mempool, health.warnings)
      `shouldBe` (CountHealth {count = 8, min = 1}, Just MempoolHealth {sources = 0, dirty = True, known = 0, held = 0, sync = MempoolSyncing}, [])
  it "gives in wallet mode no peer, and says that it has not reached the node, while the node has not answered" $ \_ -> do
    let health = walletReport following {stage = Starting, facts = Nothing}
    (health.peers, (.sync) <$> health.mempool, health.warnings)
      `shouldBe` (CountHealth {count = 0, min = 1}, Just MempoolUnknown, ["The indexer has not reached its node yet"])
  it "says in wallet mode that the indexer follows no new block while the RPC of the node does not answer" $ \_ ->
    (walletReport following {stage = NoRpc "The RPC at http://127.0.0.1:18443 cannot be reached: Connection refused."}).warnings
      `shouldBe` ["The RPC at http://127.0.0.1:18443 cannot be reached: Connection refused. Until it answers, the indexer follows no new block, and its mempool is not kept up to date"]
  it "says in wallet mode that the indexer asks the node for its new blocks every 5 seconds while it cannot hear the notifications" $ \_ ->
    (walletReport following {stage = NoChannel SequenceWay "tcp://127.0.0.1:28332: the node closed the connection"}).warnings
      `shouldBe` ["The sequence notifications of the node cannot be heard: tcp://127.0.0.1:28332: the node closed the connection. The indexer tries again, asks the node for its new blocks every 5 seconds meanwhile, and its mempool is not kept up to date"]
  it "names the node's block files in no warning of wallet mode, whatever the stage" $ \_ ->
    [warning | stage <- everyStage, warning <- (walletReport following {stage}).warnings, "block files" `T.isInfixOf` warning] `shouldBe` []
  it "says what the node lacks, with no peer, when the node publishes no sequence notifications" $ \_ -> do
    let health = healthOf FromBlockFiles defaultHealthLimits btcRegTest "0.1.0" 1750150000 following {stage = NoSequence} tips
    (health.peers.count, (.sync) <$> health.mempool, health.warnings)
      `shouldBe` ( 0,
                   Just MempoolUnknown,
                   ["The node publishes no ZeroMQ sequence notifications, which bring the indexer its mempool and its new blocks: add the line zmqpubsequence=tcp://127.0.0.1:28332 to the node's bitcoin.conf, and start the node again. If the line is there, the node could not open its address because another program holds the port: give the line another port, or stop that program, and start the node again. Until then the indexer follows the node's block files every 5 seconds, and has no mempool"]
                 )
  it "says which lines the node lacks, with no peer, when a node of Bitcoin Cash does not publish hashtx and hashblock on one address" $ \_ -> do
    let health = healthOf FromBlockFiles defaultHealthLimits btcRegTest "0.1.0" 1750150000 following {stage = NoHints ["zmqpubhashtx=tcp://127.0.0.1:28342", "zmqpubhashblock=tcp://127.0.0.1:28342"]} tips
    (health.peers.count, (.sync) <$> health.mempool, health.warnings)
      `shouldBe` ( 0,
                   Just MempoolUnknown,
                   ["The node does not publish the ZeroMQ notifications hashtx and hashblock on one address, which bring the indexer its new transactions and blocks: set the lines zmqpubhashtx=tcp://127.0.0.1:28342 and zmqpubhashblock=tcp://127.0.0.1:28342 in the node's bitcoin.conf, and start the node again. Until then the indexer follows the node's block files every 5 seconds, and compares its mempool with the node's every 30 seconds"]
                 )
  it "is not well, and says why, when the node is past its date of expiry and refuses every call" $ \_ -> do
    let health = healthOf FromBlockFiles defaultHealthLimits btcRegTest "0.1.0" 1750150000 following {stage = Expired RunByUser} tips
    (isOK health, health.warnings)
      `shouldBe` (False, ["The node refuses every call of the indexer: its release of Bitcoin Cash Node is past its date of expiry. Update the node. Until the node answers again, the indexer follows no new block or transaction, and answers from those that it saw last"])
  it "tells to give a newer bitcoind or to update the indexer when the node that the indexer runs is past its date of expiry" $ \_ ->
    (healthOf FromBlockFiles defaultHealthLimits btcRegTest "0.1.0" 1750150000 following {stage = Expired RunByIndexer} tips).warnings
      `shouldBe` ["The node refuses every call of the indexer: its release of Bitcoin Cash Node is past its date of expiry. Give the indexer the bitcoind of a newer release with --bitcoind PATH, or update the indexer, whose newer releases download a newer Bitcoin Cash Node. Until the node answers again, the indexer follows no new block or transaction, and answers from those that it saw last"]
  it "says that it has not reached its node yet, before it tried" $ \_ ->
    (healthOf FromBlockFiles defaultHealthLimits btcRegTest "0.1.0" 1750150000 following {stage = Starting} tips).warnings
      `shouldBe` ["The indexer has not reached its node yet"]
  it "says why the RPC of the node does not answer, and what the indexer does meanwhile" $ \_ ->
    (healthOf FromBlockFiles defaultHealthLimits btcRegTest "0.1.0" 1750150000 following {stage = NoRpc "The RPC at http://127.0.0.1:18443 cannot be reached: Connection refused."} tips).warnings
      `shouldBe` ["The RPC at http://127.0.0.1:18443 cannot be reached: Connection refused. Until it answers, the indexer follows the node's block files every 5 seconds, and its mempool is not kept up to date"]
  it "says why the sequence notifications of a node of Bitcoin cannot be heard" $ \_ ->
    (healthOf FromBlockFiles defaultHealthLimits btcRegTest "0.1.0" 1750150000 following {stage = NoChannel SequenceWay "tcp://127.0.0.1:28332: the node closed the connection"} tips).warnings
      `shouldBe` ["The sequence notifications of the node cannot be heard: tcp://127.0.0.1:28332: the node closed the connection. The indexer tries again, follows the node's block files every 5 seconds meanwhile, and its mempool is not kept up to date"]
  it "says why the hashtx and hashblock notifications of a node of Bitcoin Cash cannot be heard" $ \_ ->
    (healthOf FromBlockFiles defaultHealthLimits btcRegTest "0.1.0" 1750150000 following {stage = NoChannel HintsWay "tcp://127.0.0.1:28342: the node closed the connection"} tips).warnings
      `shouldBe` ["The hashtx and hashblock notifications of the node cannot be heard: tcp://127.0.0.1:28342: the node closed the connection. The indexer tries again, follows the node's block files every 5 seconds meanwhile, and compares its mempool with the node's every 30 seconds"]
  it "ends its text with one period and not two, whatever the stage" $ \_ ->
    -- Starting, NoRpc, NoSequence, NoHints, the two NoChannel, Expired,
    -- Loading and Following
    [(T.takeEnd 1 text, ".." `T.isSuffixOf` text) | stage <- everyStage, let text = healthText (healthOf FromBlockFiles defaultHealthLimits btcRegTest "0.1.0" 1750150000 following {stage} tips)]
      `shouldBe` [(".", False), (".", False), (".", False), (".", False), (".", False), (".", False), (".", False), (".", False), (".", False)]
  it "takes the best block as the best header when the node did not answer" $ \_ ->
    (healthOf FromBlockFiles defaultHealthLimits btcRegTest "0.1.0" 1750150000 following {facts = Nothing} tips).blocks `shouldBe` BlockHealth {headers = 240, blocks = 240, max = 3}
  it "takes the best block as the best header when the node gave a lower header before that block came" $ \_ ->
    (healthOf FromBlockFiles defaultHealthLimits btcRegTest "0.1.0" 1750150000 following {facts = Just NodeFacts {connections = 8, headers = 238, initial = False}} tips).blocks
      `shouldBe` BlockHealth {headers = 240, blocks = 240, max = 3}
  it "warns when the node did not answer the last time that it was asked for its peers" $ \_ ->
    (healthOf FromBlockFiles defaultHealthLimits btcRegTest "0.1.0" 1750150000 following {facts = Nothing} tips).warnings
      `shouldBe` ["The RPC of the node did not answer the last time that the indexer asked for its peers"]
  it "is not well when the last block is older than the bound of the options" $ \_ ->
    -- 600 seconds since block 240, above a bound of 599
    isOK (healthOf FromBlockFiles defaultHealthLimits {blockTimeout = 599} btcRegTest "0.1.0" 1750150000 following tips) `shouldBe` False
  it "counts the transactions held, which spend outputs found nowhere" $ \_ ->
    ((.held) <$> (healthOf FromBlockFiles defaultHealthLimits btcRegTest "0.1.0" 1750150000 NodeState {stage = Following, facts = Just NodeFacts {connections = 8, headers = 241, initial = False}, held = 2} tips).mempool) `shouldBe` Just 2
  where
    following = NodeState {stage = Following, facts = Just NodeFacts {connections = 8, headers = 241, initial = False}, held = 0}
    tips = Tips {height = 240, blockTime = 1750149400, txTime = Just 1750149900}
    -- The report of wallet mode, with a state of the node
    walletReport :: NodeState -> HealthCheck
    walletReport state = beforeFollowing state (healthOf FromRest defaultHealthLimits btcRegTest "0.1.0" 1750150000 state tips)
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

timeSpec :: SpecWith Regtest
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
cashSpec :: SpecWith Regtest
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
      `shouldReturn` "[{\"address\":\"bchreg:pvhz0xpp6qawrufzawcrwtkhlgqytmlwk3rvhsfvf9e0rehax4afksyj4uqal\",\"block\":{\"height\":118,\"position\":4},\"txid\":\"3ea2cca971848a9a6e37055611bc1f9c27f55cddfdce34af5829b44a5865883b\",\"index\":1,\"pkscript\":\"efcffce2e27909504017a6f7a8ca4e8e038d2b31c2a028358c39307b2330334ca710fd9001aa202e279821d03ae1f122ebb0372ed7fa0045efeeb446cbc12c4972f1e6fd357a9b87\",\"value\":6000,\"token\":{\"category\":\"a74c3330237b30398c3528a0c2312b8d038e4ecaa8f7a61740500979e2e2fccf\",\"amount\":\"400\"}},{\"address\":\"bchreg:pvhz0xpp6qawrufzawcrwtkhlgqytmlwk3rvhsfvf9e0rehax4afksyj4uqal\",\"block\":{\"height\":118,\"position\":1},\"txid\":\"022d73ba6f9bacdabdbc23b96ed1a6746d0d2aaa15825295f81f10e491879045\",\"index\":0,\"pkscript\":\"efcffce2e27909504017a6f7a8ca4e8e038d2b31c2a028358c39307b2330334ca722aa202e279821d03ae1f122ebb0372ed7fa0045efeeb446cbc12c4972f1e6fd357a9b87\",\"value\":10000,\"token\":{\"category\":\"a74c3330237b30398c3528a0c2312b8d038e4ecaa8f7a61740500979e2e2fccf\",\"amount\":\"0\",\"nft\":{\"capability\":\"minting\",\"commitment\":\"\"}}}]"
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
  where
    cashApp regtest = serveLayersOn bchRegTest defaultLimits regtest.layers
    answered = Reply 200 [("Content-Type", "application/json")]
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
failing :: Regtest -> Answers
failing regtest = (layerAnswers withoutNode regtest.layers) {bestBlock = \_ -> pure (Left (IndexDefect TableOfBlocks "/secret/folder/blocks.dat ends early"))}

-- | The routes with one turn, which a question for the best block holds
-- until the action given back is run.
heldTurn :: Regtest -> IO (Application, IO ())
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
heights body = decode body >>= \case
  Array blocks -> traverse (\case Object block -> KeyMap.lookup "height" block; _ -> Nothing) (toList blocks)
  _ -> Nothing

-- | The count of the items of a JSON list.
items :: L.ByteString -> Maybe Int
items body = decode body >>= \case
  Array list -> Just (length list)
  _ -> Nothing
