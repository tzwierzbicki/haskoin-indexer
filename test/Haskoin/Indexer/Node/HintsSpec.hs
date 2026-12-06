{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The notifications @hashtx@ and @hashblock@ of Bitcoin Cash Node, read
-- as hints: the messages are those that a regtest node published in each
-- case of @test\/data\/bch-notify\/README.md@, whose table gives the
-- counters of each step.
module Haskoin.Indexer.Node.HintsSpec (spec) where

import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text.Encoding (encodeUtf8)
import Data.Word (Word32)
import Haskoin.Block.Common (BlockHash)
import Haskoin.Indexer.Hex (blockHash, hex, txHash)
import Haskoin.Indexer.Node.Hints
import Haskoin.Indexer.Node.Zmq (ZmqMessage (..))
import Haskoin.Indexer.SequenceData (Recorded (..), loadRecordedIn)
import Haskoin.Transaction.Common (TxHash)
import Test.Hspec

spec :: Spec
spec = do
  hintSpec
  recordingSpec
  addressSpec

hintSpec :: Spec
hintSpec = describe "the hint of a message" $ do
  it "reads a hashtx as the transaction of its id" $
    -- hashtx 102: t1
    decodeHint ZmqMessage {topic = "hashtx", body = hex "0af1038885c68e0021e4e3e61e25ad023e974050ae086b99b3e3fac1565587a9", counter = 102}
      `shouldBe` Right (TxHint (txHash "0af1038885c68e0021e4e3e61e25ad023e974050ae086b99b3e3fac1565587a9"))
  it "reads a hashblock as the best block of its hash" $
    -- hashblock 101: b1
    decodeHint ZmqMessage {topic = "hashblock", body = hex "0f7ea50a6b7994e6b54395d93be0f4dda0b60107e8cda0584657322ac74f07ae", counter = 101}
      `shouldBe` Right (BlockHint (blockHash "0f7ea50a6b7994e6b54395d93be0f4dda0b60107e8cda0584657322ac74f07ae"))
  it "refuses a body that is not a hash of 32 bytes" $
    decodeHint ZmqMessage {topic = "hashtx", body = hex "0af1", counter = 102}
      `shouldBe` Left "a message \"hashtx\" of 2 bytes, which is not one of hashtx or hashblock"
  it "refuses another topic" $
    decodeHint ZmqMessage {topic = "rawtx", body = hex "0af1038885c68e0021e4e3e61e25ad023e974050ae086b99b3e3fac1565587a9", counter = 102}
      `shouldBe` Left "a message \"rawtx\" of 32 bytes, which is not one of hashtx or hashblock"

recordingSpec :: Spec
recordingSpec = describe "the hints of the recording of a regtest node" $
  beforeAll (map messageOf <$> loadRecordedIn "test/data/bch-notify") $ do
    it "name a transaction that enters the mempool, and no block" $ \recorded ->
      -- hashtx 102: t1
      hintsAt recorded [("hashtx", 102, 102)]
        `shouldBe` Hints {lost = False, best = Nothing, txids = [t1]}
    it "name the transactions of a block that the node connects, the coinbase first, and then the block as the best one" $ \recorded ->
      -- hashtx 105 to 108 and hashblock 101: b1 confirms t1, c1 and child
      hintsAt recorded [("hashtx", 105, 108), ("hashblock", 101, 101)]
        `shouldBe` Hints {lost = False, best = Just b1, txids = [coinbaseB1, t1, child, c1]}
    it "name the transactions of a block that conflicts with the mempool, and nothing of those that it removes" $ \recorded ->
      -- hashtx 111, 112 and hashblock 102: block by holds y, and x and
      -- its child leave the mempool
      hintsAt recorded [("hashtx", 111, 112), ("hashblock", 102, 102)]
        `shouldBe` Hints {lost = False, best = Just by, txids = [coinbaseBy, y]}
    it "name, at a reorganisation, the block that left, the mempool again, the new blocks, and only the last one as the best" $ \recorded ->
      -- hashtx 116 to 120 and hashblock 104: n1 and n2 replace b3; t3
      -- twice, for the block that leaves and as it returns to the mempool
      hintsAt recorded [("hashtx", 116, 120), ("hashblock", 104, 104)]
        `shouldBe` Hints {lost = False, best = Just n2, txids = [coinbaseB3, t3, t3, coinbaseN1, coinbaseN2]}
    it "name, over the whole recording, 30 transactions and n2 as the last best block, and nothing for a block stored alone, a refused transaction or an expiry" $ \recorded -> do
      -- hashtx 102 to 131 and hashblock 101 to 106: n1 alone, y refused
      -- and the expiry of t3 and t4 have no message
      let hints = snd (hintsOf Map.empty (subscribed recorded))
      (length hints.txids, hints.best) `shouldBe` (30, Just n2)
    it "say that no message was lost over the whole recording, each topic with its own counter" $ \recorded ->
      (snd (hintsOf Map.empty (subscribed recorded))).lost `shouldBe` False
    it "say that messages were lost when the counter of a topic skips one" $ \recorded ->
      -- hashtx 109 and 111, without 110
      (hintsAt recorded [("hashtx", 109, 109), ("hashtx", 111, 111)]).lost `shouldBe` True
    it "say that a message was lost when one cannot be read, since what it named is unknown" $ \_ ->
      (snd (hintsOf Map.empty [ZmqMessage {topic = "hashtx", body = hex "0af1", counter = 102}])).lost `shouldBe` True
    it "take the first message of each topic after a connection as no loss, whatever its counter" $ \recorded ->
      -- The subscription of the recording came after hashtx 101 and
      -- hashblock 100
      (hintsAt recorded [("hashtx", 102, 104)]).lost `shouldBe` False
    it "go on from the counters of the messages before" $ \recorded ->
      -- hashtx 113 after hashtx 112, and hashblock 103 after 102
      (snd (hintsOf (Map.fromList [("hashtx", 112), ("hashblock", 102)]) (messagesAt recorded [("hashtx", 113, 115), ("hashblock", 103, 103)]))).lost
        `shouldBe` False
    it "give the counter of the last message of each topic" $ \recorded ->
      fst (hintsOf Map.empty (messagesAt recorded [("hashtx", 113, 115), ("hashblock", 103, 103)]))
        `shouldBe` Map.fromList [("hashtx", 115), ("hashblock", 103)]
    it "make the follower look at a transaction that entered the mempool" $ \recorded ->
      -- hashtx 102: t1
      heedOf (const False) (hintsAt recorded [("hashtx", 102, 102)]) `shouldBe` LookAt [t1]
    it "make the follower follow first a block that the node names as its best and the layers do not hold" $ \recorded ->
      -- hashtx 105 to 108 and hashblock 101: b1
      heedOf (const False) (hintsAt recorded [("hashtx", 105, 108), ("hashblock", 101, 101)]) `shouldBe` FollowFirst b1
    it "make the follower look at the transactions named with a block that the layers hold already" $ \recorded ->
      heedOf (== b1) (hintsAt recorded [("hashtx", 105, 108), ("hashblock", 101, 101)])
        `shouldBe` LookAt [coinbaseB1, t1, child, c1]
    it "make the follower compare its whole mempool when a message was lost, whatever block they name" $ \recorded ->
      -- hashtx 109 and 111 without 110, then hashblock 102: by
      heedOf (const False) (hintsAt recorded [("hashtx", 109, 109), ("hashtx", 111, 111), ("hashblock", 102, 102)])
        `shouldBe` CompareAfterLoss
  where
    messageOf recorded = ZmqMessage {topic = encodeUtf8 recorded.topic, body = hex recorded.body, counter = recorded.counter}
    hintsAt recorded = snd . hintsOf Map.empty . messagesAt recorded
    -- The messages that the indexer subscribes to
    subscribed recorded = [message | message <- recorded, message.topic `elem` hintTopics]

-- | The messages of the recording whose topic and counter are in one of
-- the ranges, in the order in which they came.
messagesAt :: [ZmqMessage] -> [(Text, Word32, Word32)] -> [ZmqMessage]
messagesAt recorded ranges = [message | message <- recorded, any (\(topic, from, to) -> message.topic == encodeUtf8 topic && message.counter >= from && message.counter <= to) ranges]

addressSpec :: Spec
addressSpec = describe "where the node publishes its hints" $ do
  it "is the address of both, when the node publishes them on one" $
    -- The notifications of the recording, every topic on one address
    hintsAddress [("pubhashblock", "tcp://127.0.0.1:33609"), ("pubhashds", "tcp://127.0.0.1:33609"), ("pubhashtx", "tcp://127.0.0.1:33609")]
      `shouldBe` Right "tcp://127.0.0.1:33609"
  it "is the address that both share, when one of them is published on two" $
    hintsAddress [("pubhashtx", "tcp://127.0.0.1:28400"), ("pubhashtx", "tcp://127.0.0.1:28401"), ("pubhashblock", "tcp://127.0.0.1:28401")]
      `shouldBe` Right "tcp://127.0.0.1:28401"
  it "asks for hashblock on the address of hashtx, when the node publishes hashtx alone" $
    hintsAddress [("pubhashtx", "tcp://127.0.0.1:28400")] `shouldBe` Left ["zmqpubhashblock=tcp://127.0.0.1:28400"]
  it "asks for hashtx on the address of hashblock, when the node publishes hashblock alone" $
    hintsAddress [("pubhashblock", "tcp://127.0.0.1:28400"), ("pubrawtx", "tcp://127.0.0.1:28401")] `shouldBe` Left ["zmqpubhashtx=tcp://127.0.0.1:28400"]
  it "asks for hashblock on the address of hashtx, when the node publishes them on two addresses" $
    hintsAddress [("pubhashtx", "tcp://127.0.0.1:28400"), ("pubhashblock", "tcp://127.0.0.1:28401")] `shouldBe` Left ["zmqpubhashblock=tcp://127.0.0.1:28400"]
  it "asks for both on port 28342, when the node publishes neither" $
    hintsAddress [] `shouldBe` Left ["zmqpubhashtx=tcp://127.0.0.1:28342", "zmqpubhashblock=tcp://127.0.0.1:28342"]

-- The ids of the recording (test/data/bch-notify/steps.jsonl)
t1, c1, child, coinbaseB1, y, coinbaseBy, t3, coinbaseB3, coinbaseN1, coinbaseN2 :: TxHash
t1 = txHash "0af1038885c68e0021e4e3e61e25ad023e974050ae086b99b3e3fac1565587a9"
c1 = txHash "884549c3f25f37a72234d31583afe2f044e5c2fa75d6d8c0060bd367dbb621a9"
child = txHash "3e180ef8c206c4e573bd37581cd35d8058b329013938255a280be8bc9576984a"
coinbaseB1 = txHash "e9600bbe1a1c472642644f8e5ed547d5d8b7a88ed2fab54f3d9d81a75cd5d270"
y = txHash "2f078a52d7ea1c7027c6e6716259214876b5de51c066036842f8f5d40ef10eee"
coinbaseBy = txHash "881e220dac1cf14ea3329d611064ea7c56ff3554b8c700f40baef2273b1dab58"
t3 = txHash "8d850c1e26b3da1b27606bb7a108cc03b9abec599aec620b737f95b6899eda52"
coinbaseB3 = txHash "446c17342c763578f06a42179a6f3bf0569379fc34e7040ea8faed0e9c8bf33f"
coinbaseN1 = txHash "13954320bb93b538999094deb5d259d2d9601c2a0ebc7ef74956c8fb1fe5ea78"
coinbaseN2 = txHash "a01016c39858e7e2bb852b3a37a08839935e114eb3075f5e235730cf6523dc9c"

b1, by, n2 :: BlockHash
b1 = blockHash "0f7ea50a6b7994e6b54395d93be0f4dda0b60107e8cda0584657322ac74f07ae"
by = blockHash "2575201be57d65ecbfd6c87fd1bdbff935f11e6baffd343768bdb0ad02cf1de9"
n2 = blockHash "7d3781995105e137702d8521c8bcb0c6e3da12a812079a2d90f57c35f21de6ed"
