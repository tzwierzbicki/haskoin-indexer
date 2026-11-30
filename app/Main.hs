{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The program of the indexer: one command, which builds the index the
-- first time, then opens it, follows the node's files, and answers the
-- routes of haskoin-store until it is told to stop.
--
-- The program does the input and the output only: the options
-- ("Options"), the lines of the build ("Progress"), the signals, the
-- server and the threads. The rest is the library.
--
-- __Following.__ After the build, the follower of the chain opens the
-- index and makes its tip layer from the node's files, with every core
-- of the machine, as the build does. The server then answers from the
-- layers of the follower, and a thread keeps them up to date
-- ("Haskoin.Indexer.Follow.Loop"): every few seconds until the indexer
-- has a connection to its node. A request takes one state of the layers
-- and keeps it until its answer is encoded, so requests are answered
-- during a fold, from the layers before it. A failure of the follower
-- that no later call can mend stops the server, with its reason, and the
-- exit code 1.
--
-- __Cores.__ The first build and the start of the follower use every
-- core of the runtime, which is every core of the machine by default
-- (@-N@). The server then answers with fewer, @--cores@: a question runs
-- its reads in parallel already, and more cores made the transactions of
-- a block and the balances of a wallet slower (decision 8 and "Through
-- HTTP" of @architecture.md@).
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
import Haskoin.Indexer.Follow.Loop (followLoop, timerTiming)
import Haskoin.Indexer.Layers (Layers (..), confirmed)
import Haskoin.Indexer.Node.BlocksFolder (openBlocksFolder)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index (Index (..), describeOpenFailure)
import Haskoin.Indexer.Settled.Index qualified as Index
import Haskoin.Indexer.Web.Answers (followedSource)
import Haskoin.Indexer.Web.Application (application, newGate)
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Network.Data (Network (..))
import Network.Wai.Handler.Warp qualified as Warp
import Options (Options (..), blocksPath, readOptions)
import Paths_haskoin_indexer (version)
import Progress (eventLine, progressLine)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, doesFileExist, getHomeDirectory, listDirectory)
import System.Exit (exitFailure)
import System.FilePath ((</>))
import System.IO (BufferMode (..), hPutStrLn, hSetBuffering, stderr, stdout)
import System.Posix.Signals (Handler (..), installHandler, sigINT, sigTERM)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  options <- readOptions
  home <- getHomeDirectory
  let node = blocksPath options.network (maybe (home </> ".bitcoin") id options.node)
      index = maybe (home </> ".haskoin-indexer" </> options.network.name) id options.index
  -- A signal stops the build where it is, and the server when it serves.
  -- What it does changes once the server runs.
  thread <- myThreadId
  stop <- newIORef (stopping >> throwTo thread UserInterrupt)
  mapM_ (\signal -> installHandler signal (Catch (join (readIORef stop))) Nothing) [sigINT, sigTERM]
  stopped <- try $ do
    build options node index
    serve options node index (writeIORef stop)
  case stopped of
    Left UserInterrupt -> putStrLn "Stopped."
    Left other -> throwIO other
    Right () -> pure ()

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
  folder <- openBlocksFolder options.network node
  lastLine <- newIORef =<< getMonotonicTime
  let settings = (settingsFor (ScanFolders index temporary)) {Build.memory = options.buildMemory}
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

-- | Starts the follower of the index, and serves its answers until a
-- signal, or until the follower stops, given what sets the action of a
-- signal.
serve :: Options -> FilePath -> FilePath -> (IO () -> IO ()) -> IO ()
serve options node index onSignal = do
  folder <- openBlocksFolder options.network node
  putStrLn "Opening the index and reading the node's newer blocks."
  served <- withFollower (followSettings (Index.settingsFor index)) folder Nothing $ \follower -> do
    ours <- withLayers follower (\layers -> pure (firstBlockOf options.network layers.settled))
    unless ours $
      failWith ("The index in " <> index <> " is not one of the network " <> options.network.name <> ": its first block is another.")
    machine <- getNumProcessors
    let cores = min options.cores machine
    setNumCapabilities cores
    serveFollower options cores follower onSignal
  case served of
    Left (IndexRefused failure) -> failWith ("Cannot open the index: " <> describeOpenFailure failure)
    Left failure -> failWith (followFailure (describeFollowFailure failure))
    -- The line of the failure is in the log already
    Right (Just _) -> exitFailure
    Right Nothing -> putStrLn "Stopped."

-- | Serves the answers of a follower with so many cores, and keeps the
-- follower up to date, until a signal or a failure that stops the
-- follower: the line of that failure, when one stopped it.
serveFollower :: Options -> Int -> Follower -> (IO () -> IO ()) -> IO (Maybe String)
serveFollower options cores follower onSignal = do
  logLock <- newMVar ()
  gate <- newGate
  -- What closes the server, once it listens
  closer <- newEmptyMVar
  stopped <- newIORef Nothing
  best <- withLayers follower (\layers -> pure (confirmed layers).best)
  let address = options.host <> ":" <> show options.port
      ready = do
        putStrLn ("Serving blocks 0 to " <> show best <> " on " <> address <> " with " <> show cores <> " cores.")
        putStrLn "It follows the node's block files, but has no connection to the node yet: it has no mempool, and cannot publish a transaction."
      settings =
        Warp.setHost (fromString options.host)
          . Warp.setPort options.port
          . Warp.setBeforeMainLoop ready
          . Warp.setInstallShutdownHandler (\close -> putMVar closer close >> onSignal (stopping >> close))
          . Warp.setGracefulShutdownTimeout (Just 5)
          $ Warp.defaultSettings
      app = application (logLine logLock) defaultLimits gate (followedSource options.network (showVersion version) follower)
      -- Ends with the line of a failure, and closes the server: a stop of
      -- the server cancels it instead
      following = do
        ended <- trySync (followLoop (logLine logLock) timerTiming follower)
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
