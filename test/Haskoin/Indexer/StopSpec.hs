{-# LANGUAGE OverloadedRecordDot #-}

-- | How the program stops, whatever happens to its output: with the
-- program of this build, and the program in the place of @bitcoind@ of
-- @test\/data\/managed\/fake-node.sh@, whose RPC never answers, so that
-- the indexer waits for its node, until a signal.
module Haskoin.Indexer.StopSpec (spec) where

import Control.Exception (finally)
import Data.List (isPrefixOf)
import Data.Maybe (isJust)
import Haskoin.Indexer.Managed.Node (NodeFile (..), parseNodeFile)
import Haskoin.Indexer.Programs (Errors (..), eventually, fakeNode, readUntil, runsNode, stopNodeIn, withPiped, withProgram)
import System.Directory (canonicalizePath, doesFileExist)
import System.FilePath ((</>))
import System.IO (hClose, readFile')
import System.Posix.Signals (sigTERM, signalProcess)
import System.Process (ProcessHandle, getPid, waitForProcess)
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec = describe "a signal to the indexer" $ do
  it "stops the indexer and its node when nobody reads its output" $
    withUnread $ \unread -> do
      Just noted <- parseNodeFile <$> readFile' (unread.node </> "indexer-node")
      ended <- stop unread.process
      running <- runsNode unread.node noted.pid
      (isJust ended, running) `shouldBe` (True, False)
  it "prints no error when nobody reads its output" $
    withUnread $ \unread -> do
      _ <- stop unread.process
      -- But the warning of a system that does not let the indexer confine
      -- its node, which depends on the kernel, not on the output
      filter (not . ("The node is not confined" `isPrefixOf`)) . lines <$> readFile' unread.errors `shouldReturn` []

-- | The program, once it has started its node, with a standard output
-- whose reader has ended.
data Unread = Unread
  { process :: ProcessHandle,
    -- | the data folder of its node
    node :: FilePath,
    -- | the file of its standard error
    errors :: FilePath
  }

-- | Runs a case beside the program, from the start of its node on, with a
-- standard output whose reader has ended.
withUnread :: (Unread -> IO ()) -> IO ()
withUnread check = withProgram $ \program scratch -> do
  fake <- canonicalizePath fakeNode
  let node = scratch </> "index" </> "node"
  withPiped program (scratch </> "home") scratch "start" ["--net", "btcreg", "--dir", scratch </> "index", "--bitcoind", fake] ErrorsToFile $ \process output ->
    flip finally (stopNodeIn node) $ do
      -- The reader reads up to the start of the node, then ends
      readUntil "Starting the node of the indexer" output
      hClose output
      eventually 20 (doesFileExist (node </> "indexer-node"))
      check Unread {process, node, errors = scratch </> "start.err"}

-- | Sends SIGTERM to a program, and waits 20 seconds at most for its end.
stop :: ProcessHandle -> IO (Maybe ())
stop process = do
  Just pid <- getPid process
  signalProcess sigTERM pid
  fmap (const ()) <$> timeout 20000000 (waitForProcess process)
