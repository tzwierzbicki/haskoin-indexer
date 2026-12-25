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
-- block that waits is memory. But a reader wants to know its next height
-- early, to have the node work on that block while it works on the present
-- one. A first sync hands over a million blocks, most of them small, so the
-- hand-over itself must cost little.
--
-- == The design
--
-- The readers take the heights one after the other, from the lowest on, and
-- a height has its /turn/ when it is less than the count of readers above
-- the one that the taker takes next: the window. Only a height that has its
-- turn may be read into memory. To take a height ('takeNext') never waits:
-- a reader takes its next height while it has the present one, and waits for
-- the turn later ('waitForTurn').
--
-- == How far ahead a height is taken
--
-- Less than twice the count of readers above the one that the taker takes
-- next, with no rule for it but this one: a reader has at most one height that
-- waits for its turn. So above the window there is at most one height for each
-- reader, and the window has as many heights as there are readers. The distance
-- is what makes the early height useful: were it the window again, a reader
-- would find no height to take each time that the window is full, which is
-- most of the time.
--
-- == Why the readers cannot lock up
--
-- The lowest height not taken by the taker always goes on. If a reader has it,
-- it is the present height of that reader, or its next one, and then the
-- present one was lower, so the taker has it already: the reader waits for no
-- other thing than the turn, which the lowest height has. If no reader has
-- it, every height given to a reader is lower, so no reader waits, and the
-- first one that asks for a height gets it.
--
-- == The slots
--
-- Each height has a slot of two 'MVar's, its turn and its outcome, in a ring
-- as long as the heights that may be taken at once. The taker fills the turn
-- of one height for each height that it takes, and the reader of a height
-- fills its outcome: so each wakes one thread, the one that waits for it, and
-- no other. A slot was emptied, of both, before the height that comes to it
-- next is given to a reader.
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
    takeNext,
    waitForTurn,
    giveOutcome,
    takeOutcome,
  )
where

import Control.Concurrent.MVar (MVar, modifyMVar, newEmptyMVar, newMVar, putMVar, takeMVar)
import Control.Monad (when)
import Data.Either (isLeft)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Vector (Vector)
import Data.Vector qualified as V
import Haskoin.Block.Common (BlockHeight)

-- | What the readers of a range and its taker share. The outcome of a
-- height is why it could not be read, or what was read.
data HandOver stop made = HandOver
  { -- | the next height to take
    next :: !(MVar BlockHeight),
    -- | the slot of a height is at the height modulo their count, which is
    -- twice the count of readers
    slots :: !(Vector (Slot stop made)),
    -- | whether a height could not be read: no reader takes one after it
    failed :: !(IORef Bool)
  }

-- | What waits for the one reader of a height, and for the taker.
data Slot stop made = Slot
  { -- | full from the turn of the height until its reader knows of it
    turn :: !(MVar ()),
    outcome :: !(MVar (Either stop made))
  }

-- | A hand-over that starts at a height, for so many readers at most, one
-- at least.
newHandOver :: Int -> BlockHeight -> IO (HandOver stop made)
newHandOver readers start = do
  slots <- V.replicateM (2 * readers) (Slot <$> newEmptyMVar <*> newEmptyMVar)
  handOver <- HandOver <$> newMVar start <*> pure slots <*> newIORef False
  handOver <$ mapM_ (openTurn handOver) (take readers [start ..])

-- | 'takeNext' for a reader that has no height yet, once the height that
-- it gets has its turn.
takeHeight :: HandOver stop made -> BlockHeight -> IO (Maybe BlockHeight)
takeHeight handOver top = takeNext handOver top >>= traverse (\height -> height <$ waitForTurn handOver height)

-- | The next height for a reader, up to a top, without a wait. 'Nothing'
-- when no height is left: above the top, or after one that could not be
-- read. The reader must wait for the turn of the height, once, before it
-- takes another one.
takeNext :: HandOver stop made -> BlockHeight -> IO (Maybe BlockHeight)
takeNext handOver top = do
  failed <- readIORef handOver.failed
  modifyMVar handOver.next $ \height ->
    pure (if failed || height > top then (height, Nothing) else (height + 1, Just height))

-- | Waits until a height that the caller took may be read. The reader must
-- then give an outcome for it.
waitForTurn :: HandOver stop made -> BlockHeight -> IO ()
waitForTurn handOver height = takeMVar (slotOf handOver height).turn

-- | Gives the outcome of a height that had its turn.
giveOutcome :: HandOver stop made -> BlockHeight -> Either stop made -> IO ()
giveOutcome handOver height outcome = do
  when (isLeft outcome) $ writeIORef handOver.failed True
  putMVar (slotOf handOver height).outcome $! outcome

-- | Waits for the outcome of a height, the lowest one not taken yet, and
-- gives one height more its turn.
takeOutcome :: HandOver stop made -> BlockHeight -> IO (Either stop made)
takeOutcome handOver height = do
  outcome <- takeMVar (slotOf handOver height).outcome
  outcome <$ openTurn handOver (height + fromIntegral (V.length handOver.slots `div` 2))

openTurn :: HandOver stop made -> BlockHeight -> IO ()
openTurn handOver height = putMVar (slotOf handOver height).turn ()

slotOf :: HandOver stop made -> BlockHeight -> Slot stop made
slotOf handOver height = handOver.slots V.! (fromIntegral height `mod` V.length handOver.slots)
