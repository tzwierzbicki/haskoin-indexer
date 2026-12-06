{-# LANGUAGE DuplicateRecordFields #-}

-- | Which node the indexer uses, from the command line as the program
-- reads it, and what it does before the first start of a node of its
-- own.
module Haskoin.Indexer.Managed.ChoiceSpec (spec) where

import Haskoin.Indexer.CommandLine (readLine)
import Haskoin.Indexer.Managed.Choice
import Haskoin.Network.Constants (btc, btcRegTest)
import Test.Hspec

spec :: Spec
spec = do
  describe "the node of the indexer" $ do
    it "is one that the indexer runs, with no option" $
      (readLine [] >>= nodeChoice) `shouldBe` Right OwnNode
    it "is the node of --node, which the user runs" $
      (readLine ["--node", "/home/u/.bitcoin"] >>= nodeChoice) `shouldBe` Right (TheirNode "/home/u/.bitcoin")
    it "is the node of --node with the RPC of --node-rpc" $
      (readLine ["--node", "/n", "--node-rpc", "http://127.0.0.1:8332"] >>= nodeChoice) `shouldBe` Right (TheirNode "/n")
    it "is one that the indexer runs in the folder of --node-data" $
      (readLine ["--node-data", "/data/node"] >>= nodeChoice) `shouldBe` Right OwnNode
    it "cannot be both a node of the user and one in a folder of the indexer" $
      (readLine ["--node", "/n", "--node-data", "/d"] >>= nodeChoice) `shouldBe` Left "The options --node and --node-data cannot be given together: --node names a node that you run, and --node-data gives the folder of the node that the indexer runs itself."
    it "cannot be a node of the user with a program of the indexer" $
      (readLine ["--node", "/n", "--bitcoind", "/usr/bin/bitcoind"] >>= nodeChoice) `shouldBe` Left "The options --node and --bitcoind cannot be given together: --node names a node that you run, and --bitcoind gives the program of the node that the indexer runs itself."
    it "has no RPC to name when the indexer runs it" $
      (readLine ["--node-rpc", "http://127.0.0.1:8332"] >>= nodeChoice) `shouldBe` Left "The option --node-rpc needs --node DIR: it gives the RPC of a node that you run. The indexer reaches the node that it runs itself with no option."
  describe "the node of the indexer on a network of Bitcoin Cash" $ do
    it "is the node of --node, which the user runs" $
      (readLine ["--net", "bch", "--node", "/home/u/.bitcoin-cash"] >>= nodeChoice) `shouldBe` Right (TheirNode "/home/u/.bitcoin-cash")
    it "is never one that the indexer runs: without --node, the user is told to run Bitcoin Cash Node and to give its folder" $
      (readLine ["--net", "bchreg"] >>= nodeChoice) `shouldBe` Left noOwnNode
    it "needs --node also with --node-rpc, and is not told that the indexer reaches a node of its own" $
      (readLine ["--net", "bchtest4", "--node-rpc", "http://127.0.0.1:28332"] >>= nodeChoice) `shouldBe` Left noOwnNode
    it "refuses --bitcoind, with or without --node, since the indexer runs no node of Bitcoin Cash" $
      map (\line -> readLine line >>= nodeChoice) [["--net", "bch", "--bitcoind", "/opt/bchn/bitcoind"], ["--net", "bch", "--node", "/n", "--bitcoind", "/opt/bchn/bitcoind"]]
        `shouldBe` replicate 2 (Left "The option --bitcoind gives the program of a node that the indexer runs itself, and the indexer runs no node of Bitcoin Cash: run Bitcoin Cash Node 29.2 yourself, and give its data folder with --node DIR.")
    it "refuses --node-data, with or without --node, since the indexer runs no node of Bitcoin Cash" $
      map (\line -> readLine line >>= nodeChoice) [["--net", "bchreg", "--node-data", "/d"], ["--net", "bchreg", "--node", "/n", "--node-data", "/d"]]
        `shouldBe` replicate 2 (Left "The option --node-data gives the folder of a node that the indexer runs itself, and the indexer runs no node of Bitcoin Cash: run Bitcoin Cash Node 29.2 yourself, and give its data folder with --node DIR.")
  describe "the first start of a node of the indexer" $ do
    it "needs no question on a machine with no node and no bitcoind" $
      ((`firstStart` Facts {started = False, files = Nothing, program = Nothing, terminal = True}) <$> readLine []) `shouldBe` Right Start
    it "asks when another node has its files in the default folder of Bitcoin Core" $
      ((`firstStart` Facts {started = False, files = Just "/home/u/.bitcoin", program = Nothing, terminal = True}) <$> readLine [])
        `shouldBe` Right (Ask (Files "/home/u/.bitcoin"))
    it "asks when the PATH has a bitcoind, whatever folders are there" $
      ((`firstStart` Facts {started = False, files = Nothing, program = Just "/usr/bin/bitcoind", terminal = True}) <$> readLine [])
        `shouldBe` Right (Ask (Program "/usr/bin/bitcoind"))
    it "asks for the files, whose folder it can name, when it finds both the files and a bitcoind" $
      ((`firstStart` Facts {started = False, files = Just "/home/u/.bitcoin", program = Just "/usr/bin/bitcoind", terminal = True}) <$> readLine [])
        `shouldBe` Right (Ask (Files "/home/u/.bitcoin"))
    it "cannot ask without a terminal" $
      ((`firstStart` Facts {started = False, files = Nothing, program = Just "/usr/bin/bitcoind", terminal = False}) <$> readLine [])
        `shouldBe` Right (CannotAsk (Program "/usr/bin/bitcoind"))
    it "asks nothing once the indexer has started its node before" $
      ((`firstStart` Facts {started = True, files = Just "/home/u/.bitcoin", program = Just "/usr/bin/bitcoind", terminal = False}) <$> readLine []) `shouldBe` Right Start
    it "asks nothing when --node-data says where the node of the indexer goes" $
      ((`firstStart` Facts {started = False, files = Just "/home/u/.bitcoin", program = Just "/usr/bin/bitcoind", terminal = False}) <$> readLine ["--node-data", "/d"]) `shouldBe` Right Start
    it "asks nothing when --bitcoind gives the program of the node of the indexer" $
      ((`firstStart` Facts {started = False, files = Nothing, program = Just "/usr/bin/bitcoind", terminal = True}) <$> readLine ["--bitcoind", "/usr/bin/bitcoind"]) `shouldBe` Right Start
  describe "the question" $ do
    it "names the node that is there, the option that uses it, and where the node of the indexer would go" $
      question btc (Files "/home/u/.bitcoin") "/home/u/.haskoin-indexer/btc/node"
        `shouldBe` "A node of btc has its files in /home/u/.bitcoin. The indexer uses a node that you run only when asked: --node /home/u/.bitcoin does that.\n\
                   \Without it, the indexer runs a node of its own, with its files in /home/u/.haskoin-indexer/btc/node, which downloads the whole chain.\n\
                   \Run a node of its own? [y/N] "
    it "names the bitcoind of the PATH, and the option for a node whose folder it does not know" $
      question btc (Program "/usr/bin/bitcoind") "/home/u/.haskoin-indexer/btc/node"
        `shouldBe` "This machine has Bitcoin Core: /usr/bin/bitcoind. If you run a node of btc with it, the indexer uses that node only when asked: --node DIR does that, with the data folder of the node.\n\
                   \Without it, the indexer runs a node of its own, with its files in /home/u/.haskoin-indexer/btc/node, which downloads the whole chain.\n\
                   \Run a node of its own? [y/N] "
    it "promises no download on regtest, where the node of the indexer starts a new chain" $
      question btcRegTest (Program "/usr/bin/bitcoind") "/home/u/index/node"
        `shouldBe` "This machine has Bitcoin Core: /usr/bin/bitcoind. If you run a node of btcreg with it, the indexer uses that node only when asked: --node DIR does that, with the data folder of the node.\n\
                   \Without it, the indexer runs a node of its own, with its files in /home/u/index/node, on a new chain.\n\
                   \Run a node of its own? [y/N] "
    it "says after a no how to use the node whose files are there" $
      refusal (Files "/home/u/.bitcoin") `shouldBe` "Nothing was started. To use your node, start the indexer with --node /home/u/.bitcoin."
    it "says after a no how to use a node whose folder it does not know" $
      refusal (Program "/usr/bin/bitcoind") `shouldBe` "Nothing was started. To use your node, start the indexer with --node DIR, the data folder of the node."
    it "gives the two options to a program that cannot ask about the files of a node" $
      cannotAsk btc (Files "/home/u/.bitcoin")
        `shouldBe` "A node of btc has its files in /home/u/.bitcoin, and the indexer cannot ask whether to use it: its standard input is not a terminal. Give --node /home/u/.bitcoin to use that node, or --node-data DIR to have the indexer run a node of its own in DIR."
    it "gives the two options to a program that cannot ask about the bitcoind of the PATH" $
      cannotAsk btc (Program "/usr/bin/bitcoind")
        `shouldBe` "This machine has Bitcoin Core, /usr/bin/bitcoind, and the indexer cannot ask whether you run a node of btc with it: its standard input is not a terminal. Give --node DIR to use a node that you run, with its data folder, or --node-data DIR to have the indexer run a node of its own in DIR."

-- | What a start on a network of Bitcoin Cash without @--node@ is told:
-- the release of Bitcoin Cash Node that the indexer is checked against
-- is 29.2.
noOwnNode :: String
noOwnNode = "The indexer runs no node of Bitcoin Cash, and downloads none: run Bitcoin Cash Node 29.2 yourself, and give its data folder with --node DIR."
