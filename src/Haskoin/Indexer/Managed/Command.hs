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
-- In wallet mode the indexer reads the node's blocks through REST and
-- deletes them itself once it has read them, so its node changes three
-- settings ('walletArguments'). The second node of a new first sync in
-- the background changes two more ('secondNodeArguments').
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
    walletArguments,
    secondNodeArguments,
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

-- | The arguments of @bitcoind@ for the node of the whole index.
nodeArguments :: NodeSettings -> [String]
nodeArguments settings = argumentsWith ["-prune=0"] (notificationsOf settings) settings

-- | The arguments of @bitcoind@ for the node of wallet mode: those of
-- the whole index, with three changes.
--
-- * @-prune=1@ in the place of @-prune=0@: the node deletes no block by
--   itself, and the indexer deletes them with @pruneblockchain@, only
--   below what it has read and made durable. An automatic target
--   (@-prune=550@ or more) would delete the blocks that the indexer has
--   not read yet whenever it falls behind the node.
-- * @-rest=1@: the indexer reads the blocks and their spent outputs
--   through REST, which serves a pruned folder as any other, where the
--   readers of the node's files would have to learn pruning.
-- * @-dbcache=450@: the cache of coins, in memory up to its size, and
--   written to the drive at each flush. 450 MiB is the default of
--   Bitcoin Cash Node, and of Bitcoin Core on a machine of less than
--   4 GiB; Bitcoin Core takes 1 GiB above that. Wallet mode puts memory
--   and the drive before speed: a smaller cache flushes more often during
--   the first sync, but a node pruned by hand flushes at each deletion
--   anyway. The whole index keeps the program's default.
walletArguments :: NodeSettings -> [String]
walletArguments settings = argumentsWith walletChanges (notificationsOf settings) settings

-- | The arguments of @bitcoind@ for the second node of wallet mode, which
-- runs for the time of a new first sync in the background: those of
-- 'walletArguments', without the notifications, since nothing follows
-- that node, and with @-blocksonly=1@, since nothing reads its mempool.
-- Both programs take @-blocksonly@ and list it in their plain @-help@.
secondNodeArguments :: NodeSettings -> [String]
secondNodeArguments = argumentsWith (walletChanges <> ["-blocksonly=1"]) []

-- | What wallet mode passes in the place of @-prune=0@: see
-- 'walletArguments'.
walletChanges :: [String]
walletChanges = ["-prune=1", "-rest=1", "-dbcache=450"]

-- | The notifications that the indexer follows on the node of a setting.
notificationsOf :: NodeSettings -> [String]
notificationsOf settings =
  notificationArguments (factsOf settings.network).client.way ("tcp://127.0.0.1:" <> show settings.ports.notifications)

-- | The arguments of a node of the indexer, given what its mode passes
-- for its pruning and the notifications that it publishes.
argumentsWith :: [String] -> [String] -> NodeSettings -> [String]
argumentsWith pruning notifications settings =
  [ "-datadir=" <> settings.folder,
    -- The blocks in the data folder, whatever bitcoin.conf says: the
    -- indexer reads them there
    "-blocksdir=" <> settings.folder
  ]
    <> (factsOf settings.network).ownNode.arguments
    -- The whole index needs every block: it keeps the place of each in
    -- the node's files. Wallet mode prunes by hand
    <> pruning
    <> [ "-server=1",
         "-rpcbind=127.0.0.1",
         "-rpcallowip=127.0.0.1",
         "-rpcport=" <> show settings.ports.rpc,
         -- The cookie file, in its usual place: see the head of the module
         "-rpcpassword=",
         "-rpccookiefile=.cookie"
       ]
    <> notifications
    <> [ -- No connection from outside, and so no port of the network to hold
         "-listen=0",
         -- The indexer waits for the program itself, and reads its debug.log
         -- for nothing: only the errors of a start come out
         "-daemon=0",
         "-printtoconsole=0"
       ]

-- | The arguments that publish the notifications that the indexer
-- follows in a way, on an address: the hints of Bitcoin Cash Node on one
-- address, so that the transactions of a block come before the block.
notificationArguments :: NodeWay -> String -> [String]
notificationArguments way address = case way of
  SequenceWay -> ["-zmqpubsequence=" <> address]
  HintsWay -> ["-zmqpubhashtx=" <> address, "-zmqpubhashblock=" <> address]
