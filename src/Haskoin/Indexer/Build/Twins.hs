{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Build.Twins
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Which transaction a spend record names, when its block has several
-- transactions with the same first 8 bytes of id.
--
-- == The problem
--
-- A spend record of step 2 names the transaction that made the output
-- by its block and by the first 8 bytes of its id. Two transactions of
-- one block with the same 8 bytes are /twins/, and such a record does
-- not say which of them is spent. Chance does not make twins: a block
-- of 4,000 transactions has a pair once in 10^12 blocks. But 2^32
-- hashes find two transactions with the same 8 bytes, and whoever pays
-- for them can have both in one block. An index that could not be built
-- from then on, or that named the wrong spender, would be a way to
-- break every indexer for the price of an hour of a computer.
--
-- == The design
--
-- The whole ids are in the node's files, and nowhere in the files of
-- the build. So the step reads two blocks again for such a record: the
-- block that made the output, for the whole id of each of its
-- transactions, and the block of the spender, for the whole id that its
-- input names. 'twinsNamed' is the pure part: from the two, the
-- transactions that the record can mean, as a rule one.
--
-- They are several when the spender has an input for the same index of
-- each of the twins. It then has a record for each, and the records are
-- the same bytes: the first one takes the first twin, and the next one
-- the next twin that has no spender yet.
--
-- This costs two reads and two decodings of a block for each record,
-- which is a thousand times the cost of a record of the join. It is
-- right, and it is paid by the records of twins alone.
module Haskoin.Indexer.Build.Twins
  ( Twin (..),
    twinsNamed,
  )
where

import Haskoin.Block.Common (Block (..))
import Haskoin.Indexer.Files.Txids (idPrefix)
import Haskoin.Indexer.Scan.BuildRecord (SpendRecord (..))
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxIn (..), txHash)

-- | A transaction of a block, as far as a spend record needs it.
data Twin = Twin
  { -- | the position of its first output among the outputs of its block
    position :: !Int,
    -- | the count of its outputs
    outputs :: !Int
  }
  deriving (Eq, Show)

-- | The transactions that a spend record can mean, in the order of
-- their block: those of the block that made the output whose whole id
-- is the one of an input of the spender that has the start of id and
-- the index of the record.
--
-- The arguments are the record, the block at the height of the record,
-- and the transaction with the number of its spender. No transaction
-- means that the record does not fit the chain.
twinsNamed :: SpendRecord -> Block -> Tx -> [Twin]
twinsNamed spend made spender =
  [ Twin position (length tx.outputs)
  | (position, tx) <- zip positions made.txs,
    txHash tx `elem` named
  ]
  where
    named = [input.outpoint.hash | input <- spender.inputs, input.outpoint.index == spend.output, idPrefix input.outpoint.hash == spend.txid]
    positions = scanl (+) 0 (map (length . (.outputs)) made.txs)
