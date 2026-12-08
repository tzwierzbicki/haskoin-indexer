{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | Two nodes of the indexer at once: each with an RPC of its own, and
-- one stop for both, the node beside an action before the node of the
-- action, each after its wait; and what the signals of the program do.
-- With the program in the place of @bitcoind@ of
-- @test\/data\/managed\/fake-node.sh@, which runs until SIGTERM and whose
-- RPC nobody asks.
module Haskoin.Indexer.Managed.NodesSpec (spec) where

import Control.Concurrent (forkIO, myThreadId, newEmptyMVar, putMVar, takeMVar, threadDelay, throwTo)
import Control.Exception (AsyncException (..), finally, try)
import Control.Monad (forever, void, when)
import Data.IORef (IORef, newIORef, readIORef)
import Data.Text qualified as T
import Haskoin.Indexer.Managed.Command (NodeSettings (..), Ports (..))
import Haskoin.Indexer.Managed.Node (NodeEvent (..), NodeFile (..), Readiness (..), StartFailure, parseNodeFile, withManagedNode)
import Haskoin.Indexer.Managed.Nodes
import Haskoin.Indexer.Node.Rpc (RpcAddress (..), RpcFailure (..), call, rpcAddress)
import Haskoin.Indexer.Programs (eventually, fakeNode, lifeOnly, runsNode, tellInto)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Network.Constants (btcRegTest)
import System.Directory (canonicalizePath, doesFileExist)
import System.FilePath ((</>))
import System.Posix.Signals (sigTERM, signalProcess)
import Test.Hspec

spec :: Spec
spec = do
  rpcSpec
  stopSpec
  signalSpec

rpcSpec :: Spec
rpcSpec = describe "two nodes of the indexer at once" $
  it "are each asked through an RPC of their own: on the port of their node file, with the cookie of their folder" $
    withTwo $ \two -> do
      asked <- nodeOf two "first" two.first Ready $ \first -> nodeOf two "second" two.second Ready $ \second -> do
        -- No node writes a cookie here: a call fails on the cookie of its
        -- node's folder before it is sent
        let reached node = (,) (rpcAddress node.rpc) . either cookieOf (const Nothing) <$> call node.rpc (T.pack "getblockcount") []
        (,) <$> reached first <*> reached second
      Just first <- noted two.first
      Just second <- noted two.second
      asked
        `shouldBe` Right
          ( Right
              ( (RpcAddress {host = "127.0.0.1", port = first.ports.rpc, user = Nothing}, Just (two.first </> "regtest" </> ".cookie")),
                (RpcAddress {host = "127.0.0.1", port = second.ports.rpc, user = Nothing}, Just (two.second </> "regtest" </> ".cookie"))
              )
          )
  where
    cookieOf = \case
      NoCookie path _ -> Just path
      _ -> Nothing

stopSpec :: Spec
stopSpec = describe "the stop of two nodes of the indexer" $ do
  it "stops the node beside an action, then the node of the action, each after its end, when the action ends" $
    withTwo $ \two -> do
      both <- newEmptyMVar
      _ <- nodeOf two "first" two.first Ready $ \_ ->
        withBeside (void (nodeOf two "second" two.second Ready (\_ -> putMVar both () >> forever (threadDelay 1000000)))) (takeMVar both)
      stopped two `shouldReturn` (allEvents two, False, False)
  it "stops them in the same order when a signal interrupts the thread that runs them" $
    withTwo $ \two -> do
      thread <- myThreadId
      signals <- newSignals (throwTo thread UserInterrupt)
      both <- newEmptyMVar
      ended <- try $ nodeOf two "first" two.first Ready $ \_ ->
        withBeside (void (nodeOf two "second" two.second Ready (\_ -> putMVar both () >> forever (threadDelay 1000000)))) $ do
          _ <- forkIO (takeMVar both >> signalled signals)
          forever (threadDelay 1000000)
      (,) (either Just (const Nothing) ended) <$> stopped two `shouldReturn` (Just UserInterrupt, (allEvents two, False, False))
  it "stops both nodes when the line of the stop of the node beside the action cannot be written" $
    withTwo $ \two -> do
      both <- newEmptyMVar
      let failing name event = case event of
            -- As on a standard output whose reader has ended
            Stopping -> ioError (userError "the standard output is closed")
            _ -> tellInto two.events (name, event)
      binary <- canonicalizePath fakeNode
      let settings ports = NodeSettings {binary, folder = two.second, network = btcRegTest, ports}
          second = withLinkedNode (const (pure Ready)) settings (withManagedNode (lifeOnly (failing "second")) two.second) (\_ -> putMVar both () >> forever (threadDelay 1000000))
      _ <- nodeOf two "first" two.first Ready $ \_ -> withBeside (void second) (takeMVar both)
      -- The line of the second node throws: it says neither that it
      -- stops nor that it stopped
      stopped two `shouldReturn` ([("first", Starting two.first), ("second", Starting two.second), ("first", Stopping), ("first", Stopped)], False, False)
  it "stops a node beside the action that is still starting when the action ends" $
    withTwo $ \two -> do
      _ <- nodeOf two "first" two.first Ready $ \_ ->
        -- The RPC of the second node never answers: it is still starting
        withBeside (void (nodeOf two "second" two.second Silent (\_ -> pure ()))) $
          eventually 20 (maybe (pure False) (runsNode two.second . (.pid)) =<< noted two.second)
      stopped two `shouldReturn` (allEvents two, False, False)

signalSpec :: Spec
signalSpec = describe "the signals of the program" $ do
  it "run the action set last at the first signal" $ do
    said <- newIORef []
    signals <- newSignals (tellInto said "stop the build")
    onSignal signals (tellInto said "close the server")
    signalled signals
    readIORef said `shouldReturn` ["close the server"]
  it "do nothing at a second signal" $ do
    said <- newIORef []
    signals <- newSignals (tellInto said "close the server")
    signalled signals >> signalled signals
    readIORef said `shouldReturn` ["close the server"]
  it "never run an action set after the first signal" $ do
    said <- newIORef []
    signals <- newSignals (tellInto said "stop the build")
    signalled signals
    onSignal signals (tellInto said "close the server")
    signalled signals
    readIORef said `shouldReturn` ["stop the build"]

-- | Two new folders of nodes, and the events that their nodes tell, each
-- with the name of its node, in their order.
data Two = Two
  { first :: FilePath,
    second :: FilePath,
    events :: IORef [(String, NodeEvent)]
  }

-- | Runs a case on two new folders of nodes. A case that failed leaves no
-- node running.
withTwo :: (Two -> IO ()) -> IO ()
withTwo check = withFolderOf [] $ \scratch -> do
  root <- canonicalizePath scratch
  events <- newIORef []
  let two = Two {first = root </> "first", second = root </> "second", events}
  check two `finally` mapM_ stopLeft [two.first, two.second]
  where
    stopLeft folder =
      noted folder >>= mapM_ (\file -> runsNode folder file.pid >>= (`when` signalProcess sigTERM file.pid))

-- | Runs an action beside a node of the program in the place of
-- @bitcoind@ on one of the two folders, named in the events, whose RPC is
-- in this state.
nodeOf :: Two -> String -> FilePath -> Readiness -> (LinkedNode -> IO a) -> IO (Either StartFailure a)
nodeOf two name folder ready action = do
  binary <- canonicalizePath fakeNode
  let settings ports = NodeSettings {binary, folder, network = btcRegTest, ports}
  withLinkedNode (const (pure ready)) settings (withManagedNode (lifeOnly (tellInto two.events . (name,))) folder) action

-- | What the node file of a folder says, if it is there.
noted :: FilePath -> IO (Maybe NodeFile)
noted folder = do
  there <- doesFileExist (folder </> "indexer-node")
  if there then parseNodeFile <$> readFile (folder </> "indexer-node") else pure Nothing

-- | The events of two nodes stopped in order: the second, beside the
-- action of the first, stops first.
allEvents :: Two -> [(String, NodeEvent)]
allEvents two =
  [ ("first", Starting two.first),
    ("second", Starting two.second),
    ("second", Stopping),
    ("second", Stopped),
    ("first", Stopping),
    ("first", Stopped)
  ]

-- | The events told, and whether the node of each folder still runs.
stopped :: Two -> IO ([(String, NodeEvent)], Bool, Bool)
stopped two = (,,) <$> readIORef two.events <*> stillRuns two.first <*> stillRuns two.second
  where
    stillRuns folder = maybe (pure False) (runsNode folder . (.pid)) =<< noted folder
