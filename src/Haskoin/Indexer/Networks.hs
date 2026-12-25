{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Networks
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The networks that the indexer knows, and what it knows of each: one
-- record for each network, in one place.
--
-- == The problem
--
-- The indexer needs facts of a network that haskoin-core does not hold:
-- where the node keeps its files, the port of its RPC, the program that
-- serves it, the room that its node takes. They were spread over the
-- modules that use them, as chains of comparisons with the networks of
-- Bitcoin. Bitcoin Cash brings three more networks, with another program,
-- Bitcoin Cash Node, and one fact that haskoin-core holds otherwise: the
-- magic bytes of the node's files. haskoin-core keeps, in the field
-- @magic@ of its t'Network', the magic bytes of the messages between
-- nodes. Bitcoin Core writes the same bytes at the start of each record
-- of its files, but Bitcoin Cash Node writes those of Bitcoin
-- (@diskMagic@ of its @chainparams.cpp@): its mainnet files start with
-- @f9beb4d9@, its messages with @e3e1f3e8@.
--
-- == The design
--
-- t'NetworkFacts' holds the facts of one network, and 'factsOf' finds
-- the record of a network of haskoin-core by its name. The rest of the
-- indexer still passes the t'Network' of haskoin-core, which the readers,
-- the scanner and the answers take already, and asks this module for
-- the rest. A record passed in its place would have changed every
-- function that takes a network, for no fact more.
--
-- The six networks are those of Bitcoin and of Bitcoin Cash, by the
-- names of haskoin-core, which are those of haskoin-store: @btc@,
-- @btctest4@, @btcreg@, @bch@, @bchtest4@ and @bchreg@. The testnet3 of
-- each and the other test networks of Bitcoin Cash are left out:
-- haskoin-core gives up the testnet3 of Bitcoin for testnet4. The option
-- @--net@ of the program and the benchmarks read a name with
-- 'networkNamed', so that one list says which networks the indexer
-- takes.
--
-- One fact is not here: whether the node masks its files. The folder
-- says it, by its @xor.dat@: Bitcoin Core writes one from version 28,
-- Bitcoin Cash Node never does. The readers take the key of the folder,
-- and a key of zeros masks nothing ("Haskoin.Indexer.Node.BlockFiles").
module Haskoin.Indexer.Networks
  ( -- * The networks
    NetworkFacts (..),
    factsOf,
    knownNetworks,
    networkNamed,
    networksOfMagic,
    hasTokens,

    -- * The programs that serve them
    Client (..),
    Release (..),
    NodeWay (..),
    bitcoinCore,
    bitcoinCashNode,
    clients,

    -- * The node that the indexer runs
    OwnNode (..),
    Need (..),
    WalletNode (..),

    -- * The blocks that tell the chains apart
    Split (..),
    Proof (..),
    bitcoinCashSplits,
  )
where

import Data.List (find)
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Network.Constants (SomeNetwork (..), bch, bchRegTest, bchTest4, btc, btcRegTest, btcTest4)
import Haskoin.Network.Data (Network)

-- | What the indexer knows of a network.
data NetworkFacts = NetworkFacts
  { -- | the network of haskoin-core, whose name is the name that @--net@
    -- takes
    network :: !SomeNetwork,
    -- | the 4 magic bytes at the start of each record of the block and
    -- undo files, as a number read from them in their order
    fileMagic :: !Word32,
    -- | the folder of the network in the data folder of the node, or
    -- none for mainnet, whose files are in the data folder itself
    subfolder :: !(Maybe FilePath),
    -- | the port of the RPC of the node when its configuration names none
    rpcPort :: !Int,
    -- | The name of the chain in the node's answer to @getblockchaininfo@:
    -- @main@, @testnet4@, @test4@ or @regtest@. Two networks of one
    -- program may share their first block: the chipnet of Bitcoin Cash
    -- Node starts from the first block of its testnet4, and names itself
    -- @chip@.
    chainName :: !Text,
    -- | the program that serves the network, whose files the readers are
    -- checked against
    client :: !Client,
    -- | Whether a node of the network makes a chain of its own: regtest.
    -- It has no chain to download, and says for ever that its first
    -- download goes on.
    regtest :: !Bool,
    -- | what the indexer needs to run a node of the network itself
    ownNode :: !OwnNode,
    -- | what wallet mode needs of a pruned node of the network
    walletNode :: !WalletNode,
    -- | The blocks that prove that a chain is the chain of the network,
    -- and not one that split from it or that it split from. The indexer
    -- refuses files whose chain fails one of them.
    proofs :: ![Proof]
  }
  deriving (Eq, Show)

-- | A program that serves the nodes of a chain, as the indexer tells it
-- from what a node says of itself (@getnetworkinfo@).
data Client = Client
  { -- | its name for the user, such as @Bitcoin Core@
    name :: !String,
    -- | The name of the one part of its user agent, before the colon and
    -- the version: @Satoshi@ in @\/Satoshi:32.1.0\/@.
    agentName :: !Text,
    -- | What divides its version number into the form of Bitcoin Core,
    -- 10,000 times the major number, plus 100 times the minor number,
    -- plus the third number: 1 for Bitcoin Core, whose 320100 is 32.1.0,
    -- and 100 for Bitcoin Cash Node, whose 29020000 is 29.2.0.
    versionScale :: !Int,
    -- | The release that the readers of the indexer are checked against:
    -- the release that wrote the files of a fixture of @test\/data@.
    checked :: !Release,
    -- | the chain that it serves, for the user
    chain :: !String,
    -- | how the indexer follows a node of the program: by what the
    -- program publishes over ZeroMQ, the same on each of its networks
    way :: !NodeWay
  }
  deriving (Eq, Show)

-- | How the indexer follows a node, by what its program publishes over
-- ZeroMQ ("Haskoin.Indexer.Follow.Node"). It is a fact of the program, not
-- of the network: a release that publishes other notifications would
-- change it on every network of that program.
data NodeWay
  = -- | the channel @sequence@ of Bitcoin Core, which says each change of
    -- the best block and of the mempool, in order
    SequenceWay
  | -- | the notifications @hashtx@ and @hashblock@ of Bitcoin Cash Node,
    -- which say nothing of a transaction that leaves the mempool: hints,
    -- and comparisons of the mempool with the node's
    HintsWay
  deriving (Eq, Show)

-- | A release of a program: its major and minor numbers. Two versions
-- that differ in their third number only are the same release: both
-- programs keep that number for fixes.
data Release = Release
  { major :: !Int,
    minor :: !Int
  }
  deriving (Eq, Show)

-- | Bitcoin Core, checked against 32.1: @test\/data\/regtest@. The
-- README names this release at its head, and @docs\/own-node.md@ in the
-- configuration of Bitcoin Core: change it there too,
-- and the archives that the indexer downloads
-- ("Haskoin.Indexer.Managed.Release"), after the checks of
-- @test\/data\/regtest\/README.md@ on a node of the new release.
bitcoinCore :: Client
bitcoinCore =
  Client
    { name = "Bitcoin Core",
      agentName = "Satoshi",
      versionScale = 1,
      checked = Release {major = 32, minor = 1},
      chain = "Bitcoin",
      way = SequenceWay
    }

-- | Bitcoin Cash Node, checked against 29.2: @test\/data\/bch-regtest@.
-- Its version number has two more digits than the one of Bitcoin Core,
-- for a fourth number that its releases leave at 0
-- (@clientversion.h@ of 29.2.0). A new release changes the README, @docs\/bitcoin-cash.md@ and
-- the archives that the indexer downloads
-- ("Haskoin.Indexer.Managed.Release") with it, as for Bitcoin Core.
bitcoinCashNode :: Client
bitcoinCashNode =
  Client
    { name = "Bitcoin Cash Node",
      agentName = "Bitcoin Cash Node",
      versionScale = 100,
      checked = Release {major = 29, minor = 2},
      chain = "Bitcoin Cash",
      way = HintsWay
    }

-- | The programs that the indexer knows.
clients :: [Client]
clients = [bitcoinCore, bitcoinCashNode]

-- | What the indexer needs to run the node of a network itself.
data OwnNode = OwnNode
  { -- | The arguments of @bitcoind@ that are of the network: the chain,
    -- and what the program does by default that the indexer does not
    -- want. Bitcoin Core names the chain with @-chain@. Bitcoin Cash Node
    -- has no @-chain@, only one option for each chain other than mainnet
    -- (@cashChain@ below). It also makes and loads a wallet by default, where
    -- Bitcoin Core makes none: @-nowallet@ loads none, and leaves
    -- @createwallet@ to the user, as on Bitcoin Core.
    arguments :: ![String],
    -- | the room on the drive that the node and the first build take
    room :: !Need
  }
  deriving (Eq, Show)

-- | The options of Bitcoin Cash Node 29.2.0 that name its chain, with the
-- one of a chain set, or none for mainnet: each is given, set to 1 or to
-- 0. The node takes the options of its command line before those of its
-- @bitcoin.conf@ (@GetNetBoolArg@), and refuses to start with two set
-- (@GetChainName@): so a @bitcoin.conf@ in the folder of the node can
-- neither change its chain nor stop it, as it cannot with @-chain@ of
-- Bitcoin Core.
cashChain :: String -> [String]
cashChain chain = ["-" <> option <> "=" <> if option == chain then "1" else "0" | option <- ["regtest", "testnet", "testnet4", "scalenet", "chipnet"]]

-- | The room that a network needs, in GB of a billion bytes.
data Need = Need
  { -- | the files of its node
    node :: !Word64,
    -- | the first build of its index, at its peak, the index included
    build :: !Word64
  }
  deriving (Eq, Show)

-- | What wallet mode needs of a pruned node of a network: the node that
-- the indexer runs, or a node of the user's with @prune=1@. A node that
-- keeps its blocks has no budget and no ceiling: the blocks that the
-- indexer has not read take no room that the node would not take anyway.
data WalletNode = WalletNode
  { -- | The bytes of block and undo files (@size_on_disk@) above which
    -- the indexer prunes the node after a fold. Not a ceiling: each call
    -- of @pruneblockchain@ that deletes a file makes the node write its
    -- cache of coins to the drive, so pruning at each fold costs time,
    -- and pruning rarely costs room. The node keeps its 288 newest blocks
    -- and its window of 1024 blocks of download whatever the indexer
    -- does, so its blocks peak at the larger of the budget and that
    -- floor.
    budget :: !Word64,
    -- | The bytes of block and undo files that the node holds and the
    -- indexer has not read yet, above which the indexer turns the node's
    -- network off. A node with @prune=1@ deletes nothing by itself: with
    -- an indexer behind it, its blocks would grow without end. Counted on
    -- the unread bytes, not on the node's whole size: full blocks of
    -- Bitcoin Cash put the node's own floor above 8 GB, and the network
    -- would go off at every block.
    ceiling :: !Word64,
    -- | The room on the drive at the peak of the first sync of wallet
    -- mode, in GB: the files of the node that the indexer runs, then
    -- the wallet index. The node's part is mostly its set of unspent
    -- outputs, which a pruned node keeps whole.
    room :: !Need,
    -- | The bytes of the blocks of the chain, as the block files of an
    -- unpruned node held them on 2026-12-08: what a new download of the
    -- chain costs, which the question before the first sync says. The
    -- chain only grows, so it is the least that a download costs.
    chain :: !Word64
  }
  deriving (Eq, Show)

-- | The budget and the ceiling of every network, 2 GB and 8 GB of a
-- billion bytes, with the room and the bytes of the chain of a network.
-- The same limits on every network: on testnet4 and regtest the node
-- seldom reaches them, which costs nothing.
pruneLimits :: Need -> Word64 -> WalletNode
pruneLimits = WalletNode 2000000000 8000000000

-- | A split of two chains: from a height, each has a block of its own.
data Split = Split
  { -- | the height of the first block that differs
    height :: !BlockHeight,
    -- | the block of Bitcoin Cash at that height
    block :: !BlockHash,
    -- | the chain on the other side of the split, for the user
    other :: !String
  }
  deriving (Eq, Show)

-- | A block that proves which chain a node holds.
data Proof
  = -- | the chain of the network holds the block of Bitcoin Cash of this
    -- split
    Holds !Split
  | -- | the chain of the network holds another block at the height of
    -- this split
    Lacks !Split
  deriving (Eq, Show)

-- | The three splits that Bitcoin Cash went through, and its first block
-- after each, from the checkpoints of Bitcoin Cash Node 29.2.0
-- (@checkpointData@ of @src\/chainparams.cpp@), and confirmed by
-- @getblockhash@ on a node of Bitcoin Cash in December 2026:
--
-- * 478,559, in August 2017: Bitcoin Cash split from Bitcoin. Up to block
--   478,558 the two chains are one.
-- * 556,767, in November 2018: Bitcoin SV split from Bitcoin Cash.
-- * 661,648, in November 2020: eCash split from Bitcoin Cash.
--
-- The block of Bitcoin at 478,559 is not written here: no source on hand
-- gave it. A chain whose block 478,559 is the one of Bitcoin Cash is not
-- the chain of Bitcoin, which is all that the indexer needs to know.
bitcoinCashSplits :: [Split]
bitcoinCashSplits =
  [ fromBitcoin,
    Split {height = 556767, block = "0000000000000000004626ff6e3b936941d341c5932ece4357eeccac44e6d56c", other = "Bitcoin SV"},
    Split {height = 661648, block = "0000000000000000029e471c41818d24b8b74c911071c4ef0b4a0509f9b5a8ce", other = "eCash"}
  ]

-- | The split of Bitcoin Cash from Bitcoin: the first of
-- 'bitcoinCashSplits'.
fromBitcoin :: Split
fromBitcoin = Split {height = 478559, block = "000000000000000000651ef99cb9fcbe0dadde1d424bd9f15ff20136191a5eec", other = "Bitcoin"}

-- | The six networks that the indexer knows.
--
-- The room of the networks of Bitcoin, as measured:
--
-- * Mainnet in December 2026, at height 978,160: 897 GB of block and
--   undo files and 13 GB for the set of unspent outputs; 265 GB at the
--   peak of the first build, at height 980,205, the table of ids and
--   the inputs of the spenders included (@docs\/design\/first-build.md@, "Room on
--   the drive").
-- * testnet4 in December 2026, at height 164,707: 15 GB for the node;
--   2.8 GB at the peak of the first build, at height 167,856, whose
--   index has 1.6 GB, the table of ids and the inputs of the spenders
--   included.
-- * A regtest chain is what the user mines.
--
-- The room of the networks of Bitcoin Cash, as measured:
--
-- * Mainnet in December 2026, at height 980,580: 249 GB of block and
--   undo files and 5 GB for the set of unspent outputs; 76 GB at the
--   peak of the first build, at height 981,658, whose index has 41 GB.
-- * testnet4 in December 2026, at height 335,506: 0.5 GB for the node,
--   counted as 1 GB; 1 GB for the first build.
--
-- The room of wallet mode, at the peak of its first sync, rounded up to
-- a whole GB (estimates from measured parts, December 2026). The wallet
-- index counts the key sets of its tip layer, which live in a file of
-- its folder ("Haskoin.Indexer.Wallet.Tip.KeySets"), at their widest: a
-- first sync far behind its node keeps up to 531 blocks in the layer
-- ("Haskoin.Indexer.Wallet.Index", "Larger folds far behind the node"),
-- so about 2.4 GB with blocks of 32 MB of Bitcoin Cash (1.1 GB for 243
-- blocks), and 0.72 GB at most with blocks of 4 million units of weight
-- of Bitcoin (0.33 GB for 243 blocks of some 111,000 outputs of 12 bytes
-- a key). The seen set counts its peak at 64 bits, the default width.
--
-- The node's blocks at the peak are the floor that it keeps whatever the
-- indexer does: its 288 newest blocks and its window of 1024 blocks of
-- download, the largest 1312 blocks in a row of the chain with their
-- undo data, and two files partly filled. The tip layer is among its 288
-- newest blocks while the index keeps up with the node, as its folds
-- then take 144 blocks: only a node more than 4,032 blocks ahead of the
-- index keeps the larger layer, beside that many blocks unread, which the
-- ceiling bounds and this figure does not count.
--
-- * Bitcoin: the node 22 GB (its set of unspent outputs 16 to 18 GB at
--   the peak, its block index 0.19 GB, 3.4 GB of blocks kept at the
--   peak, 0.3 GB of other files), the wallet index 9 GB (its seen set
--   7.33 GB at the peak, @blocks.dat@ 0.18 GB, up to 0.75 GB for the
--   rest, 0.72 GB of key sets: 8.98 GB). A merge of the seen set that the
--   follower waits for writes up to 4 parts at once
--   ('Haskoin.Indexer.Wallet.Index.mergeSeenStep'), 0.2 GB more for some
--   seconds: not counted, as the key sets of the blocks of today take less
--   than 0.1 GB of their 0.72. The folder of a first sync of three
--   accounts ended at 7.42 GB, 7.11 GB of it the seen set.
--   Measured on 2026-12-14, a whole first sync of the node that the
--   indexer runs, to height 980,124: the node's folder 19.32 GB at its
--   peak, the wallet index 7.42 GB, 26.67 GB together.
-- * Bitcoin Cash: the node 10 GB (6.7 + 0.18 + 2.6 + 0.3), the wallet
--   index 6 GB (1.9 + 0.18 + 0.75 + 2.4 = 5.23). Measured on 2026-12-14,
--   a first sync from a node that has the chain, to height 981,665: the
--   wallet index 1.96 GB at its peak, its seen set 1.77 GB, its key sets
--   0.10 GB. The blocks of today are small: the 6 GB keep the room of
--   full blocks of 32 MB.
-- * testnet4 of Bitcoin: the node 2 GB (1.6 to 1.9 GB measured at the
--   peak of three pruned syncs), the wallet index 1 GB (less than 0.1 GB
--   but for its store, and 0.72 GB of key sets).
-- * testnet4 of Bitcoin Cash: not measured. A pruned node holds less than
--   an unpruned node: the room of the node of the whole index, 1 GB; the
--   wallet index less than 0.1 GB, as on testnet4 of Bitcoin, and 2.4 GB
--   of key sets: 3 GB.
--
-- The ports and the folders of Bitcoin Cash Node are those of its
-- @chainparamsbase.cpp@: on mainnet and regtest, they are those of
-- Bitcoin Core; on testnet4, the port of the RPC is 28332, where Bitcoin
-- Core has 48332.
allFacts :: [NetworkFacts]
allFacts =
  [ NetworkFacts
      { network = SomeNetwork btc,
        fileMagic = 0xf9beb4d9,
        subfolder = Nothing,
        rpcPort = 8332,
        chainName = "main",
        client = bitcoinCore,
        regtest = False,
        ownNode = OwnNode {arguments = ["-chain=main"], room = Need {node = 910, build = 265}},
        walletNode = pruneLimits Need {node = 22, build = 9} 788931813183,
        proofs = [Lacks fromBitcoin]
      },
    NetworkFacts
      { network = SomeNetwork btcTest4,
        fileMagic = 0x1c163f28,
        subfolder = Just "testnet4",
        rpcPort = 48332,
        chainName = "testnet4",
        client = bitcoinCore,
        regtest = False,
        ownNode = OwnNode {arguments = ["-chain=testnet4"], room = Need {node = 15, build = 3}},
        walletNode = pruneLimits Need {node = 2, build = 1} 12523031142,
        proofs = []
      },
    NetworkFacts
      { network = SomeNetwork btcRegTest,
        fileMagic = 0xfabfb5da,
        subfolder = Just "regtest",
        rpcPort = 18443,
        chainName = "regtest",
        client = bitcoinCore,
        regtest = True,
        ownNode = OwnNode {arguments = ["-chain=regtest"], room = Need {node = 0, build = 0}},
        walletNode = pruneLimits Need {node = 0, build = 0} 0,
        proofs = []
      },
    NetworkFacts
      { network = SomeNetwork bch,
        fileMagic = 0xf9beb4d9,
        subfolder = Nothing,
        rpcPort = 8332,
        chainName = "main",
        client = bitcoinCashNode,
        regtest = False,
        ownNode = OwnNode {arguments = cashChain "main" <> ["-nowallet"], room = Need {node = 254, build = 76}},
        walletNode = pruneLimits Need {node = 10, build = 6} 218205011274,
        proofs = map Holds bitcoinCashSplits
      },
    NetworkFacts
      { network = SomeNetwork bchTest4,
        fileMagic = 0xcd22a792,
        subfolder = Just "testnet4",
        rpcPort = 28332,
        chainName = "test4",
        client = bitcoinCashNode,
        regtest = False,
        ownNode = OwnNode {arguments = cashChain "testnet4" <> ["-nowallet"], room = Need {node = 1, build = 1}},
        walletNode = pruneLimits Need {node = 1, build = 3} 283635094,
        proofs = []
      },
    NetworkFacts
      { network = SomeNetwork bchRegTest,
        fileMagic = 0xfabfb5da,
        subfolder = Just "regtest",
        rpcPort = 18443,
        chainName = "regtest",
        client = bitcoinCashNode,
        regtest = True,
        ownNode = OwnNode {arguments = cashChain "regtest" <> ["-nowallet"], room = Need {node = 0, build = 0}},
        walletNode = pruneLimits Need {node = 0, build = 0} 0,
        proofs = []
      }
  ]

-- | The six networks: Bitcoin, then Bitcoin Cash, mainnet first. These are
-- the networks that @--net@ takes.
knownNetworks :: [SomeNetwork]
knownNetworks = map (.network) allFacts

-- | A network that the indexer knows, by its name: what @--net@ reads.
networkNamed :: String -> Maybe SomeNetwork
networkNamed name = (.network) <$> find (\facts -> facts.network.name == name) allFacts

-- | The networks whose block and undo files start each record with these
-- magic bytes ('fileMagic'), in the order of 'knownNetworks'. The two
-- testnet4 have magic bytes of their own; mainnet and regtest share
-- theirs with the network of the same kind of the other chain.
networksOfMagic :: Word32 -> [SomeNetwork]
networksOfMagic magic = [facts.network | facts <- allFacts, facts.fileMagic == magic]

-- | Whether an output of a network can hold tokens (CashTokens), at the
-- front of its script field: on the networks of Bitcoin Cash, since the
-- upgrade of May 2023. On Bitcoin the byte that starts the token data is
-- an opcode like any other ("Haskoin.Indexer.Scan.Tokens").
--
-- haskoin-core tells these networks by their
-- CashAddr prefix (@scriptToAddressBS@, @tokenPairs@), and the index must
-- give the addresses and the JSON that they give, so this is the same
-- test, and not a field of t'NetworkFacts' that could say otherwise.
hasTokens :: Network n -> Bool
hasTokens network = isJust network.cashAddrPrefix

-- | The facts of a network that the indexer knows. A network of
-- haskoin-core that is not one of 'knownNetworks', such as a testnet3,
-- is a mistake of the code: nothing reads its name from the user but
-- through 'networkNamed'.
factsOf :: Network n -> NetworkFacts
factsOf network = case find (\facts -> facts.network.name == network.name) allFacts of
  Just facts -> facts
  Nothing -> error ("the indexer knows no network " <> network.name)
