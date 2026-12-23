{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Node.Network
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Whether the node that wallet mode follows is a node of the network of
-- @--net@.
--
-- == The problem
--
-- The whole index reads the node's block files, and refuses those of
-- another network by their magic bytes and their first block. Wallet mode
-- reads the node through its RPC and its REST interface only, and
-- @--node-rpc@ reaches any node, also one of another network: a wrong
-- port, or a user and a password that the networks share in
-- @bitcoin.conf@. Such a node answers every call. Its blocks link from a
-- block 0 whose previous hash is zeros, as those of the network do, and
-- its payments to the keys of the wallet read as payments to the
-- addresses of @--net@. The index would then answer for another chain,
-- the mode file would name @--net@, and on a node with @prune=1@ the
-- indexer would delete that node's blocks and turn its network off.
--
-- == The design
--
-- A node gives its block 0 (@getblockhash 0@) and the name of its chain
-- (@chain@ of @getblockchaininfo@): a t'NodeChain'. 'chainRefusal' takes
-- the node for one of the network when both are the network's: block 0
-- is the first block of the network of haskoin-core, and the name is the
-- one that "Haskoin.Indexer.Networks" keeps. The first block alone does
-- not tell every network apart: the chipnet of Bitcoin Cash Node starts
-- from the first block of its testnet4. The name alone would trust a word
-- that the node chooses. The program of the node is checked apart
-- ('Haskoin.Indexer.Node.Version.wrongClient'): Bitcoin and Bitcoin Cash
-- share the first block of their mainnets, and the name of regtest.
--
-- The program asks at every start, before a question, before the mode
-- file and before any call that changes the node. The follower asks
-- again at each restart of the node that it notices, and before each call
-- that changes the node: a node may be replaced under a running program.
-- And it refuses a block 0 read through REST that is not the network's
-- ('firstBlockRefusal'), whatever the node said before.
--
-- Pure: the caller asks the node.
module Haskoin.Indexer.Wallet.Node.Network
  ( NodeChain (..),
    nodeChainOf,
    isChainOf,
    chainRefusal,
    firstBlockRefusal,
  )
where

import Data.Bytewise.Json (Value (..), parseEither, withObject, (.:))
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Block.Common (BlockHash, blockHashToHex, headerHash, hexToBlockHash)
import Haskoin.Indexer.Audience (RunBy (..), networkNamed, readerOf)
import Haskoin.Indexer.Networks (NetworkFacts (..), factsOf)
import Haskoin.Network.Data (Network)

-- | What a node says of its chain.
data NodeChain = NodeChain
  { -- | the hash of its block 0
    first :: !BlockHash,
    -- | the name of its chain, such as @regtest@
    name :: !Text
  }
  deriving (Eq, Show)

-- | The chain of a node from its answers to @getblockhash 0@ and to
-- @getblockchaininfo@, or what is wrong with them.
nodeChainOf :: Value -> Value -> Either String NodeChain
nodeChainOf hashAnswer info = do
  first <- case hashAnswer of
    String text | Just hash <- hexToBlockHash text -> Right hash
    _ -> Left "the answer to getblockhash is not the hash of a block"
  name <- parseEither (withObject "getblockchaininfo" (.: "chain")) info
  pure NodeChain {first, name}

-- | Whether a node follows the chain of the network: its block 0 and the
-- name of its chain.
isChainOf :: Network n -> NodeChain -> Bool
isChainOf network chain = chain.first == genesisOf network && chain.name == (factsOf network).chainName

-- | 'Nothing' when a node is a node of the network, given who runs it and
-- how the program names the node; else the sentence that refuses it. See
-- the head of the module.
chainRefusal :: RunBy -> Network n -> String -> NodeChain -> Maybe String
chainRefusal runBy network node chain
  | isChainOf network chain = Nothing
  | otherwise =
      Just
        ( "The node at "
            <> node
            <> " follows the chain \""
            <> T.unpack chain.name
            <> "\" (block 0: "
            <> hex chain.first
            <> "), not the chain of "
            <> networkNamed (readerOf runBy) network
            <> ", \""
            <> T.unpack expected
            <> "\" (block 0: "
            <> hex (genesisOf network)
            <> ")."
            <> advice runBy network
        )
  where
    expected = (factsOf network).chainName

-- | 'Nothing' when a block read as block 0 is the first block of the
-- network; else the sentence that refuses the node, given who runs it.
firstBlockRefusal :: RunBy -> Network n -> BlockHash -> Maybe String
firstBlockRefusal runBy network hash
  | hash == genesisOf network = Nothing
  | otherwise = Just ("The node gave the block " <> hex hash <> " as its block 0, and the block 0 of " <> networkNamed (readerOf runBy) network <> " is " <> hex (genesisOf network) <> ": the node follows another network." <> advice runBy network)

-- | What the user does about a node of another network, after a space:
-- the user who runs the node gives another node or another network. The
-- node that the indexer runs has neither to give, for either reader: the
-- indexer starts it on the network of the index, so the sentence says the
-- fact alone.
advice :: RunBy -> Network n -> String
advice runBy network = case runBy of
  RunByUser -> " Give the indexer a node of " <> network.name <> " (--node, --node-rpc), or give --net the network of that node."
  RunByIndexer _ -> ""

-- | The hash of the first block of a network, as haskoin-core keeps it.
genesisOf :: Network n -> BlockHash
genesisOf network = headerHash network.genesisHeader

-- | A hash as the node writes it.
hex :: BlockHash -> String
hex = T.unpack . blockHashToHex
