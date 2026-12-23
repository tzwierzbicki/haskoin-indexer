{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Run.Whole
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The whole index: a run builds it the first time, then opens it,
-- follows the node, and answers the routes of haskoin-store until it is
-- told to stop.
--
-- __The node.__ With @--node@, the indexer starts and stops nothing. Else
-- it runs a node of its own ("Haskoin.Indexer.Run.Node"), without pruning, waits until
-- the node has the chain when the index is still to build
-- ("Haskoin.Indexer.Managed.Sync"), and goes on as with a node that the
-- user runs. It stops the node last, after the server and the follower.
-- It takes the port of its server before it starts the node, or before
-- the build with a node of the user's ("Haskoin.Indexer.Run.Serve").
--
-- __Following.__ After the build, the follower of the chain opens the
-- index and makes its tip layer from the node's files, with every core
-- of the machine, as the build does. The server then answers from the
-- layers of the follower, and threads keep them up to date
-- ("Haskoin.Indexer.Follow.Loop"), woken by the node's messages
-- ("Haskoin.Indexer.Follow.Node"). A request takes one state of the
-- layers and keeps it until its answer is encoded, so requests are
-- answered during a fold, from the layers before it. A failure of the
-- follower that no later call can mend stops the server, with its
-- reason, and the exit code 1, or 78 for a damaged file of the index
-- ("Haskoin.Indexer.Files.Damage"). A node that cannot be reached stops
-- nothing: the log and @\/health@ say so, the indexer follows the node's
-- files meanwhile, and it reaches the node again by itself.
--
-- __The node and its chain.__ The program asks the node its version
-- before the build. It refuses a node of a program of another chain, such
-- as Bitcoin Cash Node for a network of Bitcoin, and warns when the node
-- is not the release that the indexer is checked against
-- ("Haskoin.Indexer.Node.Version"), but goes on. The build reads only
-- files: a node that does not answer within 5 seconds delays it no more,
-- and the follower asks again, and stops the server on a node of another
-- chain, as the start does. The files prove their chain too, by the
-- blocks where the chains split ("Haskoin.Indexer.Node.Splits"): the
-- build checks the chain that it maps, before its first step, and each
-- start checks the chain of the index and of the node's newer blocks.
--
-- __Cores.__ The first build and the start of the follower use every
-- core of the machine by default (@-N@), or @--build-cores@: the runtime
-- gets that many capabilities, and the build plans that many tasks. The
-- server then answers with fewer, @--cores@: a question runs its reads in
-- parallel already, and more cores made the transactions of a block and
-- the balances of a wallet slower (decision 8 of
-- @docs\/design\/decisions.md@, and @docs\/design\/http.md@). Each connection runs on one of these cores, the
-- next in turn ("Haskoin.Indexer.Run.Serve").
--
-- __Stopping.__ During the build, a signal stops it where it is, and the
-- next start goes on from the last step that the build completed. During
-- the start of the follower, it stops it too, in a fold included. When it
-- serves, the server stops ("Haskoin.Indexer.Run.Serve"), and the follower stops where it is,
-- in a fold too, and closes the index. The next start undoes what a fold
-- that stopped left.
module Haskoin.Indexer.Run.Whole (runWholeIndex) where

import Control.Concurrent (setNumCapabilities)
import Control.Exception (throwIO)
import Control.Monad (unless, when)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Version (showVersion)
import GHC.Clock (getMonotonicTime)
import GHC.Conc (getNumProcessors)
import Haskoin.Block.Common (headerHash)
import Haskoin.Indexer.Build.FirstBuild (Event (..), describeBuildFailure, firstBuild, settingsFor)
import Haskoin.Indexer.Build.FirstBuild qualified as Build
import Haskoin.Indexer.Build.ScanFiles (ScanFolders (..))
import Haskoin.Indexer.Exceptions (trySync)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), blockAt)
import Haskoin.Indexer.Files.Manifest (manifestPath)
import Haskoin.Indexer.FolderLock (Guarded (..), releaseFolder, sameFolder)
import Haskoin.Indexer.Follow (FollowFailure (..), FollowSettings (..), Follower, describeFollowFailure, followSettings, withFollower, withLayers)
import Haskoin.Indexer.Follow.Loop (followLoop)
import Haskoin.Indexer.Follow.Node (BlocksFrom (..), Node, newNode, renewFacts, wholeIndex, withNodeTiming)
import Haskoin.Indexer.Layers (Layers (..), confirmed)
import Haskoin.Indexer.Managed.Choice (NodeChoice (..))
import Haskoin.Indexer.Managed.Command (NodeSettings (..))
import Haskoin.Indexer.Managed.Node (describeStartFailure, withManagedNode)
import Haskoin.Indexer.Managed.Nodes (LinkedNode (..), withLinkedNode)
import Haskoin.Indexer.Managed.Room (shortage)
import Haskoin.Indexer.Managed.Sync (ChainState (..), awaitChain, expiredAtFirstStart, readiness)
import Haskoin.Indexer.Networks (Client (..), NetworkFacts (..), factsOf)
import Haskoin.Indexer.Node.BlocksFolder (describeSurveyError, hasBlockFiles, openBlocksFolder, otherNetworks)
import Haskoin.Indexer.Node.Rpc (Rpc, RpcAddress (..), describeRpcAddress, newRpc)
import Haskoin.Indexer.Node.Rpc qualified as Rpc
import Haskoin.Indexer.Node.Splits (chainMismatch, describeMismatch)
import Haskoin.Indexer.Node.Version (NodeVersion)
import Haskoin.Indexer.Options (blocksPath, buildCoresOn, cookiePath, serverCoresOn)
import Haskoin.Indexer.Run.Caller (Questions, Tell (..))
import Haskoin.Indexer.Run.Failure (Failure (..), RunFailed (..), failWith)
import Haskoin.Indexer.Run.Node (Held (..), Preparation (..), holdLock, prepareNode, startVersion, tellNode)
import Haskoin.Indexer.Run.Progress (eventLine, progressLine)
import Haskoin.Indexer.Run.Serve (Listen (..), Work (..), serveBeside, withPort)
import Haskoin.Indexer.Run.Settings (Folders (..), Settings (..))
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index (Index (..), describeOpenFailure)
import Haskoin.Indexer.Settled.Index qualified as Index
import Haskoin.Indexer.Web.Answers (followedSource, nodeAnswers)
import Haskoin.Indexer.Web.Application (application)
import Haskoin.Indexer.Web.Compress (compressed)
import Haskoin.Indexer.Web.Gate (newGate, turnsOn)
import Haskoin.Indexer.Web.Health (HealthLimits (..))
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (KnownChain, Network)
import Network.Socket (Socket)
import Paths_haskoin_indexer (version)
import System.Directory (createDirectoryIfMissing, doesFileExist)

-- | Builds the whole index if it is not there, then serves it, beside the
-- node of the settings, given what the run holds. Returns when a signal
-- stopped the server. The port of the server is taken before the node
-- starts, or before the build with a node of the user's
-- ("Haskoin.Indexer.Run.Serve").
runWholeIndex :: (KnownNetwork n) => Settings n -> Tell -> Questions -> Held -> IO ()
runWholeIndex settings tell questions held = case settings.choice of
  TheirNode folder -> do
    rpcAddress <- either (failWith tell . Other) pure settings.nodeRpc
    rpc <- newRpc rpcAddress (cookiePath settings.network folder)
    withPort tell settings.host settings.port $ \socket ->
      run settings tell folder rpc rpcAddress (Serving socket held.onSignal)
  OwnNode -> ownNode settings tell questions held

-- | What the server of a run is given: its socket, bound already, and
-- what sets the action of a signal.
data Serving = Serving
  { socket :: !Socket,
    onSignal :: IO () -> IO ()
  }

-- | Builds the index if it is not there, then serves it, beside a node
-- that runs: the data folder of the node, its RPC, which says who runs
-- the node, and where the RPC is. Returns when a signal stopped the server.
run :: (KnownNetwork n) => Settings n -> Tell -> FilePath -> Rpc -> RpcAddress -> Serving -> IO ()
run settings tell folder rpc rpcAddress serving = do
  let node = blocksPath settings.network folder
      described = describeRpcAddress rpcAddress
  started <- startVersion tell settings.network described rpc
  build settings tell node
  serve settings tell node (Linking rpc described started) serving

-- | Runs a node of the indexer, and the indexer beside it: see the head
-- of the module.
ownNode :: (KnownNetwork n) => Settings n -> Tell -> Questions -> Held -> IO ()
ownNode settings tell questions held = do
  let network = settings.network
      index = settings.folders.index
  (folder, program, ()) <- prepareNode settings tell questions held.locks Preparation {short = \folder -> shortage network folder index, first = \_ -> pure ()}
  let nodeSettings ports = NodeSettings {binary = program, folder, network, ports, audience = tell.audience}
  ran <- withPort tell settings.host settings.port $ \socket -> withLinkedNode readiness nodeSettings (withManagedNode (tellNode tell) folder) $ \node -> do
    built <- doesFileExist (manifestPath index)
    unless built $ do
      -- The first line of the wait says what the wait is
      first' <- newIORef True
      let waiting line = do
            new <- readIORef first'
            when new (writeIORef first' False >> tell.said "The node downloads and checks the chain before the indexer builds its index: hours on mainnet, and days on a slow machine or line. A stop keeps what the node has.")
            tell.said line
      -- The node stops before the run ends, as on any failure here
      (waited, state) <- maybe (failWith tell (Other expiredAtFirstStart)) pure =<< awaitChain network node.rpc waiting
      when waited (tell.said ("The node has the chain: blocks 0 to " <> show state.blocks <> "."))
    run settings tell folder node.rpc (Rpc.rpcAddress node.rpc) (Serving socket held.onSignal)
  either (failWith tell . Other . describeStartFailure) pure ran

-- | Builds the index when it has no manifest, and tidies the temporary
-- files of a build that ended otherwise, given the node's folder of
-- blocks. It first
-- refuses a folder without block files, or with the files of another
-- network: before it writes in the folder of the index, which may hold
-- the index of that network. A folder of temporary files that is not the
-- folder of the index is locked for the time of the build, which alone
-- uses it.
build :: (KnownChain n) => Settings n -> Tell -> FilePath -> IO ()
build settings tell node = do
  let index = settings.folders.index
  blocks <- hasBlockFiles node
  unless blocks $ failWith tell (Other ("No block files in " <> node <> ": give the data folder of a " <> (factsOf settings.network).client.name <> " node of " <> settings.network.name <> " with --node."))
  folder <- openBlocksFolder settings.network node
  mapM_ (failWith tell . Other . describeSurveyError) =<< otherNetworks folder
  built <- doesFileExist (manifestPath index)
  let temporary = maybe index id settings.temporary
  createDirectoryIfMissing True index
  createDirectoryIfMissing True temporary
  apart <- maybe (pure False) (fmap not . sameFolder index) settings.temporary
  temporaryLock <- if apart then Just <$> holdLock tell settings.folders.programs TemporaryFolder temporary else pure Nothing
  unless built $ do
    tell.said ("Building the index in " <> index <> " from the block files in " <> node <> ".")
    tell.said "This takes a while. If the program stops, the next start goes on from the last step done."
  cores <- (`buildCoresOn` settings) <$> getNumProcessors
  setNumCapabilities cores
  lastLine <- newIORef =<< getMonotonicTime
  let buildSettings = (settingsFor (ScanFolders index temporary)) {Build.memory = settings.buildMemory, Build.processors = Just cores}
      said line = getMonotonicTime >>= writeIORef lastLine >> tell.said line
      told = \case
        Finished {} | built -> pure ()
        Progress step done total -> do
          quiet <- (\now before -> now - before < progressSeconds) <$> getMonotonicTime <*> readIORef lastLine
          unless quiet (mapM_ said (progressLine step done total))
        event -> mapM_ said (eventLine event)
  firstBuild buildSettings folder told >>= either (failWith tell . Other . ("The build stopped: " <>) . describeBuildFailure) (const (pure ()))
  mapM_ releaseFolder temporaryLock

-- | The seconds after a line of the build before the next line that
-- says how far a step is.
progressSeconds :: Double
progressSeconds = 5

-- | The RPC of the node, which says who runs it, how the program names
-- it, and the version that the node gave at the start.
data Linking = Linking
  { rpc :: !Rpc,
    described :: !String,
    version :: !(Maybe NodeVersion)
  }

-- | Starts the follower of the index, and serves its answers until a
-- signal, or until the follower stops, given the node's folder of blocks,
-- the RPC of the node and what its server is given.
serve :: (KnownNetwork n) => Settings n -> Tell -> FilePath -> Linking -> Serving -> IO ()
serve settings tell node linking serving = do
  let index = settings.folders.index
  folder <- openBlocksFolder settings.network node
  tell.said "Opening the index and reading the node's newer blocks."
  rpcNode <- newNode settings.network linking.rpc linking.version FromBlockFiles
  served <- withFollower (followSettings (Index.settingsFor index)) {beforeLeave = renewFacts rpcNode} folder Nothing $ \follower -> do
    (ours, mismatch) <- withLayers follower $ \layers ->
      pure (firstBlockOf settings.network layers.settled, chainMismatch settings.network (fmap (headerHash . (.header)) . (confirmed layers).entryAt))
    unless ours $
      failWith tell (Other ("The index in " <> index <> " is not one of the network " <> settings.network.name <> ": its first block is another."))
    mapM_ (failWith tell . Other . describeMismatch node) mismatch
    cores <- (`serverCoresOn` settings) <$> getNumProcessors
    setNumCapabilities cores
    serveFollower settings tell cores linking rpcNode follower serving
  case served of
    Left (IndexRefused failure) -> failWith tell (Other ("Cannot open the index: " <> describeOpenFailure failure))
    Left failure@(FileDamaged _) -> do
      let line = followFailure (describeFollowFailure failure)
      tell.warned line
      throwIO (RunFailed (IndexDamaged line))
    Left failure -> failWith tell (Other (followFailure (describeFollowFailure failure)))
    -- The line of the failure is in the log already
    Right (Just failure) -> throwIO (RunFailed failure)
    Right Nothing -> pure ()

-- | Serves the answers of a follower with so many cores, and keeps the
-- follower up to date with the node, until a signal or a failure that
-- stops the follower: the line of that failure, when one stopped it.
serveFollower ::
  (KnownNetwork n) =>
  Settings n ->
  Tell ->
  Int ->
  Linking ->
  Node n ->
  Follower n ->
  Serving ->
  IO (Maybe Failure)
serveFollower settings tell cores linking node follower serving = do
  gate <- newGate (turnsOn cores)
  source <- followedSource settings.network (nodeAnswers limits (showVersion version) node) follower
  best <- withLayers follower (\layers -> pure (confirmed layers).best)
  let ready = do
        tell.said ("Serving blocks 0 to " <> show best <> " on " <> settings.host <> ":" <> show settings.port <> " with " <> show cores <> " cores.")
        tell.said ("It follows the node through its RPC at " <> linking.described <> " and its ZeroMQ notifications.")
      app = compressed (application tell.logged defaultLimits gate source)
      -- Ends with the line of a failure, which closes the server: a stop
      -- of the server cancels it instead
      following = do
        ended <- trySync (withNodeTiming tell.logged node (wholeIndex tell.logged node follower) (\timing -> followLoop tell.logged timing follower))
        let why = followFailure (either show (either id describeFollowFailure) ended)
        -- The server closes whatever its line does. The log gives up a
        -- line that it cannot write, and nothing else of the line keeps
        -- the server open
        _ <- trySync (tell.logged why)
        pure . Just $ case ended of
          Right (Right (FileDamaged _)) -> IndexDamaged why
          _ -> ChainNotFollowed why
  serveBeside tell Listen {socket = serving.socket, host = settings.host, port = settings.port, ready} serving.onSignal Work {run = following, halt = \_ -> pure ()} app
  where
    limits = HealthLimits {blockTimeout = settings.blockTimeout, txTimeout = settings.txTimeout}

-- | The line of a failure of the follower, from its sentence.
followFailure :: String -> String
followFailure why = "Cannot follow the chain: " <> why

-- | Whether the first block of an index is the first block of a
-- network.
firstBlockOf :: Network n -> Index n -> Bool
firstBlockOf network opened = maybe False (\entry -> headerHash entry.header == headerHash network.genesisHeader) (blockAt opened.blocks 0)
