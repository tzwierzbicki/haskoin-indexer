-- | The command line of the node that the indexer runs.
module Haskoin.Indexer.Managed.CommandSpec (spec) where

import Haskoin.Indexer.Managed.Command
import Haskoin.Network.Constants (btc, btcRegTest, btcTest4)
import Test.Hspec

spec :: Spec
spec = describe "the arguments of the node of the indexer" $ do
  it "keep its files in its folder, every block, and its RPC and its channel on this machine, with a cookie and no connection from outside" $
    nodeArguments NodeSettings {binary = "/usr/bin/bitcoind", folder = "/data/node", network = btc, ports = Ports {rpc = 4001, sequence = 4002}}
      `shouldBe` [ "-datadir=/data/node",
                   "-blocksdir=/data/node",
                   "-chain=main",
                   "-prune=0",
                   "-server=1",
                   "-rpcbind=127.0.0.1",
                   "-rpcallowip=127.0.0.1",
                   "-rpcport=4001",
                   "-rpcpassword=",
                   "-rpccookiefile=.cookie",
                   "-zmqpubsequence=tcp://127.0.0.1:4002",
                   "-listen=0",
                   "-daemon=0",
                   "-printtoconsole=0"
                 ]
  it "name testnet4 as Bitcoin Core does" $
    chainName btcTest4 `shouldBe` "testnet4"
  it "name regtest as Bitcoin Core does" $
    chainName btcRegTest `shouldBe` "regtest"
