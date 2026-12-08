{-# LANGUAGE OverloadedRecordDot #-}

-- | How the program stops, whatever happens to its output: with the
-- program of this build, and the program in the place of @bitcoind@ of
-- @test\/data\/managed\/fake-node.sh@, whose RPC never answers, so that
-- the indexer waits for its node, until a signal.
module Haskoin.Indexer.StopSpec (spec) where

import Control.Exception (finally)
import Control.Monad (unless, void)
import Data.List (isPrefixOf)
import Data.Maybe (isJust)
import Haskoin.Indexer.Managed.Node (NodeFile (..), parseNodeFile)
import Haskoin.Indexer.Programs (eventually, runsNode, startPiped, stopNodeIn, withProgram)
import System.Directory (canonicalizePath, doesFileExist)
import System.FilePath ((</>))
import System.IO (hClose, hGetLine, readFile')
import System.Posix.Signals (sigKILL, sigTERM, signalProcess)
import System.Process (getPid, waitForProcess)
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec = describe "a signal to the indexer" $
  it "stops the indexer and its node when nobody reads its output" $
    withProgram $ \program scratch -> do
      fake <- canonicalizePath "test/data/managed/fake-node.sh"
      let node = scratch </> "index" </> "node"
      (process, output) <- startPiped program (scratch </> "home") scratch "start" ["--net", "btcreg", "--dir", scratch </> "index", "--bitcoind", fake]
      flip finally (kill process >> stopNodeIn node) $ do
        -- The reader reads up to the start of the node, then ends
        readUntilStart output
        hClose output
        eventually 20 (doesFileExist (node </> "indexer-node"))
        Just noted <- parseNodeFile <$> readFile' (node </> "indexer-node")
        Just pid <- getPid process
        signalProcess sigTERM pid
        ended <- timeout 20000000 (waitForProcess process)
        running <- runsNode node noted.pid
        (isJust ended, running) `shouldBe` (True, False)
  where
    readUntilStart output = do
      line <- hGetLine output
      unless ("Starting the node of the indexer" `isPrefixOf` line) (readUntilStart output)
    -- A program that did not stop: the end of a case that failed
    kill process = getPid process >>= mapM_ (\pid -> signalProcess sigKILL pid >> void (waitForProcess process))
