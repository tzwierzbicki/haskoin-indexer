{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | A node of the indexer with an RPC of its own, and what the signals of
-- the program do. With the program in the place of @bitcoind@ of
-- @test\/data\/managed\/fake-node.sh@, which runs until SIGTERM and whose
-- RPC nobody asks.
module Haskoin.Indexer.Managed.NodesSpec (spec) where

import Control.Exception (finally)
import Data.IORef (newIORef, readIORef)
import Data.Text qualified as T
import Haskoin.Indexer.Managed.Command (NodeSettings (..), Ports (..))
import Haskoin.Indexer.Managed.Node (NodeFile (..), Readiness (..), parseNodeFile, withManagedNode)
import Haskoin.Indexer.Managed.Nodes
import Haskoin.Indexer.Node.Rpc (RpcAddress (..), RpcFailure (..), call, rpcAddress)
import Haskoin.Indexer.Programs (fakeNode, stopNodeIn, tellInto)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Network.Constants (btcRegTest)
import System.Directory (canonicalizePath)
import System.FilePath ((</>))
import System.IO (readFile')
import Test.Hspec

spec :: Spec
spec = do
  rpcSpec
  signalSpec

rpcSpec :: Spec
rpcSpec = describe "a node of the indexer" $
  it "is asked through an RPC of its own: on the port of its node file, with the cookie of its folder" $
    withFolderOf [] $ \scratch -> do
      folder <- (</> "node") <$> canonicalizePath scratch
      binary <- canonicalizePath fakeNode
      let settings ports = NodeSettings {binary, folder, network = btcRegTest, ports}
          -- No node writes a cookie here: a call fails on the cookie of its
          -- node's folder before it is sent
          reached node = (,) (rpcAddress node.rpc) . either cookieOf (const Nothing) <$> call node.rpc (T.pack "getblockcount") []
      asked <- withLinkedNode (const (pure Ready)) settings (withManagedNode (const (pure ())) folder) reached `finally` stopNodeIn folder
      Just noted <- parseNodeFile <$> readFile' (folder </> "indexer-node")
      asked `shouldBe` Right (RpcAddress {host = "127.0.0.1", port = noted.ports.rpc, user = Nothing}, Just (folder </> "regtest" </> ".cookie"))
  where
    cookieOf = \case
      NoCookie path _ -> Just path
      _ -> Nothing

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
