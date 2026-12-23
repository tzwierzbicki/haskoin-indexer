{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- | The trial @store-compare@: the comparison of the routes of the indexer
-- with those of a real haskoin-store 3, on a regtest chain made for it and
-- on unconfirmed transactions of every kind. Both servers get the same
-- requests, and must give the same status, type and bytes.
--
-- > stack bench --fast haskoin-indexer:bench:store-compare --ba 'WORK --indexer BIN --store-image IMAGE'
--
-- It replaces @bench\/check\/store_compare.py@, and keeps its checks
-- (@claude-notes\/compare.md@ says how to run it). A run:
--
-- 1. starts a regtest node of its own in @WORK\/node@ ("Trial.Nodes"), and
--    Valkey and haskoin-store, which follow the node as the indexer does
--    ("Trial.Servers");
-- 2. makes a chain with every case that a wallet meets ("Trial.Chain", or
--    on Bitcoin Cash the chain of the test data, "Trial.Cash.Scenario"),
--    and starts the indexer in its middle: it builds its index of the
--    first blocks and follows the rest, folds its tip layer into its files
--    during the run, and sees the reorganisation at the end of the chain;
-- 3. waits until both servers have the best block of the node, and checks
--    in the log of the indexer that it folded;
-- 4. asks both servers the same requests ("Trial.Requests") and counts the
--    differences whose cause @docs\/design\/decisions.md@ lists ("Trial.Known"); each
--    other one goes to @WORK\/differences.txt@ ("Trial.Compare");
-- 5. then makes unconfirmed transactions in stages ("Trial.Mempool",
--    "Trial.Cash.Mempool"), and on Bitcoin Cash blocks across the switch to
--    one-minute blocks ("Trial.Cash.FasterBlocks"), and compares again;
-- 6. with @--hw BIN@, runs haskoin-wallet's @hw@ against the indexer, in
--    wallet mode, and on Bitcoin on a pruned node ("Trial.Hw"), in the
--    place of @bench\/check\/hw_trial.py@;
-- 7. stops all it started, also on an error or a signal; with @--keep@ it
--    waits first, holding the nodes and the servers, until @--stop@ or a
--    signal.
--
-- With @--reuse@ a WORK of an earlier run is taken again: the chain is not
-- made again, and the nodes and servers that still answer (those of a run
-- that @--keep@ holds) are asked without being started.
module Main (main) where

import Control.Concurrent (myThreadId, threadDelay, throwTo)
import Control.Exception (Exception (..), asyncExceptionFromException, asyncExceptionToException, finally, handle)
import Control.Monad (forever, unless, void, when)
import Data.Bytewise.Json (Value (..))
import Data.List (isInfixOf)
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Haskoin.Indexer.Node.Rpc (Rpc)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, doesPathExist, listDirectory, makeAbsolute)
import System.Exit (ExitCode (..), exitWith)
import System.FilePath ((</>))
import System.IO (BufferMode (..), hPutStrLn, hSetBuffering, stderr, stdout)
import System.Posix.Process (getProcessID)
import System.Posix.Signals (Handler (..), installHandler, sigTERM, signalProcess)
import Trial.Addresses (mainnetAddress, unpaidCash)
import Trial.Ask (newAsker, otherSource)
import Trial.Cash.Build (foldCashChain, makeCashChain)
import Trial.Cash.FasterBlocks (fasterBlocksStage)
import Trial.Cash.Mempool (cashMempoolStages)
import Trial.Chain (chainFacts, makeChain)
import Trial.Compare (Comparison (..), Servers (..))
import Trial.Env
import Trial.Hw (hwStage)
import Trial.Mempool (mempoolStages)
import Trial.Nodes (Bitcoind, answers, findBitcoind, minerOptions, nodeOptions, withNode)
import Trial.Options
import Trial.Requests (Facts (..), Inputs (..), chainRequests)
import Trial.Rpc (TrialFailure (..), callNode, firstOf, items, nodeAt, quit, shown, text)
import Trial.Servers (bestHash, folds, newIndexer, stopIndexer, withStore)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  -- SIGTERM becomes an exception of the main thread, so that every
  -- bracket runs and nothing of the run is left
  me <- myThreadId
  void $ installHandler sigTERM (Catch (throwTo me Terminated)) Nothing
  settings <- readSettings
  handle (\Terminated -> exitWith (ExitFailure 143)) . handle (\(TrialFailure why) -> hPutStrLn stderr why >> exitWith (ExitFailure 1)) $
    if settings.stop then stopKept settings.work else run settings

-- | SIGTERM, as an exception of the main thread. It comes from another
-- thread, so a step that catches its own failures ('trySync') lets it
-- through.
data Terminated = Terminated
  deriving (Show)

instance Exception Terminated where
  toException = asyncExceptionToException
  fromException = asyncExceptionFromException

-- | A run of the comparison.
run :: Settings -> IO ()
run settings = do
  program <- maybe (quit "give --indexer BIN") makeAbsolute settings.indexer
  let work = settings.work
      ports = portsFrom settings.first
      cash = settings.chain == BitcoinCash
      net = if cash then "bchreg" else "btcreg"
      nodeFolder = work </> "node"
  fresh <- not . (settings.reuse &&) <$> doesDirectoryExist (nodeFolder </> "regtest")
  taken <- doesPathExist work >>= \there -> if there then not . null <$> listDirectory work else pure False
  when (fresh && taken) $ quit (work <> " is not empty: give a new folder, or --reuse")
  createDirectoryIfMissing True work
  getProcessID >>= writeFile (work </> "trial.pid") . show
  asker <- newAsker
  node <- nodeAt ports.rpc nodeFolder
  indexer <- newIndexer program settings ports net
  let servers = Servers {asker, store = ports.store, index = ports.index}
      env = Env {settings, ports, cash, net, node, nodeFolder, asker, indexer, comparison = Comparison {servers, work, cash}}
  bitcoind <- findBitcoind settings
  withMainNode env bitcoind $
    (if cash then withMiner env bitcoind else ($ Nothing)) $ \miner -> do
      storeUp <- isJust <$> bestHash asker ports.store
      (if storeUp then id else withStore settings ports net (nodeFolder </> "regtest" </> "blocks") asker) $
        (compareAll env fresh miner >> mapM_ (hwStage env bitcoind) settings.hw >> when settings.keep (holdKept env)) `finally` stopIndexer indexer

-- | Runs an action beside the node that both servers follow: the one that
-- answers on the port of the run, else one started for the run, which
-- must publish over ZeroMQ.
withMainNode :: Env -> Bitcoind -> IO a -> IO a
withMainNode env bitcoind action = do
  running <- answers env.node
  if running
    then action
    else withNode bitcoind "node" env.nodeFolder env.ports.rpc (nodeOptions env.settings.chain env.ports) $ do
      -- A node that cannot bind its ZeroMQ port starts all the same, and
      -- publishes nothing: the indexer would then have no mempool
      notifications <- items <$> callNode env.node "getzmqnotifications" []
      when (null notifications) $
        quit
          ( "the node publishes no ZeroMQ notifications: another program holds port "
              <> show env.ports.zmq
              <> ", maybe for an outgoing connection (Linux takes those from 32768 to 60999); run again, or with other --ports"
          )
      action

-- | Runs an action beside the miner of Bitcoin Cash, which builds and
-- checks the blocks, with no peer: the one that answers on its port, else
-- one started for the run.
withMiner :: Env -> Bitcoind -> (Maybe Rpc -> IO a) -> IO a
withMiner env bitcoind action = do
  let folder = env.settings.work </> "miner"
  miner <- nodeAt env.ports.miner folder
  running <- answers miner
  (if running then id else withNode bitcoind "miner" folder env.ports.miner minerOptions) (action (Just miner))

-- | The steps of the comparison, once the nodes and haskoin-store run: see
-- the head of the module.
compareAll :: Env -> Bool -> Maybe Rpc -> IO ()
compareAll env fresh miner = do
  let mempoolOnly = env.settings.mempoolOnly
  -- The first comparison of a run writes differences.txt anew, but after
  -- --mempool-only, which adds to it
  first <- case miner of
    Just cashMiner | fresh -> do
      chain <- makeCashChain env cashMiner
      bothAtBest env
      unless mempoolOnly $ chainFacts env >>= \facts -> compareChain env "the chain, in the tip layer" facts True
      foldCashChain env chain
      pure False
    _ -> do
      when fresh (makeChain env)
      pure (not mempoolOnly)
  served <- isJust <$> bestHash env.asker env.ports.index
  unless served (startIndexerOnce env)
  bothAtBest env
  followed <- folds env.settings.work
  mapM_ (T.putStrLn . ("indexer: " <>) . T.pack) followed
  unless (any ("settled" `isInfixOf`) followed) $ quit "the indexer did not fold: the comparison would ask its tip layer only"
  facts <- chainFacts env
  unless mempoolOnly $ compareChain env "the chain" facts first
  case miner of
    Just cashMiner -> cashMempoolStages env cashMiner facts.stale >> fasterBlocksStage env cashMiner
    Nothing -> mempoolStages env facts.stale

-- | Asks both servers every request of a whole chain.
compareChain :: Env -> Text -> Facts -> Bool -> IO ()
compareChain env stage facts first = do
  unpaid <- if env.cash then pure unpaidCash else text <$> inWallet env "users" "getnewaddress" ["", "bech32"]
  lastTx <- firstOf "a chain with no transaction" (reverse facts.txids)
  lastRaw <- text <$> rpc env "getrawtransaction" [String lastTx]
  let inputs = Inputs {cash = env.cash, unpaid, mainnet = mainnetAddress env.cash, lastRaw, fromOther = isJust (otherSource env.asker)}
  compareStage env stage (chainRequests facts inputs) facts.stale first

-- | Holds the nodes and the servers of a run with @--keep@ until a signal:
-- @--stop@ sends it SIGTERM. The comparison is over, so the stop ends the
-- run as a run without @--keep@ ends, with the code 0.
holdKept :: Env -> IO ()
holdKept env = do
  say ("kept: the node's RPC on " <> shown env.ports.rpc <> ", haskoin-store on " <> shown env.ports.store <> ", the indexer on " <> shown env.ports.index <> "; stop with --stop")
  handle (\Terminated -> say "stopped by SIGTERM") (forever (threadDelay 3600000000))

-- | Stops the run that holds a WORK, by the pid that it wrote there, once
-- its command line shows that it is of WORK, and waits for its end: it
-- stops its indexer, its containers and its nodes.
stopKept :: FilePath -> IO ()
stopKept work = do
  pid <- read <$> readFile (work </> "trial.pid")
  command <- readFile ("/proc" </> show pid </> "cmdline")
  unless (work `isInfixOf` command) $ quit ("the process " <> show pid <> " is not a run of " <> work)
  signalProcess sigTERM pid
  let wait :: Int -> IO ()
      wait left = do
        alive <- doesPathExist ("/proc" </> show pid)
        when alive $ if left == 0 then quit ("the run, pid " <> show pid <> ", did not stop in 5 minutes") else threadDelay 100000 >> wait (left - 1)
  wait 3000
  say (T.pack ("stopped what ran in " <> work))
