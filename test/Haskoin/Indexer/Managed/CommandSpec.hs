-- | The command line of the node that the indexer runs.
module Haskoin.Indexer.Managed.CommandSpec (spec) where

import Haskoin.Indexer.Managed.Command
import Haskoin.Network.Constants (bch, bchRegTest, bchTest4, btc, btcRegTest, btcTest4)
import Test.Hspec

spec :: Spec
spec = do
  describe "the arguments of the node of the indexer on Bitcoin" $ do
    it "keep its files in its folder, every block, and its RPC and its channel on this machine, with a cookie and no connection from outside" $
      nodeArguments NodeSettings {binary = "/usr/bin/bitcoind", folder = "/data/node", network = btc, ports = Ports {rpc = 4001, notifications = 4002}}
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
      chainOf btcTest4 `shouldBe` ["-chain=testnet4"]
    it "name regtest as Bitcoin Core does" $
      chainOf btcRegTest `shouldBe` ["-chain=regtest"]
  describe "the arguments of the node of the indexer on Bitcoin Cash" $ do
    it "keep the same files, blocks, RPC and cookie, with no wallet, and publish hashtx and hashblock on one address" $
      nodeArguments NodeSettings {binary = "/opt/bchn/bin/bitcoind", folder = "/data/node", network = bchTest4, ports = Ports {rpc = 4001, notifications = 4002}}
        `shouldBe` [ "-datadir=/data/node",
                     "-blocksdir=/data/node",
                     "-regtest=0",
                     "-testnet=0",
                     "-testnet4=1",
                     "-scalenet=0",
                     "-chipnet=0",
                     "-nowallet",
                     "-prune=0",
                     "-server=1",
                     "-rpcbind=127.0.0.1",
                     "-rpcallowip=127.0.0.1",
                     "-rpcport=4001",
                     "-rpcpassword=",
                     "-rpccookiefile=.cookie",
                     "-zmqpubhashtx=tcp://127.0.0.1:4002",
                     "-zmqpubhashblock=tcp://127.0.0.1:4002",
                     "-listen=0",
                     "-daemon=0",
                     "-printtoconsole=0"
                   ]
    it "name mainnet by setting every other chain to 0, since Bitcoin Cash Node has no -chain" $
      chainOf bch `shouldBe` ["-regtest=0", "-testnet=0", "-testnet4=0", "-scalenet=0", "-chipnet=0"]
    it "name regtest by setting it to 1 and the other chains to 0" $
      chainOf bchRegTest `shouldBe` ["-regtest=1", "-testnet=0", "-testnet4=0", "-scalenet=0", "-chipnet=0"]
  describe "the arguments of the node of wallet mode" $ do
    it "prune by hand, serve REST and take a cache of 450 MiB, in the place of every block, on Bitcoin" $
      walletArguments NodeSettings {binary = "/usr/bin/bitcoind", folder = "/data/node", network = btc, ports = Ports {rpc = 4001, notifications = 4002}}
        `shouldBe` [ "-datadir=/data/node",
                     "-blocksdir=/data/node",
                     "-chain=main",
                     "-prune=1",
                     "-rest=1",
                     "-dbcache=450",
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
    it "keep the chain, the absence of a wallet and the notifications of Bitcoin Cash Node" $
      walletArguments NodeSettings {binary = "/opt/bchn/bin/bitcoind", folder = "/data/node", network = bchTest4, ports = Ports {rpc = 4001, notifications = 4002}}
        `shouldBe` [ "-datadir=/data/node",
                     "-blocksdir=/data/node",
                     "-regtest=0",
                     "-testnet=0",
                     "-testnet4=1",
                     "-scalenet=0",
                     "-chipnet=0",
                     "-nowallet",
                     "-prune=1",
                     "-rest=1",
                     "-dbcache=450",
                     "-server=1",
                     "-rpcbind=127.0.0.1",
                     "-rpcallowip=127.0.0.1",
                     "-rpcport=4001",
                     "-rpcpassword=",
                     "-rpccookiefile=.cookie",
                     "-zmqpubhashtx=tcp://127.0.0.1:4002",
                     "-zmqpubhashblock=tcp://127.0.0.1:4002",
                     "-listen=0",
                     "-daemon=0",
                     "-printtoconsole=0"
                   ]
  describe "the arguments of the second node of wallet mode" $
    it "are those of the first node with no notifications, and blocks only" $
      secondNodeArguments NodeSettings {binary = "/usr/bin/bitcoind", folder = "/data/sync-node", network = btc, ports = Ports {rpc = 4003, notifications = 4004}}
        `shouldBe` [ "-datadir=/data/sync-node",
                     "-blocksdir=/data/sync-node",
                     "-chain=main",
                     "-prune=1",
                     "-rest=1",
                     "-dbcache=450",
                     "-blocksonly=1",
                     "-server=1",
                     "-rpcbind=127.0.0.1",
                     "-rpcallowip=127.0.0.1",
                     "-rpcport=4003",
                     "-rpcpassword=",
                     "-rpccookiefile=.cookie",
                     "-listen=0",
                     "-daemon=0",
                     "-printtoconsole=0"
                   ]
  where
    -- The arguments that name a chain
    chainOf network =
      filter
        (\argument -> takeWhile (/= '=') argument `elem` ["-chain", "-regtest", "-testnet", "-testnet4", "-scalenet", "-chipnet"])
        (nodeArguments NodeSettings {binary = "bitcoind", folder = "/n", network, ports = Ports {rpc = 1, notifications = 2}})
