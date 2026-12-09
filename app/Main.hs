{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The program of the indexer: one command, which runs the whole index
-- ("WholeIndex"), or wallet mode ("WalletMode"), by what the folder of
-- the index holds and what the start asks.
--
-- The program does the input and the output only: the options
-- ("Haskoin.Indexer.Options"), its lines ("Lines", "Progress"), the
-- signals, the node ("NodeStart"), the server ("Serve") and the threads.
-- The rest is the library.
--
-- __The start.__ Before anything else uses the folder of the index, the
-- program locks it ("Haskoin.Indexer.FolderLock"), then reads the mode of
-- the index from it ("Haskoin.Indexer.Wallet.Mode.Start"): before any
-- question, and before a node is chosen or started, since the node of
-- the whole index keeps every block, and the node of wallet mode deletes
-- them. A start that asks for another mode than the folder holds is
-- refused with its reason.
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
-- __Stopping.__ SIGINT and SIGTERM stop the program, which says so at
-- once. Before the server runs, they stop it where it is, its node
-- included. Once it serves, they stop the server, then what runs beside
-- it, then the node ("Serve"). Only the first signal counts: a second
-- one finds a program that stops already, which waits for its node
-- ("Haskoin.Indexer.Managed.Nodes"). A stop by a signal ends with the
-- code 0, and a failure with the code 1, in both modes.
module Main (main) where

import Control.Concurrent (myThreadId, throwTo)
import Control.Exception (AsyncException (..), throwIO, try)
import Data.Maybe (fromMaybe)
import Haskoin.Indexer.FolderLock (Guarded (..))
import Haskoin.Indexer.Managed.Choice (nodeChoice)
import Haskoin.Indexer.Managed.Nodes (catchSignals, newSignals)
import Haskoin.Indexer.Managed.Nodes qualified as Nodes
import Haskoin.Indexer.Options (Options (..), readOptions)
import Haskoin.Indexer.Wallet.Mode.Folder (readHolds)
import Haskoin.Indexer.Wallet.Mode.Start (Start (..), askedOf, describeRefusal, startOf)
import Haskoin.Network.Data (Network (..))
import Lines (failWith, newLog, say, stoppingThen)
import NodeStart (holdLock, indexerHome)
import System.Directory (getHomeDirectory)
import System.FilePath ((</>))
import System.IO (BufferMode (..), hSetBuffering, stderr, stdout)
import WalletMode (WalletStart (..), runWalletMode)
import WholeIndex (runWholeIndex)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  -- A line of the log in one write, which a full pipe takes whole or not
  -- at all ('Lines.logLine'): unbuffered, it is written a character at a
  -- time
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
  holds <- readHolds index
  mode <- case startOf holds (askedOf options) of
    Refused why -> failWith (describeRefusal index why)
    WholeIndex -> pure Nothing
    FirstWalletStart width -> pure (Just (FirstStart width))
    WalletStart file -> pure (Just (LaterStart file))
  logs <- newLog
  -- A signal stops the start where it is, and the server when it serves.
  -- What it does changes once the server runs.
  thread <- myThreadId
  signals <- newSignals (stoppingThen (throwTo thread UserInterrupt))
  catchSignals signals
  let onSignal = Nodes.onSignal signals
  stopped <- try $ case mode of
    Nothing -> runWholeIndex options logs home index choice onSignal
    Just start -> runWalletMode options logs home index choice start onSignal
  case stopped of
    Left UserInterrupt -> say "Stopped."
    Left other -> throwIO other
    Right () -> say "Stopped."
