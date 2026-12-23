{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Whether the node of wallet mode is a node of the network of @--net@,
-- by its block 0 and the name of its chain. The hashes of block 0 were
-- read from each node: over RPC (@getblockhash 0@) from Bitcoin Core
-- 32.1 on main, testnet4 and regtest, and from Bitcoin Cash Node 29.2.0
-- on main, test4, chip and regtest; and in the first block file of the
-- nodes of testnet4 of both programs.
module Haskoin.Indexer.Wallet.Node.NetworkSpec (spec) where

import Control.Monad (forM_)
import Data.Bytewise.Json (Value (..), decode)
import Data.Maybe (fromJust)
import Data.Text (Text)
import Haskoin.Indexer.Audience (Audience (..), RunBy (..))
import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Indexer.Wallet.Node.Network
import Haskoin.Network.Constants (SomeNetwork (..), bch, bchRegTest, bchTest4, btc, btcRegTest, btcTest4)
import Test.Hspec

spec :: Spec
spec = do
  answersSpec
  chainSpec
  firstBlockSpec

answersSpec :: Spec
answersSpec = describe "the chain of a node, from its answers" $ do
  it "is its block 0 from getblockhash 0 and the name of its chain from getblockchaininfo" $
    nodeChainOf (String regtestGenesis) (fromJust (decode "{\"chain\":\"regtest\",\"blocks\":120}"))
      `shouldBe` Right NodeChain {first = blockHash regtestGenesis, name = "regtest"}
  it "is not read from an answer to getblockhash that is not a hash" $
    nodeChainOf (Number 0) (fromJust (decode "{\"chain\":\"regtest\"}"))
      `shouldBe` Left "the answer to getblockhash is not the hash of a block"

chainSpec :: Spec
chainSpec = describe "a node" $ do
  forM_
    [ (SomeNetwork btc, mainGenesis, "main"),
      (SomeNetwork btcTest4, "00000000da84f2bafbbc53dee25a72ae507ff4914b867c565be350b0da8bf043", "testnet4"),
      (SomeNetwork btcRegTest, regtestGenesis, "regtest"),
      (SomeNetwork bch, mainGenesis, "main"),
      (SomeNetwork bchTest4, "000000001dd410c49a788668ce26751718cc797474d3152a5fc073dd44fd9f7b", "test4"),
      (SomeNetwork bchRegTest, regtestGenesis, "regtest")
    ]
    $ \(SomeNetwork network, genesis, chain) ->
      it ("is taken for " <> network.name <> " with the block 0 and the chain name of its nodes") $
        chainRefusal RunByUser network node (NodeChain (blockHash genesis) chain) `shouldBe` Nothing
  it "of regtest, a node of the user's, is refused for btctest4, with both chains and what to do" $
    chainRefusal RunByUser btcTest4 node (NodeChain (blockHash regtestGenesis) "regtest")
      `shouldBe` Just "The node at http://127.0.0.1:18443 follows the chain \"regtest\" (block 0: 0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206), not the chain of --net btctest4, \"testnet4\" (block 0: 00000000da84f2bafbbc53dee25a72ae507ff4914b867c565be350b0da8bf043). Give the indexer a node of btctest4 (--node, --node-rpc), or give --net the network of that node."
  it "of regtest, run by the indexer, is refused for btctest4 with both chains and no remedy, since the indexer chose its network" $
    chainRefusal (RunByIndexer ProgramUser) btcTest4 node (NodeChain (blockHash regtestGenesis) "regtest")
      `shouldBe` Just "The node at http://127.0.0.1:18443 follows the chain \"regtest\" (block 0: 0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206), not the chain of --net btctest4, \"testnet4\" (block 0: 00000000da84f2bafbbc53dee25a72ae507ff4914b867c565be350b0da8bf043)."
  it "of regtest is refused for btctest4 with both chains, and no option, for a program that embeds the indexer" $
    chainRefusal (RunByIndexer EmbeddingUser) btcTest4 node (NodeChain (blockHash regtestGenesis) "regtest")
      `shouldBe` Just "The node at http://127.0.0.1:18443 follows the chain \"regtest\" (block 0: 0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206), not the chain of the network btctest4, \"testnet4\" (block 0: 00000000da84f2bafbbc53dee25a72ae507ff4914b867c565be350b0da8bf043)."
  it "of Bitcoin mainnet is refused for btcreg" $
    chainRefusal RunByUser btcRegTest node (NodeChain (blockHash mainGenesis) "main")
      `shouldBe` Just "The node at http://127.0.0.1:18443 follows the chain \"main\" (block 0: 000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f), not the chain of --net btcreg, \"regtest\" (block 0: 0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206). Give the indexer a node of btcreg (--node, --node-rpc), or give --net the network of that node."
  -- Bitcoin Cash Node 29.2.0 starts its chipnet from the block 0 of its
  -- testnet4
  it "of the chipnet of Bitcoin Cash Node is refused for bchtest4, which shares its block 0, by the name of its chain" $
    chainRefusal RunByUser bchTest4 node (NodeChain (blockHash "000000001dd410c49a788668ce26751718cc797474d3152a5fc073dd44fd9f7b") "chip")
      `shouldBe` Just "The node at http://127.0.0.1:18443 follows the chain \"chip\" (block 0: 000000001dd410c49a788668ce26751718cc797474d3152a5fc073dd44fd9f7b), not the chain of --net bchtest4, \"test4\" (block 0: 000000001dd410c49a788668ce26751718cc797474d3152a5fc073dd44fd9f7b). Give the indexer a node of bchtest4 (--node, --node-rpc), or give --net the network of that node."
  -- The program of the node tells them apart
  -- ('Haskoin.Indexer.Node.Version.wrongClient')
  it "of Bitcoin regtest is not told from one of Bitcoin Cash regtest by its chain" $
    chainRefusal RunByUser bchRegTest node (NodeChain (blockHash regtestGenesis) "regtest") `shouldBe` Nothing
  where
    node = "http://127.0.0.1:18443"

firstBlockSpec :: Spec
firstBlockSpec = describe "a block read at height 0" $ do
  it "is taken when it is the block 0 of the network" $
    firstBlockRefusal RunByUser btcTest4 (blockHash "00000000da84f2bafbbc53dee25a72ae507ff4914b867c565be350b0da8bf043") `shouldBe` Nothing
  it "refuses a node of the user's when it is the block 0 of another network" $
    firstBlockRefusal RunByUser btcTest4 (blockHash regtestGenesis)
      `shouldBe` Just "The node gave the block 0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206 as its block 0, and the block 0 of --net btctest4 is 00000000da84f2bafbbc53dee25a72ae507ff4914b867c565be350b0da8bf043: the node follows another network. Give the indexer a node of btctest4 (--node, --node-rpc), or give --net the network of that node."
  it "refuses the node of another network that the indexer runs, with no remedy, since the indexer chose its network" $
    firstBlockRefusal (RunByIndexer ProgramUser) btcTest4 (blockHash regtestGenesis)
      `shouldBe` Just "The node gave the block 0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206 as its block 0, and the block 0 of --net btctest4 is 00000000da84f2bafbbc53dee25a72ae507ff4914b867c565be350b0da8bf043: the node follows another network."
  it "refuses the node of another network, and names no option, for a program that embeds the indexer" $
    firstBlockRefusal (RunByIndexer EmbeddingUser) btcTest4 (blockHash regtestGenesis)
      `shouldBe` Just "The node gave the block 0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206 as its block 0, and the block 0 of the network btctest4 is 00000000da84f2bafbbc53dee25a72ae507ff4914b867c565be350b0da8bf043: the node follows another network."

-- | The block 0 of mainnet, on Bitcoin and Bitcoin Cash.
mainGenesis :: Text
mainGenesis = "000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f"

-- | The block 0 of regtest, on Bitcoin and Bitcoin Cash.
regtestGenesis :: Text
regtestGenesis = "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206"
