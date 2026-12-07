{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The facts that the indexer keeps of each network: the six networks,
-- and what tells the files and the nodes of Bitcoin Cash from those of
-- Bitcoin.
module Haskoin.Indexer.NetworksSpec (spec) where

import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Indexer.Networks
import Haskoin.Network.Constants (bch, bchRegTest, btc, btcTest4)
import Haskoin.Network.Data (Network (..))
import Test.Hspec

spec :: Spec
spec = do
  describe "the networks" $ do
    it "are the three networks of Bitcoin and the three of Bitcoin Cash, by the names of haskoin-store" $
      map (.name) knownNetworks `shouldBe` ["btc", "btctest4", "btcreg", "bch", "bchtest4", "bchreg"]
    it "are found by their names" $
      map networkNamed ["bchreg", "btctest4"] `shouldBe` [Just bchRegTest, Just btcTest4]
    it "leave out the testnet3 of Bitcoin, and the other test networks of Bitcoin Cash" $
      map networkNamed ["btctest", "bchtest", "bchtest3"] `shouldBe` [Nothing, Nothing, Nothing]

  describe "the files of a network" $ do
    it "start each record with the magic bytes of the network in its files" $
      -- From diskMagic in chainparams.cpp of Bitcoin Cash Node 29.2.0, and
      -- the magic bytes of Bitcoin Core, which writes those of its messages
      map ((.fileMagic) . factsOf) knownNetworks `shouldBe` [0xf9beb4d9, 0x1c163f28, 0xfabfb5da, 0xf9beb4d9, 0xcd22a792, 0xfabfb5da]
    it "of mainnet Bitcoin Cash start with the magic bytes of Bitcoin, and not with those of its messages" $
      ((factsOf bch).fileMagic, bch.magic) `shouldBe` (0xf9beb4d9, 0xe3e1f3e8)
    it "tell the two testnet4 apart by their magic bytes, and not the two mainnets nor the two regtests" $
      map (map (.name) . networksOfMagic) [0x1c163f28, 0xcd22a792, 0xf9beb4d9, 0xfabfb5da, 0x0b110907]
        `shouldBe` [["btctest4"], ["bchtest4"], ["btc", "bch"], ["btcreg", "bchreg"], []]
    it "are in the folder of the network in the data folder of the node, and for mainnet in the data folder itself" $
      map ((.subfolder) . factsOf) knownNetworks
        `shouldBe` [Nothing, Just "testnet4", Just "regtest", Nothing, Just "testnet4", Just "regtest"]

  describe "the node of wallet mode" $
    it "is pruned past 2 GB of blocks, and loses its network past 8 GB of blocks not read, on every network" $
      map (\network -> ((factsOf network).walletNode.budget, (factsOf network).walletNode.ceiling)) knownNetworks
        `shouldBe` [(2000000000, 8000000000), (2000000000, 8000000000), (2000000000, 8000000000), (2000000000, 8000000000), (2000000000, 8000000000), (2000000000, 8000000000)]

  describe "the node of a network" $ do
    it "answers its RPC on the port of its program by default: Bitcoin Cash Node on 28332 on testnet4, where Bitcoin Core is on 48332" $
      map ((.rpcPort) . factsOf) knownNetworks `shouldBe` [8332, 48332, 18443, 8332, 28332, 18443]
    it "runs Bitcoin Core on the networks of Bitcoin, and Bitcoin Cash Node on those of Bitcoin Cash" $
      map ((.name) . (.client) . factsOf) knownNetworks
        `shouldBe` ["Bitcoin Core", "Bitcoin Core", "Bitcoin Core", "Bitcoin Cash Node", "Bitcoin Cash Node", "Bitcoin Cash Node"]
    it "is followed by its channel sequence on the networks of Bitcoin, and by hints and comparisons on those of Bitcoin Cash, whose node has no channel sequence" $
      map ((.way) . (.client) . factsOf) knownNetworks `shouldBe` [SequenceWay, SequenceWay, SequenceWay, HintsWay, HintsWay, HintsWay]
    it "runs with no wallet, when the indexer runs it, on the networks of Bitcoin Cash, whose node makes one by default" $
      map (elem "-nowallet" . (.arguments) . (.ownNode) . factsOf) knownNetworks `shouldBe` [False, False, False, True, True, True]
    it "makes a chain of its own on regtest" $
      map ((.regtest) . factsOf) knownNetworks `shouldBe` [False, False, True, False, False, True]

  describe "the proofs of the chain of a network" $ do
    it "are, for mainnet Bitcoin, the block 478,559 of Bitcoin Cash, which its chain lacks" $
      [(split.height, split.block) | Lacks split <- (factsOf btc).proofs]
        `shouldBe` [(478559, blockHash "000000000000000000651ef99cb9fcbe0dadde1d424bd9f15ff20136191a5eec")]
    it "are, for mainnet Bitcoin Cash, its blocks after its splits from Bitcoin, Bitcoin SV and eCash" $
      [(split.height, split.other) | Holds split <- (factsOf bch).proofs]
        `shouldBe` [(478559, "Bitcoin"), (556767, "Bitcoin SV"), (661648, "eCash")]
    it "are none on the test networks, whose chains split from no other" $
      map ((.proofs) . factsOf) (filter (\network -> network.name /= "btc" && network.name /= "bch") knownNetworks) `shouldBe` [[], [], [], []]
