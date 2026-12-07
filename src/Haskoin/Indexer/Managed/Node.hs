{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Managed.Node
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The node that the indexer runs: its start, its watch and its stop.
--
-- == The problem
--
-- By default the user runs no node: the indexer starts a @bitcoind@ of
-- its own, in a folder of its own, and stops it when it stops. A node
-- holds the chain in files that a hard stop can damage, and a node that
-- lost its files downloads the chain again, for days. So the indexer
-- must never kill its node, must not start a second one on the same
-- folder, and must find again a node that outlived it.
--
-- == The design
--
-- 'withManagedNode' starts the node, runs an action beside it, and stops
-- the node when the action ends, however it ends.
--
-- __The start.__ The node is a child of the indexer, in a session of
-- its own, so that a Ctrl-C in the terminal reaches the indexer alone,
-- which then stops the node in its turn. It gets its settings as
-- arguments ("Haskoin.Indexer.Managed.Command"), with two ports that the
-- indexer found free on this machine: those of the last run of the node
-- when they still are, so that a user who calls @bitcoin-cli@ on the
-- node keeps its port from one start to the next. The indexer writes the
-- process and the ports in the file @indexer-node@ of the data folder,
-- and what the node writes on its standard error, which is why a start
-- failed, in @indexer-bitcoind.err@ there.
--
-- __A node that is there already.__ An indexer that was killed leaves
-- its node running, which is the safe thing for the node's files. The
-- next start reads @indexer-node@, and when that process still runs with
-- this data folder among its arguments, the indexer takes it as its
-- node, with the ports of the file, and starts none.
--
-- __Ready.__ A node that starts loads its files before its RPC answers,
-- for seconds or minutes. The indexer waits for it, and says what the
-- node says that it does. A node that ends before it answers, at this
-- first start, ends the indexer with the last line of the node's errors:
-- another program holds its folder or its port, or the program is not a
-- @bitcoind@.
--
-- __The watch.__ When the node ends by itself later, the indexer says
-- so, with the last line of the node's errors, and starts it again on
-- the same ports after 5 seconds. A node that ends within a minute of
-- its start waits twice as long each time, up to a minute. The follower
-- of the chain reaches the node again by itself, as it does with a node
-- that the user runs.
--
-- __The stop.__ The indexer sends the node SIGTERM, on which Bitcoin
-- Core and Bitcoin Cash Node stop as on their command @stop@, also while
-- they start, and waits
-- for the process to end, with no limit: a node writes its cache to the
-- drive first, which can take minutes. A second signal to the indexer
-- does not end the wait. The indexer never sends SIGKILL. A node that
-- has ended already, by itself or by the stop of another indexer, is not
-- stopped again: the indexer asks @\/proc@ whether its process still
-- runs, since the thread that waits for the process can learn of its end
-- later.
--
-- What is pure is apart and tested alone: the file @indexer-node@
-- ('renderNodeFile', 'parseNodeFile') and the test of a process by its
-- arguments ('runsOn').
module Haskoin.Indexer.Managed.Node
  ( -- * The node
    ManagedNode,
    NodeEvent (..),
    describeNodeEvent,
    StartFailure (..),
    describeStartFailure,
    Readiness (..),
    withManagedNode,
    nodePorts,

    -- * Pure parts
    NodeFile (..),
    renderNodeFile,
    parseNodeFile,
    runsOn,
    nodeFilePath,
    errorsPath,
  )
where

import Control.Concurrent (MVar, forkIO, newEmptyMVar, putMVar, readMVar, threadDelay, tryReadMVar)
import Control.Concurrent.Async (withAsync)
import Control.Concurrent.STM (TVar, atomically, newTVarIO, readTVarIO, writeTVar)
import Control.Exception (IOException, SomeException, bracket, displayException, mask_, try, uninterruptibleMask_)
import Control.Monad (unless, void)
import Data.ByteString.Char8 qualified as C
import Data.Maybe (isJust, listToMaybe)
import Data.Void (Void)
import GHC.Clock (getMonotonicTime)
import Haskoin.Indexer.Build.Drive (writeDurably)
import Haskoin.Indexer.Managed.Command (NodeSettings (..), Ports (..), nodeArguments)
import Network.Socket (Family (..), SockAddr (..), SocketOption (..), SocketType (..), bind, close, defaultProtocol, setSocketOption, socket, socketPort, tupleToHostAddress)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO (IOMode (..), openBinaryFile)
import System.Posix.Signals (sigTERM, signalProcess)
import System.Posix.Types (ProcessID)
import System.Process (CreateProcess (..), StdStream (..), createProcess, getPid, proc, waitForProcess)
import Text.Read (readMaybe)

-- | What the indexer notes of its node, in the file @indexer-node@ of the
-- node's data folder.
data NodeFile = NodeFile
  { -- | the process of the node
    pid :: !ProcessID,
    ports :: !Ports
  }
  deriving (Eq, Show)

-- | The file @indexer-node@ of a data folder.
nodeFilePath :: FilePath -> FilePath
nodeFilePath folder = folder </> "indexer-node"

-- | The file of a data folder that takes what the node writes on its
-- standard error.
errorsPath :: FilePath -> FilePath
errorsPath folder = folder </> "indexer-bitcoind.err"

-- | The lines of the file @indexer-node@. The port of the notifications
-- is on the line @sequence@, the first notification that it carried, on
-- Bitcoin Cash Node too: the files of the nodes of earlier releases of
-- the indexer stay readable.
renderNodeFile :: NodeFile -> String
renderNodeFile file = unlines ["pid " <> show file.pid, "rpc " <> show file.ports.rpc, "sequence " <> show file.ports.notifications]

-- | What a file @indexer-node@ says, or 'Nothing' for one that the
-- indexer did not write whole.
parseNodeFile :: String -> Maybe NodeFile
parseNodeFile text = case map words (lines text) of
  [["pid", pid], ["rpc", rpc], ["sequence", channel]] -> NodeFile <$> (fromInteger <$> readMaybe pid) <*> (Ports <$> readMaybe rpc <*> readMaybe channel)
  _ -> Nothing

-- | Whether the arguments of a process, as @\/proc\/PID\/cmdline@ gives
-- them, are those of a node on a data folder: the system gives a number
-- of process again to another program once the first has ended.
runsOn :: FilePath -> C.ByteString -> Bool
runsOn folder arguments = C.pack ("-datadir=" <> folder) `elem` C.split '\0' arguments

-- | A node that runs.
data Running = Running
  { pid :: !ProcessID,
    -- | filled when the process has ended
    ended :: !(MVar ())
  }

-- | The node of the indexer.
data ManagedNode = ManagedNode
  { settings :: !NodeSettings,
    running :: !(TVar Running)
  }

-- | The ports of the node.
nodePorts :: ManagedNode -> Ports
nodePorts node = node.settings.ports

-- | What happens to the node, for the log.
data NodeEvent
  = -- | the indexer starts a node in this data folder
    Starting !FilePath
  | -- | a node of the indexer runs already on this data folder
    Found !FilePath
  | -- | the node ended by itself, with the last line of its errors; it
    -- is started again after so many seconds
    Ended !(Maybe String) !Int
  | -- | the node could not be started again, with the reason; the next
    -- try comes after so many seconds
    NotStarted !String !Int
  | -- | the indexer has started the node again
    Again
  | -- | what the node says that it does before its RPC answers
    Loading !String
  | -- | the indexer stops the node
    Stopping
  | -- | the node has stopped
    Stopped
  deriving (Eq, Show)

-- | The line of an event.
describeNodeEvent :: NodeEvent -> String
describeNodeEvent = \case
  Starting folder -> "Starting the node of the indexer, with its files in " <> folder <> "."
  Found folder -> "The node of the indexer runs already, with its files in " <> folder <> ": the indexer uses it."
  Ended why wait -> "The node stopped by itself" <> maybe "" (\line -> ", and said: " <> line) why <> ". The indexer starts it again in " <> show wait <> " s."
  NotStarted why wait -> "The node did not start: " <> why <> " The indexer tries again in " <> show wait <> " s."
  Again -> "The indexer has started the node again."
  Loading what -> "The node is starting: " <> what
  Stopping -> "Stopping the node, which writes its data to the drive first: this can take minutes."
  Stopped -> "The node has stopped."

-- | Why the node did not start.
data StartFailure
  = -- | the program cannot be run, with its path and the reason
    NoProgram !FilePath !String
  | -- | the data folder cannot be used, with the reason
    NoFolder !FilePath !String
  | -- | the node ended before its RPC answered, with the last line of
    -- its errors
    EndedAtStart !(Maybe String)
  deriving (Eq, Show)

-- | Whether the RPC of the node answers.
data Readiness
  = Ready
  | -- | not yet: the node loads its files, and says what it does
    Warming !String
  | -- | not yet, and the node says nothing
    Silent
  deriving (Eq, Show)

-- | A sentence that says why the node did not start.
describeStartFailure :: StartFailure -> String
describeStartFailure = \case
  NoProgram path why -> "The indexer cannot run " <> path <> ": " <> why <> "."
  NoFolder path why -> "The indexer cannot use the folder " <> path <> " for its node: " <> why <> "."
  EndedAtStart why -> "The node ended as it started" <> maybe "." (\line -> ", and said: " <> line) why

-- | Runs an action beside the node of the indexer, on a data folder and
-- with a program: the node that runs there already, or one that it
-- starts, on ports that it finds. The action runs once the RPC of the
-- node answers, which the third argument asks, given the ports. The node
-- is watched meanwhile, and stopped after the action: see the head of
-- the module. The first argument takes the lines of the log.
withManagedNode :: (NodeEvent -> IO ()) -> FilePath -> (Ports -> NodeSettings) -> (Ports -> IO Readiness) -> (ManagedNode -> IO a) -> IO (Either StartFailure a)
withManagedNode tell folder settingsWith ready action = do
  made <- try (createDirectoryIfMissing True folder)
  case made of
    Left (e :: IOException) -> pure (Left (NoFolder folder (displayException e)))
    Right () ->
      -- Masked from the start to the end of the stop: a signal between
      -- the two cannot leave a node that the indexer forgot
      bracket (mask_ start) (either (const (pure ())) stop) $ \case
        Left failure -> pure (Left failure)
        Right node ->
          answers node Nothing >>= \case
            Left failure -> pure (Left failure)
            Right () -> Right <$> withAsync (watch tell node) (\_ -> action node)
  where
    -- Waits for the RPC, and says each new thing that the node does
    answers node said = do
      running <- readTVarIO node.running
      gone <- isJust <$> tryReadMVar running.ended
      if gone
        then Left . EndedAtStart <$> lastError folder
        else
          ready node.settings.ports >>= \case
            Ready -> pure (Right ())
            Warming what | said /= Just what -> tell (Loading what) >> pause >> answers node (Just what)
            _ -> pause >> answers node said
    pause = threadDelay 500000
    start =
      adopted folder >>= \case
        Just (file, running) -> do
          tell (Found folder)
          Right . ManagedNode (settingsWith file.ports) <$> newTVarIO running
        Nothing -> do
          ports <- portsFor folder
          let settings = settingsWith ports
          tell (Starting folder)
          spawn settings >>= \case
            Left why -> pure (Left (NoProgram settings.binary why))
            Right running -> Right . ManagedNode settings <$> newTVarIO running
    stop node = do
      running <- readTVarIO node.running
      over <- hasEnded node.settings.folder running
      unless over $ do
        tell Stopping
        -- Gone between the two lines: nothing to stop
        _ <- try (signalProcess sigTERM running.pid) :: IO (Either IOException ())
        -- A second signal to the indexer does not end the wait: the
        -- indexer would leave a node that still writes its files
        uninterruptibleMask_ (readMVar running.ended)
        tell Stopped

-- | Whether a node has ended: the thread that waits for its process has
-- seen it end, or the process no longer runs as a node on the data
-- folder.
--
-- The second test sees an end at once. A node that the indexer started
-- is its child: from its end until the thread that waits for it runs
-- again, its process is a zombie, which gives no arguments. With the
-- first test alone, a stop in that moment said that it stopped a node
-- that had ended, and sent SIGTERM to a number of process that the
-- system may have given to another program. That happened when a second
-- indexer had taken the node and stopped it, or when the node ended by
-- itself as the indexer stopped.
hasEnded :: FilePath -> Running -> IO Bool
hasEnded folder running = do
  seen <- isJust <$> tryReadMVar running.ended
  if seen then pure True else not <$> alive folder running.pid

-- | The node that the file @indexer-node@ of a data folder names, when
-- its process still runs on that folder.
adopted :: FilePath -> IO (Maybe (NodeFile, Running))
adopted folder = do
  noted <- notedIn folder
  case noted of
    Nothing -> pure Nothing
    Just file -> do
      there <- alive folder file.pid
      if not there
        then pure Nothing
        else do
          ended <- newEmptyMVar
          let wait = do
                still <- alive folder file.pid
                if still then threadDelay 500000 >> wait else putMVar ended ()
          _ <- forkIO wait
          pure (Just (file, Running {pid = file.pid, ended}))

-- | What the file @indexer-node@ of a data folder says, if it is there
-- and whole.
notedIn :: FilePath -> IO (Maybe NodeFile)
notedIn folder = either (\(_ :: IOException) -> Nothing) parseNodeFile <$> try (readFile (nodeFilePath folder))

-- | Whether a process runs, as a node on a data folder.
alive :: FilePath -> ProcessID -> IO Bool
alive folder pid = either (\(_ :: IOException) -> False) (runsOn folder) <$> try (C.readFile ("/proc" </> show pid </> "cmdline"))

-- | Starts a node, and notes it in its data folder: the node, or why the
-- program did not run.
spawn :: NodeSettings -> IO (Either String Running)
spawn settings = do
  started <- try $ do
    errors <- openBinaryFile (errorsPath settings.folder) WriteMode
    (_, _, _, process) <-
      createProcess
        (proc settings.binary (nodeArguments settings))
          { std_in = NoStream,
            std_out = UseHandle errors,
            std_err = UseHandle errors,
            close_fds = True,
            -- Away from the terminal of the indexer and from its signals
            new_session = True
          }
    getPid process >>= \case
      Nothing -> ioError (userError "the program ended at once")
      Just pid -> do
        ended <- newEmptyMVar
        _ <- forkIO (void (waitForProcess process) >> putMVar ended ())
        writeDurably (nodeFilePath settings.folder) (C.pack (renderNodeFile NodeFile {pid, ports = settings.ports}))
        pure Running {pid, ended}
  pure (either (\(e :: SomeException) -> Left (displayException e)) Right started)

-- | Starts the node again each time that it ends by itself.
watch :: (NodeEvent -> IO ()) -> ManagedNode -> IO Void
watch tell node = getMonotonicTime >>= go firstWait
  where
    go wait started = do
      running <- readTVarIO node.running
      readMVar running.ended
      lived <- subtract started <$> getMonotonicTime
      -- A node that ran for a while is started again soon; one that
      -- ends as it starts, less and less often
      let now = if lived > 60 then firstWait else wait
      said <- lastError node.settings.folder
      tell (Ended said now)
      again now
      go (min 60 (2 * now)) =<< getMonotonicTime
    again wait = do
      threadDelay (wait * 1000000)
      -- Masked: a stop of the indexer between the start and its note
      -- would leave a node that nothing stops
      mask_ (spawn node.settings >>= either (pure . Left) (\running -> Right <$> atomically (writeTVar node.running running))) >>= \case
        Right () -> tell Again
        Left why -> do
          let next = min 60 (2 * wait)
          tell (NotStarted (why <> ".") next)
          again next
    firstWait = 5

-- | The last line that the node wrote on its standard error, if any.
lastError :: FilePath -> IO (Maybe String)
lastError folder = either (\(_ :: IOException) -> Nothing) (listToMaybe . reverse . filter (not . null) . lines) <$> try (readFile (errorsPath folder))

-- | The ports of a node to start on a data folder: those of its last
-- run when no program listens on them, or two that are free. Another
-- program can take one before the node does: the node then fails to
-- start, and says so.
portsFor :: FilePath -> IO Ports
portsFor folder =
  notedIn folder >>= \case
    Just file -> do
      free <- and <$> mapM (fmap isJust . listenOn) [file.ports.rpc, file.ports.notifications]
      if free then pure file.ports else fresh
    Nothing -> fresh
  where
    fresh = Ports <$> anyPort <*> anyPort
    anyPort = maybe (ioError (userError "this machine has no free port")) pure =<< listenOn 0

-- | Listens for a moment on a port of this machine, or on any free one
-- for 0: the port, or 'Nothing' when a program holds it.
listenOn :: Int -> IO (Maybe Int)
listenOn port = bracket (socket AF_INET Stream defaultProtocol) close $ \listener -> do
  -- As Bitcoin Core listens: a port that a node left a moment ago,
  -- whose last connections the system still remembers, is free
  setSocketOption listener ReuseAddr 1
  bound <- try (bind listener (SockAddrInet (fromIntegral port) (tupleToHostAddress (127, 0, 0, 1))))
  case bound of
    Left (_ :: IOException) -> pure Nothing
    Right () -> Just . fromIntegral <$> socketPort listener
