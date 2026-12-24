{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Web.TxsJson
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The body of an answer of whole transactions (@\/transactions@ and
-- @\/transactions\/block\/HASH@), as a list of JSON in a few buffers.
--
-- == The design
--
-- The transactions of a block are bytes ("Haskoin.Indexer.Settled.FullTxs"),
-- and the kernel "Haskoin.Indexer.Kernel.Json" writes their JSON, many in
-- one buffer. A few go through the encoder in Haskell
-- ('transactionJson'), which writes the same bytes: those of the
-- mempool, and those that the kernel leaves (its header says which).
--
-- An answer is cut into parts, each a list of its own buffers, which join
-- in order. One part takes all of a small answer, and a block of many
-- transactions has one for every @txsOfPart@ of them: the parts are
-- written at once on the cores of the runtime. Each transaction is written
-- after a comma, so that a part does not have to know what is before it.
--
-- A buffer has room for what is left to write, as @roomOf@ guesses it, up
-- to @bufferSize@. A guess that is too low costs one more buffer.
module Haskoin.Indexer.Web.TxsJson
  ( answerTxsJson,
    foundTxsJson,
  )
where

import Control.Concurrent (getNumCapabilities)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (char7)
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Lazy qualified as L
import Data.Vector.Storable qualified as VS
import Data.Word (Word8)
import Foreign.ForeignPtr (ForeignPtr, withForeignPtr)
import Foreign.Ptr (Ptr)
import Haskoin.Indexer.Answers (AnswerTxs (..))
import Haskoin.Indexer.Kernel.Json (AddressRules, KernelRun, Run (..), Stop (..), Written (..), addressRules, bufferSize, withRun, writeTxs)
import Haskoin.Indexer.Scan.Record (TxRecord (..))
import Haskoin.Indexer.Settled.FullTxs (FoundTxs (..), TxRun (..), transactionOf)
import Haskoin.Indexer.Settled.Index (Failure)
import Haskoin.Indexer.Web.Json (rendered, transactionJson)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (Network)
import Haskoin.Store.Data (Transaction)
import Sediment.Parallel (pooled)

-- | The JSON of a list of transactions, or why one of them cannot be
-- written: its bytes do not hold what the index says.
foundTxsJson :: (KnownNetwork n) => Network n -> [FoundTxs n] -> IO (Either Failure L.ByteString)
foundTxsJson network = answerTxsJson network . map Found

-- | 'foundTxsJson' for a list of which a part is JSON already.
answerTxsJson :: (KnownNetwork n) => Network n -> [AnswerTxs n] -> IO (Either Failure L.ByteString)
answerTxsJson network found = case partsOf found of
  [] -> pure (Right "[]")
  parts -> do
    cores <- getNumCapabilities
    written <- pooled cores parts (partJson network (addressRules network))
    pure (L.fromChunks . asList . concat <$> sequence written)

-- | A list from the buffers of its items, each after a comma: the first
-- comma gives its place to the bracket.
asList :: [ByteString] -> [ByteString]
asList = \case
  first : rest -> "[" : BS.drop 1 first : rest <> ["]"]
  [] -> ["[]"]

-- | Transactions that are written one after the other.
data Piece n
  = -- | those of a run from a rank to another, the last one left out
    Stored !TxRun !Int !Int
  | Values ![Transaction n]
  | -- | JSON as it is
    Text !ByteString

-- | The parts of an answer: see the head of the module.
partsOf :: [AnswerTxs n] -> [[Piece n]]
partsOf = go []
  where
    go small = \case
      [] -> [reverse small | not (null small)]
      InJson json : rest -> go (Text json : small) rest
      Found (OfBlock txs) : rest
        | count <= txsOfPart -> go (Stored txs 0 count : small) rest
        | otherwise -> go small [] <> [[Stored txs from (min count (from + txsOfPart))] | from <- [0, txsOfPart .. count - 1]] <> go [] rest
        where
          count = VS.length txs.run.txs
      Found (Decoded tx) : rest ->
        let (others, after) = values rest
         in go (Values (tx : others) : small) after
    values = \case
      Found (Decoded tx) : rest -> let (others, after) = values rest in (tx : others, after)
      rest -> ([], rest)

-- | The most transactions of a block in one part: some 200 kB of JSON in
-- the blocks of testnet4.
txsOfPart :: Int
txsOfPart = 256

-- | What is written of a part: the buffers that are full, newest first,
-- and the one that is not.
data Body = Body
  { full :: ![ByteString],
    memory :: !(ForeignPtr Word8),
    size :: !Int,
    used :: !Int
  }

-- | A part with a new buffer of a size, after those that it has.
withBuffer :: Int -> [ByteString] -> IO Body
withBuffer size full = (\memory -> Body {full, memory, size, used = 0}) <$> BI.mallocByteString size

-- | All the buffers of a part, newest first. The room of a large
-- transaction is up to 5 times its JSON, and an answer waits for its
-- client: such a buffer gives its bytes to one of their size.
buffersOf :: Body -> [ByteString]
buffersOf body
  | body.used == 0 = body.full
  | body.size > bufferSize = BS.copy written : body.full
  | otherwise = written : body.full
  where
    written = BI.BS body.memory body.used

-- | The buffers of a part, in order.
partJson :: (KnownNetwork n) => Network n -> AddressRules -> [Piece n] -> IO (Either Failure [ByteString])
partJson network rules part = go part =<< withBuffer (roomOf part) []
  where
    go pieces body = case pieces of
      [] -> pure (Right (reverse (buffersOf body)))
      Values txs : rest -> go rest =<< after rest (reverse (L.toChunks (rendered (foldMap afterComma txs))))
      Text json : rest -> go rest =<< after rest [json]
      Stored txs from to : rest -> do
        (written, next) <- withRun txs.run (maybe (pure (body, from)) (\run -> writeFrom rules run (roomOf pieces) to from body))
        if next >= to
          then go rest written
          else -- A transaction that the kernel leaves to the encoder
            case transactionOf txs next of
              Left failure -> pure (Left failure)
              Right tx -> go (Values [tx] : Stored txs (next + 1) to : rest) written
      where
        -- A new buffer for the rest, after these ones
        after rest ready = withBuffer (roomOf rest) (ready <> buffersOf body)
    afterComma tx = char7 ',' <> transactionJson network tx

-- | Writes the transactions of a run from a rank to another with the
-- kernel, each new buffer with so much room at least, up to the first
-- one that the kernel does not write: gives its rank.
writeFrom :: AddressRules -> Ptr KernelRun -> Int -> Int -> Int -> Body -> IO (Body, Int)
writeFrom rules run room to = go
  where
    go from body = do
      written <- withForeignPtr body.memory $ \p -> writeTxs rules run from to p body.size body.used
      let after = Body {full = body.full, memory = body.memory, size = body.size, used = written.used}
      case written.stop of
        Full needed -> withBuffer (max room needed) (buffersOf after) >>= go written.next
        _ -> pure (after, written.next)

-- | A guess of the bytes that pieces need, 'bufferSize' at most: for a
-- transaction alone, somewhat more than the kernel asks for one whose
-- scripts are of the usual kinds, and all that a buffer can have for
-- transactions of a block. The values make buffers of their own.
roomOf :: [Piece n] -> Int
roomOf = go 1
  where
    go !room pieces
      | room >= bufferSize = bufferSize
      | otherwise = case pieces of
          [] -> room
          Values _ : rest -> go room rest
          Text _ : rest -> go room rest
          Stored txs 0 1 : rest | VS.length txs.run.txs == 1 -> go (room + roomOfTx (VS.head txs.run.txs)) rest
          Stored _ from to : rest -> go (if from < to then bufferSize else room) rest
    roomOfTx tx = 512 + 480 * tx.inputCount + 384 * tx.outputCount + 3 * tx.size
