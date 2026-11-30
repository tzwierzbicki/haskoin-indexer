{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The program of the indexer: one command, which builds the index the
-- first time, then opens it and answers the routes of haskoin-store
-- until it is told to stop.
--
-- The program does the input and the output only: the options
-- ("Options"), the lines of the build ("Progress"), the signals and the
-- server. The rest is the library.
--
-- __Cores.__ The first build uses every core of the runtime, which is
-- every core of the machine by default (@-N@). The server then answers
-- with fewer, @--cores@: a question runs its reads in parallel already,
-- and more cores made the transactions of a block and the balances of a
-- wallet slower (decision 8 and "Through HTTP" of @architecture.md@).
--
-- __Stopping.__ SIGINT and SIGTERM stop the program. During the build,
-- they stop it where it is, and the next start goes on from the last
-- step that the build completed. When it serves, the server stops
-- taking connections, gives the requests that run five seconds to end,
-- and closes the index.
module Main (main) where

import Control.Concurrent (MVar, myThreadId, newMVar, setNumCapabilities, throwTo, withMVar)
import Control.Exception (AsyncException (..), catch, throwIO, try)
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
import Haskoin.Indexer.Files.Manifest (Manifest (..), manifestPath)
import Haskoin.Indexer.Node.BlocksFolder (openBlocksFolder)
import Haskoin.Indexer.Settled.Index (Index (..), describeOpenFailure, withIndex)
import Haskoin.Indexer.Settled.Index qualified as Index
import Haskoin.Indexer.Web.Answers (settledAnswers)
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
  stop <- newIORef (throwTo thread UserInterrupt)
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

-- | Opens the index and serves it until a signal, given what sets the
-- action of a signal.
serve :: Options -> FilePath -> FilePath -> (IO () -> IO ()) -> IO ()
serve options node index onSignal = do
  machine <- getNumProcessors
  let cores = min options.cores machine
  setNumCapabilities cores
  folder <- openBlocksFolder options.network node
  logLock <- newMVar ()
  gate <- newGate
  let address = options.host <> ":" <> show options.port
  opened <- withIndex (Index.settingsFor index) folder $ \opened -> do
    unless (firstBlockOf options.network opened) $
      failWith ("The index in " <> index <> " is not one of the network " <> options.network.name <> ": its first block is another.")
    let top = opened.manifest.height
        ready = do
          putStrLn ("Serving blocks 0 to " <> show top <> " on " <> address <> " with " <> show cores <> " cores.")
          putStrLn "The indexer does not follow the chain yet: it answers from these blocks only."
        settings =
          Warp.setHost (fromString options.host)
            . Warp.setPort options.port
            . Warp.setBeforeMainLoop ready
            . Warp.setInstallShutdownHandler (\close -> onSignal (putStrLn "Stopping." >> close))
            . Warp.setGracefulShutdownTimeout (Just 5)
            $ Warp.defaultSettings
        app = application (logLine logLock) defaultLimits gate (settledAnswers (showVersion version) opened)
    Warp.runSettings settings app `catch` \(e :: IOException) ->
      -- The description of the system, such as "Address already in use":
      -- the kind of the error alone ("resource busy") says less
      failWith ("Cannot serve on " <> address <> ": " <> e.ioe_description <> ".")
  either (failWith . ("Cannot open the index: " <>) . describeOpenFailure) (const (putStrLn "Stopped.")) opened

-- | Whether the first block of the index is the first block of a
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
