{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Node.Sequence
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The messages of the ZeroMQ channel @sequence@ of Bitcoin Core, read:
-- each change of the best block and of the mempool, in the order of the
-- node, and whether a message was lost ("Haskoin.Indexer.Node.Zmq").
--
-- == What the node says
--
-- The body of a message is a hash of 32 bytes, in the order in which
-- people write it, a letter, and for a transaction the sequence of the
-- mempool, 8 bytes, least significant first:
--
-- > C  a block joined the best chain           33 bytes
-- > D  a block left it                         33 bytes
-- > A  a transaction entered the mempool       41 bytes
-- > R  a transaction left it, not for a block  41 bytes
--
-- This was checked on a regtest node of Bitcoin Core 32.1, which also
-- showed the order in which the node says things
-- (@test\/data\/sequence\/README.md@):
--
-- * the transactions that a block confirms leave the mempool with no
--   message: the follower takes them out when it publishes the block;
-- * a transaction that a block replaces leaves with an @R@ before the @C@
--   of the block, and one that a fee replaces, before the @A@ of the one
--   that replaces it;
-- * after a block left the chain, its transactions that the new chain
--   does not hold come back with an @A@ each, after the @C@ of the new
--   chain, or after the @D@ when nothing replaces it.
--
-- The sequence of the mempool counts every change of the mempool, those
-- of blocks too, which have no message: so a gap in it says nothing.
-- @getrawmempool@ gives the sequence of the next change with the mempool
-- that it lists: a change below it is in that list already. The counter
-- of the messages, the third part of each, counts the messages of the
-- channel: a gap in it is a lost message. 'meaningOf' puts the three
-- together.
module Haskoin.Indexer.Node.Sequence
  ( Change (..),
    decodeChange,
    follows,
    Meaning (..),
    meaningOf,
  )
where

import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Serialize (Serialize, decode)
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHash)
import Haskoin.Transaction.Common (TxHash)
import Text.Printf (printf)

-- | A change that the node says.
data Change
  = -- | a block joined the best chain
    Connected !BlockHash
  | -- | a block left the best chain
    Disconnected !BlockHash
  | -- | a transaction entered the mempool, at this sequence of the mempool
    Added !TxHash !Word64
  | -- | a transaction left the mempool, not for a block, at this sequence
    Removed !TxHash !Word64
  deriving (Eq, Show)

-- | The change of the body of a message, or why it is none.
decodeChange :: ByteString -> Either String Change
decodeChange body = case (BS.length body, BS.unpack (BS.take 1 (BS.drop 32 body))) of
  (33, [0x43]) -> Connected <$> hash
  (33, [0x44]) -> Disconnected <$> hash
  (41, [0x41]) -> Added <$> hash <*> pure sequence'
  (41, [0x52]) -> Removed <$> hash <*> pure sequence'
  (size, _) -> Left (printf "a message of %d bytes that is not one of the channel sequence" size)
  where
    -- The bytes of a hash are the reverse of the order in which it is
    -- written
    hash :: (Serialize a) => Either String a
    hash = decode (BS.reverse (BS.take 32 body))
    sequence' = BS.foldr (\byte number -> number `shiftL` 8 .|. fromIntegral byte) 0 (BS.drop 33 body)

-- | Whether a message with a counter follows the message before it, whose
-- counter is given, or is the first one heard, with no message lost
-- between them. The counter goes from the largest number back to 0.
follows :: Maybe Word32 -> Word32 -> Bool
follows before counter = maybe True (\previous -> counter == previous + 1) before

-- | What a message of the channel means to an indexer that holds a list of
-- the mempool.
data Meaning
  = -- | a change to make
    Apply !Change
  | -- | a change of the mempool that the list holds already
    Known
  | -- | messages were lost, or this one cannot be read, with why: the
    -- mempool must be read whole again
    Lost !String
  deriving (Eq, Show)

-- | What a message means, given the sequence of the mempool that the list
-- of the indexer was read at, the counter of the message heard before it,
-- if one was since the connection, and its own counter and body.
meaningOf :: Word64 -> Maybe Word32 -> Word32 -> ByteString -> Meaning
meaningOf listedAt before counter body
  | not (follows before counter) = Lost "messages of the node were lost"
  | otherwise = case decodeChange body of
      Left why -> Lost why
      Right (Added _ at) | at < listedAt -> Known
      Right (Removed _ at) | at < listedAt -> Known
      Right change -> Apply change
