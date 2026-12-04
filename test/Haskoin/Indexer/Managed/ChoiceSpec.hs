{-# LANGUAGE DuplicateRecordFields #-}

-- | Which node the indexer uses, from the command line as the program
-- reads it, and what it does before the first start of a node of its
-- own.
module Haskoin.Indexer.Managed.ChoiceSpec (spec) where

import Haskoin.Indexer.CommandLine (readLine)
import Haskoin.Indexer.Managed.Choice
import Haskoin.Network.Constants (btc)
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
  describe "the first start of a node of the indexer" $ do
    it "needs no question on a machine with no other node" $
      ((`firstStart` Facts {started = False, theirs = False, terminal = True}) <$> readLine []) `shouldBe` Right Start
    it "asks when another node has its files in the default folder of Bitcoin Core" $
      ((`firstStart` Facts {started = False, theirs = True, terminal = True}) <$> readLine []) `shouldBe` Right Ask
    it "cannot ask without a terminal" $
      ((`firstStart` Facts {started = False, theirs = True, terminal = False}) <$> readLine []) `shouldBe` Right CannotAsk
    it "asks nothing once the indexer has started its node before" $
      ((`firstStart` Facts {started = True, theirs = True, terminal = False}) <$> readLine []) `shouldBe` Right Start
    it "asks nothing when --node-data says where the node of the indexer goes" $
      ((`firstStart` Facts {started = False, theirs = True, terminal = False}) <$> readLine ["--node-data", "/d"]) `shouldBe` Right Start
    it "asks nothing when --bitcoind gives the program of the node of the indexer" $
      ((`firstStart` Facts {started = False, theirs = True, terminal = True}) <$> readLine ["--bitcoind", "/b"]) `shouldBe` Right Start
  describe "the question" $ do
    it "names the node that is there, the option that uses it, and where the node of the indexer would go" $
      question btc "/home/u/.bitcoin" "/home/u/.haskoin-indexer/btc/node"
        `shouldBe` "A node of btc has its files in /home/u/.bitcoin. The indexer uses a node that you run only when asked: --node /home/u/.bitcoin does that.\n\
                   \Without it, the indexer runs a node of its own, with its files in /home/u/.haskoin-indexer/btc/node, which downloads the whole chain.\n\
                   \Run a node of its own? [y/N] "
    it "takes y and yes for a yes, in any case" $
      map saysYes ["y", "Y", "yes", "YES", " y "] `shouldBe` [True, True, True, True, True]
    it "takes anything else for a no, the empty answer too" $
      map saysYes ["", "n", "N", "no", "yy", "ok"] `shouldBe` [False, False, False, False, False, False]
    it "says after a no how to use the node that is there" $
      refusal "/home/u/.bitcoin" `shouldBe` "Nothing was started. To use your node, start the indexer with --node /home/u/.bitcoin."
    it "gives the two options to a program that cannot ask" $
      cannotAsk btc "/home/u/.bitcoin"
        `shouldBe` "A node of btc has its files in /home/u/.bitcoin, and the indexer cannot ask whether to use it: its standard input is not a terminal. Give --node /home/u/.bitcoin to use that node, or --node-data DIR to have the indexer run a node of its own in DIR."
