{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Processes that a spec starts and waits for: the program
-- @haskoin-indexer@ of this build, and the process of a node.
module Haskoin.Indexer.Programs
  ( eventually,
    eventuallyGives,
    runsNode,
    argumentsOf,
    nodesOn,
    stopNodeIn,
    terminate,
    fakeNode,
    onPath,
    tellInto,
    lifeOnly,
    freePort,
    withBitcoind,
    withUserNode,
    withPruningUserNode,
    mine,
    mustCall,
    builtIndexer,
    withProgram,
    Started (..),
    startIndexer,
    startAnswering,
    Errors (..),
    withPiped,
    readUntil,
    bestServed,
    blocksHealthServed,
    Serving (..),
    withServing,
    stopStarted,
  )
where

import Control.Exception (IOException, bracket, finally, try)
import Control.Monad (filterM, unless, void, when)
import Data.ByteString.Char8 qualified as C
import Data.Bytewise.Json (Value (..), decode, parseMaybe, toRealFloat, (.:))
import Data.IORef (IORef, atomicModifyIORef')
import Data.List (isPrefixOf)
import Data.Maybe (listToMaybe, mapMaybe)
import Data.Text (Text)
import GHC.Stack (HasCallStack)
import Haskoin.Indexer.Audience (Audience (..))
import Haskoin.Indexer.Backoff (waitFor)
import Haskoin.Indexer.Managed.Command (NodeSettings (..), Ports (..))
import Haskoin.Indexer.Managed.IndexId (newIndexId)
import Haskoin.Indexer.Managed.Node (NodeEvent (..), NodeFile (..), checkNodeFolder, describeStartFailure, parseNodeFile, runsOn, withManagedNode, withWalletNode)
import Haskoin.Indexer.Managed.Nodes (LinkedNode (..), withLinkedNode)
import Haskoin.Indexer.Managed.Sync (readiness)
import Haskoin.Indexer.Node.Rpc (Rpc, call)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Started (Started (..), startFrom, startIndexer, startWith, stopStarted, terminate)
import Haskoin.Indexer.TestBitcoind (WithoutNode (..), testBitcoind, withoutNode)
import Haskoin.Network.Constants (btcRegTest)
import Network.HTTP.Client (HttpException, defaultManagerSettings, httpLbs, newManager, parseRequest, responseBody, responseStatus)
import Network.HTTP.Types (statusCode)
import Network.Socket qualified as Socket
import System.Directory (canonicalizePath, doesFileExist, findExecutable, listDirectory)
import System.Environment (getExecutablePath, lookupEnv)
import System.FilePath (takeDirectory, (</>))
import System.IO (Handle, IOMode (..), hClose, hGetLine, openFile, readFile', withFile)
import System.Posix.IO (FdOption (..), closeFd, createPipe, fdToHandle, setFdOption)
import System.Posix.IO.ByteString (fdWrite)
import System.Posix.Signals (sigKILL, signalProcess)
import System.Posix.Terminal (openPseudoTerminal)
import System.Posix.Types (Fd, ProcessID)
import System.Process (ProcessHandle, StdStream (..), getPid, waitForProcess)
import Test.Hspec (expectationFailure, pendingWith)
import Text.Read (readMaybe)

-- | Waits for a condition, which it checks again with a pause that grows
-- from 20 ms to 250 ms ('waitFor'), and fails the case at the line of its
-- call when the backstop of "Haskoin.Indexer.Backoff" ends first. A wait
-- that gave up in silence let the case go on, and fail later on a check
-- that hid the cause, or pass with no proof.
eventually :: (HasCallStack) => IO Bool -> IO ()
eventually condition = void (eventuallyGives id condition)

-- | Waits, as 'eventually', until an action gives a value that meets a
-- condition, and gives that value: the first one read that meets it, for
-- a case that checks more of it than the condition.
eventuallyGives :: (HasCallStack) => (a -> Bool) -> IO a -> IO a
eventuallyGives = waitFor "a condition to hold"

-- | Whether a process runs as a node on a folder.
runsNode :: FilePath -> ProcessID -> IO Bool
runsNode folder pid = do
  there <- doesFileExist ("/proc" </> show pid </> "cmdline")
  if there then runsOn folder <$> C.readFile ("/proc" </> show pid </> "cmdline") else pure False

-- | The arguments of a running process, as the system gives them.
argumentsOf :: ProcessID -> IO [String]
argumentsOf pid = map C.unpack . C.split '\0' . C.dropWhileEnd (== '\0') <$> C.readFile ("/proc" </> show pid </> "cmdline")

-- | The processes that run as a node on a folder: none, once a program
-- that ran its node there has ended as it should. A process that ends
-- while the list is read is not in it.
nodesOn :: FilePath -> IO [ProcessID]
nodesOn folder = do
  pids <- mapMaybe readMaybe <$> listDirectory "/proc"
  filterM (\pid -> either (const False) id <$> try @IOException (runsNode folder pid)) pids

-- | The program in the place of @bitcoind@, which runs until SIGTERM
-- (@test\/data\/managed\/README.md@).
fakeNode :: FilePath
fakeNode = "test/data/managed/fake-node.sh"

-- | The path of a program that every system has, such as @cat@. It is not
-- in @\/bin@ everywhere: NixOS and the builds of Nix have only @sh@ there.
onPath :: (HasCallStack) => String -> IO FilePath
onPath name = findExecutable name >>= maybe (error ("no " <> name <> " on the PATH")) pure

-- | Keeps what the indexer tells, such as the events of a node, in their
-- order: the watch of a node tells them from a thread of its own.
tellInto :: IORef [a] -> a -> IO ()
tellInto told event = atomicModifyIORef' told (\before -> (before <> [event], ()))

-- | Tells the events of a node but the line of its confinement, whose
-- words depend on the kernel of the machine: for a case on the start,
-- the watch or the stop, which holds on every kernel.
lifeOnly :: (NodeEvent -> IO ()) -> NodeEvent -> IO ()
lifeOnly tell = \case
  Confining _ -> pure ()
  event -> tell event

-- | Stops a node that outlived its indexer, in a data folder, with
-- SIGTERM, as its indexer would: the end of a case that failed.
stopNodeIn :: FilePath -> IO ()
stopNodeIn folder = do
  there <- doesFileExist (folder </> "indexer-node")
  when there $
    (parseNodeFile <$> readFile' (folder </> "indexer-node"))
      >>= mapM_
        ( \noted -> do
            alive <- runsNode folder noted.pid
            when alive (terminate noted.pid >> eventually (not <$> runsNode folder noted.pid))
        )

-- | A port of the loopback where nothing listens: one that the system gave
-- a socket, which is closed again. A program may listen there, and a
-- client finds nobody there.
--
-- A case that needs a free port asks this, never a fixed port: any
-- program of the machine may hold a fixed one, since an outgoing
-- connection takes a port of the range of local ports
-- (@\/proc\/sys\/net\/ipv4\/ip_local_port_range@). Linux gives this socket
-- an odd port, and an outgoing connection an even one: a connection does
-- not take the port given here before the case uses it.
freePort :: IO Int
freePort = bracket (Socket.socket Socket.AF_INET Socket.Stream Socket.defaultProtocol) Socket.close $ \sock -> do
  Socket.bind sock (Socket.SockAddrInet 0 (Socket.tupleToHostAddress (127, 0, 0, 1)))
  fromIntegral <$> Socket.socketPort sock

-- | Runs a case with the @bitcoind@ of Bitcoin Core of the specs
-- ('testBitcoind'): that of the @PATH@, else one that the tests
-- downloaded. Without one, the case fails on CI and is pending elsewhere,
-- with the reason ('withoutNode').
withBitcoind :: (HasCallStack) => (FilePath -> IO a) -> IO a
withBitcoind action = testBitcoind >>= either endWithout action
  where
    -- Both calls of hspec throw, and so end the case: the 'fail' after
    -- them only gives the action its type
    endWithout reason =
      lookupEnv "CI" >>= \ci -> case withoutNode ci reason of
        FailCase message -> expectationFailure message >> fail message
        PendCase message -> pendingWith message >> fail message

-- | Runs a case beside a regtest node that the case runs, as a user runs
-- a node of Bitcoin Core: the @bitcoind@ of the specs ('withBitcoind'),
-- in a folder, with the ports and the ZeroMQ channel that the indexer
-- gives its own node. The node stops after the case.
withUserNode :: FilePath -> (LinkedNode -> IO ()) -> IO ()
withUserNode folder action = withBitcoind $ \binary -> do
  let settings ports = NodeSettings {binary, folder, network = btcRegTest, ports, audience = ProgramUser}
  withLinkedNode readiness settings (withManagedNode (const (pure ())) folder) action
    >>= either (expectationFailure . describeStartFailure) pure

-- | 'withUserNode', with a node that deletes its blocks on request
-- (@prune=1@) and answers REST: the arguments of the node of wallet
-- mode. Its folder holds the node file of that node too, which a start
-- with @--node@ does not read.
withPruningUserNode :: FilePath -> (LinkedNode -> IO ()) -> IO ()
withPruningUserNode folder action = withBitcoind $ \binary -> do
  let settings ports = NodeSettings {binary, folder, network = btcRegTest, ports, audience = ProgramUser}
  index <- newIndexId
  cleared <- checkNodeFolder index btcRegTest folder >>= either (\_ -> fail ("the folder " <> folder <> " is not free for a node")) pure
  withLinkedNode readiness settings (withWalletNode (const (pure ())) cleared (pure [])) action
    >>= either (expectationFailure . describeStartFailure) pure

-- | Mines blocks on a regtest node of Bitcoin Core, to an output that
-- anyone spends.
mine :: (HasCallStack) => Rpc -> Int -> IO ()
mine rpc count = do
  -- The descriptor with its checksum, which the call wants
  Right (Object info) <- call rpc "getdescriptorinfo" [String "raw(51)"]
  Just descriptor <- pure (parseMaybe (.: "descriptor") info)
  mustCall rpc "generatetodescriptor" [Number (fromIntegral count), descriptor]

-- | A call of the node's RPC that must succeed, such as the mining of a
-- block that the case then waits for: a refusal fails the case at the
-- line of the call, with the node's reason. Ignored, it left the case to
-- wait in vain, and to fail later with no sign of the cause.
mustCall :: (HasCallStack) => Rpc -> Text -> [Value] -> IO ()
mustCall rpc method parameters =
  call rpc method parameters >>= either (\failure -> expectationFailure ("The node refused " <> show method <> ": " <> show failure)) (const (pure ()))

-- | The program @haskoin-indexer@ that Stack built with the specs: it is
-- in the folder beside the one of the program of the specs. 'Nothing'
-- when it is not there.
builtIndexer :: IO (Maybe FilePath)
builtIndexer = do
  specs <- getExecutablePath
  let program = takeDirectory (takeDirectory specs) </> "haskoin-indexer" </> "haskoin-indexer"
  there <- doesFileExist program
  pure (if there then Just program else Nothing)

-- | Runs a case with the built program and a new scratch folder, in which
-- the case makes its folders: pending when Stack built no program.
withProgram :: (FilePath -> FilePath -> IO ()) -> IO ()
withProgram action =
  builtIndexer >>= \case
    Nothing -> pendingWith "the program haskoin-indexer is not built beside the specs"
    Just program -> withFolderOf [] $ \scratch -> canonicalizePath scratch >>= action program

-- | Starts a program as 'startIndexer' does, but with a terminal as its
-- standard input, on which a user types a line: a program that asks a
-- question reads it as the answer. The action that closes the terminal
-- comes with it, once the program has ended.
startAnswering :: FilePath -> FilePath -> FilePath -> String -> [String] -> String -> IO (Started, IO ())
startAnswering program home folder word arguments answer = do
  (user, terminal) <- openPseudoTerminal
  setFdOption user CloseOnExec True
  input <- fdToHandle terminal
  let output = folder </> (word <> ".out")
      errors = folder </> (word <> ".err")
  process <- withFile output WriteMode $ \out -> withFile errors WriteMode $ \err -> startFrom (UseHandle input) program home arguments out err
  -- The program alone holds the terminal's end that it reads
  hClose input
  _ <- fdWrite user (C.pack (answer <> "\n"))
  pure (Started {process, output, errors}, closeFd user)

-- | What a case gives a program as its standard error.
data Errors
  = -- | the file @WORD.err@ of the folder of the case
    ErrorsToFile
  | -- | a pipe whose reader has ended: each write fails
    ErrorsBroken
  | -- | a full pipe that nobody reads: each write waits
    ErrorsFull

-- | Runs a case beside a program started as 'startIndexer' starts one, but
-- for its outputs. Its standard output is a pipe, whose read end the case
-- gets, to read, and to close as a reader that ends; its standard error is
-- what the case asks. A program that still runs after the case is killed
-- with SIGKILL: the end of a case that failed.
withPiped :: FilePath -> FilePath -> FilePath -> String -> [String] -> Errors -> (ProcessHandle -> Handle -> IO ()) -> IO ()
withPiped program home folder word arguments errors action = do
  (reader, writer) <- pipe
  out <- fdToHandle writer
  (err, held) <- case errors of
    ErrorsToFile -> (,pure ()) <$> openFile (folder </> (word <> ".err")) WriteMode
    ErrorsBroken -> do
      (gone, end) <- pipe
      closeFd gone
      (,pure ()) <$> fdToHandle end
    ErrorsFull -> do
      (unread, end) <- pipe
      fill end
      (,closeFd unread) <$> fdToHandle end
  process <- startWith program home arguments out err
  -- The program alone holds the ends that it writes
  hClose out >> hClose err
  output <- fdToHandle reader
  action process output `finally` (kill process >> held >> hClose output)
  where
    -- A program that did not stop: the end of a case that failed
    kill process = getPid process >>= mapM_ (\pid -> signalProcess sigKILL pid >> void (waitForProcess process))

-- | A pipe whose read end no program that a spec starts gets a copy of: it
-- would keep the pipe open after the case closes its own.
pipe :: IO (Fd, Fd)
pipe = do
  (readEnd, writeEnd) <- createPipe
  setFdOption readEnd CloseOnExec True
  pure (readEnd, writeEnd)

-- | Fills a pipe, from its write end, until it takes nothing more.
fill :: Fd -> IO ()
fill end = do
  setFdOption end NonBlockingRead True
  let more = try @IOException (fdWrite end (C.replicate 4096 'x')) >>= either (const (pure ())) (const more)
  more
  -- The program waits on a full pipe, as on one whose reader sleeps
  setFdOption end NonBlockingRead False

-- | Reads the lines of an output up to the first that begins with a text.
readUntil :: String -> Handle -> IO ()
readUntil text output = do
  line <- hGetLine output
  unless (text `isPrefixOf` line) (readUntil text output)

-- | The status of @\/health@ of a program on a port of the loopback, and
-- the two heights of its check @blocks@: the node's best header,
-- 'Nothing' while the indexer does not know it, and the best block of the
-- index. 'Nothing' when the program does not answer, or its report has no
-- check @blocks@, as during a first sync of wallet mode.
blocksHealthServed :: Int -> IO (Maybe (Int, Maybe Integer, Integer))
blocksHealthServed port = do
  manager <- newManager defaultManagerSettings
  request <- parseRequest ("http://127.0.0.1:" <> show port <> "/health")
  answer <- try @HttpException (httpLbs request manager)
  pure $ do
    served <- either (const Nothing) Just answer
    Object report <- decode (responseBody served)
    Array checks <- parseMaybe (.: "checks") report
    Object facts <- listToMaybe [facts | Object check <- checks, parseMaybe (.: "type") check == Just (String "blocks"), Just facts <- [parseMaybe (.: "data") check]]
    Number blocks <- parseMaybe (.: "blocks") facts
    headers <- case parseMaybe (.: "headers") facts of
      Just (Number height) -> Just (Just (truncate (toRealFloat height :: Double)))
      Just Null -> Just Nothing
      _ -> Nothing
    pure (statusCode (responseStatus served), headers, truncate (toRealFloat blocks :: Double))

-- | A program that a case started, once it serves.
data Serving = Serving
  { process :: ProcessHandle,
    -- | the port where it answers
    port :: Int
  }

-- | Runs a case beside the program of the whole index, once it serves,
-- with this standard error, on a regtest node of the user's that has
-- mined so many blocks before the program starts.
withServing :: Errors -> Int -> (LinkedNode -> Serving -> IO ()) -> IO ()
withServing errors blocks check = withProgram $ \program scratch ->
  withUserNode (scratch </> "node") $ \node -> do
    mine node.rpc blocks
    port <- freePort
    let arguments = ["--net", "btcreg", "--dir", scratch </> "index", "--node", node.folder, "--node-rpc", "http://127.0.0.1:" <> show node.ports.rpc, "--port", show port]
    withPiped program (scratch </> "home") scratch "start" arguments errors $ \process output -> do
      readUntil "It follows the node" output
      check node Serving {process, port}

-- | The height of the best block that a program serves on a port of the
-- loopback, if it answers.
bestServed :: Int -> IO (Maybe Integer)
bestServed port = do
  manager <- newManager defaultManagerSettings
  request <- parseRequest ("http://127.0.0.1:" <> show port <> "/block/best?notx=true")
  answer <- try @HttpException (httpLbs request manager)
  pure $ case decode . responseBody =<< either (const Nothing) Just answer of
    Just (Object block) | Just (Number height) <- parseMaybe (.: "height") block -> Just (truncate (toRealFloat height :: Double))
    _ -> Nothing
