{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The program of the indexer: one command, which builds the index the
-- first time, then opens it, follows the node, and answers the routes of
-- haskoin-store until it is told to stop.
--
-- The program does the input and the output only: the options
-- ("Haskoin.Indexer.Options"), the lines of the build ("Progress"), the
-- signals, the server and the threads. The rest is the library.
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
-- __The version of the node.__ The program asks the node its version
-- before the build, and warns when it is not the release of Bitcoin Core
-- that the indexer is checked against ("Haskoin.Indexer.Node.Version"),
-- but goes on. The build reads only files: a node that does not answer
-- within 5 seconds delays it no more, and the follower asks again.
--
-- __Cores.__ The first build and the start of the follower use every
-- core of the machine by default (@-N@), or @--build-cores@: the runtime
-- gets that many capabilities, and the build plans that many tasks. The
-- server then answers with fewer, @--cores@: a question runs its reads in
-- parallel already, and more cores made the transactions of a block and
-- the balances of a wallet slower (decision 8 and "Through HTTP" of
-- @architecture.md@).
--
-- __Stopping.__ SIGINT and SIGTERM stop the program, which says so at
-- once. During the build, they stop it where it is, and the next start
-- goes on from the last step that the build completed. During the start
-- of the follower, they stop it too, in a fold included. When it serves,
-- the server stops taking connections, gives the requests that run five
-- seconds to end, and the follower stops where it is, in a fold too, and
-- closes the index. The next start undoes what a fold that stopped left.
module Main (main) where

import Control.Concurrent (MVar, myThreadId, newEmptyMVar, newMVar, putMVar, readMVar, setNumCapabilities, throwTo, withMVar)
import Control.Concurrent.Async (withAsync)
import Control.Exception (AsyncException (..), SomeAsyncException, SomeException, catch, fromException, throwIO, try)
import Control.Monad (join, unless)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List (isPrefixOf)
import Data.String (fromString)
import Data.Version (showVersion)
import GHC.Clock (getMonotonicTime)
import GHC.Conc (getNumProcessors)
import GHC.IO.Exception (IOException (..))
import Haskoin.Block.Common (headerHash)
import Haskoin.Indexer.Build.FirstBuild (Event (..), describeBuildFailure, firstBuild, settingsFor)
import Haskoin.Indexer.Build.FirstBuild qualified as Build
import Haskoin.Indexer.Build.ScanFiles (ScanFolders (..))
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), blockAt)
import Haskoin.Indexer.Files.Manifest (manifestPath)
import Haskoin.Indexer.Follow (FollowFailure (..), Follower, describeFollowFailure, followSettings, withFollower, withLayers)
import Haskoin.Indexer.Follow.Loop (followLoop)
import Haskoin.Indexer.Follow.Node (newNode, withNodeTiming)
import Haskoin.Indexer.Layers (Layers (..), confirmed)
import Haskoin.Indexer.Node.BlocksFolder (openBlocksFolder)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index (Index (..), describeOpenFailure)
import Haskoin.Indexer.Settled.Index qualified as Index
import Haskoin.Indexer.Node.Rpc (Rpc, describeRpcAddress, newRpc, nodeVersion)
import Haskoin.Indexer.Node.Version (NodeVersion, versionWarning)
import Haskoin.Indexer.Web.Answers (followedSource, nodeAnswers)
import Haskoin.Indexer.Web.Application (application, newGate)
import Haskoin.Indexer.Web.Health (HealthLimits (..))
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Network.Data (Network (..))
import Network.Wai.Handler.Warp qualified as Warp
import Haskoin.Indexer.Options (Options (..), blocksPath, buildCoresOn, cookiePath, readOptions, rpcAddressOf, serverCoresOn)
import Paths_haskoin_indexer (version)
import Progress (eventLine, progressLine)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, doesFileExist, getHomeDirectory, listDirectory)
import System.Exit (exitFailure)
import System.FilePath ((</>))
import System.IO (BufferMode (..), hPutStrLn, hSetBuffering, stderr, stdout)
import System.Posix.Signals (Handler (..), installHandler, sigINT, sigTERM)
import System.Timeout (timeout)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  options <- readOptions
  home <- getHomeDirectory
  let folder = maybe (home </> ".bitcoin") id options.node
      node = blocksPath options.network folder
      index = maybe (home </> ".haskoin-indexer" </> options.network.name) id options.index
  rpcAddress <- either failWith pure (rpcAddressOf options)
  rpc <- newRpc rpcAddress (cookiePath options.network folder)
  -- A signal stops the build where it is, and the server when it serves.
  -- What it does changes once the server runs.
  thread <- myThreadId
  stop <- newIORef (stopping >> throwTo thread UserInterrupt)
  mapM_ (\signal -> installHandler signal (Catch (join (readIORef stop))) Nothing) [sigINT, sigTERM]
  stopped <- try $ do
    started <- startVersion rpc
    build options node index
    serve options node index (Linking rpc (describeRpcAddress rpcAddress) started) (writeIORef stop)
  case stopped of
    Left UserInterrupt -> putStrLn "Stopped."
    Left other -> throwIO other
    Right () -> pure ()

-- | The version of the node, if its RPC answers within 5 seconds, after
-- the line that warns of a version that the indexer is not checked
-- against.
startVersion :: Rpc -> IO (Maybe NodeVersion)
startVersion rpc =
  timeout 5000000 (nodeVersion rpc) >>= \case
    Just (Right said) -> Just said <$ mapM_ (hPutStrLn stderr) (versionWarning said)
    _ -> pure Nothing

-- | Builds the index when it has no manifest, and tidies the temporary
-- files of a build that ended otherwise.
build :: Options -> FilePath -> FilePath -> IO ()
build options node index = do
  blocks <- hasBlockFiles node
  unless blocks $ failWith ("No block files in " <> node <> ": give the data folder of a Bitcoin Core node of " <> options.network.name <> " with --node.")
  built <- doesFileExist (manifestPath index)
  let temporary = maybe index id options.temporary
  createDirectoryIfMissing True index
  createDirectoryIfMissing True temporary
  unless built $ do
    putStrLn ("Building the index in " <> index <> " from the block files in " <> node <> ".")
    putStrLn "This takes a while. If the program stops, the next start goes on from the last step done."
  cores <- (`buildCoresOn` options) <$> getNumProcessors
  setNumCapabilities cores
  folder <- openBlocksFolder options.network node
  lastLine <- newIORef =<< getMonotonicTime
  let settings = (settingsFor (ScanFolders index temporary)) {Build.memory = options.buildMemory, Build.processors = Just cores}
      said line = getMonotonicTime >>= writeIORef lastLine >> putStrLn line
      tell = \case
        Finished {} | built -> pure ()
        Progress step done total -> do
          quiet <- (\now before -> now - before < progressSeconds) <$> getMonotonicTime <*> readIORef lastLine
          unless quiet (mapM_ said (progressLine step done total))
        event -> mapM_ said (eventLine event)
  firstBuild settings folder tell >>= either (failWith . ("The build stopped: " <>) . describeBuildFailure) (const (pure ()))

-- | The seconds after a line of the build before the next line that
-- says how far a step is.
progressSeconds :: Double
progressSeconds = 5

-- | Whether a folder holds the block files of a node.
hasBlockFiles :: FilePath -> IO Bool
hasBlockFiles folder = do
  exists <- doesDirectoryExist folder
  if exists then any ("blk" `isPrefixOf`) <$> listDirectory folder else pure False

-- | The RPC of the node, how the program names it, and the version that
-- the node gave at the start.
data Linking = Linking
  { rpc :: !Rpc,
    described :: !String,
    version :: !(Maybe NodeVersion)
  }

-- | Starts the follower of the index, and serves its answers until a
-- signal, or until the follower stops, given the RPC of the node and what
-- sets the action of a signal.
serve :: Options -> FilePath -> FilePath -> Linking -> (IO () -> IO ()) -> IO ()
serve options node index linking onSignal = do
  folder <- openBlocksFolder options.network node
  putStrLn "Opening the index and reading the node's newer blocks."
  served <- withFollower (followSettings (Index.settingsFor index)) folder Nothing $ \follower -> do
    ours <- withLayers follower (\layers -> pure (firstBlockOf options.network layers.settled))
    unless ours $
      failWith ("The index in " <> index <> " is not one of the network " <> options.network.name <> ": its first block is another.")
    cores <- (`serverCoresOn` options) <$> getNumProcessors
    setNumCapabilities cores
    serveFollower options cores linking follower onSignal
  case served of
    Left (IndexRefused failure) -> failWith ("Cannot open the index: " <> describeOpenFailure failure)
    Left failure -> failWith (followFailure (describeFollowFailure failure))
    -- The line of the failure is in the log already
    Right (Just _) -> exitFailure
    Right Nothing -> putStrLn "Stopped."

-- | Serves the answers of a follower with so many cores, and keeps the
-- follower up to date with the node, until a signal or a failure that
-- stops the follower: the line of that failure, when one stopped it.
serveFollower :: Options -> Int -> Linking -> Follower -> (IO () -> IO ()) -> IO (Maybe String)
serveFollower options cores linking follower onSignal = do
  logLock <- newMVar ()
  node <- newNode options.network linking.rpc linking.version
  gate <- newGate
  -- What closes the server, once it listens
  closer <- newEmptyMVar
  stopped <- newIORef Nothing
  best <- withLayers follower (\layers -> pure (confirmed layers).best)
  let address = options.host <> ":" <> show options.port
      ready = do
        putStrLn ("Serving blocks 0 to " <> show best <> " on " <> address <> " with " <> show cores <> " cores.")
        putStrLn ("It follows the node through its RPC at " <> linking.described <> " and its ZeroMQ notifications.")
      settings =
        Warp.setHost (fromString options.host)
          . Warp.setPort options.port
          . Warp.setBeforeMainLoop ready
          . Warp.setInstallShutdownHandler (\close -> putMVar closer close >> onSignal (stopping >> close))
          . Warp.setGracefulShutdownTimeout (Just 5)
          $ Warp.defaultSettings
      limits = HealthLimits {blockTimeout = options.blockTimeout, txTimeout = options.txTimeout}
      answers = nodeAnswers limits (showVersion version) node
      app = application (logLine logLock) defaultLimits gate (followedSource options.network answers follower)
      -- Ends with the line of a failure, and closes the server: a stop of
      -- the server cancels it instead
      following = do
        ended <- trySync (withNodeTiming (logLine logLock) node follower (\timing -> followLoop (logLine logLock) timing follower))
        let why = followFailure (either show describeFollowFailure ended)
        writeIORef stopped (Just why)
        logLine logLock why
        join (readMVar closer)
  withAsync following $ \_ ->
    Warp.runSettings settings app `catch` \(e :: IOException) ->
      -- The description of the system, such as "Address already in use":
      -- the kind of the error alone ("resource busy") says less
      failWith ("Cannot serve on " <> address <> ": " <> e.ioe_description <> ".")
  readIORef stopped

-- | Says that a signal stops the program.
stopping :: IO ()
stopping = putStrLn "Stopping."

-- | The line of a failure of the follower, from its sentence.
followFailure :: String -> String
followFailure why = "Cannot follow the chain: " <> why

-- | An action, or the exception that it threw, unless the exception came
-- from another thread: a stop is not caught.
trySync :: IO a -> IO (Either SomeException a)
trySync action =
  try action >>= \case
    Left e | Just (_ :: SomeAsyncException) <- fromException e -> throwIO e
    other -> pure other

-- | Whether the first block of an index is the first block of a
-- network.
firstBlockOf :: Network -> Index -> Bool
firstBlockOf network opened = maybe False (\entry -> headerHash entry.header == headerHash network.genesisHeader) (blockAt opened.blocks 0)

-- | A line of the log of the server, on the standard error, one at a
-- time.
logLine :: MVar () -> String -> IO ()
logLine lock line = withMVar lock (\() -> hPutStrLn stderr line)

-- | Ends the program with a message on the standard error.
failWith :: String -> IO a
failWith message = hPutStrLn stderr message >> exitFailure
