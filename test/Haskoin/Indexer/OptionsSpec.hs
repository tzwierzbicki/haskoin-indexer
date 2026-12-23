{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The command line of the program, read as the program reads it: the
-- network, the options of the node, of @\/health@, of the cores and of
-- wallet mode, and where the files of the node are.
module Haskoin.Indexer.OptionsSpec (spec) where

import Haskoin.Indexer.CommandLine (readLine)
import Haskoin.Indexer.ModeFiles (bits)
import Haskoin.Indexer.Node.Rpc (RpcAddress (..))
import Haskoin.Indexer.Options
import Haskoin.Indexer.Wallet.Input (Source (..))
import Haskoin.Indexer.Web.Health (BlockLimit (..))
import Haskoin.Network.Constants (SomeNetwork (..), bch, bchRegTest, bchTest4, btc, btcRegTest, btcTest4)
import Test.Hspec

spec :: Spec
spec = do
  networkSpec
  coresSpec
  nodeSpec
  healthSpec
  pathSpec
  walletSpec
  checkSpec

networkSpec :: Spec
networkSpec = describe "the network" $ do
  it "is mainnet of Bitcoin by default" $
    ((.network) <$> readLine []) `shouldBe` Right (SomeNetwork btc)
  it "is any of the six networks of Bitcoin and of Bitcoin Cash, by the names of haskoin-store" $
    mapM (\name -> (.network) <$> readLine ["--net", name]) ["btc", "btctest4", "btcreg", "bch", "bchtest4", "bchreg"]
      `shouldBe` Right
        [ SomeNetwork btc,
          SomeNetwork btcTest4,
          SomeNetwork btcRegTest,
          SomeNetwork bch,
          SomeNetwork bchTest4,
          SomeNetwork bchRegTest
        ]
  it "refuses a network that the indexer does not know, and names the six" $
    either Just (const Nothing) (readLine ["--net", "bchtest3"]) `shouldBe` Just "option --net: The network must be btc, btctest4, btcreg, bch, bchtest4 or bchreg."

coresSpec :: Spec
coresSpec = describe "the cores" $ do
  it "leave the first build every core by default" $
    ((.buildCores) <$> readLine []) `shouldBe` Right Nothing
  it "give the first build the cores of --build-cores" $
    ((.buildCores) <$> readLine ["--build-cores", "2"]) `shouldBe` Right (Just 2)
  it "refuse no core for the first build" $
    either Just (const Nothing) (readLine ["--build-cores", "0"]) `shouldBe` Just "option --build-cores: The count of cores must be a whole number above 0."
  it "give the first build every core of the machine by default" $
    (buildCoresOn 24 <$> readLine []) `shouldBe` Right 24
  it "give the first build no more cores than the machine has" $
    (buildCoresOn 4 <$> readLine ["--build-cores", "16"]) `shouldBe` Right 4
  it "give the server 4 cores by default, whatever the first build has" $
    (serverCoresOn 24 <$> readLine ["--build-cores", "16"]) `shouldBe` Right 4
  it "give the server no more cores than the machine has" $
    (serverCoresOn 2 <$> readLine ["--cores", "8"]) `shouldBe` Right 2

nodeSpec :: Spec
nodeSpec = describe "the node" $ do
  it "is named by no option by default: the indexer runs its own" $
    ((\options -> (options.node, options.nodeData, options.bitcoind)) <$> readLine []) `shouldBe` Right (Nothing, Nothing, Nothing)
  it "is the one that the user runs in the folder of --node" $
    ((.node) <$> readLine ["--node", "/home/u/.bitcoin"]) `shouldBe` Right (Just "/home/u/.bitcoin")
  it "has its files in the folder of --node-data when the indexer runs it" $
    ((.nodeData) <$> readLine ["--node-data", "/data/node"]) `shouldBe` Right (Just "/data/node")
  it "is the program of --bitcoind when the indexer runs it" $
    ((.bitcoind) <$> readLine ["--bitcoind", "/opt/bitcoin/bin/bitcoind"]) `shouldBe` Right (Just "/opt/bitcoin/bin/bitcoind")
  rpcSpec

rpcSpec :: Spec
rpcSpec = describe "the RPC of a node that the user runs" $ do
  it "is on this machine on the port of Bitcoin Core for mainnet by default" $
    (readLine [] >>= rpcAddressOf) `shouldBe` Right RpcAddress {host = "127.0.0.1", port = 8332, user = Nothing}
  it "is on the port of testnet4 for testnet4" $
    ((.port) <$> (readLine ["--net", "btctest4"] >>= rpcAddressOf)) `shouldBe` Right 48332
  it "is on the port of regtest for regtest" $
    ((.port) <$> (readLine ["--net", "btcreg"] >>= rpcAddressOf)) `shouldBe` Right 18443
  it "is on the ports of Bitcoin Cash Node for Bitcoin Cash: those of Bitcoin Core for mainnet and regtest, and 28332 for testnet4" $
    -- chainparamsbase.cpp of Bitcoin Cash Node 29.2.0
    mapM (\name -> (.port) <$> (readLine ["--net", name, "--node", "/n"] >>= rpcAddressOf)) ["bch", "bchtest4", "bchreg"] `shouldBe` Right [8332, 28332, 18443]
  it "is where --node-rpc says, with its user" $
    (readLine ["--node-rpc", "http://alice:secret@10.0.0.2:8332"] >>= rpcAddressOf) `shouldBe` Right RpcAddress {host = "10.0.0.2", port = 8332, user = Just ("alice", "secret")}
  it "says which option is wrong" $
    (readLine ["--node-rpc", "127.0.0.1:8332"] >>= rpcAddressOf) `shouldBe` Left "The option --node-rpc is wrong: the address of the RPC must start with http://: 127.0.0.1:8332."

healthSpec :: Spec
healthSpec = describe "the bounds of /health" $ do
  it "are those of haskoin-store by default: the limit of the network for a block, 30 minutes for a transaction" $
    ((\options -> (options.blockTimeout, options.txTimeout)) <$> readLine []) `shouldBe` Right (ChainLimit, 1800)
  it "are those of the options" $
    ((\options -> (options.blockTimeout, options.txTimeout)) <$> readLine ["--block-timeout", "600", "--tx-timeout", "60"]) `shouldBe` Right (LimitSeconds 600, 60)
  it "has no limit for a block with --block-timeout -1, as haskoin-store" $
    mapM (fmap (.blockTimeout) . readLine) [["--block-timeout", "-1"], ["--block-timeout=-1"]] `shouldBe` Right [NoLimit, NoLimit]
  it "refuses a limit for a block of 0 seconds, or below 0 other than -1" $
    [either Just (const Nothing) (readLine ["--block-timeout", value]) | value <- ["0", "-2", "soon"]]
      `shouldBe` replicate 3 (Just "option --block-timeout: The count of seconds must be a whole number above 0, or -1 for no limit.")

pathSpec :: Spec
pathSpec = describe "the files of the node" $ do
  it "are in the data folder for mainnet" $
    (blocksPath btc "/data", cookiePath btc "/data") `shouldBe` ("/data/blocks", "/data/.cookie")
  it "are in the folder of testnet4 for testnet4" $
    (blocksPath btcTest4 "/data", cookiePath btcTest4 "/data") `shouldBe` ("/data/testnet4/blocks", "/data/testnet4/.cookie")
  it "are in the folder of regtest for regtest" $
    (blocksPath btcRegTest "/data", cookiePath btcRegTest "/data") `shouldBe` ("/data/regtest/blocks", "/data/regtest/.cookie")
  it "are in the folders of Bitcoin Cash Node for Bitcoin Cash, which are those of Bitcoin Core" $
    [ (blocksPath network "/data", cookiePath network "/data")
    | SomeNetwork network <- [SomeNetwork bch, SomeNetwork bchTest4, SomeNetwork bchRegTest]
    ]
      `shouldBe` [("/data/blocks", "/data/.cookie"), ("/data/testnet4/blocks", "/data/testnet4/.cookie"), ("/data/regtest/blocks", "/data/regtest/.cookie")]

walletSpec :: Spec
walletSpec = describe "the options of wallet mode" $ do
  it "ask for nothing of wallet mode by default" $
    ((\options -> (options.wallet, options.descriptors, options.fingerprintBits, options.yes)) <$> readLine []) `shouldBe` Right (False, Nothing, Nothing, False)
  it "ask for wallet mode with --wallet" $
    ((.wallet) <$> readLine ["--wallet"]) `shouldBe` Right True
  it "read the accounts from the file of --descriptors" $
    (descriptorsSource <$> ((.descriptors) =<< either (const Nothing) Just (readLine ["--descriptors", "/home/u/w.jsonl"]))) `shouldBe` Just (FromFile "/home/u/w.jsonl")
  it "read the accounts from the standard input with --descriptors -" $
    (descriptorsSource <$> ((.descriptors) =<< either (const Nothing) Just (readLine ["--descriptors", "-"]))) `shouldBe` Just FromStandardInput
  it "give the width of the fingerprints of --fingerprint-bits" $
    ((.fingerprintBits) <$> readLine ["--fingerprint-bits", "56"]) `shouldBe` Right (Just (bits 56))
  it "refuse a width that is not a whole count of bytes from 48 to 96 bits, and name the seven" $
    either Just (const Nothing) (readLine ["--fingerprint-bits", "60"]) `shouldBe` Just "option --fingerprint-bits: The width must be 48, 56, 64, 72, 80, 88 or 96 bits."
  it "say yes in advance with --yes" $
    ((.yes) <$> readLine ["--yes"]) `shouldBe` Right True

checkSpec :: Spec
checkSpec = describe "the check of the database" $ do
  it "is not asked for by default" $
    ((.checkDatabase) <$> readLine []) `shouldBe` Right False
  it "is asked for with --check-database, beside the folder of the index" $
    ((\options -> (options.checkDatabase, options.index)) <$> readLine ["--check-database", "--dir", "/data/index"]) `shouldBe` Right (True, Just "/data/index")
