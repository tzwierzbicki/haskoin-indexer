{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- | What every step of a run of @store-compare@ reaches: its settings, the
-- node that both servers follow, the two servers, and the comparison; and
-- the calls that the steps share.
module Trial.Env
  ( Env (..),
    rpc,
    inWallet,
    bothAtBest,
    startIndexerOnce,
    indexerStarted,
    compareStage,
    say,
  )
where

import Data.Bytewise.Json (Value)
import Data.IORef (readIORef)
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text.IO qualified as T
import Haskoin.Indexer.Node.Rpc (Rpc, walletRpc)
import Trial.Ask (Asker, Request)
import Trial.Compare (Comparison)
import Trial.Compare qualified as Compare
import Trial.Options (Ports (..), Settings)
import Trial.Rpc (callNode, text)
import Trial.Servers (Indexer (..), startIndexer, waitForBest)

-- | A run.
data Env = Env
  { settings :: !Settings,
    ports :: !Ports,
    -- | whether the chain is Bitcoin Cash
    cash :: !Bool,
    -- | the network of both servers: @btcreg@ or @bchreg@
    net :: !Text,
    -- | the RPC of the node that both servers follow
    node :: !Rpc,
    -- | its data folder
    nodeFolder :: !FilePath,
    asker :: !Asker,
    indexer :: !Indexer,
    comparison :: !Comparison
  }

-- | A call of the node that both servers follow, which must succeed.
rpc :: Env -> Text -> [Value] -> IO Value
rpc env = callNode env.node

-- | A call of a wallet of that node.
inWallet :: Env -> Text -> Text -> [Value] -> IO Value
inWallet env name = callNode (walletRpc name env.node)

-- | Waits until both servers have the best block of the node.
bothAtBest :: Env -> IO ()
bothAtBest env = do
  best <- text <$> rpc env "getbestblockhash" []
  waitForBest env.asker env.ports.store best
  waitForBest env.asker env.ports.index best

-- | Starts the indexer, unless this run has started it.
startIndexerOnce :: Env -> IO ()
startIndexerOnce env = indexerStarted env >>= \started -> if started then pure () else startIndexer env.asker env.indexer

-- | Whether this run has started the indexer.
indexerStarted :: Env -> IO Bool
indexerStarted env = isJust <$> readIORef env.indexer.running

-- | Asks both servers the requests of a stage, with the hashes of the
-- blocks of other branches; the first stage of a run writes
-- @differences.txt@ anew.
compareStage :: Env -> Text -> [Request] -> [Text] -> Bool -> IO ()
compareStage env = Compare.compareStage env.comparison

-- | Prints a line of the run.
say :: Text -> IO ()
say = T.putStrLn
