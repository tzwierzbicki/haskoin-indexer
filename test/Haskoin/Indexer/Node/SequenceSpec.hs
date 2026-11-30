{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The messages of the channel @sequence@, read: the bodies are those
-- that a regtest node published (@test\/data\/sequence\/README.md@).
module Haskoin.Indexer.Node.SequenceSpec (spec) where

import Data.Either (rights)
import Haskoin.Indexer.Hex (blockHash, hex, txHash)
import Haskoin.Indexer.Node.Sequence
import Haskoin.Indexer.SequenceData (Recorded (..), loadRecorded)
import Test.Hspec

spec :: Spec
spec = do
  changeSpec
  meaningSpec
  recordingSpec

changeSpec :: Spec
changeSpec = describe "the change of a message" $ do
  it "reads a C as the block of its hash that joined the chain" $
    -- Counter 105: the block of step 3
    decodeChange (hex "4406f9f7e36a2e73a288fc9f911c098b218ad8d218eb8dae5359eec3b5edfdfd43")
      `shouldBe` Right (Connected (blockHash "4406f9f7e36a2e73a288fc9f911c098b218ad8d218eb8dae5359eec3b5edfdfd"))
  it "reads a D as the block of its hash that left the chain" $
    -- Counter 115: invalidateblock b3
    decodeChange (hex "44b019f2ccb7a68c8c5221550d161e7936735ba805dd2b1d453bf14c24f2fca844")
      `shouldBe` Right (Disconnected (blockHash "44b019f2ccb7a68c8c5221550d161e7936735ba805dd2b1d453bf14c24f2fca8"))
  it "reads an A as the transaction of its hash that came, with its sequence" $
    -- Counter 102: t1, the first change of the mempool
    decodeChange (hex "3794f1da98497324ee279ef6330cf1fff15ae1d05f9e5bc0a7222012cabeea75410100000000000000")
      `shouldBe` Right (Added (txHash "3794f1da98497324ee279ef6330cf1fff15ae1d05f9e5bc0a7222012cabeea75") 1)
  it "reads an R as the transaction of its hash that left, with its sequence" $
    -- Counter 107: r1, which its replacement removed
    decodeChange (hex "672eca69205853aebad1d39e1719a251524a47e2560b12c13c6947f989b6fb17520800000000000000")
      `shouldBe` Right (Removed (txHash "672eca69205853aebad1d39e1719a251524a47e2560b12c13c6947f989b6fb17") 8)
  it "reads the sequence least significant byte first" $
    -- 0x0102 = 258
    decodeChange (hex "3794f1da98497324ee279ef6330cf1fff15ae1d05f9e5bc0a7222012cabeea75410201000000000000")
      `shouldBe` Right (Added (txHash "3794f1da98497324ee279ef6330cf1fff15ae1d05f9e5bc0a7222012cabeea75") 258)
  it "refuses a body of another size" $
    decodeChange (hex "4406f9f7e36a2e73a288fc9f911c098b218ad8d218eb8dae5359eec3b5edfdfd4300")
      `shouldBe` Left "a message of 34 bytes that is not one of the channel sequence"
  it "refuses a letter that the channel does not send" $
    decodeChange (hex "3794f1da98497324ee279ef6330cf1fff15ae1d05f9e5bc0a7222012cabeea75580100000000000000")
      `shouldBe` Left "a message of 41 bytes that is not one of the channel sequence"

meaningSpec :: Spec
meaningSpec = describe "what a message means" $ do
  it "is a change to make when its counter follows the one before" $
    meaningOf 0 (Just 104) 105 connected `shouldBe` Apply (Connected (blockHash "4406f9f7e36a2e73a288fc9f911c098b218ad8d218eb8dae5359eec3b5edfdfd"))
  it "is a change to make when it is the first message of a connection" $
    meaningOf 0 Nothing 105 connected `shouldBe` Apply (Connected (blockHash "4406f9f7e36a2e73a288fc9f911c098b218ad8d218eb8dae5359eec3b5edfdfd"))
  it "says that messages were lost when its counter skips one" $
    meaningOf 0 (Just 103) 105 connected `shouldBe` Lost "messages of the node were lost"
  it "says that messages were lost when its counter goes back" $
    meaningOf 0 (Just 105) 105 connected `shouldBe` Lost "messages of the node were lost"
  it "takes the counter after the largest one as 0" $
    meaningOf 0 (Just 4294967295) 0 connected `shouldBe` Apply (Connected (blockHash "4406f9f7e36a2e73a288fc9f911c098b218ad8d218eb8dae5359eec3b5edfdfd"))
  it "is known when a list of the mempool read at a later sequence holds it" $
    -- t1 is A 1, and getrawmempool then gives the sequence 2
    meaningOf 2 (Just 101) 102 added `shouldBe` Known
  it "is a change to make when it is at the sequence of the list" $
    meaningOf 1 (Just 101) 102 added `shouldBe` Apply (Added (txHash "3794f1da98497324ee279ef6330cf1fff15ae1d05f9e5bc0a7222012cabeea75") 1)
  it "is a change to make for a block whatever the sequence of the list" $
    meaningOf 1000 (Just 104) 105 connected `shouldBe` Apply (Connected (blockHash "4406f9f7e36a2e73a288fc9f911c098b218ad8d218eb8dae5359eec3b5edfdfd"))
  it "says that a message that cannot be read loses the mempool" $
    meaningOf 0 (Just 104) 105 (hex "00") `shouldBe` Lost "a message of 1 bytes that is not one of the channel sequence"
  where
    connected = hex "4406f9f7e36a2e73a288fc9f911c098b218ad8d218eb8dae5359eec3b5edfdfd43"
    added = hex "3794f1da98497324ee279ef6330cf1fff15ae1d05f9e5bc0a7222012cabeea75410100000000000000"

recordingSpec :: Spec
recordingSpec = describe "the recording of a regtest node" $
  beforeAll loadRecorded $ do
    it "reads as 106 blocks that joined, 2 that left, 12 transactions that came and 2 that left" $ \recorded -> do
      let changes = rights (map (decodeChange . hex . (.body)) recorded)
      (length changes, length [() | Connected _ <- changes], length [() | Disconnected _ <- changes], length [() | Added _ _ <- changes], length [() | Removed _ _ <- changes])
        `shouldBe` (122, 106, 2, 12, 2)
    it "has no message that a counter shows as lost" $ \recorded ->
      [meaning | (previous, message) <- zip (Nothing : map (Just . (.counter)) recorded) recorded, meaning@(Lost _) <- [meaningOf 0 previous message.counter (hex message.body)]] `shouldBe` []
    it "gives the changes of the mempool sequences that grow, with a gap for each transaction that a block took" $ \recorded ->
      -- 1, 2 and 3, then 7 after the block of step 3, which took 3
      -- transactions with no message
      [at | Right change <- map (decodeChange . hex . (.body)) recorded, at <- case change of Added _ n -> [n]; Removed _ n -> [n]; _ -> []]
        `shouldBe` [1, 2, 3, 7, 8, 9, 10, 11, 12, 13, 17, 18, 19, 23]
