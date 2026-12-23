{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- | The chain of Bitcoin Cash of a run: the chain of the test data
-- ("Trial.Cash.Scenario"), which both servers follow as it grows, then the
-- blocks that fold it into the files of the indexer.
--
-- The miner builds each block; the node that both servers follow gets it
-- as from a peer. The indexer starts once the node has block
-- 'indexerStart': it builds its index of the blocks below, and follows the
-- rest. From then on the node gets a block only when both servers have the
-- one before, so that they see each case, stale blocks and
-- reorganisations included.
module Trial.Cash.Build
  ( makeCashChain,
    foldCashChain,
    indexerStart,
  )
where

import Control.Monad (filterM, forM_, when)
import Data.Bytewise.Json (Value (..))
import Data.IORef (readIORef)
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Haskoin.Block.Common (Block (..))
import Haskoin.Indexer.Node.Rpc (Rpc)
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxIn (..), txHashToHex)
import Trial.Cash.Chain
import Trial.Cash.Kit (newKit)
import Trial.Cash.Scenario (runScenario)
import Trial.Cash.Tx (parseBlock)
import Trial.Env
import Trial.Rpc (integer, shown)

-- | The height at which the indexer starts, below which it builds its
-- index from the node's files.
indexerStart :: Integer
indexerStart = 110

-- | The height up to which the chain grows, so that the indexer folds
-- the cases into its files.
folded :: Int
folded = 280

-- | The chain of the test data of Bitcoin Cash, made by a miner, which
-- both servers follow as it grows; with its cases printed by height, and
-- a block that confirms what the stale blocks held.
makeCashChain :: Env -> Rpc -> IO Chain
makeCashChain env miner = do
  kit <- newKit miner
  chain <- newChain miner env.node kit (afterDelivery env)
  runScenario chain
  cases <- sort <$> readIORef chain.cases
  forM_ cases $ \(heights, description) -> say ("case at " <> T.intercalate ", " (map shown heights) <> ": " <> description)
  confirmStaleSpends env chain
  count <- integer <$> rpc env "getblockcount" []
  say ("chain: " <> shown (count + 1) <> " blocks, the cases of the test data")
  pure chain

-- | What follows a delivery of blocks to the node, decided before it: once
-- the indexer runs, a wait until both servers have the best block; before,
-- the start of the indexer when the node has 'indexerStart' blocks.
afterDelivery :: Env -> IO (IO ())
afterDelivery env = do
  started <- indexerStarted env
  pure $
    if started
      then bothAtBest env
      else do
        count <- integer <$> rpc env "getblockcount" []
        when (count >= indexerStart) (startIndexerOnce env)

-- | A block with the transactions of the stale blocks whose outputs the
-- main chain has unspent. A reorganisation of the cases gives them back
-- to the node's mempool, which drops them an hour later on the node's
-- clock, with no message: haskoin-store would keep them unconfirmed.
confirmStaleSpends :: Env -> Chain -> IO ()
confirmStaleSpends env chain = do
  mined <- Map.elems <$> readIORef chain.blocks
  stale <- filterM (\b -> if b.height == 0 then pure False else (/= String b.hash) <$> rpc env "getblockhash" [Number (fromIntegral b.height)]) mined
  txs <- filterM spendsUnspent (concat [drop 1 (parseBlock b.raw).txs | b <- stale])
  block <- extend chain Nothing txs
  say ("block " <> shown block.height <> " confirms the " <> shown (length txs) <> " transactions of stale blocks that the main chain can take")
  where
    spendsUnspent tx = and <$> mapM (\i -> (/= Null) <$> rpc env "gettxout" [String (txHashToHex i.outpoint.hash), Number (fromIntegral i.outpoint.index), Bool False]) tx.inputs

-- | Blocks of a coinbase each, up to 'folded': the indexer folds the cases
-- into its files.
foldCashChain :: Env -> Chain -> IO ()
foldCashChain env chain = do
  fillTo chain folded
  count <- integer <$> rpc env "getblockcount" []
  say ("chain: " <> shown (count + 1) <> " blocks")
