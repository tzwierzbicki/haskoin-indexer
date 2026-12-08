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
-- __The node.__ Without @--node@, the indexer runs a node of its own
-- ("Haskoin.Indexer.Managed.Node"), of Bitcoin Core or of Bitcoin Cash
-- Node by the network. It first asks each @bitcoind@ that it finds what
-- it is, and runs none of the other chain
-- ("Haskoin.Indexer.Managed.Program"). Before the first start of that
-- node, it asks the user when the machine shows that the user has a node
-- already ("Haskoin.Indexer.Managed.Choice"), finds or downloads
-- the program @bitcoind@, after a question before a download
-- ("Haskoin.Indexer.Managed.Fetch"), and refuses a
-- drive that is too small ("Haskoin.Indexer.Managed.Room"). It then
-- starts the node, waits until the node has the chain when the index is
-- still to build ("Haskoin.Indexer.Managed.Sync"), and goes on as with a
-- node that the user runs. It stops the node last, after the server and
-- the follower. With @--node@, it starts and stops nothing.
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
-- next in turn ('connectionsInTurn'): the runtime would move it to a core
-- that sleeps.
--
-- __The time slice.__ The program is linked with a time slice of 1 ms
-- (@-C0.001@ in @package.yaml@), in place of GHC's 20 ms. A thread runs
-- for a slice before the next thread of its core, so a light request that
-- comes to the core of a page of 200,000 items waits until the slice of
-- the page ends. The shorter slice cut the 99th percentile of such
-- requests to about a third, for an idle server that wakes more often
-- ("Why the runtime keeps its default options, all but the slice" of
-- @architecture.md@). @+RTS -C0.02 -RTS@ gives GHC's slice back.
--
-- __Memory.__ While it serves, a thread collects the whole heap every 10
-- seconds ('freeReceiveBuffers'): else, with the recv of Hackage, the
-- memory that Warp receives the requests in waits for a major collection,
-- which a load of small requests brings too seldom. The copy of recv that
-- this repository builds with does not need it.
--
-- __Stopping.__ SIGINT and SIGTERM stop the program, which says so at
-- once. During the build, they stop it where it is, and the next start
-- goes on from the last step that the build completed. During the start
-- of the follower, they stop it too, in a fold included. When it serves,
-- the server stops taking connections, gives the requests that run five
-- seconds to end, and the follower stops where it is, in a fold too, and
-- closes the index. The next start undoes what a fold that stopped left.
--
-- __Its lines.__ No line of the program ever stops what the program does
-- ('written'): a line that its output refuses is lost, and one that its
-- output does not take within a second is given up. The lines of the
-- start, the build, the download and the stop go to the standard output
-- ('say'), the warnings and the message of a failure to the standard
-- error ('warn', 'failWith'), and what happens while the indexer serves
-- to the log, on the standard error too ('logLine'). So on an output
-- whose reader has ended, as after @| tee@ that the same Ctrl-C stopped,
-- the stop goes on, its node included, prints no error, and the program
-- ends with the code 0. With a log that nobody reads, the indexer follows
-- its node, starts it again when it ends, and answers the requests that
-- write a line; a failure of the follower still stops the server, with
-- the code 1. On an output that a reader does not read, as a full pipe,
-- a line is given up after a second, and the end of the process waits
-- for the reader, after the node has stopped.
module Main (main) where

import Control.Concurrent (MVar, forkOnWithUnmask, modifyMVar_, myThreadId, newEmptyMVar, newMVar, putMVar, readMVar, setNumCapabilities, threadDelay, throwTo)
import Control.Concurrent.Async (withAsync)
import Control.Exception (AsyncException (..), SomeAsyncException, SomeException, catch, fromException, throwIO, try)
import Control.Monad (forM, forever, join, unless, void, when, (>=>))
import Data.Functor ((<&>))
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.Maybe (fromMaybe, isJust)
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
import Haskoin.Indexer.Follow.Node (RunBy (..), newNode, wholeIndex, withNodeTiming)
import Haskoin.Indexer.FolderLock (Guarded (..), Locked, aloneOf, describeAlone, describeLockRefusal, lockFolder, releaseFolder, sameFolder)
import Haskoin.Indexer.Layers (Layers (..), confirmed)
import Haskoin.Indexer.Build.Drive (freeBytes)
import Haskoin.Indexer.Managed.Answer (saysYes, saysYesOrNothing)
import Haskoin.Indexer.Managed.Choice (Facts (..), FirstStart (..), NodeChoice (..), Sign, cannotAsk, filesSign, firstStart, nodeChoice, programSign, question, refusal)
import Haskoin.Indexer.Managed.Command (NodeSettings (..))
import Haskoin.Indexer.Managed.Fetch (askIdentity, cannotAskDownload, describeFetchFailure, downloadQuestion, downloadRefused, fetchBitcoind, findDownloaded, findGiven, findOnPath, noArchive, ownBitcoind)
import Haskoin.Indexer.Managed.Node (NodeEvent (..), describeNodeEvent, describeStartFailure, withManagedNode)
import Haskoin.Indexer.Managed.Nodes (LinkedNode (..), catchSignals, newSignals, withLinkedNode)
import Haskoin.Indexer.Managed.Nodes qualified as Nodes
import Haskoin.Indexer.Managed.Program (Bitcoind (..), Place (..), choose, describeBitcoind)
import Haskoin.Indexer.Managed.Release (Archive (..), Download (..), archiveFor, downloadOf, megabytes)
import Haskoin.Indexer.Managed.Room (Drives (..), shortOf)
import Haskoin.Indexer.Managed.Sync (ChainState (..), awaitChain, expiredAtFirstStart, readiness)
import Haskoin.Indexer.Node.BlocksFolder (describeSurveyError, firstFileNetworks, hasBlockFiles, openBlocksFolder, otherNetworks)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index (Index (..), describeOpenFailure)
import Haskoin.Indexer.Settled.Index qualified as Index
import Haskoin.Indexer.Node.Rpc (Rpc, RpcAddress (..), describeRpcAddress, newRpc, nodeVersion)
import Haskoin.Indexer.Node.Rpc qualified as Rpc
import Haskoin.Indexer.Node.Splits (chainMismatch, describeMismatch)
import Haskoin.Indexer.Node.Version (NodeVersion, versionWarning, wrongClient)
import Haskoin.Indexer.Networks (Client (..), NetworkFacts (..), factsOf)
import Haskoin.Indexer.Web.Answers (followedSource, nodeAnswers)
import Haskoin.Indexer.Web.Application (application)
import Haskoin.Indexer.Web.Compress (compressed)
import Haskoin.Indexer.Web.Gate (newGate, turnsOn)
import Haskoin.Indexer.Web.Health (HealthLimits (..))
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Network.Data (Network (..))
import Network.HTTP.Client.TLS (newTlsManager)
import Network.Wai.Handler.Warp qualified as Warp
import Haskoin.Indexer.Options (Options (..), blocksPath, buildCoresOn, cookiePath, readOptions, rpcAddressOf, serverCoresOn)
import Haskoin.Indexer.Wallet.Mode.Folder (readHolds)
import Haskoin.Indexer.Wallet.Mode.Start (askedOf, refusalBeforeWalletMode, startOf)
import Paths_haskoin_indexer (version)
import Progress (eventLine, progressLine)
import System.Directory (canonicalizePath, createDirectoryIfMissing, doesDirectoryExist, doesFileExist, getHomeDirectory, makeAbsolute)
import System.Exit (exitFailure)
import System.FilePath (dropTrailingPathSeparator, takeDirectory, (</>))
import System.IO (BufferMode (..), hFlush, hIsTerminalDevice, hPutStrLn, hSetBuffering, stderr, stdin, stdout)
import System.IO.Error (catchIOError)
import System.Info (arch)
import System.Mem (performMajorGC)
import System.Posix.Files (deviceID, getFileStatus)
import System.Timeout (timeout)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  -- A line of the log in one write, which a full pipe takes whole or not
  -- at all ('logLine'): unbuffered, it is written a character at a time
  hSetBuffering stderr LineBuffering
  options <- readOptions
  home <- getHomeDirectory
  choice <- either failWith pure (nodeChoice options)
  let index = fromMaybe (indexerHome home </> options.network.name) options.index
  -- Before anything else uses the folder. The lock lasts until the
  -- process ends: nothing closes its descriptors.
  _ <- holdLock home IndexFolder index
  -- Before the node is chosen: the node of the whole index keeps every
  -- block
  wholeIndexOnly options index
  logs <- newLog
  -- A signal stops the build where it is, and the server when it serves.
  -- What it does changes once the server runs. Only the first signal
  -- counts: a second one finds a program that stops already, which waits
  -- for its node ("Haskoin.Indexer.Managed.Nodes").
  thread <- myThreadId
  signals <- newSignals (stoppingThen (throwTo thread UserInterrupt))
  catchSignals signals
  let onSignal = Nodes.onSignal signals
  stopped <- try $ case choice of
    TheirNode folder -> do
      rpcAddress <- either failWith pure (rpcAddressOf options)
      rpc <- newRpc rpcAddress (cookiePath options.network folder)
      run options logs home folder index rpc rpcAddress RunByUser onSignal
    OwnNode -> ownNode options logs home index onSignal
  case stopped of
    Left UserInterrupt -> say "Stopped."
    Left other -> throwIO other
    Right () -> say "Stopped."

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
  -- One spelling of the path, from the root, with no link: bitcoind
  -- needs a path from the root, and the indexer finds its node again by
  -- this path among the arguments of the process
  folder <- dropTrailingPathSeparator <$> canonicalizePath (fromMaybe (index </> "node") options.nodeData)
  let network = options.network
      download = downloadOf (factsOf network).client
      kept = ownBitcoind (indexerHome home) download
  -- What each bitcoind is, before a question: one of the other chain is
  -- no sign of a node of the network, and does not run
  given <- forM options.bitcoind $ findGiven >=> either (\path -> failWith ("The option --bitcoind names no program that this user can run: " <> path <> ".")) pure
  onPath <- if isJust given then pure Nothing else findOnPath
  downloaded <- if isJust given then pure Nothing else findDownloaded kept
  (passed, chosen) <- either failWith pure (choose network given onPath downloaded)
  files <- filesOf network (home </> ".bitcoin")
  facts <- Facts <$> doesDirectoryExist folder <*> pure files <*> pure (programSign network =<< onPath) <*> hIsTerminalDevice stdin
  -- A folder that is there may hold the node of another indexer: locked
  -- before a question or a download. One that is not there is locked
  -- after the questions, which ask whether it is there, so that a start
  -- that stops at one leaves no folder behind
  early <- if facts.started then Just <$> holdLock home NodeFolder folder else pure Nothing
  case firstStart options facts of
    Start -> pure ()
    CannotAsk sign -> failWith (cannotAsk network sign)
    Ask sign -> do
      answer <- ask (question network sign folder)
      unless (saysYes answer) (failWith (refusal sign))
  -- Before anything is downloaded
  first <- not <$> hasBlockFiles (blocksPath network folder)
  when first $ do
    drives <- drivesOf folder index
    mapM_ failWith (shortOf network folder index drives)
  mapM_ say passed
  program <- bitcoindFor network download kept chosen
  let settings ports = NodeSettings {binary = program, folder, network, ports}
  -- Before the node is found or started
  _ <- maybe (holdLock home NodeFolder folder) pure early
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

-- | The folder of the indexer in the home folder, given the home folder:
-- the default folders of the indexes, the program bitcoind that the
-- indexer downloads, and the locks of "Haskoin.Indexer.FolderLock".
indexerHome :: FilePath -> FilePath
indexerHome home = home </> ".haskoin-indexer"

-- | Locks a folder for this process, given the home folder, or ends the
-- program with the reason ("Haskoin.Indexer.FolderLock"). The log says
-- when the lock is in one place only.
holdLock :: FilePath -> Guarded -> FilePath -> IO Locked
holdLock home guarded folder =
  lockFolder (indexerHome home </> "locks") guarded folder >>= \case
    Left why -> failWith (describeLockRefusal guarded folder why)
    Right locked -> locked <$ mapM_ (warn . describeAlone folder) (aloneOf locked)

-- | Ends the program unless the folder of the index is one of the whole
-- index, or none yet: the program has no option of wallet mode yet
-- ("Haskoin.Indexer.Wallet.Mode.Start").
wholeIndexOnly :: Options -> FilePath -> IO ()
wholeIndexOnly options index = do
  holds <- readHolds index
  mapM_ failWith (refusalBeforeWalletMode index (startOf holds (askedOf options)))

-- | Writes the line of an event of the node: on the standard output for
-- what a start and a stop do, and in the log for what happens to the
-- node while the indexer serves.
tellNode :: Log -> NodeEvent -> IO ()
tellNode logs event = case event of
  Ended {} -> logLine logs line
  NotStarted {} -> logLine logs line
  Again -> logLine logs line
  _ -> say line
  where
    line = describeNodeEvent event

-- | The program of the node of the indexer on a network, given the
-- release that it downloads, where it keeps it, and the program chosen,
-- if any: when there is none, it downloads one.
bitcoindFor :: Network -> Download -> FilePath -> Maybe Bitcoind -> IO FilePath
bitcoindFor network download kept = \case
  Just found -> found.path <$ say (describeBitcoind network found)
  Nothing -> case archiveFor download arch of
    Nothing -> failWith (noArchive download arch)
    Just archive -> do
      terminal <- hIsTerminalDevice stdin
      unless terminal (failWith (cannotAskDownload download))
      -- The end of the input is not the Enter key: no download
      answer <- maybe "no" id <$> askLine (downloadQuestion download archive kept)
      unless (saysYesOrNothing answer) (failWith (downloadRefused download))
      say ("Downloading " <> download.program <> " " <> download.release <> ".")
      manager <- newTlsManager
      let told size = say ("Downloaded " <> show (megabytes size) <> " MB.")
      fetchBitcoind manager archive kept told >>= either (failWith . describeFetchFailure download) pure
      say ("Its SHA-256 is the one that the indexer holds for this archive: " <> archive.sha256 <> ".")
      identity <- askIdentity kept
      kept <$ say (describeBitcoind network (Bitcoind Downloaded kept identity))

-- | The sign of the block files of the default folder of the nodes, for
-- a network: see "Haskoin.Indexer.Managed.Choice". A folder whose files
-- cannot be read is a sign, as one of the network.
filesOf :: Network -> FilePath -> IO (Maybe Sign)
filesOf network theirs = do
  let blocks = blocksPath network theirs
  there <- hasBlockFiles blocks
  if not there
    then pure Nothing
    else do
      found <- (firstFileNetworks =<< openBlocksFolder network blocks) `catchIOError` const (pure [])
      pure (filesSign network theirs found)

-- | Asks a question on the standard output, and reads the answer on the
-- same line: 'Nothing' when the input ends before an answer, or when the
-- output does not take the question ('written').
askLine :: String -> IO (Maybe String)
askLine text = do
  -- A question that cannot be shown gets no answer
  shown <- written (putStr text >> hFlush stdout)
  if shown /= Written then pure Nothing else (Just <$> getLine) `catchIOError` const (pure Nothing)

-- | Asks a question whose answer is a no when none comes.
ask :: String -> IO String
ask text = maybe "" id <$> askLine text

-- | The room on the drives of the data folder of the node and of the
-- folder of the index, which may not be there yet: the room of the
-- folder above them that is.
drivesOf :: FilePath -> FilePath -> IO Drives
drivesOf node index = do
  nodeAt <- existing node
  indexAt <- existing =<< makeAbsolute index
  Drives <$> freeBytes nodeAt <*> freeBytes indexAt <*> ((==) <$> device nodeAt <*> device indexAt)
  where
    device path = deviceID <$> getFileStatus path
    existing path = do
      there <- doesDirectoryExist path
      if there || takeDirectory path == path then pure path else existing (takeDirectory path)

-- | The version of the node, if its RPC answers within 5 seconds, after
-- the line that warns of a version that the indexer is not checked
-- against. It stops the program on a node of a program of another chain,
-- given how the address of its RPC is written.
startVersion :: Network -> String -> Rpc -> IO (Maybe NodeVersion)
startVersion network address rpc =
  timeout 5000000 (nodeVersion rpc) >>= \case
    Just (Right said) -> do
      mapM_ failWith (wrongClient address network said)
      Just said <$ mapM_ warn (versionWarning (factsOf network).client said)
    _ -> pure Nothing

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
  node <- newNode options.network linking.rpc linking.version linking.runBy
  gate <- newGate (turnsOn cores)
  turn <- newIORef 0
  -- What closes the server, once it listens
  closer <- newEmptyMVar
  stopped <- newIORef Nothing
  best <- withLayers follower (\layers -> pure (confirmed layers).best)
  let address = options.host <> ":" <> show options.port
      ready = do
        say ("Serving blocks 0 to " <> show best <> " on " <> address <> " with " <> show cores <> " cores.")
        say ("It follows the node through its RPC at " <> linking.described <> " and its ZeroMQ notifications.")
      settings =
        Warp.setHost (fromString options.host)
          . Warp.setPort options.port
          . Warp.setBeforeMainLoop ready
          . Warp.setInstallShutdownHandler (\close -> putMVar closer close >> onSignal (stoppingThen close))
          . Warp.setGracefulShutdownTimeout (Just 5)
          . Warp.setFork (connectionsInTurn turn)
          -- Warp's own handler writes the same line on the standard
          -- error, outside the log: a full one held the thread of the
          -- connection, a broken one ended it
          . Warp.setOnException (\_ e -> when (Warp.defaultShouldDisplayException e) (logLine logs (show e)))
          $ Warp.defaultSettings
      limits = HealthLimits {blockTimeout = options.blockTimeout, txTimeout = options.txTimeout}
      answers = nodeAnswers limits (showVersion version) node
      app = compressed (application (logLine logs) defaultLimits gate (followedSource options.network answers follower))
      -- Ends with the line of a failure, and closes the server: a stop of
      -- the server cancels it instead
      following = do
        ended <- trySync (withNodeTiming (logLine logs) node (wholeIndex (logLine logs) node follower) (\timing -> followLoop (logLine logs) timing follower))
        let why = followFailure (either show (either id describeFollowFailure) ended)
        writeIORef stopped (Just why)
        -- The server closes whatever its line does. The log gives up a
        -- line that it cannot write, and nothing else of the line keeps
        -- the server open. Not `finally`: a stop cancels this thread,
        -- whose wait for the closer would then hold the stop when the
        -- server never listened
        _ <- trySync (logLine logs why)
        join (readMVar closer)
  withAsync following $ \_ -> withAsync freeReceiveBuffers $ \_ ->
    Warp.runSettings settings app `catch` \(e :: IOException) ->
      -- The description of the system, such as "Address already in use":
      -- the kind of the error alone ("resource busy") says less
      failWith ("Cannot serve on " <> address <> ": " <> e.ioe_description <> ".")
  readIORef stopped

-- | How Warp starts the thread of each connection: on the cores of the
-- runtime in turn, and held on its core.
--
-- GHC's runtime moves a thread that waits for its core to a core that has
-- nothing to run, and wakes that core. When one client asks one
-- transaction at a time, the thread of its connection so ran each
-- request on a core that had slept, slower, with its caches emptied in
-- the deep sleep. On testnet4 inside 4 cores, one such request took 148
-- to 158 µs of processor time, and 308 to 329 µs from the client's
-- side; held on its core, 72 µs and 89 to 90 µs (2026-12-05). The
-- threads that a question started for each of its reads had kept every
-- core awake, at a cost under load: since the reads from memory start
-- none ("Haskoin.Indexer.CacheFirst"), the one client had lost two
-- thirds of its answers a second. Held, the connections share the cores
-- by their count; the threads that a question starts for its parts
-- still move to the cores that have nothing to run. A huge question
-- runs on a thread of its own, not held ("Haskoin.Indexer.Web.Gate"): run
-- on the thread of its connection, a page of 200,000 items kept the light
-- questions of its core waiting, since the runtime moves no held thread.
connectionsInTurn ::
  -- | the count of connections started, which gives the next core
  IORef Int ->
  -- | what the thread of the connection runs
  ((forall a. IO a -> IO a) -> IO ()) ->
  IO ()
connectionsInTurn started connection = do
  core <- atomicModifyIORef' started (\count -> (count + 1, count))
  void (forkOnWithUnmask core connection)

-- | Collects the whole heap every 10 seconds while the server runs, so
-- that the memory that Warp received the requests in goes back to the
-- system.
--
-- Warp reads each connection into blocks of 16 KiB that the package recv
-- takes with @malloc@, outside GHC's heap, and that a finalizer frees once
-- the collector finds a block dead. A connection fills a block with some
-- 200 small requests, so the block outlives the minor collections, and
-- only a major collection frees it. Major collections come when the old
-- generation has doubled, and small requests add little to it: on
-- testnet4, 90 s of @\/health@ at 250,000 answers a second left 1.7 GiB
-- of blocks to free, and each minor collection copied more as they piled
-- up, so that the answers a second fell by a fifth. With this collection,
-- the same load kept the server at 330 MiB, at 283,000 answers a second
-- to the end, for 1 to 2 ms of processor time a collection (18 to 119 ms
-- on mainnet, by the size of the mempool layer, which the collector
-- copies). GHC's own major collection after 0.3 s without work frees the
-- blocks after a burst; this one is for a load with no pause. No setting
-- of Warp reaches the blocks (@architecture.md@, "The cost of each
-- question").
--
-- The @stack.yaml@ of this repository links a copy of recv that takes the
-- blocks in GHC's heap, where the collector counts them and frees them
-- without this collection (@vendor\/README.md@). It stays for a build
-- without that file, such as one of the package from Hackage, which links
-- the recv of Hackage.
freeReceiveBuffers :: IO ()
freeReceiveBuffers = forever (threadDelay 10_000_000 >> performMajorGC)

-- | Says that a signal stops the program, then stops it with an action,
-- which the line never holds back ('say'): on a standard output whose
-- reader had ended, the line threw, and the program went on serving with
-- no signal left to stop it.
stoppingThen :: IO () -> IO ()
stoppingThen action = say "Stopping." >> action

-- | Writes a line of the program on the standard output: its start, its
-- build, the download of its node, its stop. The line is given up when
-- the output does not take it ('written'), and the program goes on.
say :: String -> IO ()
say = void . written . putStrLn

-- | Writes a line on the standard error outside the log of the server, as
-- a warning of the start or the message of a failure, given up as 'say'
-- gives a line up.
warn :: String -> IO ()
warn = void . written . hPutStrLn stderr

-- | What became of a line that the program wrote.
data Written
  = -- | the output took it
    Written
  | -- | the output took nothing for a second
    GivenUp
  | -- | the output refused it
    Failed
  deriving (Eq)

-- | Writes on an output, one second at most, and gives up what the output
-- does not take: no line of the program ever stops what the program does,
-- as its stop, its node, the follower of the chain, a request or the
-- build. A line is information for a reader, and a reader that left or
-- sleeps must not stop the indexer, nor leave half of it running.
--
-- An output whose reader has ended, or that is closed, refuses a write at
-- once: GHC ignores SIGPIPE, so the write fails with EPIPE, or EBADF. The
-- line is lost. On an output that takes nothing, as a full pipe whose
-- reader sleeps, the write waits: it is given up after a second. In the
-- runs, the lines of a stop given up so came out once the reader read
-- again, and a line of the log given up was lost; the end of the process
-- waited for the reader. Only the failures of the write itself are
-- caught: any other failure is seen.
written :: IO () -> IO Written
written write =
  try (timeout 1000000 write) <&> \case
    Right (Just ()) -> Written
    Right Nothing -> GivenUp
    Left (_ :: IOException) -> Failed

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

-- | The log of the server, on the standard error: what the follower, the
-- watch of the node and the requests say while the indexer serves. It
-- holds the time until which it gives its lines up ('logLine').
newtype Log = Log (MVar Double)

-- | A log that writes its lines.
newLog :: IO Log
newLog = Log <$> newMVar 0

-- | Writes a line in the log, one line at a time, as 'written' writes a
-- line: a log that cannot be written never stops the follower, the watch
-- of the node or a request. A failure of the follower still closes the
-- server, whatever its line does.
--
-- Once the output has taken nothing for a second, the log gives its lines
-- up at once for 'quietSeconds', then tries again. Else, while the reader
-- sleeps, each line would hold the thread that writes it for a second,
-- and each thread that waits for its turn after it: a burst of lines, as
-- the blocks of a reorganisation, would hold the follower that many
-- seconds. So a reader that sleeps costs a writer one second every
-- 'quietSeconds' at most, and the lines of those seconds are lost. A
-- broken output refuses each line at once, for the cost of a write.
logLine :: Log -> String -> IO ()
logLine (Log quiet) line = modifyMVar_ quiet $ \until' -> do
  now <- getMonotonicTime
  if now < until'
    then pure until'
    else
      written (hPutStrLn stderr line) <&> \case
        GivenUp -> now + quietSeconds
        _ -> until'

-- | The seconds for which the log gives its lines up after one that the
-- output did not take: see 'logLine'.
quietSeconds :: Double
quietSeconds = 10

-- | Ends the program with a message on the standard error ('warn'): the
-- node, if any, then stops, whatever the message does.
failWith :: String -> IO a
failWith message = warn message >> exitFailure
