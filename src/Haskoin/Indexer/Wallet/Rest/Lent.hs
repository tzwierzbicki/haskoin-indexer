{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Rest.Lent
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- A block of a reading whose memory the next blocks use again
-- ("Haskoin.Indexer.Wallet.Rest.Room"), and the two ways to use it.
--
-- == The problem
--
-- The action of 'Haskoin.Indexer.Wallet.Rest.Range.readRange' gets a
-- block, and once it returns, the memory of the block is the one of a
-- later block. In Haskell, a value made from the block may be evaluated
-- long after, and would then read the later block: a wrong record or a
-- wrong balance, with no failure. No test of the action alone would show
-- it.
--
-- == The design
--
-- The action gets no t'CheckedBlock' but a t'Lent' one, which it can only
-- 'look' at, for an answer that is evaluated whole before anything else
-- runs, or copy ('copied') into a block that is its own for as long as
-- it likes. Nearly every block of a first sync holds nothing of the
-- wallet, and needs looks only. The few others are copied, 2 to 4 MB
-- each, less than a millisecond, and the code that takes records out of
-- them stays free to be lazy.
--
-- An answer of 'look' must not be a part of the block, such as its bytes:
-- the type cannot refuse that.
module Haskoin.Indexer.Wallet.Rest.Lent
  ( Lent,
    lend,
    look,
    copied,
  )
where

import Control.DeepSeq (NFData, force)
import Control.Exception (evaluate)
import Data.ByteString qualified as BS
import Data.Vector.Storable qualified as VS
import Haskoin.Indexer.Scan.Record (BlockScan (..))
import Haskoin.Indexer.Wallet.Rest.Block (CheckedBlock (..))

-- | A block that may change once the action that got it ends.
newtype Lent = Lent CheckedBlock

-- | A block, lent for the time of an action.
lend :: CheckedBlock -> Lent
lend = Lent

-- | What a function makes of a lent block, evaluated whole now. The
-- result must hold no part of the block: see the head of the module.
look :: (NFData a) => Lent -> (CheckedBlock -> a) -> IO a
look (Lent block) answer = evaluate (force (answer block))

-- | A copy of a lent block, which nothing changes.
copied :: Lent -> IO CheckedBlock
copied (Lent block) = do
  bytes <- evaluate (BS.copy block.bytes)
  spentBytes <- evaluate (BS.copy block.spentBytes)
  txs <- evaluate (VS.force block.scan.txs)
  outputs <- evaluate (VS.force block.outputs)
  inputs <- evaluate (VS.force block.inputs)
  evaluate
    CheckedBlock
      { hash = block.hash,
        header = block.header,
        bytes,
        spentBytes,
        scan = block.scan {txs},
        outputs,
        inputs,
        outputStarts = block.outputStarts,
        inputStarts = block.inputStarts
      }
