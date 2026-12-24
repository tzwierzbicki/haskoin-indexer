{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Settled.CachedTxs
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The settled transactions of an answer whose bytes are all in the memory
-- of the system: from their ids to the JSON ('cachedJson') or to the raw
-- bytes ('cachedRaw') of the answer, with no value between.
--
-- == The problem
--
-- An answer of 100 transactions makes some 700 small reads, and almost
-- always finds all of them in memory. Each read through
-- "Haskoin.Indexer.Settled.Index" is cheap, but its buffer, its values and
-- its call cost more than the read: 11 µs and 30 KiB a transaction, of
-- which the system took 4 µs.
--
-- == The design
--
-- The kernel "Haskoin.Indexer.Kernel.Fetch" makes the reads, in two calls
-- for each transaction. This module does what is not the kernel's: it opens
-- the node's files between the calls ("Haskoin.Indexer.Node.OpenFiles"),
-- gives the buffers, and keeps away from the kernel the transactions that
-- the settled files alone do not answer: one that the tip layer or the
-- mempool may hold, and one of which they spend an output.
--
-- What the kernel or this module does not decide comes back as an id, at
-- its place in the list, for the readers in Haskell
-- ("Haskoin.Indexer.Settled.FullTxs", "Haskoin.Indexer.Settled.Txs"): they
-- wait for the drive, join the layers and name each defect, so the rules
-- stay in one place. Such an id costs the calls that did not decide: a page
-- that is not in memory ends them at once.
module Haskoin.Indexer.Settled.CachedTxs
  ( cachedJson,
    cachedRaw,
    withOthers,
  )
where

import Control.Concurrent (getNumCapabilities)
import Control.Exception (IOException, try)
import Data.ByteString (ByteString)
import Data.ByteString.Internal qualified as BI
import Data.Either (lefts)
import Data.Word (Word8)
import Foreign.ForeignPtr (ForeignPtr, plusForeignPtr, withForeignPtr)
import Haskoin.Indexer.Files.Txids (idPrefix)
import Haskoin.Indexer.Kernel.Fetch
import Haskoin.Indexer.Kernel.Json (bufferSize)
import Haskoin.Indexer.Node.BlocksFolder (Kind (..), pooled)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index
import Haskoin.Transaction.Common (TxHash)
import System.Posix.Types (Fd)

-- | The JSON of the transactions of ids, in the order of the ids: pieces of
-- text that hold one transaction or more, each after a comma, and between
-- them the ids that are left to the readers in Haskell. An id that no block
-- has gives nothing. The function says whether the mempool holds a
-- transaction or spends an output of it.
cachedJson :: Confirmed n -> (TxHash -> Bool) -> [TxHash] -> IO [Either TxHash ByteString]
cachedJson confirmed inPool = overParts confirmed (go noText)
  where
    go text direct = \case
      [] -> pure (reverse (piecesOf text))
      txid : rest ->
        fetched confirmed inPool direct txid (jsonAt text direct txid (length rest)) >>= \case
          Fetched after -> go after direct rest
          Absent -> go text direct rest
          Undecided -> go text {pieces = Left txid : piecesOf text, from = text.used} direct rest
    jsonAt text direct txid others place = do
      size <- placeField place Size
      outputs <- placeField place Outputs
      first <- placeField place FirstOutput
      if confirmed.spentAbove (fromIntegral first) outputs
        then pure Undecided
        else do
          let guess = roomFor size outputs
          roomy <- if guess <= text.size - text.used then pure text else newBuffer (min bufferSize (guess * (others + 1))) text
          withFilesOf direct place (writeInto roomy direct txid place)
    writeInto text direct txid place blockFile undoFile = do
      wrote <- withForeignPtr text.memory $ \out -> writeJsonAt direct.fetch txid place blockFile undoFile out text.size text.used
      case wrote of
        Wrote used -> pure (Fetched text {used})
        NoRoom needed -> newBuffer needed text >>= \larger -> writeInto larger direct txid place blockFile undoFile
        NotWritten -> pure Undecided

-- | The raw transactions of ids, as 'cachedJson' gives the JSON. The
-- function says whether the mempool holds a transaction.
cachedRaw :: Confirmed n -> (TxHash -> Bool) -> [TxHash] -> IO [Either TxHash ByteString]
cachedRaw confirmed inPool = overParts confirmed (\direct -> fmap concat . mapM (rawOf direct))
  where
    rawOf direct txid =
      fetched confirmed inPool direct txid (rawIn direct txid) >>= \case
        Fetched raw -> pure [Right raw]
        Absent -> pure []
        Undecided -> pure [Left txid]
    rawIn direct txid place = do
      file <- placeField place InBlockFile
      withNodeFileOf direct BlockFile file (fmap (maybe Undecided Fetched) . rawAt direct.fetch txid place)

-- | What the ids that are left give through a reader, at their places
-- among what is there already, or the failure of the first that has one.
withOthers :: Index n -> (TxHash -> Lookup (Maybe a)) -> [Either TxHash a] -> Lookup [a]
withOthers index readOne items = joined items <$> inParallel index readOne (lefts items)
  where
    joined (Right item : rest) found = item : joined rest found
    joined (Left _ : rest) (one : found) = maybe id (:) one (joined rest found)
    joined _ _ = []

-- | Gives the ids to a function in parts, on as many threads as the runtime
-- has cores when there is more than one part, and joins what it gives. A
-- part of 32 transactions takes some 150 µs, and a thread a few.
--
-- An index without the files for the kernels leaves every id.
overParts :: Confirmed n -> (Direct -> [TxHash] -> IO [Either TxHash a]) -> [TxHash] -> IO [Either TxHash a]
overParts confirmed part txids = case confirmed.index.direct of
  Nothing -> pure (map Left txids)
  Just direct -> do
    cores <- getNumCapabilities
    concat <$> pooled cores (chunks txids) (part direct)
  where
    chunks [] = []
    chunks ids = let (some, rest) = splitAt 32 ids in some : chunks rest

-- | What an action makes of the place of the transaction of an id.
-- 'Undecided' too for one that a layer above the settled files may hold,
-- and when the system refuses a file of the node: the reader in Haskell
-- then says which.
fetched :: Confirmed n -> (TxHash -> Bool) -> Direct -> TxHash -> (FetchPlace -> IO (Fetched a)) -> IO (Fetched a)
fetched confirmed inPool direct txid action
  | inPool txid || confirmed.heldAbove (idPrefix txid) = pure Undecided
  | otherwise =
      placeOf direct.fetch txid >>= \case
        Fetched place -> either (\(_ :: IOException) -> Undecided) id <$> try (action place)
        Absent -> pure Absent
        Undecided -> pure Undecided
{-# INLINE fetched #-}

-- | Runs an action on the node's block file and undo file of a transaction.
-- A coinbase has no undo data to read: its block file stands for both.
withFilesOf :: Direct -> FetchPlace -> (Fd -> Fd -> IO a) -> IO a
withFilesOf direct place action = do
  blockFile <- placeField place InBlockFile
  undoSize <- placeField place UndoSize
  undoFile <- placeField place InUndoFile
  withNodeFileOf direct BlockFile blockFile $ \block ->
    if undoSize == 0 then action block block else withNodeFileOf direct UndoFile undoFile (action block)

-- | The JSON of a part so far.
data Text = Text
  { -- | the pieces that are done, newest first
    pieces :: ![Either TxHash ByteString],
    -- | the buffer that is being filled
    memory :: !(ForeignPtr Word8),
    size :: !Int,
    -- | where the next piece starts in it, and where it ends so far
    from :: !Int,
    used :: !Int
  }

noText :: Text
noText = Text {pieces = [], memory = BI.nullForeignPtr, size = 0, from = 0, used = 0}

-- | The pieces of a part, with what its buffer holds, newest first.
piecesOf :: Text -> [Either TxHash ByteString]
piecesOf text
  | text.used == text.from = text.pieces
  | otherwise = Right (BI.BS (text.memory `plusForeignPtr` text.from) (text.used - text.from)) : text.pieces

-- | The same text with a new buffer, of so many bytes.
newBuffer :: Int -> Text -> IO Text
newBuffer size text = (\memory -> Text {pieces = piecesOf text, memory, size, from = 0, used = 0}) <$> BI.mallocByteString size

-- | A guess of the bytes that the kernel asks for a transaction, from its
-- size and its count of outputs: enough for inputs of 107 bytes or more,
-- as those of the usual kinds are, and usual scripts. A guess that is too
-- low costs a second call. The numbers come from a file that may be
-- damaged, so the guess is not above the buffer of an answer: the kernel
-- gives the room that a larger transaction needs, once it has checked it.
roomFor :: Int -> Int -> Int
roomFor size outputs = min bufferSize (1024 + 8 * size + 384 * outputs)
