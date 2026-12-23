{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Options
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The command line of the indexer: one command, with its options. It is
-- part of the library so that a test reads a command line as the program
-- does ('parser').
--
-- The options are few, and named as those of haskoin-store where they
-- mean the same: @--net@, @--dir@, @--host@, @--port@, @--node-rpc@,
-- @--block-timeout@ and @--tx-timeout@ (decision 6 of @docs\/design\/decisions.md@).
-- @--net@ takes the networks that "Haskoin.Indexer.Networks" knows, by
-- their names there, which are those of haskoin-store.
--
-- The defaults keep the server to this machine, and need nothing of the
-- user: the indexer runs a node of its own, in a folder of its index
-- ("Haskoin.Indexer.Managed.Node"), on Bitcoin and on Bitcoin Cash.
-- @--node DIR@ names a node that the user runs instead, by its data
-- folder: its RPC is then on the port of the network of this machine,
-- with the cookie that the node writes in that folder, unless
-- @--node-rpc@ says otherwise. The indexer asks the node
-- where it publishes its ZeroMQ notifications, so that no option names
-- them. "Haskoin.Indexer.Managed.Choice" says which options go together.
--
-- Five options are of wallet mode ("Haskoin.Indexer.Wallet.Mode.Start"):
-- @--wallet@ asks for it at the first start of an index, which then
-- remembers its mode; @--descriptors@ names the file of the accounts, or
-- @-@ for standard input, never the accounts themselves: a command line
-- is shown to every user of the machine; @--fingerprint-bits@ gives the
-- width of the seen set at the first start; @--yes@ answers the
-- questions of wallet mode for a program with no terminal; and
-- @--new-sync@ starts a new first sync of the index in its
-- folder ("Haskoin.Indexer.Wallet.NewSync"), on the user's word for
-- that way alone: @--yes@ never starts one. Its name is
-- 'newSyncOption', which the sentences that name it take.
--
-- @--check-database@ is no mode of the index but a command of its own: it
-- checks the files of the index folder ('index', or the default folder of
-- @--net@) and ends ("Haskoin.Indexer.CheckDatabase").
module Haskoin.Indexer.Options
  ( Options (..),
    readOptions,
    parser,
    buildCoresOn,
    serverCoresOn,
    blocksPath,
    cookiePath,
    rpcAddressOf,
    sizeBytes,
    descriptorsSource,
    newSyncOption,
  )
where

import Control.Monad ((<=<))
import Data.Char (isDigit)
import Data.List (intercalate)
import Data.Version (showVersion)
import Data.Word (Word64)
import GHC.Records (HasField)
import Haskoin.Indexer.Networks (NetworkFacts (..), factsOf, knownNetworks, networkNamed)
import Haskoin.Indexer.Node.Rpc (RpcAddress, parseRpcAddress)
import Haskoin.Indexer.Wallet.Input (Source (..))
import Haskoin.Indexer.Wallet.Mode.File (Width, widthOf)
import Haskoin.Indexer.Web.Health (BlockLimit (..), readBlockLimit)
import Haskoin.Network.Constants (SomeNetwork (..), btc, withNetwork)
import Haskoin.Network.Data (Network)
import Options.Applicative
import Paths_haskoin_indexer (version)
import System.FilePath ((</>))
import Text.Read (readMaybe)

-- | What the command line asks.
data Options = Options
  { -- | the network of the node
    network :: !SomeNetwork,
    -- | The data folder of a node that the user runs, or its
    -- @-blocksdir@. Without it, the indexer runs a node of its own.
    node :: !(Maybe FilePath),
    -- | the data folder of the node that the indexer runs
    nodeData :: !(Maybe FilePath),
    -- | the program @bitcoind@ of the node that the indexer runs
    bitcoind :: !(Maybe FilePath),
    -- | the folder of the index
    index :: !(Maybe FilePath),
    -- | the folder of the temporary files of the first build
    temporary :: !(Maybe FilePath),
    -- | the address that the server listens on
    host :: !String,
    -- | the port that the server listens on
    port :: !Int,
    -- | the bytes of memory that the first build may use, its map of the
    -- node's files included
    buildMemory :: !(Maybe Int),
    -- | the cores that the first build and the start of the follower may
    -- use, instead of every core of the machine
    buildCores :: !(Maybe Int),
    -- | the cores that answer questions
    cores :: !Int,
    -- | the address of the RPC of the node, as the user wrote it
    nodeRpc :: !(Maybe String),
    -- | the most seconds since the best block for @\/health@: the limit
    -- of the network as in Haskoin Store, unless the user gave one
    -- ('Haskoin.Indexer.Web.Health.blockTimeoutOf')
    blockTimeout :: !BlockLimit,
    -- | the most seconds since the last transaction or block before
    -- @\/health@ says that the mempool is quiet
    txTimeout :: !Word64,
    -- | whether the start asks for wallet mode: @--wallet@
    wallet :: !Bool,
    -- | the file of the accounts of wallet mode, or @-@ for standard
    -- input: @--descriptors@ ('descriptorsSource')
    descriptors :: !(Maybe FilePath),
    -- | the width of a fingerprint of the seen set of a new wallet index
    fingerprintBits :: !(Maybe Width),
    -- | whether the questions of wallet mode are answered yes in advance
    yes :: !Bool,
    -- | whether a new first sync of a wallet index starts in its folder
    newSync :: !Bool,
    -- | whether to check the files of the index and end, with no node and no
    -- server: @--check-database@ ("Haskoin.Indexer.CheckDatabase")
    checkDatabase :: !Bool
  }

-- | The options of the command line, or the help, the version or an
-- error, which end the program.
readOptions :: IO Options
readOptions = execParser (info (parser <**> helper <**> versionOption) about)
  where
    versionOption = simpleVersioner ("haskoin-indexer " <> showVersion version)
    about =
      fullDesc
        <> header "haskoin-indexer - answers haskoin-wallet from the files of a node of Bitcoin or Bitcoin Cash"
        <> progDesc "Runs a node of Bitcoin Core or of Bitcoin Cash Node on this machine, or uses a node that you run, builds an index of its blocks, then answers haskoin-wallet as haskoin-store does."
        <> footer
          "By default the indexer runs a node of its own, of Bitcoin Core on \
          \Bitcoin (btc, btctest4 and btcreg) and of Bitcoin Cash Node on \
          \Bitcoin Cash (bch, bchtest4 and bchreg): it starts bitcoind, which \
          \downloads the chain the first time, and stops it when it stops. It \
          \uses the bitcoind of --bitcoind, or the one of the PATH, or asks to \
          \download Bitcoin Core from bitcoincore.org or Bitcoin Cash Node from \
          \its release on GitHub, and checks its SHA-256. It never runs the \
          \bitcoind of the other chain. With --node DIR it uses a node that you \
          \run instead, which must not be pruned and needs in its bitcoin.conf \
          \the line zmqpubsequence=tcp://127.0.0.1:28332 on Bitcoin, or the \
          \lines zmqpubhashtx=tcp://127.0.0.1:28342 and \
          \zmqpubhashblock=tcp://127.0.0.1:28342 on Bitcoin Cash; its RPC is \
          \reached with the cookie of its data folder, unless --node-rpc gives \
          \a user and a password. The index is made from the block and undo \
          \files of the node. The first start builds it, and a start after that \
          \opens it. The indexer then follows the node."

-- | The option that starts a new first sync of a wallet index in its
-- folder. Its name is in this one place of the code.
newSyncOption :: String
newSyncOption = "--new-sync"

-- | The parser of the options.
parser :: Parser Options
parser =
  Options
    <$> option
      (eitherReader (\name -> maybe (Left ("The network must be " <> names <> ".")) Right (networkNamed name)))
      ( long "net"
          <> metavar "NAME"
          <> value (SomeNetwork btc)
          <> showDefaultWith (.name)
          <> help ("the network of the node: " <> names)
      )
    <*> optional (strOption (long "node" <> metavar "DIR" <> help "the data folder, or the -blocksdir, of a node that you run (default: the indexer runs a node of its own)"))
    <*> optional (strOption (long "node-data" <> metavar "DIR" <> help "the data folder of the node that the indexer runs (default: the folder node of the index)"))
    <*> optional (strOption (long "bitcoind" <> metavar "PATH" <> help "the program bitcoind of the node that the indexer runs (default: the one of the PATH, or the one that the indexer downloads, after a question)"))
    <*> optional (strOption (long "dir" <> metavar "DIR" <> help "the folder of the index (default: ~/.haskoin-indexer/NAME)"))
    <*> optional (strOption (long "temp" <> metavar "DIR" <> help "the folder of the temporary files of the first build (default: the folder of the index)"))
    <*> strOption (long "host" <> metavar "ADDRESS" <> value "127.0.0.1" <> showDefault <> help "the address to listen on: * for every address of the machine")
    <*> option (positive "port") (long "port" <> metavar "PORT" <> value 3000 <> showDefault <> help "the port to listen on")
    <*> optional (option (eitherReader size) (long "build-memory" <> metavar "SIZE" <> help "the memory that the first build may use, in bytes, or in MiB or GiB with M or G (default: half of the memory available)"))
    <*> optional (option (positive "count of cores") (long "build-cores" <> metavar "N" <> help "the cores that the first build, and the start of the server that brings the index to the node, compute on, at most those of the machine (default: all of them); up to N more threads read the node's files ahead of the scan of the blocks"))
    <*> option (positive "count of cores") (long "cores" <> metavar "N" <> value 4 <> showDefault <> help "the cores that answer questions and follow the node once the server listens, at most those of the machine; --build-cores gives those of the first build")
    <*> optional (strOption (long "node-rpc" <> metavar "URL" <> help "with --node, the JSON-RPC of the node, http://[USER:PASSWORD@]HOST[:PORT] (default: http://127.0.0.1 on the port of the network, with the cookie of the node's data folder)"))
    <*> option (eitherReader readBlockLimit) (long "block-timeout" <> metavar "SECONDS" <> value ChainLimit <> help "/health says that the indexer is not healthy when its best block is older; -1 for no limit (default: by the network, as haskoin-store: 14400 on Bitcoin, 28800 on Bitcoin Cash, 5400 once its blocks are one minute apart, no limit on regtest)")
    <*> option (positive "count of seconds") (long "tx-timeout" <> metavar "SECONDS" <> value (30 * 60) <> showDefault <> help "the check of the mempool of /health is degraded when no transaction or block came for longer, as in haskoin-store; the indexer stays healthy")
    <*> switch (long "wallet" <> help "at the first start of an index, wallet mode: an index of the accounts of --descriptors only, on a node that the indexer prunes as it reads, or on a node that you run; a later start needs no option, the index remembers its mode")
    <*> optional (strOption (long "descriptors" <> metavar "FILE" <> help "in wallet mode, the accounts: a file of output descriptors, one a line, or the file of hw exportwallet, that only you can read; - for standard input"))
    <*> optional (option (eitherReader bits) (long "fingerprint-bits" <> metavar "BITS" <> help "at the first start of wallet mode, the width of the fingerprints of the addresses that the chain has paid: 48, 56, 64, 72, 80, 88 or 96 (default: 64); more bits take more room, and refuse fewer addresses by mistake"))
    <*> switch (long "yes" <> help "in wallet mode, answers yes to its questions, for a program with no terminal: to the accounts that it follows before its first sync, to the pruning of a node that you run, and to the use of a node folder that holds the blocks of another")
    <*> switch (long (drop 2 newSyncOption) <> help "in wallet mode, a new first sync of the index in its folder: it reads the whole chain again, which a pruned node downloads again, and hw cannot sync until it ends; it reads the past of the addresses that the index refuses")
    <*> switch (long "check-database" <> help "reads the files of the index that never change, compares each with the checksum of the manifest, prints each damaged file and the result, and ends with 0 when all are sound and 1 otherwise; it starts no node and no server, and is safe beside a running indexer; the flat files, which each fold changes, have no checksum; in a folder of wallet mode, it checks the wallet index of the live generation")
  where
    names = intercalate ", " (map (.name) (init knownNetworks)) <> " or " <> (last knownNetworks).name
    bits = maybe (Left "The width must be 48, 56, 64, 72, 80, 88 or 96 bits.") Right . (widthOf <=< readMaybe)
    size = maybe (Left "The size must be a number of bytes, or of MiB or GiB with M or G, such as 512M or 8G.") Right . sizeBytes
    positive what = eitherReader $ \text -> case readMaybe text of
      Just n | n > 0 -> Right n
      _ -> Left ("The " <> what <> " must be a whole number above 0.")

-- | The cores that the first build and the start of the server compute
-- on, on a machine of so many cores: those of @--build-cores@, at most
-- those of the machine, or all of them. Of the options, or of the
-- settings of a run ("Haskoin.Indexer.Run.Settings"), which have the
-- same field.
buildCoresOn :: (HasField "buildCores" r (Maybe Int)) => Int -> r -> Int
buildCoresOn machine options = maybe machine (min machine) options.buildCores

-- | The cores that answer questions once the server listens, on a machine
-- of so many cores: those of @--cores@, at most those of the machine. Of
-- the options, or of the settings of a run.
serverCoresOn :: (HasField "cores" r Int) => Int -> r -> Int
serverCoresOn machine options = min machine options.cores

-- | The folder of the block files of a node of a network, from its data
-- folder or its @-blocksdir@, as Bitcoin Core and Bitcoin Cash Node place
-- it.
blocksPath :: Network n -> FilePath -> FilePath
blocksPath network folder = networkFolder network folder </> "blocks"

-- | The cookie file of the RPC of a node of a network, from its data
-- folder, as Bitcoin Core and Bitcoin Cash Node place it.
cookiePath :: Network n -> FilePath -> FilePath
cookiePath network folder = networkFolder network folder </> ".cookie"

-- | The folder of a network in a folder of a node.
networkFolder :: Network n -> FilePath -> FilePath
networkFolder network folder = maybe folder (folder </>) (factsOf network).subfolder

-- | The address of the RPC of the node that the options give, or why it
-- is none: by default, this machine on the port of the program of the
-- network.
rpcAddressOf :: Options -> Either String RpcAddress
rpcAddressOf options = case parseRpcAddress (withNetwork options.network (\network -> (factsOf network).rpcPort)) (maybe "http://127.0.0.1" id options.nodeRpc) of
  Left why -> Left ("The option --node-rpc is wrong: " <> why <> ".")
  Right address -> Right address

-- | A size in bytes, or in MiB or GiB with the suffix M or G.
sizeBytes :: String -> Maybe Int
sizeBytes size = case span isDigit size of
  ("", _) -> Nothing
  (digits, suffix) -> (*) <$> readMaybe digits <*> lookup suffix [("", 1), ("M", 2 ^ (20 :: Int)), ("G", 2 ^ (30 :: Int))]

-- | Where the accounts of @--descriptors@ come from: @-@ is standard
-- input, anything else a file.
descriptorsSource :: FilePath -> Source
descriptorsSource = \case
  "-" -> FromStandardInput
  path -> FromFile path
