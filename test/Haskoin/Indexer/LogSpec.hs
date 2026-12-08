{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | What the indexer does when nobody reads its log, the standard error
-- where it writes what happens while it serves: with the program of this
-- build and the @bitcoind@ of the @PATH@ on regtest, pending without one.
-- The standard error is a pipe whose reader has ended, or a full pipe
-- that nobody reads.
module Haskoin.Indexer.LogSpec (spec) where

import Control.Exception (finally)
import Data.Aeson (Value (..))
import Haskoin.Indexer.Managed.Command (Ports (..))
import Haskoin.Indexer.Managed.Node (NodeFile (..), parseNodeFile)
import Haskoin.Indexer.Managed.Nodes (LinkedNode (..))
import Haskoin.Indexer.Node.Rpc (call)
import Haskoin.Indexer.Programs
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO (readFile')
import System.Posix.Signals (sigKILL, sigTERM, signalProcess)
import System.Process (ProcessHandle, getPid, waitForProcess)
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec = describe "a log that nobody reads" $ do
  it "the indexer goes on following its node when nobody reads its log" $
    withServing ErrorsBroken 0 $ \node serving -> do
      mine node.rpc 1
      eventually 30 ((== Just 1) <$> bestServed serving.port)
      bestServed serving.port `shouldReturn` Just 1
  it "the indexer goes on following its node when its log is a full pipe that nobody reads" $
    withServing ErrorsFull 0 $ \node serving -> do
      mine node.rpc 1
      eventually 30 ((== Just 1) <$> bestServed serving.port)
      bestServed serving.port `shouldReturn` Just 1
  it "a failure of the follower stops the indexer when nobody reads its log" $
    -- With 102 blocks, the build settles blocks 0 to 2. A node whose best
    -- block goes back to block 0 leaves settled blocks, which the
    -- follower refuses: it fails
    withServing ErrorsBroken 102 $ \node serving -> do
      Right one <- call node.rpc "getblockhash" [Number 1]
      _ <- call node.rpc "invalidateblock" [one]
      timeout 60000000 (waitForProcess serving.process) `shouldReturn` Just (ExitFailure 1)
  it "the indexer starts its node again when the node ends and nobody reads its log" $
    withProgram $ \program scratch -> withBitcoind $ \bitcoind -> do
      port <- freePort
      let node = scratch </> "index" </> "node"
          noted = parseNodeFile <$> readFile' (node </> "indexer-node")
      withPiped program (scratch </> "home") scratch "start" ["--net", "btcreg", "--dir", scratch </> "index", "--bitcoind", bitcoind, "--port", show port] ErrorsBroken $ \process output ->
        flip finally (stopNodeIn node) $ do
          readUntil "It follows the node" output
          Just first <- noted
          signalProcess sigKILL first.pid
          -- Another node than the one killed runs on the folder
          let restarted =
                noted >>= \case
                  Just now | now.pid /= first.pid -> runsNode node now.pid
                  _ -> pure False
          -- The indexer starts its node again 5 seconds after its end
          eventually 30 restarted
          again <- restarted
          stop process
          again `shouldBe` True

-- | The program once it serves.
data Serving = Serving
  { process :: ProcessHandle,
    -- | the port where it answers
    port :: Int
  }

-- | Runs a case beside the program, once it serves, with this standard
-- error, on a regtest node of the user's that has mined so many blocks
-- before the program starts.
withServing :: Errors -> Int -> (LinkedNode -> Serving -> IO ()) -> IO ()
withServing errors blocks check = withProgram $ \program scratch ->
  withUserNode (scratch </> "node") $ \node -> do
    mine node.rpc blocks
    port <- freePort
    let arguments = ["--net", "btcreg", "--dir", scratch </> "index", "--node", node.folder, "--node-rpc", "http://127.0.0.1:" <> show node.ports.rpc, "--port", show port]
    withPiped program (scratch </> "home") scratch "start" arguments errors $ \process output -> do
      readUntil "It follows the node" output
      check node Serving {process, port}

-- | Stops a program as a user does, with SIGTERM, and waits for its end.
stop :: ProcessHandle -> IO ()
stop process = getPid process >>= mapM_ (\pid -> signalProcess sigTERM pid >> () <$ waitForProcess process)
