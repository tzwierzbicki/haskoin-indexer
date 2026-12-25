{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Rest.Range
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The blocks of the node's chain from a height on, read through REST in
-- the order of the chain, each checked ("Haskoin.Indexer.Wallet.Rest.Block")
-- and linked to the block before: what the first sync of wallet mode reads,
-- and what it reads again to catch up with its node (@docs\/design\/wallet\/rest.md@,
-- "Reading through REST").
--
-- == The problem
--
-- A first sync reads every block of the chain, a million on Bitcoin, and
-- each block costs three requests: the hash of its height, the block, and
-- the outputs that it spends. One request after the other, the node waits
-- for each next request and the reader for each answer. And the node's
-- chain can change while it is read, between any two requests.
--
-- == The design
--
-- 'readRange' reads with several connections at once, each in a thread of
-- its own, each taking the next height, and gives the blocks to an action
-- in the order of the heights, up to a top that the caller gives: the
-- best block that the node's RPC names
-- ("Haskoin.Indexer.Wallet.Follow.Statement"). No thread takes a height
-- above it, and the reading ends there ('AtBest'). A thread reads a block
-- into memory only within a window as wide as the count of connections above
-- the block that the action takes next. So at most that many blocks wait in
-- memory, besides the one that the action has: the memory is bounded by the
-- count of connections and the size of the largest blocks, whatever the speed
-- of the action. How the threads share the heights and hand the blocks over
-- is in "Haskoin.Indexer.Wallet.Rest.HandOver".
--
-- That memory is used again from block to block, and not left to the
-- collector ("Haskoin.Indexer.Wallet.Rest.Room"): each block is read into
-- a room, which is free for a later block once the action has returned.
-- So the action gets a t'Lent' block, which it may look at or copy.
--
-- Each block must name, as its previous block, the block given before it,
-- or the hash that the caller gave for the first one. When it does not,
-- the node changed its chain between two requests, or it contradicts
-- itself. The block is read again once: a node that moved on gives a block
-- that is linked now. If it still is not, the reader asks the node for the
-- hash of the height below. When the node's chain no longer holds the block
-- given before, it is a reorganisation: the reader stops and says so, and
-- what to do is the caller's. When the chain still holds it, the node
-- contradicts itself: that is a failure.
--
-- The reading stops at the first height that it cannot read, and says
-- why ('End'), with the position from which to go on: the end of the
-- node's chain, a block that the node deleted, a reorganisation, a block
-- refused by the checks, or a request that failed. It never retries a
-- failed request but the one of the reorganisation above, and a request
-- whose connection the node had closed (the client sends it again on a new
-- connection): what to do then, wait or stop, is the caller's.
--
-- The node and the reader of a block work at the same time where they can:
-- the reader asks for the spent outputs as soon as it has the bytes of the
-- block, and checks the block while the node looks for them
-- ('Haskoin.Indexer.Node.Rest.Client.getWhile'). Asked after the check, each
-- of the two would wait for the other. The price is paid for a block that
-- the check refuses only, which is rare: a request for nothing, and a
-- connection closed with its answer unread.
--
-- == The next block asked ahead
--
-- For the same reason, a thread asks for its next block as soon as its
-- connection has given both answers of the present one, before it does the
-- rest of the work on it. That request may go out for a height above the
-- window, and its answer waits outside this program, one for each connection
-- at most, in the buffers of the system and in the node: it is read when the
-- height comes into the window. So the node has as many blocks to make as
-- there are connections, also while the window is full, and each reader finds
-- its answer ready when the action takes a block. The indexer holds no more
-- blocks than without it.
--
-- When the action stands still for more than 30 s, the node closes the
-- connections whose answers wait. They are then asked again
-- ("Haskoin.Indexer.Node.Rest.Client", "A request sent ahead"), so a slow
-- action is never taken for a failure of the node. The hash of a height asked
-- ahead may be older when its block is read: that is the chain that changes
-- between two requests, as above. A thread that is stopped with an answer
-- unread closes its connection, or the system would hold the answer until
-- the next request on it.
--
-- == What a 404 says
--
-- The node answers 404 for a height above its chain, and for a block or
-- spent outputs that it does not have. The reader then asks for the
-- height of its chain and the height below which it deleted blocks
-- (@\/rest\/chaininfo.json@): above its chain is the end of the chain for
-- now ('AtTip'), below the height of its pruning is a block deleted
-- ('Pruned'), and anything else is a block that the node does not have,
-- with its words ('Missing'). That is as far as the node lets the two
-- cases apart. A chain that ends below the position is its end only if
-- the chain still holds the block given last: a reorganisation to a
-- shorter chain is a reorganisation, not the end. The same holds for a
-- block that the node does not have: between the 404 and the question,
-- a node that reorganises may have dropped the height and covered it
-- again, on another branch (a reorganisation) or on the same block below
-- (the reader asks once more). Taken for a missing block, either would
-- cost the caller a pause.
--
-- == The work of the threads
--
-- The threads of the connections also check each block and build its
-- arrays ('readBlock'), so that the checks run on as many cores as there
-- are connections, and the action gets blocks ready to use. They also
-- apply a function of the caller to each block, and evaluate its result
-- whole before they hand it to the action beside the block: work that
-- depends on the block alone then runs on those cores too, not in the
-- thread of the action. The follower of wallet mode sorts there the ids
-- and the key sets of each block, as every block goes through its one
-- thread of the steps. The function is not part of 'readBlock', which
-- also serves single reads whose callers do not want that work. What it
-- makes must hold no part of the block, whose memory a later block uses.
module Haskoin.Indexer.Wallet.Rest.Range
  ( -- * Reading a range
    Position (..),
    firstPosition,
    readRange,
    End (..),
    describeEnd,

    -- * Reading one block
    readBlock,
    ReadFailure (..),
    describeReadFailure,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (mapConcurrently_, race)
import Control.DeepSeq (NFData, force)
import Control.Exception (evaluate, onException)
import Control.Monad (forever, (>=>))
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), except, runExceptT, withExceptT)
import Data.Bifunctor (first)
import Data.ByteString qualified as BS
import Data.Bytewise (decode)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Block.Common (BlockHash, BlockHeader (..), BlockHeight, blockHashToHex)
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds)
import Haskoin.Indexer.Node.Rest (ChainInfo (..), askBlockAhead, blockBytes, chainInfo, hashAtHeight, spentBytesWhile)
import Haskoin.Indexer.Node.Rest.Client (Connection, Failure (..), closeConnection, describeFailure)
import Haskoin.Indexer.Wallet.Rest.Block (BlockFailure, CheckedBlock (..), ScannedBlock, checkBytesIn, checkSpentIn, describeBlockFailure, largestSpent)
import Haskoin.Indexer.Wallet.Rest.HandOver (giveOutcome, newHandOver, takeHeight, takeNext, takeOutcome, waitForTurn)
import Haskoin.Indexer.Wallet.Rest.Lent (Lent, lend)
import Haskoin.Indexer.Wallet.Rest.Room (Room (..), giveRoom, memoryFor, newRoom, newRooms, takeRoom)

-- | Where a reading goes on: the height of the next block, and the hash
-- that this block must name as its previous one.
data Position = Position
  { height :: !BlockHeight,
    previous :: !BlockHash
  }
  deriving (Eq, Show)

-- | The position of the first block of a chain, whose header names a
-- previous hash of zeros.
firstPosition :: Position
firstPosition = Position {height = 0, previous = either error id (decode (BS.replicate 32 0))}

-- | Why a reading stopped at its position.
data End
  = -- | the reading reached the top that the caller gave
    AtBest
  | -- | the node has no block at this height: the end of its chain, for
    -- now
    AtTip
  | -- | The node deleted the block or its spent outputs: the height is
    -- below the one of its pruning. With its words.
    Pruned !Text
  | -- | The node does not have the block or its spent outputs, though it is
    -- in its chain and was not pruned. With its words.
    Missing !Text
  | -- | The block at this height does not name the previous hash of the
    -- position, and the node's chain no longer holds that block: it left
    -- the chain after it was read.
    Reorganised
  | -- | the block at this height names this previous block, while the
    -- node's chain still holds the block of the position below it
    PreviousDiffers !BlockHash
  | -- | the block could not be read
    Stopped !ReadFailure
  deriving (Eq, Show)

-- | A sentence that says why a reading stopped at a position.
describeEnd :: Position -> End -> String
describeEnd position = \case
  AtBest -> "The reading reached height " <> show (position.height - 1) <> ", the best block that the node's RPC names."
  AtTip -> "The node has no block at height " <> show position.height <> " yet."
  Pruned words' -> "The node deleted the block at height " <> show position.height <> ": " <> T.unpack words' <> "."
  Missing words' -> "The node does not have the block at height " <> show position.height <> ": " <> T.unpack words' <> "."
  Reorganised -> "The node's chain changed: block " <> hex position.previous <> " left it, at height " <> show (position.height - 1) <> "."
  PreviousDiffers named -> "The node gives at height " <> show position.height <> " a block that follows block " <> hex named <> ", while its chain holds block " <> hex position.previous <> " below it."
  Stopped failure -> "The block at height " <> show position.height <> " could not be read. " <> describeReadFailure failure
  where
    hex = T.unpack . blockHashToHex

-- | Why a block could not be read.
data ReadFailure
  = -- | a request failed
    Failed !Failure
  | -- | the answers are not the block asked and its spent outputs
    Refused !BlockFailure
  deriving (Eq, Show)

-- | A sentence that says why a block could not be read.
describeReadFailure :: ReadFailure -> String
describeReadFailure = \case
  Failed failure -> describeFailure failure
  Refused failure -> describeBlockFailure failure

-- | The block of a hash and its spent outputs, checked. The spent outputs
-- are asked once the bytes of the block are there, and read once the block
-- is checked, with the bound that its inputs give ('largestSpent'). The
-- checks run, and the arrays of the block are built, before it returns: in
-- the thread that read the block, not in the one that takes it. A block
-- that the check refuses leaves the connection closed.
readBlock :: Connection -> AddressKinds -> BlockHash -> IO (Either ReadFailure CheckedBlock)
readBlock connection kinds hash = newRoom >>= \room -> runExceptT (receiveBlock room connection hash >>= checkReceived room kinds)

-- | The two answers of the node for a block, in a room: the bytes of the
-- block, checked, and those of its spent outputs. The connection is then free.
receiveBlock :: Room -> Connection -> BlockHash -> ExceptT ReadFailure IO (ScannedBlock, BS.ByteString)
receiveBlock room connection hash = do
  bytes <- withExceptT Failed (ExceptT (blockBytes (memoryFor room.bytes) connection hash))
  (scanned, answer) <- withExceptT Refused (ExceptT (spentBytesWhile (memoryFor room.spentBytes) connection largestSpent hash (checkBytesIn room hash bytes)))
  (scanned,) <$> withExceptT Failed (except answer)

-- | The rest of the work on a block received in this room. The block changes
-- when the room is used again.
checkReceived :: Room -> AddressKinds -> (ScannedBlock, BS.ByteString) -> ExceptT ReadFailure IO CheckedBlock
checkReceived room kinds (scanned, spent) = withExceptT Refused (ExceptT (checkSpentIn room kinds scanned spent))

-- | Reads the blocks of the node's chain from a position on, in order,
-- with these connections at once, and gives each to an action with its
-- height, up to a top height, or until a height that it cannot read: that
-- position and why. The action gets each block with what a function
-- made of it in the thread that read it, evaluated whole: see "The work
-- of the threads" in the head of the module. The block is lent: its memory
-- is the one of a later block once the action returns.
--
-- The action runs in a thread that the reading starts for it, a new one
-- each time that it reads again from a position, and never beside the
-- caller, which waits. On every way out (the end, an exception of the
-- action, an exception of the caller such as a stop), the reading stops
-- that thread and the requests that run, and waits until each has ended
-- before it returns or throws (@race@ of the @async@ library). An
-- exception of the action is thrown again in the caller. So the action
-- and the caller never run at once, and what they share needs no lock:
-- that wait orders their reads and writes.
readRange ::
  (NFData made) =>
  [Connection] ->
  AddressKinds ->
  Position ->
  BlockHeight ->
  (CheckedBlock -> made) ->
  (BlockHeight -> Lent -> made -> IO ()) ->
  IO (Position, End)
readRange [] _ start _ _ _ = pure (start, Stopped (Failed (Unreachable "no connection to read with")))
readRange connections@(asker : _) kinds start top make deliver = go start Nothing
  where
    go position again = do
      (at, stop) <- inOrder connections kinds position top make deliver
      case stop of
        -- The node may have moved between two requests: once more
        Unlinked named
          | again /= Just at.height -> go at (Just at.height)
          | otherwise -> (at,) <$> unlinked at named
        Absent words' ->
          absent at words' >>= \case
            -- The node may have dropped the height and covered it again
            -- between two requests: once more
            Missing _ | again /= Just at.height -> go at (Just at.height)
            end -> pure (at, end)
        Ended end -> pure (at, end)
    unlinked at named = stillHolds at (PreviousDiffers named)
    -- Why the node has no block at the position, as far as it says
    absent at words' =
      chainInfo asker >>= \case
        Left failure -> pure (Stopped (Failed failure))
        Right info
          -- A chain that ends below the position ends there only if it
          -- still holds the block given last: a chain that became shorter
          -- may have left it
          | at.height > info.blocks -> stillHolds at AtTip
          | Just below <- info.prunedBelow, at.height < below -> pure (Pruned words')
          -- A chain that covers the height again, after the 404, may have
          -- left the block given last on its way
          | otherwise -> stillHolds at (Missing words')
    -- This end when the node's chain still holds the block of the position
    -- below, and a reorganisation when it does not
    stillHolds at end
      | at.height == 0 = pure end
      | otherwise =
          hashAtHeight asker (at.height - 1) >>= \case
            Right hash | hash == at.previous -> pure end
            Right _ -> pure Reorganised
            -- The node's chain is shorter now
            Left (NotFound _) -> pure Reorganised
            Left failure -> pure (Stopped (Failed failure))

-- | Why 'inOrder' stopped.
data Stop
  = -- | the block of the position names this previous block, not the one
    -- of the position
    Unlinked !BlockHash
  | -- | the node answered 404, with its words
    Absent !Text
  | Ended !End

-- | One pass of 'readRange': the blocks in order from a position, read by a
-- thread for each connection within the window, until one cannot be given.
inOrder ::
  (NFData made) =>
  [Connection] ->
  AddressKinds ->
  Position ->
  BlockHeight ->
  (CheckedBlock -> made) ->
  (BlockHeight -> Lent -> made -> IO ()) ->
  IO (Position, Stop)
inOrder connections kinds start top make deliver = do
  handOver <- newHandOver (length connections) start.height
  -- One room for each block in memory: those that wait, those that are
  -- read, and the one that the action has
  rooms <- newRooms
  let reader connection = (takeHeight handOver top >>= mapM_ (ask connection >=> readAsked connection)) `onException` closeConnection connection
      -- The hash of a height, and the request for its block sent
      ask connection height = do
        named <- hashAtHeight connection height
        mapM_ (askBlockAhead connection) named
        pure (height, named)
      -- Reads a block asked, whose height has its turn, then the next ones
      readAsked connection (height, named) = do
        room <- takeRoom rooms
        runExceptT (withExceptT Failed (except named) >>= receiveBlock room connection) >>= \case
          Left failure -> giveOutcome handOver height (Left (stopOf failure))
          Right received -> do
            next <- takeNext handOver top >>= traverse (ask connection)
            -- Evaluated here, in this thread, and not in the giver's
            result <- runExceptT $ do
              block <- checkReceived room kinds received
              made <- lift (evaluate (force (make block)))
              pure (room, block, made)
            giveOutcome handOver height (first stopOf result)
            -- The last call of the function, which `mapM_` would not make it:
            -- a range may have a million blocks
            maybe (pure ()) (\asked -> waitForTurn handOver (fst asked) >> readAsked connection asked) next
      giver position
        | position.height > top = pure (position, Ended AtBest)
        | otherwise =
            -- The readers go on while the action has the block
            takeOutcome handOver position.height >>= \case
              Left stop -> pure (position, stop)
              Right (room, block, made)
                | block.header.prev /= position.previous -> pure (position, Unlinked block.header.prev)
                | otherwise -> do
                    deliver position.height (lend block) made
                    giveRoom rooms room
                    giver Position {height = position.height + 1, previous = block.hash}
  -- The readers end when no height is left to take; the giver ends the
  -- pass, which stops the readers that still run
  either id id <$> race (mapConcurrently_ reader connections >> forever (threadDelay maxBound)) (giver start)
  where
    stopOf = \case
      Failed (NotFound words') -> Absent words'
      failure -> Ended (Stopped failure)
