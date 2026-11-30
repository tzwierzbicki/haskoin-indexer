{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Web.Answers
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What the routes ask: the answers of the indexer, as a record of
-- functions, and the record that the settled files give.
--
-- == Why a record
--
-- An answer joins three layers (@architecture.md@, "The three layers of
-- an answer"), and only the first, the settled files, is written. The
-- routes take the answers as a record, t'Answers', and know nothing of
-- where they come from. So the tip layer and the mempool layer will give
-- another record, with no change to the routes, and a test serves the
-- routes with a record of its own: one that fails, or one that waits, to
-- see what the server does then.
--
-- The alternative, routes that take an open index, would tie each route
-- to the settled files, and a test of an error of the server would need
-- a damaged copy of the index.
--
-- == What the settled files give
--
-- 'settledAnswers' gives the questions of "Haskoin.Indexer.Answers"
-- their index, and adds three things that only the web layer of
-- haskoin-store needs:
--
-- * where a list starts ('settledStart'), from the parameter @height@,
--   as haskoin-store reads it;
-- * the report of @\/health@ ("Haskoin.Indexer.Web.Health");
-- * what @POST \/transactions@ can do with a transaction, which is
--   nothing yet, but to say that a settled block holds it.
module Haskoin.Indexer.Web.Answers
  ( Answers (..),
    Publication (..),
    settledAnswers,
    settledStart,
    lastBlockAtOrBefore,
  )
where

import Data.Word (Word64)
import Haskoin.Address (Address)
import Haskoin.Block.Common (BlockHash (..), BlockHeader (..), BlockHeight)
import Haskoin.Indexer.Answers (Limits, Start (..), TxList)
import Haskoin.Indexer.Answers qualified as Settled
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), Blocks, blockAt, heightOfHash)
import Haskoin.Indexer.Files.Manifest (Manifest (..))
import Haskoin.Indexer.Settled.Index (Failure, Index (..), runLookup)
import Haskoin.Indexer.Settled.Txs (findTx)
import Haskoin.Indexer.Web.Health (healthOf)
import Haskoin.Network.Data (Network)
import Haskoin.Store.Data (Balance, BlockData, HealthCheck, Transaction, TxRef, Unspent)
import Haskoin.Store.WebCommon (StartParam (..))
import Haskoin.Transaction.Common (Tx, TxHash (..), txHash)
import System.Posix.Time (epochTime)

-- | The answers that the routes give, each a function: see the head of
-- the module. Each ends with a 'Failure' when a file holds what cannot
-- be right, which the server answers as an error of its own.
data Answers = Answers
  { -- | the network of the answers, for the addresses of the requests and
    -- of the answers
    network :: Network,
    -- | @GET \/block\/best@
    bestBlock :: TxList -> IO (Either Failure BlockData),
    -- | @GET \/block\/heights@: the blocks at heights, in their order,
    -- each once
    blocksAtHeights :: TxList -> [BlockHeight] -> IO (Either Failure [BlockData]),
    -- | @GET \/block\/latest@
    latestBlocks :: TxList -> IO (Either Failure [BlockData]),
    -- | @GET \/transactions\/block\/HASH@: 'Nothing' for a block that the
    -- indexer does not have
    blockTransactions :: BlockHash -> IO (Either Failure (Maybe [Transaction])),
    -- | @GET \/transactions@
    transactions :: [TxHash] -> IO (Either Failure [Transaction]),
    -- | @GET \/transactions\/raw@
    rawTransactions :: [TxHash] -> IO (Either Failure [Tx]),
    -- | @GET \/address\/balances@
    balances :: [Address] -> IO (Either Failure [Balance]),
    -- | @GET \/address\/ADDRESS\/transactions@, with limits that the
    -- routes bounded: a limit of 0 is never asked
    addressTxs :: Address -> Limits -> IO (Either Failure [TxRef]),
    -- | @GET \/address\/unspent@, the same
    unspents :: [Address] -> Limits -> IO (Either Failure [Unspent]),
    -- | Where a list starts, from the parameter @height@ of a request:
    -- 'Nothing' for a list from its newest entry.
    startOf :: StartParam -> IO (Either Failure (Maybe Start)),
    -- | @GET \/health@: the report of now
    health :: IO HealthCheck,
    -- | @POST \/transactions@: what became of a transaction to publish
    publish :: Tx -> IO (Either Failure Publication)
  }

-- | What became of a transaction that a client asked to publish.
data Publication
  = -- | A block holds it already. haskoin-store answers this with the id
    -- of the transaction, as a success.
    InBlock
  | -- | The indexer has no connection to its node, so it could not hand
    -- the transaction to anyone. haskoin-store answers a store with no
    -- peer to hand a transaction to with a server error, which
    -- haskoin-wallet words as "could not hand the transaction to a
    -- node".
    NoNode
  deriving (Eq, Show)

-- | The answers of the settled files of an open index, for a version of
-- the indexer, which @\/health@ names: see the head of the module.
settledAnswers :: String -> Index -> Answers
settledAnswers version index =
  Answers
    { network = index.network,
      bestBlock = Settled.bestBlock index,
      blocksAtHeights = Settled.blocksAtHeights index,
      latestBlocks = Settled.latestBlocks index,
      blockTransactions = Settled.blockTransactions index,
      transactions = Settled.transactions index,
      rawTransactions = Settled.rawTransactions index,
      balances = Settled.balances index,
      addressTxs = Settled.addressTxs index,
      unspents = Settled.unspents index,
      startOf = settledStart index,
      health = (\now -> healthOf index.network version (fromIntegral (fromEnum now)) top timestamp) <$> epochTime,
      publish = \tx -> runLookup (maybe NoNode (const InBlock) <$> findTx index (txHash tx))
    }
  where
    top = index.manifest.height
    timestamp = maybe 0 (\entry -> entry.header.timestamp) (blockAt index.blocks top)

-- | Where a list starts, as haskoin-store reads the parameter @height@
-- (@parseStart@ of @Haskoin.Store.Web@):
--
-- * a hash is the transaction of that id when there is one, else the
--   block of that hash, else no start at all: the list starts at its
--   newest entry;
-- * a height is the block at that height, even above the last block;
-- * a time is the last block whose time is at or before it
--   ('lastBlockAtOrBefore'), or no start when the first block is after
--   it.
settledStart :: Index -> StartParam -> IO (Either Failure (Maybe Start))
settledStart index = \case
  StartParamHash {hash} ->
    runLookup $
      findTx index (TxHash hash) >>= \case
        Just _ -> pure (Just (AtTx (TxHash hash)))
        Nothing -> pure (AtBlock <$> heightOfHash index.blocks (BlockHash hash))
  StartParamHeight {height} -> pure (Right (Just (AtBlock (fromIntegral height))))
  StartParamTime {time} -> pure (Right (AtBlock <$> lastBlockAtOrBefore index.blocks index.manifest.height time))

-- | The height of the last block whose time is at or before a time, in
-- seconds since 1970, among the blocks up to a height, or 'Nothing' when
-- the first block is after it.
--
-- The times of the blocks of a chain do not always rise, so "the last
-- block" depends on how it is searched. This is the search of
-- haskoin-store, which is @lastSmallerOrEqual@ of haskoin-core: a
-- search by halves between the first block and the last, step for step,
-- so that both give the same block for any time.
lastBlockAtOrBefore :: Blocks -> BlockHeight -> Word64 -> Maybe BlockHeight
lastBlockAtOrBefore blocks top time = go 0 top
  where
    order height = maybe GT (\entry -> compare (fromIntegral entry.header.timestamp) time) (blockAt blocks height)
    go low high
      | order low == GT = Nothing
      | order high /= GT = Just high
      | high - low <= 1 = Just low
      | order low /= GT && order middle /= LT = go low middle
      | order middle /= GT && order high /= LT = go middle high
      | otherwise = Nothing
      where
        middle = low + (high - low) `div` 2
