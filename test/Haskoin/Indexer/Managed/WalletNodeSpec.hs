{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The node of wallet mode: its node file, whose folder it may use, its
-- start beside a node left from before, and its end with a parent that
-- is killed, beside the node of the whole index, which outlives it. With
-- the program in the place of @bitcoind@ of
-- @test\/data\/managed\/fake-node.sh@; one case runs the @bitcoind@ of the
-- @PATH@ on regtest, when the machine has one.
--
-- A killed parent is this program of the specs, started again with one
-- case only: the one that stands for an indexer, which exists only in a
-- process whose environment names its folder.
module Haskoin.Indexer.Managed.WalletNodeSpec (spec) where

import Control.Concurrent (readMVar, tryReadMVar)
import Control.Exception (IOException, try)
import Data.Bytewise.Json (Value (..), parseMaybe, (.:))
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Maybe (fromMaybe, isJust)
import Haskoin.Indexer.Audience (Audience (..))
import Haskoin.Indexer.Backoff (hang, newChildOf)
import Haskoin.Indexer.Managed.Command (NodeSettings (..), Ports (..))
import Haskoin.Indexer.Managed.IndexId (IndexId, newIndexId, parseIndexId)
import Haskoin.Indexer.Managed.Node
import Haskoin.Indexer.Managed.Spawn (Child (..), Program (..), startChild)
import Haskoin.Indexer.Managed.Sync (readiness)
import Haskoin.Indexer.ModeFiles (firstWalletIndex)
import Haskoin.Indexer.Node.Rpc (Rpc, RpcAddress (..), call, newRpc)
import Haskoin.Indexer.Options (cookiePath)
import Haskoin.Indexer.Programs (argumentsOf, eventually, fakeNode, freePort, lifeOnly, runsNode, tellInto, terminate, withBitcoind)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Wallet.Mode.File (ModeFile (..))
import Haskoin.Indexer.Wallet.Mode.Folder (currentMode, newModeWriter)
import Haskoin.Indexer.Wallet.Node.Calls (PruneAnswer (..), nodeBlocks, pruneDue, pruneTo, setNetworkActive, turnOnIfOff)
import Haskoin.Indexer.Wallet.Node.Claim (PruneRight (..))
import Haskoin.Indexer.Wallet.Node.Kind (NodeBlocks (..), Pruning (..))
import Haskoin.Indexer.Wallet.Node.Prune (Reach (..))
import Haskoin.Network.Constants (btcRegTest, btcTest4)
import Haskoin.Network.Data (Net (..))
import System.Directory (canonicalizePath, createDirectoryIfMissing, doesFileExist)
import System.Environment (getEnvironment, getExecutablePath, lookupEnv)
import System.FilePath ((</>))
import System.IO (IOMode (..), readFile', withFile)
import System.Posix.Signals (sigKILL, sigTERM, signalProcess)
import System.Process (CreateProcess (..), StdStream (..), getPid, proc, waitForProcess, withCreateProcess)
import Test.Hspec

spec :: Spec
spec = do
  parent <- runIO (lookupEnv parentVariable)
  maybe (pure ()) parentSpec parent
  fileSpec
  folderSpec
  linesSpec
  runSpec
  killSpec
  bitcoindSpec

-- | The id of an index, as a case gives it.
thisIndex :: IndexId
thisIndex = fromMaybe (error "the id of an index") (parseIndexId "5f0c2b7e9a14d3c68e21f0a4b7d95c3e")

-- | The id of an index that its node file names, for an index made
-- before its file @index-id@: the device and the inode of its folder,
-- 2,049 = 0x801 and 131,073 = 0x20001.
oldIndex :: IndexId
oldIndex = fromMaybe (error "the name of a folder") (parseIndexId "801-20001")

fileSpec :: Spec
fileSpec = describe "the node file of wallet mode" $ do
  it "holds the lines of the whole index, then the mode and the id of the index" $
    renderOwnedNodeFile (WalletIndex thisIndex) NodeFile {pid = 4242, ports = Ports {rpc = 4001, notifications = 4002}}
      `shouldBe` "pid 4242\nrpc 4001\nsequence 4002\nmode wallet\nindex 5f0c2b7e9a14d3c68e21f0a4b7d95c3e\n"
  it "is the node file of the whole index for the whole index" $
    renderOwnedNodeFile WholeIndex NodeFile {pid = 4242, ports = Ports {rpc = 4001, notifications = 4002}}
      `shouldBe` "pid 4242\nrpc 4001\nsequence 4002\n"
  it "is read back with its owner" $
    parseOwnedNodeFile "pid 4242\nrpc 4001\nsequence 4002\nmode wallet\nindex 5f0c2b7e9a14d3c68e21f0a4b7d95c3e\n"
      `shouldBe` Just (WalletIndex thisIndex, NodeFile {pid = 4242, ports = Ports {rpc = 4001, notifications = 4002}})
  it "is read with its owner when it names the folder of an index made before the file index-id" $
    parseOwnedNodeFile "pid 4242\nrpc 4001\nsequence 4002\nmode wallet\nindex 801-20001\n"
      `shouldBe` Just (WalletIndex oldIndex, NodeFile {pid = 4242, ports = Ports {rpc = 4001, notifications = 4002}})
  it "is read as that of the whole index when it has three lines" $
    parseOwnedNodeFile "pid 4242\nrpc 4001\nsequence 4002\n"
      `shouldBe` Just (WholeIndex, NodeFile {pid = 4242, ports = Ports {rpc = 4001, notifications = 4002}})
  it "is not read by the whole index, which takes it for a file not written whole" $
    parseNodeFile "pid 4242\nrpc 4001\nsequence 4002\nmode wallet\nindex 5f0c2b7e9a14d3c68e21f0a4b7d95c3e\n" `shouldBe` Nothing
  it "is not read when its mode is another" $
    parseOwnedNodeFile "pid 4242\nrpc 4001\nsequence 4002\nmode whole\nindex 5f0c2b7e9a14d3c68e21f0a4b7d95c3e\n" `shouldBe` Nothing
  it "is not read when its index is no id" $
    parseOwnedNodeFile "pid 4242\nrpc 4001\nsequence 4002\nmode wallet\nindex 5f0c2b7e\n" `shouldBe` Nothing

folderSpec :: Spec
folderSpec = describe "the folder of a node, for a start of wallet mode" $ do
  it "is this index's when its node file names this index" $
    otherOwner thisIndex (Just "pid 4242\nrpc 4001\nsequence 4002\nmode wallet\nindex 5f0c2b7e9a14d3c68e21f0a4b7d95c3e\n") True `shouldBe` Nothing
  it "is this index's when it is new, with no node file and no block file" $
    otherOwner thisIndex Nothing False `shouldBe` Nothing
  it "is another wallet index's when its node file names another index" $
    otherOwner thisIndex (Just "pid 4242\nrpc 4001\nsequence 4002\nmode wallet\nindex c1a90e4f27b8d65310fe9a7c4d2b8e61\n") True
      `shouldBe` (AWalletIndex <$> parseIndexId "c1a90e4f27b8d65310fe9a7c4d2b8e61")
  it "is a whole index's when its node file has three lines" $
    otherOwner thisIndex (Just "pid 4242\nrpc 4001\nsequence 4002\n") True `shouldBe` Just AWholeIndex
  it "is unknown when it holds block files and no node file" $
    otherOwner thisIndex Nothing True `shouldBe` Just Unknown
  it "is unknown when its node file was not written whole" $
    otherOwner thisIndex (Just "pid 4242\nrpc 4001\n") False `shouldBe` Just Unknown
  it "is cleared when it is new" $
    withFolderOf [] $ \folder ->
      either (const False) (const True) <$> checkNodeFolder thisIndex btcRegTest (folder </> "node") `shouldReturn` True
  it "is not cleared when it holds block files of the network and no node file" $
    withFolderOf [] $ \folder -> do
      createDirectoryIfMissing True (folder </> "node" </> "regtest" </> "blocks")
      writeFile (folder </> "node" </> "regtest" </> "blocks" </> "blk00000.dat") ""
      either (.owner) (const AWholeIndex) <$> checkNodeFolder thisIndex btcRegTest (folder </> "node") `shouldReturn` Unknown

linesSpec :: Spec
linesSpec = describe "what wallet mode says of its node" $ do
  it "says that it stops a node left from before, and starts it again" $
    describeNodeEvent (LeftBefore "/data/node")
      `shouldBe` "A node that an earlier run of the indexer started still runs, with its files in /data/node: the indexer stops it, and starts it again."
  it "says that it stops a node left from before it deletes the index" $
    describeNodeEvent (LeftBeforeDeletion "/data/index/node")
      `shouldBe` "A node that an earlier run of the indexer started still runs, with its files in /data/index/node: the indexer stops it before it deletes the index."
  it "says that it cannot stop a node left from before, with its process and the reason of the system" $
    describeStartFailure (LeftNotStopped "/data/node" 4242 "Operation not permitted")
      `shouldBe` "The indexer cannot stop the node that an earlier run started with its files in /data/node, the process 4242: Operation not permitted. Stop that process first."
  it "names the node of a whole index" $
    describeOtherOwner AWholeIndex `shouldBe` "the node of a whole index of haskoin-indexer"
  it "names another wallet index by its id, and the file that holds it" $
    describeOtherOwner (AWalletIndex thisIndex) `shouldBe` "the node of another wallet index of haskoin-indexer, whose file index-id holds 5f0c2b7e9a14d3c68e21f0a4b7d95c3e"

runSpec :: Spec
runSpec = describe "the node of wallet mode" $ do
  it "runs during the action, noted with its mode and its index, and has stopped after it" $
    withWalletFolder $ \folder ownIndex events run -> do
      inside <- run $ \node -> do
        Just (owner, noted) <- parseOwnedNodeFile <$> readFile' (folder </> "indexer-node")
        (,,) owner (noted.ports == nodePorts node) <$> runsNode folder noted.pid
      inside `shouldBe` Right (WalletIndex ownIndex, True, True)
      Just (_, noted) <- parseOwnedNodeFile <$> readFile' (folder </> "indexer-node")
      runsNode folder noted.pid `shouldReturn` False
      readIORef events `shouldReturn` [Starting folder, Stopping, Stopped]
  it "gives the node at each start the arguments that it asks for then, also when it starts it again after an end of its own" $ do
    added <- newIORef ["-reindex"]
    withWalletFolderAdding (readIORef added) $ \folder _ events run -> do
      given <- run $ \_ -> do
        Just (_, first) <- parseOwnedNodeFile <$> readFile' (folder </> "indexer-node")
        firstArguments <- argumentsOf first.pid
        writeIORef added []
        signalProcess sigKILL first.pid
        -- The node starts again after 5 seconds
        eventually (elem Again <$> readIORef events)
        Just (_, second) <- parseOwnedNodeFile <$> readFile' (folder </> "indexer-node")
        secondArguments <- argumentsOf second.pid
        pure (elem "-reindex" firstArguments, elem "-reindex" secondArguments)
      given `shouldBe` Right (True, False)
  it "stops a node that it left from before, and starts its own, on the same ports" $
    withWalletFolder $ \folder ownIndex events run -> do
      node <- canonicalizePath fakeNode
      left <- startChild Program {path = node, arguments = ["-datadir=" <> folder], errors = folder </> "left", deathSignal = Nothing, confinement = Nothing}
      -- Ports that are free now, as the earlier run found them: another
      -- program of the machine may hold a fixed port ('freePort')
      leftPorts <- Ports <$> freePort <*> freePort
      writeFile (folder </> "indexer-node") (renderOwnedNodeFile (WalletIndex ownIndex) NodeFile {pid = left.pid, ports = leftPorts})
      inside <- run $ \started -> do
        Just (_, noted) <- parseOwnedNodeFile <$> readFile' (folder </> "indexer-node")
        (,) (noted.pid /= left.pid, nodePorts started) <$> runsNode folder left.pid
      inside `shouldBe` Right ((True, leftPorts), False)
      readIORef events `shouldReturn` [LeftBefore folder, Stopping, Stopped, Starting folder, Stopping, Stopped]
  it "stops a node that it left from before when the line that says that it stops cannot be written" $
    withFolderOf [] $ \scratch -> do
      folder <- canonicalizePath scratch
      ownIndex <- newIndexId
      binary <- canonicalizePath fakeNode
      left <- startChild Program {path = binary, arguments = ["-datadir=" <> folder], errors = folder </> "left", deathSignal = Nothing, confinement = Nothing}
      writeFile (folder </> "indexer-node") (renderOwnedNodeFile (WalletIndex ownIndex) NodeFile {pid = left.pid, ports = Ports {rpc = 44218, notifications = 44219}})
      Right cleared <- checkNodeFolder ownIndex btcRegTest folder
      let settings ports = NodeSettings {binary, folder, network = btcRegTest, ports, audience = ProgramUser}
          -- As on a standard output whose reader has ended
          tell = \case
            Stopping -> ioError (userError "the standard output is closed")
            _ -> pure ()
      started <- try @IOException (withWalletNode tell cleared (pure []) settings (const (pure Ready)) (\_ -> pure ()))
      running <- runsNode folder left.pid
      -- A node that runs on when the case fails
      tryReadMVar left.ended >>= maybe (terminate left.pid >> readMVar left.ended) pure
      (either (const "the error of the line") (const "no error") started :: String, running) `shouldBe` ("the error of the line", False)
  it "takes, after a yes, the folder of a whole index whose node does not run, and notes its own node there" $
    withFolderOf [] $ \scratch -> do
      folder <- canonicalizePath scratch
      ownIndex <- newIndexId
      binary <- canonicalizePath fakeNode
      -- No process runs as a node with the number 1
      writeFile (folder </> "indexer-node") (renderNodeFile NodeFile {pid = 1, ports = Ports {rpc = 44216, notifications = 44217}})
      Left others <- checkNodeFolder ownIndex btcRegTest folder
      let settings ports = NodeSettings {binary, folder, network = btcRegTest, ports, audience = ProgramUser}
      inside <- withWalletNode (const (pure ())) (agreed others) (pure []) settings (const (pure Ready)) $ \_ ->
        fmap fst . parseOwnedNodeFile <$> readFile' (folder </> "indexer-node")
      (others.owner, inside) `shouldBe` (AWholeIndex, Right (Just (WalletIndex ownIndex)))
  it "leaves alone the running node of a whole index whose folder is not cleared" $
    withFolderOf [] $ \scratch -> do
      folder <- canonicalizePath scratch
      node <- canonicalizePath fakeNode
      theirs <- startChild Program {path = node, arguments = ["-datadir=" <> folder], errors = folder </> "theirs", deathSignal = Nothing, confinement = Nothing}
      let noted = renderNodeFile NodeFile {pid = theirs.pid, ports = Ports {rpc = 44212, notifications = 44213}}
      writeFile (folder </> "indexer-node") noted
      checked <- either (.owner) (const Unknown) <$> checkNodeFolder thisIndex btcRegTest folder
      later <- (,) <$> readFile' (folder </> "indexer-node") <*> runsNode folder theirs.pid
      signalProcess sigTERM theirs.pid >> readMVar theirs.ended
      (checked, later) `shouldBe` (AWholeIndex, (noted, True))

killSpec :: Spec
killSpec = describe "a kill of the indexer with SIGKILL" $ do
  it "stops the node of wallet mode" $
    withKilledParent "wallet" $ \folder noted _ -> do
      eventually (not <$> runsNode folder noted.pid)
      runsNode folder noted.pid `shouldReturn` False
  it "leaves the node of the whole index, which the next start takes again" $
    withKilledParent "whole" $ \folder noted settings -> do
      -- The stand-in starts a child, then another, after its parent was
      -- reaped: a signal of death would have ended it after the first
      first <- newChildOf noted.pid Nothing
      second <- maybe (pure Nothing) (newChildOf noted.pid . Just) first
      running <- (isJust second &&) <$> runsNode folder noted.pid
      events <- newIORef []
      taken <- withManagedNode (tellInto events) folder settings (const (pure Ready)) (pure . nodePorts)
      told <- readIORef events
      gone <- not <$> runsNode folder noted.pid
      (running, taken == Right noted.ports, told, gone) `shouldBe` (True, True, [Found folder, Stopping, Stopped], True)

bitcoindSpec :: Spec
bitcoindSpec = describe "a bitcoind that wallet mode runs" $ do
  it "prunes by hand, takes a chain too short for pruning as not yet, and turns its network off" $ do
    answer <- withRegtestNode $ \_ rpc _ -> do
      blocks <- nodeBlocks rpc
      pruned <- pruneTo IndexersNode rpc 0
      off <- setNetworkActive rpc False
      active <- networkActive rpc
      pure (fmap (.pruning) blocks, pruned, off, active)
    answer `shouldBe` Right (Right (ByHand 0), NotYet "Blockchain is too short for pruning.", Right (), Right (Just (Bool False)))
  it "is neither turned on, nor its flag cleared, nor pruned, for an index of another network" $ do
    answer <- withRegtestNode $ \folder rpc ports -> do
      writer <- newModeWriter folder firstWalletIndex {offline = True}
      off <- setNetworkActive rpc False
      turned <- turnOnIfOff btcTest4 writer rpc
      pruned <- pruneDue btcTest4 IndexersNode rpc 0 (Folded 100)
      active <- networkActive rpc
      mode <- currentMode writer
      let refusal = "The node at http://127.0.0.1:" <> show ports.rpc <> " follows the chain \"regtest\" (block 0: 0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206), not the chain of --net btctest4, \"testnet4\" (block 0: 00000000da84f2bafbbc53dee25a72ae507ff4914b867c565be350b0da8bf043). Give the indexer a node of btctest4 (--node, --node-rpc), or give --net the network of that node."
      pure (off, turned == Left refusal, pruned == Just (OtherNetwork refusal), active, mode.offline)
    answer `shouldBe` Right (Right (), True, True, Right (Just (Bool False)), True)
  where
    -- Runs an action beside a bitcoind of regtest that wallet mode runs,
    -- given the scratch folder, the node's RPC and its ports
    withRegtestNode :: (FilePath -> Rpc -> Ports -> IO a) -> IO (Either StartFailure a)
    withRegtestNode action =
      withBitcoind $ \program -> withFolderOf [] $ \scratch -> do
        folder <- canonicalizePath scratch
        ownIndex <- newIndexId
        Right cleared <- checkNodeFolder ownIndex btcRegTest (folder </> "node")
        let settings ports = NodeSettings {binary = program, folder = folder </> "node", network = btcRegTest, ports, audience = ProgramUser}
            rpcOf ports = newRpc RpcAddress {host = "127.0.0.1", port = ports.rpc, user = Nothing} (cookiePath btcRegTest (folder </> "node"))
        withWalletNode (const (pure ())) cleared (pure []) settings (\ports -> readiness =<< rpcOf ports) $ \node -> do
          rpc <- rpcOf (nodePorts node)
          action folder rpc (nodePorts node)
    networkActive rpc = fmap (\case Object fields -> parseMaybe (.: "networkactive") fields; _ -> Nothing) <$> call rpc "getnetworkinfo" []

-- | Runs a case on a new folder of a node, with the id of its index, the
-- events that the indexer tells, and a way to run an action
-- beside the node of wallet mode there.
withWalletFolder ::
  ( FilePath ->
    IndexId ->
    IORef [NodeEvent] ->
    (forall a. (ManagedNode 'BtcRegTest -> IO a) -> IO (Either StartFailure a)) ->
    IO ()
  ) ->
  IO ()
withWalletFolder = withWalletFolderAdding (pure [])

-- | 'withWalletFolder' for a node that gets at each start the arguments
-- that an action gives then.
withWalletFolderAdding ::
  IO [String] ->
  ( FilePath ->
    IndexId ->
    IORef [NodeEvent] ->
    (forall a. (ManagedNode 'BtcRegTest -> IO a) -> IO (Either StartFailure a)) ->
    IO ()
  ) ->
  IO ()
withWalletFolderAdding added check = withFolderOf [] $ \scratch -> do
  folder <- canonicalizePath scratch
  ownIndex <- newIndexId
  binary <- canonicalizePath fakeNode
  events <- newIORef []
  -- A new folder: no node file, no block file
  Right cleared <- checkNodeFolder ownIndex btcRegTest folder
  let settings ports = NodeSettings {binary, folder, network = btcRegTest, ports, audience = ProgramUser}
  check folder ownIndex events (withWalletNode (lifeOnly (tellInto events)) cleared added settings (const (pure Ready)))

-- | The variable of the environment that names, in a process of the
-- specs that stands for an indexer, its mode and its folder.
parentVariable :: String
parentVariable = "HASKOIN_INDEXER_TEST_KILLED_PARENT"

-- | The one case of a process that stands for an indexer: it runs the
-- node of its mode on its folder, says when the node runs, and waits to
-- be killed.
parentSpec :: String -> Spec
parentSpec value = it "stands for an indexer that a kill ends" $ do
  let (mode, folder) = drop 1 <$> break (== ' ') value
  binary <- canonicalizePath fakeNode
  let settings ports = NodeSettings {binary, folder, network = btcRegTest, ports, audience = ProgramUser}
      ready = writeFile (folder </> "ready") "" >> hang
  _ <-
    if mode == "wallet"
      then do
        ownIndex <- newIndexId
        Right cleared <- checkNodeFolder ownIndex btcRegTest folder
        withWalletNode (const (pure ())) cleared (pure []) settings (const (pure Ready)) (const ready)
      else withManagedNode (const (pure ())) folder settings (const (pure Ready)) (const ready)
  pure ()

-- | Starts this program of the specs as an indexer of a mode on a new
-- folder, waits for its node, kills it with SIGKILL, and runs a case on
-- the folder, what the node file said, and the settings of a node there.
withKilledParent :: String -> (FilePath -> NodeFile -> (Ports -> NodeSettings 'BtcRegTest) -> IO ()) -> IO ()
withKilledParent mode check = withFolderOf [] $ \scratch -> do
  folder <- canonicalizePath scratch
  self <- getExecutablePath
  inherited <- getEnvironment
  binary <- canonicalizePath fakeNode
  withFile (folder </> "parent.out") WriteMode $ \out -> do
    let parent =
          (proc self ["--match", "stands for an indexer that a kill ends"])
            { env = Just ((parentVariable, mode <> " " <> folder) : inherited),
              std_out = UseHandle out,
              std_err = UseHandle out
            }
    withCreateProcess parent $ \_ _ _ process -> do
      eventually (doesFileExist (folder </> "ready"))
      Just (_, noted) <- parseOwnedNodeFile <$> readFile' (folder </> "indexer-node")
      Just parentPid <- getPid process
      signalProcess sigKILL parentPid
      _ <- waitForProcess process
      check folder noted (\ports -> NodeSettings {binary, folder, network = btcRegTest, ports, audience = ProgramUser})
