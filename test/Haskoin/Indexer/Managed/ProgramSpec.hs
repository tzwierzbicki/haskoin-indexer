-- | Which program the node of the indexer runs: what a @bitcoind@ says
-- that it is, and the one that the indexer chooses.
module Haskoin.Indexer.Managed.ProgramSpec (spec) where

import Haskoin.Indexer.Managed.Program
import Haskoin.Indexer.Networks (bitcoinCashNode, bitcoinCore)
import Haskoin.Network.Constants (bch, bchRegTest, bchTest4, btc, btcRegTest)
import Test.Hspec

spec :: Spec
spec = do
  identitySpec
  chooseSpec
  linesSpec

identitySpec :: Spec
identitySpec = describe "what a program says that it is" $ do
  it "is Bitcoin Core, with its version, by the first line of its --version" $
    identityOf "Bitcoin Core daemon version v32.1.0 bitcoind\nCopyright (C) 2009-2026 The Bitcoin Core developers\n"
      `shouldBe` Known bitcoinCore "32.1.0"
  it "is Bitcoin Cash Node, with its version without the commit of the build" $
    identityOf "Bitcoin Cash Node Daemon version v29.2.0-07576013c\nCopyright (C) 2009-2026 The Bitcoin developers\n"
      `shouldBe` Known bitcoinCashNode "29.2.0"
  it "is a program that the indexer does not know, with its first line, when it names another" $
    identityOf "Bitcoin Knots daemon version v29.2.knots20251110\nCopyright (C) 2009-2025 The Bitcoin Knots developers\n"
      `shouldBe` Unknown "Bitcoin Knots daemon version v29.2.knots20251110"
  it "is a program that the indexer does not know when it gives no version after its name" $
    identityOf "Bitcoin Core daemon\n" `shouldBe` Unknown "Bitcoin Core daemon"
  it "is a program that the indexer does not know when it says nothing" $
    identityOf "" `shouldBe` Unknown ""

chooseSpec :: Spec
chooseSpec = describe "the program of the node of the indexer" $ do
  it "is the program of --bitcoind when it is the program of the network" $
    choose bch (Just (Bitcoind Given "/opt/bchn/bin/bitcoind" cashNode)) Nothing Nothing
      `shouldBe` Right ([], Just (Bitcoind Given "/opt/bchn/bin/bitcoind" cashNode))
  it "refuses the program of --bitcoind when it is the program of the other chain, and says what to do" $
    choose bch (Just (Bitcoind Given "/usr/bin/bitcoind" core)) Nothing Nothing
      `shouldBe` Left "The bitcoind of --bitcoind, /usr/bin/bitcoind, is Bitcoin Core 32.1.0, and --net bch is Bitcoin Cash: give the bitcoind of Bitcoin Cash Node, or leave the option out, and the indexer finds or downloads one."
  it "is the bitcoind of the PATH before the one that the indexer downloaded, on Bitcoin as before" $
    choose btc Nothing (Just (Bitcoind OnPath "/usr/bin/bitcoind" core)) (Just (Bitcoind Downloaded "/home/u/.haskoin-indexer/bitcoin-core-32.1/bitcoind" core))
      `shouldBe` Right ([], Just (Bitcoind OnPath "/usr/bin/bitcoind" core))
  it "passes over the bitcoind of the PATH of the other chain, says so, and takes the one that the indexer downloaded" $
    choose bchTest4 Nothing (Just (Bitcoind OnPath "/usr/bin/bitcoind" core)) (Just (Bitcoind Downloaded "/home/u/.haskoin-indexer/bitcoin-cash-node-29.2.0/bitcoind" cashNode))
      `shouldBe` Right
        ( ["The bitcoind of the PATH, /usr/bin/bitcoind, is Bitcoin Core 32.1.0, and --net bchtest4 is Bitcoin Cash: the indexer does not run it."],
          Just (Bitcoind Downloaded "/home/u/.haskoin-indexer/bitcoin-cash-node-29.2.0/bitcoind" cashNode)
        )
  it "is none, for a download, when the only bitcoind is of the other chain" $
    choose btcRegTest Nothing (Just (Bitcoind OnPath "/opt/bchn/bin/bitcoind" cashNode)) Nothing
      `shouldBe` Right (["The bitcoind of the PATH, /opt/bchn/bin/bitcoind, is Bitcoin Cash Node 29.2.0, and --net btcreg is Bitcoin: the indexer does not run it."], Nothing)
  it "is a bitcoind that names no program that the indexer knows, which may be of the network" $
    choose bchRegTest Nothing (Just (Bitcoind OnPath "/usr/local/bin/bitcoind" (Unknown ""))) Nothing
      `shouldBe` Right ([], Just (Bitcoind OnPath "/usr/local/bin/bitcoind" (Unknown "")))
  it "is none, for a download, when the machine has no bitcoind" $
    choose bch Nothing Nothing Nothing `shouldBe` Right ([], Nothing)
  where
    core = Known bitcoinCore "32.1.0"
    cashNode = Known bitcoinCashNode "29.2.0"

linesSpec :: Spec
linesSpec = describe "the line that names the program of the node" $ do
  it "names the program, its version, and the option that gave it" $
    describeBitcoind bch (Bitcoind Given "/opt/bchn/bin/bitcoind" (Known bitcoinCashNode "29.2.0"))
      `shouldBe` "The node of the indexer is Bitcoin Cash Node 29.2.0, the bitcoind of --bitcoind: /opt/bchn/bin/bitcoind."
  it "names the PATH for a program found there" $
    describeBitcoind btc (Bitcoind OnPath "/usr/bin/bitcoind" (Known bitcoinCore "32.1.0"))
      `shouldBe` "The node of the indexer is Bitcoin Core 32.1.0, the bitcoind of the PATH: /usr/bin/bitcoind."
  it "says that the indexer downloaded the program that it downloaded" $
    describeBitcoind bchTest4 (Bitcoind Downloaded "/home/u/.haskoin-indexer/bitcoin-cash-node-29.2.0/bitcoind" (Known bitcoinCashNode "29.2.0"))
      `shouldBe` "The node of the indexer is Bitcoin Cash Node 29.2.0, the bitcoind that the indexer downloaded: /home/u/.haskoin-indexer/bitcoin-cash-node-29.2.0/bitcoind."
  it "says what a program that names no program that the indexer knows says of itself" $
    describeBitcoind btc (Bitcoind OnPath "/usr/bin/bitcoind" (Unknown "Bitcoin Knots daemon version v29.2.knots20251110"))
      `shouldBe` "The node of the indexer is the bitcoind of the PATH: /usr/bin/bitcoind. It does not name itself Bitcoin Core: its --version says \"Bitcoin Knots daemon version v29.2.knots20251110\"."
  it "says that a program said nothing of itself" $
    describeBitcoind bch (Bitcoind Given "/opt/bitcoind" (Unknown ""))
      `shouldBe` "The node of the indexer is the bitcoind of --bitcoind: /opt/bitcoind. It does not name itself Bitcoin Cash Node: its --version says nothing."
  it "names a program that the indexer does not know as a bitcoind in the question" $
    programName (Unknown "") `shouldBe` "a bitcoind"
