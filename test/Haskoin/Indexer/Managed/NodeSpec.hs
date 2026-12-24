{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The node that the indexer runs: the file that notes it, and its
-- start, its watch and its stop, with a program in the place of
-- @bitcoind@ that runs until SIGTERM
-- (@test\/data\/managed\/fake-node.sh@). One case runs the @bitcoind@ of
-- the @PATH@ on regtest, when the machine has one.
module Haskoin.Indexer.Managed.NodeSpec (spec) where

import Control.Exception (IOException, displayException, try)
import Data.Bytewise.Json (Value (..), parseMaybe, (.:))
import Data.IORef (IORef, newIORef, readIORef)
import Haskoin.Indexer.Audience (Audience (..))
import Haskoin.Indexer.Managed.Command (NodeSettings (..), Ports (..))
import Haskoin.Indexer.Managed.Node
import Haskoin.Indexer.Managed.Spawn (Call (Restrict), ConfineFailure (..), How (Refused))
import Haskoin.Indexer.Managed.Sync (readiness)
import Haskoin.Indexer.Node.Rpc (RpcAddress (..), call, newRpc)
import Haskoin.Indexer.Options (cookiePath)
import Haskoin.Indexer.Programs (eventually, lifeOnly, onPath, runsNode, tellInto, withBitcoind)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Network.Constants (btc, btcRegTest, btcTest4)
import Haskoin.Network.Data (Net (..))
import System.Directory (canonicalizePath, createDirectoryIfMissing, doesDirectoryExist, doesFileExist, makeAbsolute)
import System.FilePath ((</>))
import System.Posix.Signals (sigKILL, signalProcess)
import Test.Hspec

spec :: Spec
spec = do
  fileSpec
  folderSpec
  linesSpec
  runSpec
  bitcoindSpec

fileSpec :: Spec
fileSpec = describe "the note of the node of the indexer" $ do
  it "holds the process and the two ports, one on a line" $
    renderNodeFile NodeFile {pid = 4242, ports = Ports {rpc = 4001, notifications = 4002}} `shouldBe` "pid 4242\nrpc 4001\nsequence 4002\n"
  it "is read back" $
    parseNodeFile "pid 4242\nrpc 4001\nsequence 4002\n" `shouldBe` Just NodeFile {pid = 4242, ports = Ports {rpc = 4001, notifications = 4002}}
  it "is not read when a line is missing" $
    parseNodeFile "pid 4242\nrpc 4001\n" `shouldBe` Nothing
  it "is not read when a number is not one" $
    parseNodeFile "pid 4242\nrpc here\nsequence 4002\n" `shouldBe` Nothing
  it "names a process that runs a node on the folder when its arguments have that data folder" $
    runsOn "/data/node" "bitcoind\0-datadir=/data/node\0-prune=0\0" `shouldBe` True
  it "does not name a process whose data folder is another" $
    runsOn "/data/node" "bitcoind\0-datadir=/data/node2\0-prune=0\0" `shouldBe` False
  it "does not name another program that got the number of the process" $
    runsOn "/data/node" "vim\0/data/node/bitcoin.conf\0" `shouldBe` False

folderSpec :: Spec
folderSpec = describe "the data folder of the node of a network" $ do
  it "holds the node of another network when it holds the blocks of mainnet and none of regtest" $
    withBlocksIn ["blocks"] $ \folder ->
      otherNetworkBlocks btcRegTest folder `shouldReturn` Just (folder </> "blocks")
  it "holds the node of another network when it holds the blocks of testnet4 and none of mainnet" $
    withBlocksIn ["testnet4/blocks"] $ \folder ->
      otherNetworkBlocks btc folder `shouldReturn` Just (folder </> "testnet4" </> "blocks")
  it "holds no node of another network when it holds the blocks of its network too" $
    withBlocksIn ["blocks", "regtest/blocks"] $ \folder ->
      otherNetworkBlocks btcRegTest folder `shouldReturn` Nothing
  it "holds no node of another network when it is not there" $
    withFolderOf [] $ \scratch ->
      otherNetworkBlocks btcRegTest (scratch </> "node") `shouldReturn` Nothing
  it "is refused with the network and the blocks of the other" $
    describeOtherNetwork ProgramUser btcTest4 "/data/node" "/data/node/blocks"
      `shouldBe` "The folder /data/node holds the blocks of a node of another network, in /data/node/blocks, and none of btctest4. The indexer runs its node of btctest4 in a folder of that network only: give it another folder with --node-data."
  it "is refused with the network and the blocks of the other, and no option, for a program that embeds the indexer" $
    describeOtherNetwork EmbeddingUser btcTest4 "/data/node" "/data/node/blocks"
      `shouldBe` "The folder /data/node holds the blocks of a node of another network, in /data/node/blocks, and none of btctest4. The indexer runs its node of btctest4 in a folder of that network only: give it another folder."

-- | Runs a case on a data folder with an empty block file in each of
-- these folders of blocks.
withBlocksIn :: [FilePath] -> (FilePath -> IO ()) -> IO ()
withBlocksIn folders check = withFolderOf [] $ \scratch -> do
  let node = scratch </> "node"
  mapM_ (\blocks -> createDirectoryIfMissing True (node </> blocks) >> writeFile (node </> blocks </> "blk00000.dat") "") folders
  check node

linesSpec :: Spec
linesSpec = describe "what the indexer says of its node" $ do
  it "says where the files of a node that it starts go" $
    describeNodeEvent (Starting "/data/node") `shouldBe` "Starting the node of the indexer, with its files in /data/node."
  it "says that it uses a node that runs already" $
    describeNodeEvent (Found "/data/node") `shouldBe` "The node of the indexer runs already, with its files in /data/node: the indexer uses it."
  it "says what the node does while it starts" $
    describeNodeEvent (Loading "Loading block index…") `shouldBe` "The node is starting: Loading block index…"
  it "gives the last words of a node that stopped by itself, and when it starts again" $
    describeNodeEvent (Ended (Just "Error: Disk space is too low!") 5) `shouldBe` "The node stopped by itself, and said: Error: Disk space is too low!. The indexer starts it again in 5 s."
  it "says so when a node that stopped by itself said nothing" $
    describeNodeEvent (Ended Nothing 10) `shouldBe` "The node stopped by itself. The indexer starts it again in 10 s."
  it "says why a stop takes time" $
    describeNodeEvent Stopping `shouldBe` "Stopping the node, which writes its data to the drive first: this can take minutes."
  it "gives the last words of a node that ended as it started" $
    describeStartFailure (EndedAtStart (Just "Error: Cannot obtain a lock on directory /data/node."))
      `shouldBe` "The node ended as it started, and said: Error: Cannot obtain a lock on directory /data/node."
  it "names the call that failed and --node, for a node that the system does not let it confine" $
    describeStartFailure (NoProgram "/data/bitcoind" (displayException (ConfineFailure Restrict (Refused "Argument list too long"))))
      `shouldBe` "The indexer cannot run /data/bitcoind: it cannot be confined: landlock_restrict_self failed (Argument list too long). To run a node yourself instead, give its folder with --node."

runSpec :: Spec
runSpec = describe "the node of the indexer" $ do
  it "runs during the action, noted in its folder, and has stopped after it" $
    withNode "test/data/managed/fake-node.sh" Ready $ \folder events run -> do
      inside <- run $ \node -> do
        Just noted <- parseNodeFile <$> readFile (folder </> "indexer-node")
        noted.ports `shouldBe` nodePorts node
        runsNode folder noted.pid
      inside `shouldBe` Right True
      Just noted <- parseNodeFile <$> readFile (folder </> "indexer-node")
      runsNode folder noted.pid `shouldReturn` False
      readIORef events `shouldReturn` [Starting folder, Stopping, Stopped]
  it "starts again on the ports of its last run" $
    withNode "test/data/managed/fake-node.sh" Ready $ \_ _ run -> do
      first <- run (pure . nodePorts)
      second <- run (pure . nodePorts)
      second `shouldBe` first
  it "is not started twice: a second indexer takes the node that runs, with its ports" $
    withNode "test/data/managed/fake-node.sh" Ready $ \folder events run -> do
      both <- run $ \first -> run (\second -> pure (nodePorts first == nodePorts second))
      both `shouldBe` Right (Right True)
      -- The first indexer may say meanwhile that its node stopped
      (filter (/= Ended Nothing 5) <$> readIORef events) `shouldReturn` [Starting folder, Found folder, Stopping, Stopped]
  it "is started again when it ends by itself" $
    withNode "test/data/managed/fake-node.sh" Ready $ \folder events run -> do
      again <- run $ \_ -> do
        Just first <- parseNodeFile <$> readFile (folder </> "indexer-node")
        signalProcess sigKILL first.pid
        -- The node starts again after 5 seconds
        eventually (elem Again <$> readIORef events)
        Just second <- parseNodeFile <$> readFile (folder </> "indexer-node")
        (,) (second.pid /= first.pid, second.ports == first.ports) <$> runsNode folder second.pid
      again `shouldBe` Right ((True, True), True)
      readIORef events `shouldReturn` [Starting folder, Ended Nothing 5, Again, Stopping, Stopped]
  it "says how the system lets it confine the node, just after the line of its start" $
    withFolderOf [] $ \scratch -> do
      folder <- canonicalizePath scratch
      binary <- canonicalizePath "test/data/managed/fake-node.sh"
      events <- newIORef []
      let settings ports = NodeSettings {binary, folder, network = btcRegTest, ports, audience = ProgramUser}
      -- Whatever the kernel: confined, or not with the reason
      _ <- withManagedNode (tellInto events) folder settings (const (pure Ready)) (\_ -> pure ())
      readIORef events >>= (`shouldSatisfy` \case [Starting _, Confining _, Stopping, Stopped] -> True; _ -> False)
  it "ends the indexer when the program ends before it answers" $ do
    false <- onPath "false"
    withNode false Silent $ \_ _ run ->
      run (\_ -> pure ()) `shouldReturn` Left (EndedAtStart Nothing)
  it "ends the indexer when the program cannot be run" $
    withNode "/nowhere/bitcoind" Silent $ \_ _ run ->
      run (\_ -> pure ()) >>= (`shouldSatisfy` \case Left (NoProgram "/nowhere/bitcoind" _) -> True; _ -> False)
  it "is stopped when the line that says that it stops cannot be written" $
    withFolderOf [] $ \scratch -> do
      folder <- canonicalizePath scratch
      binary <- canonicalizePath "test/data/managed/fake-node.sh"
      let settings ports = NodeSettings {binary, folder, network = btcRegTest, ports, audience = ProgramUser}
          -- As on a standard output whose reader has ended
          tell = \case
            Stopping -> ioError (userError "the standard output is closed")
            _ -> pure ()
      ended <- try @IOException (withManagedNode tell folder settings (const (pure Ready)) (\_ -> pure ()))
      Just noted <- parseNodeFile <$> readFile (folder </> "indexer-node")
      running <- runsNode folder noted.pid
      (either (const "the error of the line") (const "no error") ended :: String, running) `shouldBe` ("the error of the line", False)

bitcoindSpec :: Spec
bitcoindSpec = describe "a bitcoind that the indexer runs" $
  it "keeps a regtest chain in its folder, and answers the RPC on the port of the indexer with the cookie of that folder" $
    withBitcoind $ \program -> withFolderOf [] $ \scratch -> do
      folder <- canonicalizePath scratch
      let settings ports = NodeSettings {binary = program, folder, network = btcRegTest, ports, audience = ProgramUser}
          rpcOf ports = newRpc RpcAddress {host = "127.0.0.1", port = ports.rpc, user = Nothing} (cookiePath btcRegTest folder)
      answer <- withManagedNode (const (pure ())) folder settings (\ports -> readiness =<< rpcOf ports) $ \node -> do
        rpc <- rpcOf (nodePorts node)
        info <- call rpc "getblockchaininfo" []
        blocks <- doesFileExist (folder </> "regtest" </> "blocks" </> "blk00000.dat")
        pure (fmap (\case Object fields -> (parseMaybe (.: "chain") fields, parseMaybe (.: "blocks") fields, parseMaybe (.: "pruned") fields); _ -> (Nothing, Nothing, Nothing)) info, blocks)
      answer `shouldBe` Right (Right (Just (String "regtest"), Just (Number 0), Just (Bool False)), True)
      doesDirectoryExist (folder </> "regtest") `shouldReturn` True

-- | Runs a case on a new data folder, with the events that the indexer
-- tells, in their order, and a way to run an action beside a node of
-- this program on that folder, whose RPC is in this state.
withNode ::
  FilePath ->
  Readiness ->
  ( FilePath ->
    IORef [NodeEvent] ->
    (forall a. (ManagedNode 'BtcRegTest -> IO a) -> IO (Either StartFailure a)) ->
    IO ()
  ) ->
  IO ()
withNode program ready check = withFolderOf [] $ \scratch -> do
  folder <- canonicalizePath scratch
  -- With its links kept: @false@ can be a link to one program of many
  -- names, which does what its name says
  binary <- makeAbsolute program
  events <- newIORef []
  let settings ports = NodeSettings {binary, folder, network = btcRegTest, ports, audience = ProgramUser}
  check folder events (withManagedNode (lifeOnly (tellInto events)) folder settings (const (pure ready)))
