{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Managed.Command
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The command line of the node that the indexer runs.
--
-- == The problem
--
-- The indexer needs a few things of its node: its files in a folder that
-- it knows, with every block, its RPC and its ZeroMQ notifications on
-- this machine. A user who runs their own node writes them in
-- @bitcoin.conf@. For its own node, the indexer must set them with no
-- file to write, and without a clash with another node of the machine,
-- which may hold the usual ports of Bitcoin Core or of Bitcoin Cash Node.
--
-- == The design
--
-- 'nodeArguments' gives every setting that the indexer needs as an
-- argument of @bitcoind@. Both programs take an argument before the same
-- setting of @bitcoin.conf@, so the user may keep a @bitcoin.conf@ in the
-- data folder of this node for what the indexer does not set, such as a
-- proxy, a limit of the traffic or the size of the cache, and cannot
-- undo there what the indexer needs. The ports of the RPC and of the
-- notifications are given by the caller, which takes free ones
-- ("Haskoin.Indexer.Managed.Node"). The node accepts no connection from
-- outside (@-listen=0@), so it needs no port of the network.
--
-- Most arguments are the same for the two programs. Those of the network,
-- the chain and the wallet, are facts of the network
-- ('Haskoin.Indexer.Networks.arguments'). The notifications are those
-- that the indexer follows on the program ('notificationArguments'): the channel
-- @sequence@ of Bitcoin Core, and @hashtx@ and @hashblock@ on one address
-- of Bitcoin Cash Node, which has no @sequence@.
--
-- The indexer proves itself to the RPC with the cookie file that the node
-- writes at each start. A node with a password of the RPC writes none,
-- and @bitcoin.conf@ can place the file elsewhere: the arguments give an
-- empty password, with which both programs write the cookie, and the
-- usual name of the file. A user of @rpcauth@ in that @bitcoin.conf@
-- keeps it: it leaves the cookie on.
module Haskoin.Indexer.Managed.Command
  ( NodeSettings (..),
    Ports (..),
    nodeArguments,
    notificationArguments,
  )
where

import Haskoin.Indexer.Networks (Client (..), NetworkFacts (..), NodeWay (..), OwnNode (..), factsOf)
import Haskoin.Network.Data (Network)

-- | The ports of a node on this machine.
data Ports = Ports
  { -- | the port of its RPC
    rpc :: !Int,
    -- | the port where it publishes the ZeroMQ notifications that the
    -- indexer follows
    notifications :: !Int
  }
  deriving (Eq, Show)

-- | What the indexer decides of the node that it runs.
data NodeSettings = NodeSettings
  { -- | the program @bitcoind@
    binary :: !FilePath,
    -- | the data folder of the node
    folder :: !FilePath,
    network :: !Network,
    ports :: !Ports
  }

-- | The arguments of @bitcoind@ for a node of the indexer.
nodeArguments :: NodeSettings -> [String]
nodeArguments settings =
  [ "-datadir=" <> settings.folder,
    -- The blocks in the data folder, whatever bitcoin.conf says: the
    -- indexer reads them there
    "-blocksdir=" <> settings.folder
  ]
    <> facts.ownNode.arguments
    <> [ -- Every block: the index keeps the place of each in the node's files
         "-prune=0",
         "-server=1",
         "-rpcbind=127.0.0.1",
         "-rpcallowip=127.0.0.1",
         "-rpcport=" <> show settings.ports.rpc,
         -- The cookie file, in its usual place: see the head of the module
         "-rpcpassword=",
         "-rpccookiefile=.cookie"
       ]
    <> notificationArguments facts.client.way ("tcp://127.0.0.1:" <> show settings.ports.notifications)
    <> [ -- No connection from outside, and so no port of the network to hold
         "-listen=0",
         -- The indexer waits for the program itself, and reads its debug.log
         -- for nothing: only the errors of a start come out
         "-daemon=0",
         "-printtoconsole=0"
       ]
  where
    facts = factsOf settings.network

-- | The arguments that publish the notifications that the indexer
-- follows in a way, on an address: the hints of Bitcoin Cash Node on one
-- address, so that the transactions of a block come before the block.
notificationArguments :: NodeWay -> String -> [String]
notificationArguments way address = case way of
  SequenceWay -> ["-zmqpubsequence=" <> address]
  HintsWay -> ["-zmqpubhashtx=" <> address, "-zmqpubhashblock=" <> address]
