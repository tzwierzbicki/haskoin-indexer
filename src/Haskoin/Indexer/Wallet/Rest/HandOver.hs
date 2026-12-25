{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Rest.HandOver
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- How the threads that read the blocks of a range share the heights among
-- them, and give what they read, in the order of the heights, to the one
-- thread that takes it ("Haskoin.Indexer.Wallet.Rest.Range").
--
-- == The problem
--
-- Several readers finish their blocks in any order, and one taker wants
-- them in order. A reader must not go too far ahead of the taker, as each
-- block that waits is memory. A first sync hands over a million blocks,
-- most of them small, so the hand-over itself must cost little.
--
-- == The design
--
-- Each height has a slot, an 'MVar', in a ring as large as the count of
-- heights that may be read ahead. The reader of a height fills its slot,
-- and the taker empties the slots in turn: the only thread that wakes is
-- the one that waits for this height. The readers take the heights one at
-- a time. One of them, which holds the next height, waits for the taker to
-- come near enough, and the others wait for their turn: so a height that
-- the taker takes wakes one reader, and not all.
--
-- A height is at most as far ahead as the ring is long, so its slot was
-- emptied before the height was given to a reader: a reader never waits
-- to fill a slot.
--
-- Rejected: one transaction of STM on shared variables, as before
-- 2026-12-25. Each commit woke every thread that waited, and each of them
-- then waited again, which enters it in the queue of each variable that it
-- read and takes it out later. In a first sync of testnet4 on 4 cores, this
-- took 29 to 51 % of the processor time, more when the thread that applies
-- the blocks became faster.
module Haskoin.Indexer.Wallet.Rest.HandOver
  ( HandOver,
    newHandOver,
    takeHeight,
    giveOutcome,
    takeOutcome,
  )
where

import Control.Concurrent.MVar (MVar, modifyMVar, newEmptyMVar, newMVar, putMVar, takeMVar, tryPutMVar)
import Control.Monad (void, when)
import Data.Either (isLeft)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Vector (Vector)
import Data.Vector qualified as V
import Haskoin.Block.Common (BlockHeight)

-- | What the readers of a range and its taker share. The outcome of a
-- height is why it could not be read, or what was read.
data HandOver stop made = HandOver
  { -- | the next height to read: a reader holds it while it waits for the
    -- taker to come near enough
    next :: !(MVar BlockHeight),
    -- | the slot of a height is at the height modulo their count
    slots :: !(Vector (MVar (Either stop made))),
    -- | the height that the taker takes next
    lowest :: !(IORef BlockHeight),
    -- | full when the taker took a height since a reader last waited for it
    moved :: !(MVar ()),
    -- | whether a height could not be read: no reader takes one after it
    failed :: !(IORef Bool)
  }

-- | A hand-over that starts at a height, whose readers may take so many
-- heights, one at least, from the one that the taker takes next on.
newHandOver :: Int -> BlockHeight -> IO (HandOver stop made)
newHandOver ahead start =
  HandOver <$> newMVar start <*> V.replicateM ahead newEmptyMVar <*> newIORef start <*> newEmptyMVar <*> newIORef False

-- | The next height for a reader, up to a top, once the taker is near
-- enough. 'Nothing' when no height is left: above the top, or after one
-- that could not be read. The reader must give an outcome for the height.
takeHeight :: HandOver stop made -> BlockHeight -> IO (Maybe BlockHeight)
takeHeight handOver top = modifyMVar handOver.next whenNear
  where
    whenNear height = do
      failed <- readIORef handOver.failed
      lowest <- readIORef handOver.lowest
      if
        | failed || height > top -> pure (height, Nothing)
        | height < lowest + fromIntegral (V.length handOver.slots) -> pure (height + 1, Just height)
        -- The taker moves 'lowest' before it fills this, so a move after
        -- the read above is not missed
        | otherwise -> takeMVar handOver.moved >> whenNear height

-- | Gives the outcome of a height that 'takeHeight' gave.
giveOutcome :: HandOver stop made -> BlockHeight -> Either stop made -> IO ()
giveOutcome handOver height outcome = do
  when (isLeft outcome) $ writeIORef handOver.failed True
  putMVar (slotOf handOver height) $! outcome

-- | Waits for the outcome of a height, the lowest one not taken yet, and
-- lets the readers go one height further.
takeOutcome :: HandOver stop made -> BlockHeight -> IO (Either stop made)
takeOutcome handOver height = do
  outcome <- takeMVar (slotOf handOver height)
  writeIORef handOver.lowest (height + 1)
  outcome <$ void (tryPutMVar handOver.moved ())

slotOf :: HandOver stop made -> BlockHeight -> MVar (Either stop made)
slotOf handOver height = handOver.slots V.! (fromIntegral height `mod` V.length handOver.slots)
