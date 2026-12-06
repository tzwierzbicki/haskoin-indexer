{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The version of the node: which nodes the start refuses, which get
-- the warning, its line, and when the follower writes it again. The
-- indexer is checked against Bitcoin Core 32.1 and Bitcoin Cash Node
-- 29.2.
module Haskoin.Indexer.Node.VersionSpec (spec) where

import Haskoin.Indexer.Networks (bitcoinCashNode, bitcoinCore)
import Haskoin.Indexer.Node.Version
import Haskoin.Network.Constants (bch, bchRegTest, btc, btcRegTest)
import Test.Hspec

spec :: Spec
spec = do
  refusalSpec
  warningSpec
  cashWarningSpec
  newsSpec

-- The user agents and version numbers of Bitcoin Cash Node are those
-- that a node of 29.2.0 gives (@test/data/bch-regtest/README.md@).
refusalSpec :: Spec
refusalSpec = describe "the refusal of a node of another chain" $ do
  it "refuses Bitcoin Cash Node 29.2.0 for --net btc, and names the node, the network and the program to run" $
    wrongClient "http://127.0.0.1:8332" btc cashNode
      `shouldBe` Just "The node at http://127.0.0.1:8332 is Bitcoin Cash Node 29.2.0, and --net btc is Bitcoin: give the data folder and the RPC of a node that runs Bitcoin Core."
  it "refuses Bitcoin Cash Node for --net btcreg, with the comments of -uacomment in its user agent" $
    wrongClient "http://127.0.0.1:18443" btcRegTest NodeVersion {number = 29020000, agent = "/Bitcoin Cash Node:29.2.0(alice)/"}
      `shouldBe` Just "The node at http://127.0.0.1:18443 is Bitcoin Cash Node 29.2.0, and --net btcreg is Bitcoin: give the data folder and the RPC of a node that runs Bitcoin Core."
  it "refuses Bitcoin Core 32.1.0 for --net bch" $
    wrongClient "http://127.0.0.1:8332" bch NodeVersion {number = 320100, agent = "/Satoshi:32.1.0/"}
      `shouldBe` Just "The node at http://127.0.0.1:8332 is Bitcoin Core 32.1.0, and --net bch is Bitcoin Cash: give the data folder and the RPC of a node that runs Bitcoin Cash Node."
  it "does not refuse Bitcoin Core for --net btc" $
    wrongClient "http://127.0.0.1:8332" btc NodeVersion {number = 320100, agent = "/Satoshi:32.1.0/"} `shouldBe` Nothing
  it "does not refuse another release of Bitcoin Cash Node for --net bchreg" $
    wrongClient "http://127.0.0.1:18443" bchRegTest NodeVersion {number = 28000100, agent = "/Bitcoin Cash Node:28.0.1/"} `shouldBe` Nothing
  it "does not refuse a program that it does not know, whatever its chain" $
    wrongClient "http://127.0.0.1:8332" bch NodeVersion {number = 320100, agent = "/Satoshi:32.1.0/Knots:20251110/"} `shouldBe` Nothing
  where
    cashNode = NodeVersion {number = 29020000, agent = "/Bitcoin Cash Node:29.2.0/"}

cashWarningSpec :: Spec
cashWarningSpec = describe "the warning of the version of a node of Bitcoin Cash" $ do
  it "is not given for Bitcoin Cash Node 29.2.0" $
    versionWarning bitcoinCashNode NodeVersion {number = 29020000, agent = "/Bitcoin Cash Node:29.2.0/"} `shouldBe` Nothing
  it "names an older release of Bitcoin Cash Node, 28.0.1, read from its version number with two more digits" $
    -- 28000100 / 100 = 280001: 28, then 00, then 01
    versionWarning bitcoinCashNode NodeVersion {number = 28000100, agent = "/Bitcoin Cash Node:28.0.1/"}
      `shouldBe` Just "The node is Bitcoin Cash Node 28.0.1, and the indexer is checked against Bitcoin Cash Node 29.2 only. It goes on, but another version can change the formats of the block and undo files, which are internal to Bitcoin Cash Node: the index could be wrong, or the indexer could stop on files that it cannot read."
  it "names a node of another program" $
    versionWarning bitcoinCashNode NodeVersion {number = 2010000, agent = "/BCH Unlimited:2.1.0/"}
      `shouldBe` Just "The node names itself /BCH Unlimited:2.1.0/, which is not Bitcoin Cash Node, and the indexer is checked against Bitcoin Cash Node 29.2 only. It goes on, but another node can write its block and undo files in other formats: the index could be wrong, or the indexer could stop on files that it cannot read."

warningSpec :: Spec
warningSpec = describe "the warning of the version of the node" $ do
  it "is not given for Bitcoin Core 32.1.0" $
    versionWarning bitcoinCore NodeVersion {number = 320100, agent = "/Satoshi:32.1.0/"} `shouldBe` Nothing
  it "is not given for Bitcoin Core 32.1.1, a version of the release 32.1 too" $
    versionWarning bitcoinCore NodeVersion {number = 320101, agent = "/Satoshi:32.1.1/"} `shouldBe` Nothing
  it "is not given for Bitcoin Core 32.1.0 with the comments of -uacomment in its user agent" $
    versionWarning bitcoinCore NodeVersion {number = 320100, agent = "/Satoshi:32.1.0(alice; bob)/"} `shouldBe` Nothing
  it "names an older release of Bitcoin Core, 32.0.0, and the risk" $
    versionWarning bitcoinCore NodeVersion {number = 320000, agent = "/Satoshi:32.0.0/"}
      `shouldBe` Just "The node is Bitcoin Core 32.0.0, and the indexer is checked against Bitcoin Core 32.1 only. It goes on, but another version can change the formats of the block and undo files, which are internal to Bitcoin Core: the index could be wrong, or the indexer could stop on files that it cannot read."
  it "names a newer minor release of Bitcoin Core, 32.2.0" $
    versionWarning bitcoinCore NodeVersion {number = 320200, agent = "/Satoshi:32.2.0/"}
      `shouldBe` Just "The node is Bitcoin Core 32.2.0, and the indexer is checked against Bitcoin Core 32.1 only. It goes on, but another version can change the formats of the block and undo files, which are internal to Bitcoin Core: the index could be wrong, or the indexer could stop on files that it cannot read."
  it "names a newer major release of Bitcoin Core, 33.0.0" $
    versionWarning bitcoinCore NodeVersion {number = 330000, agent = "/Satoshi:33.0.0/"}
      `shouldBe` Just "The node is Bitcoin Core 33.0.0, and the indexer is checked against Bitcoin Core 32.1 only. It goes on, but another version can change the formats of the block and undo files, which are internal to Bitcoin Core: the index could be wrong, or the indexer could stop on files that it cannot read."
  it "names a node that adds a part of its own to the user agent of Bitcoin Core, whatever its version number" $
    versionWarning bitcoinCore NodeVersion {number = 320100, agent = "/Satoshi:32.1.0/Knots:20251110/"}
      `shouldBe` Just "The node names itself /Satoshi:32.1.0/Knots:20251110/, which is not Bitcoin Core, and the indexer is checked against Bitcoin Core 32.1 only. It goes on, but another node can write its block and undo files in other formats: the index could be wrong, or the indexer could stop on files that it cannot read."
  it "names a node of another name" $
    versionWarning bitcoinCore NodeVersion {number = 320100, agent = "/btcd:0.24.2/"}
      `shouldBe` Just "The node names itself /btcd:0.24.2/, which is not Bitcoin Core, and the indexer is checked against Bitcoin Core 32.1 only. It goes on, but another node can write its block and undo files in other formats: the index could be wrong, or the indexer could stop on files that it cannot read."

newsSpec :: Spec
newsSpec = describe "the line on a version that the node gives" $ do
  it "is the warning at the first answer of a node of another release" $
    versionNews bitcoinCore Nothing release33
      `shouldBe` Just "The node is Bitcoin Core 33.0.0, and the indexer is checked against Bitcoin Core 32.1 only. It goes on, but another version can change the formats of the block and undo files, which are internal to Bitcoin Core: the index could be wrong, or the indexer could stop on files that it cannot read."
  it "is not written again when the node gives the version that it gave last" $
    versionNews bitcoinCore (Just release33) release33 `shouldBe` Nothing
  it "is the warning when the node comes back with another release than the checked one" $
    versionNews bitcoinCore (Just release321) release33
      `shouldBe` Just "The node is Bitcoin Core 33.0.0, and the indexer is checked against Bitcoin Core 32.1 only. It goes on, but another version can change the formats of the block and undo files, which are internal to Bitcoin Core: the index could be wrong, or the indexer could stop on files that it cannot read."
  it "is not given when the node comes back with the checked release" $
    versionNews bitcoinCore (Just release33) release321 `shouldBe` Nothing
  it "is not given for the checked release of Bitcoin Cash Node, on a network of Bitcoin Cash" $
    versionNews bitcoinCashNode Nothing NodeVersion {number = 29020000, agent = "/Bitcoin Cash Node:29.2.0/"} `shouldBe` Nothing
  it "names another release of Bitcoin Cash Node, 29.3.0, against the checked release of that program, on a network of Bitcoin Cash" $
    versionNews bitcoinCashNode (Just NodeVersion {number = 29020000, agent = "/Bitcoin Cash Node:29.2.0/"}) NodeVersion {number = 29030000, agent = "/Bitcoin Cash Node:29.3.0/"}
      `shouldBe` Just "The node is Bitcoin Cash Node 29.3.0, and the indexer is checked against Bitcoin Cash Node 29.2 only. It goes on, but another version can change the formats of the block and undo files, which are internal to Bitcoin Cash Node: the index could be wrong, or the indexer could stop on files that it cannot read."
  where
    release321 = NodeVersion {number = 320100, agent = "/Satoshi:32.1.0/"}
    release33 = NodeVersion {number = 330000, agent = "/Satoshi:33.0.0/"}
