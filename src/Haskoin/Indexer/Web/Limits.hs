{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Web.Limits
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The bounds of the routes: how much one request may ask, and how many
-- requests the server answers at once.
--
-- == The problem
--
-- A question can cost a lot: the 200,000 newest transactions of a busy
-- address take a second, and all the unspent outputs of the largest
-- record of mainnet take ten (@architecture.md@, "The cost of each
-- question"). The answers give everything for a limit of 0, as the
-- library of haskoin-store does. So the routes bound each list, as the
-- web layer of haskoin-store does, and bound the requests that run at
-- once, because nothing bounds the reads of all the questions together
-- ("Haskoin.Indexer.Settled.Index").
--
-- == Where the numbers come from
--
-- The four bounds of the lists are the defaults of @WebLimits@ in
-- haskoin-store (@Haskoin.Store.Web@), so that a client sees the same
-- pages: 200,000 items, 5,000 full transactions, an offset of 50,000 and
-- 100 items when a request gives no limit. haskoin-store bounds the
-- answers and not the requests; the indexer bounds the items that a
-- request names too, with the bound of the items of its answer, since
-- each item named costs reads.
--
-- The count of requests at once, 100, and the wait for a turn, one
-- second, are decision 8 of @architecture.md@. The wait is the one of
-- haskoin-store (@requestWait@), and a request that waited for it is
-- refused as haskoin-store refuses it, with 429.
module Haskoin.Indexer.Web.Limits
  ( WebLimits (..),
    defaultLimits,
    formBytes,
  )
where

import Data.Word (Word32)

-- | The bounds of the routes. A bound of a list that is 0 is no bound,
-- as in haskoin-store.
data WebLimits = WebLimits
  { -- | The most items of a list: transactions of an address, unspent
    -- outputs. Also the most items that a request names: addresses,
    -- heights of blocks without their transactions, ids of raw
    -- transactions.
    maxItems :: !Word32,
    -- | The most full items: the ids of @\/transactions@, whose answer
    -- holds each transaction whole, and the heights of blocks with every
    -- id of their transactions.
    maxFullItems :: !Word32,
    -- | the largest offset in a list
    maxOffset :: !Word32,
    -- | the items of a list when the request gives no limit
    defaultItems :: !Word32,
    -- | The requests answered at once. A health check is not counted:
    -- it reads nothing.
    atOnce :: !Int,
    -- | The microseconds that a request waits for its turn when the
    -- server answers 'atOnce' already. It is refused after.
    wait :: !Int
  }
  deriving (Eq, Show)

-- | The bounds of the indexer: see the head of the module.
defaultLimits :: WebLimits
defaultLimits =
  WebLimits
    { maxItems = 200000,
      maxFullItems = 5000,
      maxOffset = 50000,
      defaultItems = 100,
      atOnce = 100,
      wait = 1000000
    }

-- | The most bytes of a form of parameters in the body of a request: 80
-- for each item that a request may name, 16 MB with the default bounds.
-- An address of Bitcoin has 62 characters at most and an id 64, and a
-- comma between two takes 3 bytes in a form. Without 'maxItems', 16 MB.
formBytes :: WebLimits -> Int
formBytes limits
  | limits.maxItems == 0 = 16000000
  | otherwise = 80 * fromIntegral limits.maxItems
