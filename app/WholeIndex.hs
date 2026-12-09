{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The whole index: the program builds it the first time, then opens it,
-- follows the node, and answers the routes of haskoin-store until it is
-- told to stop.
--
-- __The node.__ With @--node@, the indexer starts and stops nothing. Else
-- it runs a node of its own ("NodeStart"), without pruning, waits until
-- the node has the chain when the index is still to build
-- ("Haskoin.Indexer.Managed.Sync"), and goes on as with a node that the
-- user runs. It stops the node last, after the server and the follower.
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
-- reason, and the exit code 1. A node that cannot be reached stops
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
-- the balances of a wallet slower (decision 8 and "Through HTTP" of
-- @architecture.md@). Each connection runs on one of these cores, the
-- next in turn ("Serve").
--
-- __Stopping.__ During the build, a signal stops it where it is, and the
-- next start goes on from the last step that the build completed. During
-- the start of the follower, it stops it too, in a fold included. When it
-- serves, the server stops ("Serve"), and the follower stops where it is,
-- in a fold too, and closes the index. The next start undoes what a fold
-- that stopped left.
module WholeIndex (runWholeIndex) where

import Control.Concurrent (setNumCapabilities)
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
import Haskoin.Indexer.Follow (FollowFailure (..), Follower, describeFollowFailure, followSettings, withFollower, withLayers)
import Haskoin.Indexer.Follow.Loop (followLoop)
import Haskoin.Indexer.Follow.Node (BlocksFrom (..), RunBy (..), newNode, wholeIndex, withNodeTiming)
import Haskoin.Indexer.FolderLock (Guarded (..), releaseFolder, sameFolder)
import Haskoin.Indexer.Layers (Layers (..), confirmed)
import Haskoin.Indexer.Managed.Choice (NodeChoice (..))
import Haskoin.Indexer.Managed.Command (NodeSettings (..))
import Haskoin.Indexer.Managed.Node (describeStartFailure, withManagedNode)
import Haskoin.Indexer.Managed.Nodes (LinkedNode (..), withLinkedNode)
import Haskoin.Indexer.Managed.Room (shortOf)
import Haskoin.Indexer.Managed.Sync (ChainState (..), awaitChain, expiredAtFirstStart, readiness)
import Haskoin.Indexer.Networks (Client (..), NetworkFacts (..), factsOf)
import Haskoin.Indexer.Node.BlocksFolder (describeSurveyError, hasBlockFiles, openBlocksFolder, otherNetworks)
import Haskoin.Indexer.Node.Rpc (Rpc, RpcAddress (..), describeRpcAddress, newRpc)
import Haskoin.Indexer.Node.Rpc qualified as Rpc
import Haskoin.Indexer.Node.Splits (chainMismatch, describeMismatch)
import Haskoin.Indexer.Node.Version (NodeVersion)
import Haskoin.Indexer.Options (Options (..), blocksPath, buildCoresOn, cookiePath, rpcAddressOf, serverCoresOn)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index (Index (..), describeOpenFailure)
import Haskoin.Indexer.Settled.Index qualified as Index
import Haskoin.Indexer.Web.Answers (followedSource, nodeAnswers)
import Haskoin.Indexer.Web.Application (application)
import Haskoin.Indexer.Web.Compress (compressed)
import Haskoin.Indexer.Web.Gate (newGate, turnsOn)
import Haskoin.Indexer.Web.Health (HealthLimits (..))
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Network.Data (Network (..))
import Lines (Log, failWith, logLine, say)
import NodeStart (Preparation (..), holdLock, prepareNode, startVersion, tellNode)
import Paths_haskoin_indexer (version)
import Progress (eventLine, progressLine)
import Serve (Listen (..), Work (..), serveBeside)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.Exit (exitFailure)

-- | Builds the whole index if it is not there, then serves it, beside the
-- node of the choice, given the home folder, the folder of the index and
-- what sets the action of a signal. Returns when a signal stopped the
-- server.
runWholeIndex :: Options -> Log -> FilePath -> FilePath -> NodeChoice -> (IO () -> IO ()) -> IO ()
runWholeIndex options logs home index choice onSignal = case choice of
  TheirNode folder -> do
    rpcAddress <- either failWith pure (rpcAddressOf options)
    rpc <- newRpc rpcAddress (cookiePath options.network folder)
    run options logs home folder index rpc rpcAddress RunByUser onSignal
  OwnNode -> ownNode options logs home index onSignal

-- | Builds the index if it is not there, then serves it, beside a node
-- that runs: the home folder, the data folder of the node, its RPC, where
-- the RPC is and who runs the node. Returns when a signal stopped the
-- server.
run :: Options -> Log -> FilePath -> FilePath -> FilePath -> Rpc -> RpcAddress -> RunBy -> (IO () -> IO ()) -> IO ()
run options logs home folder index rpc rpcAddress runBy onSignal = do
  let node = blocksPath options.network folder
      described = describeRpcAddress rpcAddress
  started <- startVersion options.network described rpc
  build options home node index
  serve options logs node index (Linking rpc described started runBy) onSignal

-- | Runs a node of the indexer, and the indexer beside it: see the head
-- of the module.
ownNode :: Options -> Log -> FilePath -> FilePath -> (IO () -> IO ()) -> IO ()
ownNode options logs home index onSignal = do
  let network = options.network
  (folder, program, ()) <- prepareNode options home index Preparation {short = \folder -> shortOf network folder index, first = \_ -> pure ()}
  let settings ports = NodeSettings {binary = program, folder, network, ports}
  ran <- withLinkedNode readiness settings (withManagedNode (tellNode logs) folder) $ \node -> do
    built <- doesFileExist (manifestPath index)
    unless built $ do
      -- The first line of the wait says what the wait is
      first' <- newIORef True
      let tell line = do
            new <- readIORef first'
            when new (writeIORef first' False >> say "The node downloads and checks the chain before the indexer builds its index: hours on mainnet, and days on a slow machine or line. A stop keeps what the node has.")
            say line
      -- The node stops before the program ends, as on any failure here
      (waited, state) <- maybe (failWith expiredAtFirstStart) pure =<< awaitChain network node.rpc tell
      when waited (say ("The node has the chain: blocks 0 to " <> show state.blocks <> "."))
    run options logs home folder index node.rpc (Rpc.rpcAddress node.rpc) RunByIndexer onSignal
  either (failWith . describeStartFailure) pure ran

-- | Builds the index when it has no manifest, and tidies the temporary
-- files of a build that ended otherwise, given the home folder. It first
-- refuses a folder without block files, or with the files of another
-- network: before it writes in the folder of the index, which may hold
-- the index of that network. A folder of temporary files that is not the
-- folder of the index is locked for the time of the build, which alone
-- uses it.
build :: Options -> FilePath -> FilePath -> FilePath -> IO ()
build options home node index = do
  blocks <- hasBlockFiles node
  unless blocks $ failWith ("No block files in " <> node <> ": give the data folder of a " <> (factsOf options.network).client.name <> " node of " <> options.network.name <> " with --node.")
  folder <- openBlocksFolder options.network node
  mapM_ (failWith . describeSurveyError) =<< otherNetworks folder
  built <- doesFileExist (manifestPath index)
  let temporary = maybe index id options.temporary
  createDirectoryIfMissing True index
  createDirectoryIfMissing True temporary
  apart <- maybe (pure False) (fmap not . sameFolder index) options.temporary
  temporaryLock <- if apart then Just <$> holdLock home TemporaryFolder temporary else pure Nothing
  unless built $ do
    say ("Building the index in " <> index <> " from the block files in " <> node <> ".")
    say "This takes a while. If the program stops, the next start goes on from the last step done."
  cores <- (`buildCoresOn` options) <$> getNumProcessors
  setNumCapabilities cores
  lastLine <- newIORef =<< getMonotonicTime
  let settings = (settingsFor (ScanFolders index temporary)) {Build.memory = options.buildMemory, Build.processors = Just cores}
      said line = getMonotonicTime >>= writeIORef lastLine >> say line
      tell = \case
        Finished {} | built -> pure ()
        Progress step done total -> do
          quiet <- (\now before -> now - before < progressSeconds) <$> getMonotonicTime <*> readIORef lastLine
          unless quiet (mapM_ said (progressLine step done total))
        event -> mapM_ said (eventLine event)
  firstBuild settings folder tell >>= either (failWith . ("The build stopped: " <>) . describeBuildFailure) (const (pure ()))
  mapM_ releaseFolder temporaryLock

-- | The seconds after a line of the build before the next line that
-- says how far a step is.
progressSeconds :: Double
progressSeconds = 5

-- | The RPC of the node, how the program names it, the version that the
-- node gave at the start, and who runs the node.
data Linking = Linking
  { rpc :: !Rpc,
    described :: !String,
    version :: !(Maybe NodeVersion),
    runBy :: !RunBy
  }

-- | Starts the follower of the index, and serves its answers until a
-- signal, or until the follower stops, given the RPC of the node and what
-- sets the action of a signal.
serve :: Options -> Log -> FilePath -> FilePath -> Linking -> (IO () -> IO ()) -> IO ()
serve options logs node index linking onSignal = do
  folder <- openBlocksFolder options.network node
  say "Opening the index and reading the node's newer blocks."
  served <- withFollower (followSettings (Index.settingsFor index)) folder Nothing $ \follower -> do
    (ours, mismatch) <- withLayers follower $ \layers ->
      pure (firstBlockOf options.network layers.settled, chainMismatch options.network (fmap (headerHash . (.header)) . (confirmed layers).entryAt))
    unless ours $
      failWith ("The index in " <> index <> " is not one of the network " <> options.network.name <> ": its first block is another.")
    mapM_ (failWith . describeMismatch node) mismatch
    cores <- (`serverCoresOn` options) <$> getNumProcessors
    setNumCapabilities cores
    serveFollower options logs cores linking follower onSignal
  case served of
    Left (IndexRefused failure) -> failWith ("Cannot open the index: " <> describeOpenFailure failure)
    Left failure -> failWith (followFailure (describeFollowFailure failure))
    -- The line of the failure is in the log already
    Right (Just _) -> exitFailure
    Right Nothing -> pure ()

-- | Serves the answers of a follower with so many cores, and keeps the
-- follower up to date with the node, until a signal or a failure that
-- stops the follower: the line of that failure, when one stopped it.
serveFollower :: Options -> Log -> Int -> Linking -> Follower -> (IO () -> IO ()) -> IO (Maybe String)
serveFollower options logs cores linking follower onSignal = do
  node <- newNode options.network linking.rpc linking.version linking.runBy FromBlockFiles
  gate <- newGate (turnsOn cores)
  best <- withLayers follower (\layers -> pure (confirmed layers).best)
  let ready = do
        say ("Serving blocks 0 to " <> show best <> " on " <> options.host <> ":" <> show options.port <> " with " <> show cores <> " cores.")
        say ("It follows the node through its RPC at " <> linking.described <> " and its ZeroMQ notifications.")
      limits = HealthLimits {blockTimeout = options.blockTimeout, txTimeout = options.txTimeout}
      answers = nodeAnswers (const id) limits (showVersion version) node
      app = compressed (application (logLine logs) defaultLimits gate (followedSource options.network answers follower))
      -- Ends with the line of a failure, which closes the server: a stop
      -- of the server cancels it instead
      following = do
        ended <- trySync (withNodeTiming (logLine logs) node (wholeIndex (logLine logs) node follower) (\timing -> followLoop (logLine logs) timing follower))
        let why = followFailure (either show (either id describeFollowFailure) ended)
        -- The server closes whatever its line does. The log gives up a
        -- line that it cannot write, and nothing else of the line keeps
        -- the server open
        _ <- trySync (logLine logs why)
        pure (Just why)
  serveBeside logs Listen {host = options.host, port = options.port, ready} onSignal Work {run = following, halt = \_ -> pure ()} app

-- | The line of a failure of the follower, from its sentence.
followFailure :: String -> String
followFailure why = "Cannot follow the chain: " <> why

-- | Whether the first block of an index is the first block of a
-- network.
firstBlockOf :: Network -> Index -> Bool
firstBlockOf network opened = maybe False (\entry -> headerHash entry.header == headerHash network.genesisHeader) (blockAt opened.blocks 0)
