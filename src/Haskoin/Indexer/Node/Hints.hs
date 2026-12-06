{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Node.Hints
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The ZeroMQ notifications @hashtx@ and @hashblock@ of Bitcoin Cash Node,
-- read as hints: the transactions that the node names, the block that it
-- names as its best, and whether a message was lost
-- ("Haskoin.Indexer.Node.Zmq").
--
-- == What the node says
--
-- Bitcoin Cash Node has no channel @sequence@. Its body of @hashtx@ is the
-- id of a transaction, and of @hashblock@ the hash of a block, 32 bytes in
-- the order in which people write them. A regtest node of Bitcoin Cash
-- Node 29.2.0 showed when it publishes them
-- (@test\/data\/bch-notify\/README.md@):
--
-- * @hashtx@ when a transaction enters the mempool; for each transaction
--   of a block that it connects or disconnects, the coinbase first; and
--   for each transaction of the mempool again at each block that it
--   disconnects, as it takes the mempool aside and accepts it again;
-- * @hashblock@ for the new best block only: not for the blocks before it
--   that join the chain with it, and not when blocks only leave the
--   chain;
-- * nothing when a transaction leaves the mempool without a block: in
--   conflict with a block, expired, or evicted from a full mempool.
--
-- So a message is a hint, not a change: @hashtx@ says "look at this
-- transaction", and @hashblock@ "this block is the best one now". The
-- follower checks each hint against the node, and compares its mempool
-- with the node's for what no message says
-- ("Haskoin.Indexer.Follow.Node").
--
-- Each topic has its own counter of 4 bytes, which counts the messages of
-- that topic from 0 since the node started. A gap in the counter of a topic
-- is a lost message of that topic ('follows'). The node keeps 1,000
-- messages at most for the indexer, the default of its ZeroMQ library,
-- which Bitcoin Cash Node has no option for: a block of more transactions
-- loses some, as a regtest node showed with blocks of 10,000 and 100,000
-- transactions. The two topics come in the
-- order of the node only on one address, on one socket: the messages of a
-- block come before its @hashblock@ there, which the follower uses.
module Haskoin.Indexer.Node.Hints
  ( Hint (..),
    decodeHint,
    hintTopics,
    Counters,
    Hints (..),
    hintsOf,
    Heed (..),
    heedOf,
    hintsAddress,
    suggestedAddress,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Serialize (Serialize, decode)
import Data.Text (Text)
import Data.Word (Word32)
import Haskoin.Block.Common (BlockHash)
import Haskoin.Indexer.Node.Sequence (follows)
import Haskoin.Indexer.Node.Zmq (ZmqMessage (..))
import Haskoin.Transaction.Common (TxHash)
import Text.Printf (printf)

-- | What one message names.
data Hint
  = -- | a transaction: in the mempool, or in a block that joined or left
    -- the chain
    TxHint !TxHash
  | -- | the best block of the node
    BlockHint !BlockHash
  deriving (Eq, Show)

-- | The hint of a message, or why it is none.
decodeHint :: ZmqMessage -> Either String Hint
decodeHint message = case (message.topic, BS.length message.body) of
  ("hashtx", 32) -> TxHint <$> hash
  ("hashblock", 32) -> BlockHint <$> hash
  (topic, size) -> Left (printf "a message %s of %d bytes, which is not one of hashtx or hashblock" (show topic) size)
  where
    -- The bytes of a hash are the reverse of the order in which it is
    -- written
    hash :: (Serialize a) => Either String a
    hash = decode (BS.reverse message.body)

-- | The topics that the follower subscribes to.
hintTopics :: [ByteString]
hintTopics = ["hashtx", "hashblock"]

-- | The counter of the last message of each topic heard since the
-- connection.
type Counters = Map ByteString Word32

-- | What messages say, together.
data Hints = Hints
  { -- | whether a message was lost, or could not be read: the mempool must
    -- be compared whole with the node's
    lost :: !Bool,
    -- | the last block that the node named as its best
    best :: !(Maybe BlockHash),
    -- | the transactions that it named, in their order, with each time
    -- that it named them
    txids :: ![TxHash]
  }
  deriving (Eq, Show)

-- | What messages say, in their order, given the counters of the messages
-- heard before them since the connection, with the counters after them.
hintsOf :: Counters -> [ZmqMessage] -> (Counters, Hints)
hintsOf counters messages = (after, Hints {lost, best, txids = reverse named})
  where
    (after, lost, best, named) = foldl' hear (counters, False, Nothing, []) messages
    hear (known, missed, block, txs) message =
      let counted = Map.insert message.topic message.counter known
          gap = missed || not (follows (Map.lookup message.topic known) message.counter)
       in case decodeHint message of
            Right (TxHint txid) -> (counted, gap, block, txid : txs)
            Right (BlockHint hash) -> (counted, gap, Just hash, txs)
            Left _ -> (counted, True, block, txs)

-- | What the follower does with hints.
data Heed
  = -- | compares its whole mempool with the node's, after a message that
    -- was lost or could not be read
    CompareAfterLoss
  | -- | follows first the best block that the node named, which the layers
    -- do not hold: the comparison after it covers the transactions named
    -- with it
    FollowFirst !BlockHash
  | -- | looks at the transactions named
    LookAt ![TxHash]
  deriving (Eq, Show)

-- | What the follower does with hints, given whether the layers hold a
-- block.
heedOf :: (BlockHash -> Bool) -> Hints -> Heed
heedOf held = \case
  Hints {lost = True} -> CompareAfterLoss
  Hints {best = Just hash} | not (held hash) -> FollowFirst hash
  hints -> LookAt hints.txids

-- | Where the node publishes both @hashtx@ and @hashblock@, from the list
-- of its notifications (@getzmqnotifications@), or else the lines of its
-- @bitcoin.conf@ that would make it publish both on one address: the
-- address of the one that it publishes, or 'suggestedAddress'.
hintsAddress :: [(Text, String)] -> Either [String] String
hintsAddress published = case (addresses "pubhashtx", addresses "pubhashblock") of
  (txs, blocks) | (shared : _) <- filter (`elem` blocks) txs -> Right shared
  (tx : _, _) -> Left ["zmqpubhashblock=" <> tx]
  ([], block : _) -> Left ["zmqpubhashtx=" <> block]
  ([], []) -> Left ["zmqpubhashtx=" <> suggestedAddress, "zmqpubhashblock=" <> suggestedAddress]
  where
    addresses kind = [address | (named, address) <- published, named == kind]

-- | The address that the lines of 'hintsAddress' name when the node
-- publishes neither notification: port 28342, which no default of
-- Bitcoin Core or of Bitcoin Cash Node uses, while Bitcoin Core's own
-- examples take 28332 and Bitcoin Cash Node's testnet4 RPC answers there.
suggestedAddress :: String
suggestedAddress = "tcp://127.0.0.1:28342"
