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
-- The settled transactions of an answer, read by a kernel: from their ids to the JSON ('cachedJson') or to the raw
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
-- join the layers and name each defect, so the rules stay in one place.
--
-- A transaction with bytes that are not in memory comes back as an id too,
-- with a mark, so that the others of the list go into large buffers with no
-- wait. 'withOthers' then asks the kernel for each such id by itself, round
-- after round with what the others miss ("Haskoin.Indexer.FanOut"), and the
-- readers in Haskell only for those that it leaves again. A first version
-- left them all to these readers: 100 transactions with nothing in memory
-- took twice the processor time.
module Haskoin.Indexer.Settled.CachedTxs
  ( LeftOut (..),
    cachedJson,
    oneJson,
    cachedRaw,
    oneRaw,
    withOthers,
  )
where

import Control.Exception (IOException, try)
import Control.Monad.Trans.Class (lift)
import Data.ByteString (ByteString)
import Data.ByteString.Internal qualified as BI
import Data.Either (lefts)
import Data.Word (Word8)
import Foreign.ForeignPtr (ForeignPtr, plusForeignPtr, withForeignPtr)
import Haskoin.Indexer.Cold (Asked (Answered), untilRead)
import Haskoin.Indexer.Cold qualified as Cold
import Haskoin.Indexer.FanOut (onFreeCores)
import Haskoin.Indexer.Files.Txids (idPrefix)
import Haskoin.Indexer.Kernel.Fetch
import Haskoin.Indexer.Kernel.Json (bufferSize)
import Haskoin.Indexer.Node.BlocksFolder (Kind (..))
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index
import Haskoin.Transaction.Common (TxHash)
import System.Posix.Types (Fd)

-- | An id that the first calls of the kernel leave.
data LeftOut = LeftOut
  { txid :: !TxHash,
    -- | whether bytes that are not in memory are the reason, so that the
    -- kernel can answer once they are
    cold :: !Bool
  }
  deriving (Eq, Show)

leftOut :: TxHash -> Fetched a -> LeftOut
leftOut txid = \case
  Cold _ -> LeftOut {txid, cold = True}
  _ -> LeftOut {txid, cold = False}

-- | The JSON of the transactions of ids, in the order of the ids: pieces of
-- text that hold one transaction or more, each after a comma, and between
-- them the ids that are left, each a t'LeftOut'. An id that no block
-- has gives nothing. The function says whether the mempool holds a
-- transaction or spends an output of it.
cachedJson :: Confirmed n -> (TxHash -> Bool) -> [TxHash] -> IO [Either LeftOut ByteString]
cachedJson confirmed inPool = overParts confirmed (go noText)
  where
    go text direct = \case
      [] -> pure (reverse (piecesOf text))
      txid : rest ->
        fetched confirmed inPool direct txid (jsonAt confirmed text direct txid (length rest)) >>= \case
          Fetched after -> go after direct rest
          Absent -> go text direct rest
          other -> go text {pieces = Left (leftOut txid other) : piecesOf text, from = text.used} direct rest

-- | The JSON of the settled transaction of an id, after a comma: 'Nothing'
-- inside for an id that no block has, and outside for a transaction that is
-- left to the readers in Haskell. It waits for the drive, by the rule of
-- "Haskoin.Indexer.Cold".
oneJson :: Confirmed n -> (TxHash -> Bool) -> TxHash -> IO (Maybe (Maybe ByteString))
oneJson confirmed inPool = untilFetched confirmed $ \direct txid ->
  fmap textOf <$> fetched confirmed inPool direct txid (jsonAt confirmed noText direct txid 0)
  where
    textOf text = BI.BS text.memory text.used

-- | Adds the JSON of the transaction of an id at its place to a text, which
-- so many others may follow.
jsonAt :: Confirmed n -> Text -> Direct -> TxHash -> Int -> FetchPlace -> IO (Fetched Text)
jsonAt confirmed text direct txid others place = do
  size <- placeField place Size
  outputs <- placeField place Outputs
  first <- placeField place FirstOutput
  if confirmed.spentAbove (fromIntegral first) outputs
    then pure Undecided
    else do
      let guess = roomFor size outputs
      roomy <- if guess <= text.size - text.used then pure text else newBuffer (min bufferSize (guess * (others + 1))) text
      withFilesOf direct place (writeInto roomy)
  where
    writeInto roomy blockFile undoFile = do
      wrote <- withForeignPtr roomy.memory $ \out -> writeJsonAt direct.fetch txid place blockFile undoFile out roomy.size roomy.used
      case wrote of
        Wrote used -> pure (Fetched roomy {used})
        NoRoom needed -> newBuffer needed roomy >>= \larger -> writeInto larger blockFile undoFile
        WroteCold reads' -> pure (Cold reads')
        NotWritten -> pure Undecided

-- | The raw transactions of ids, as 'cachedJson' gives the JSON. The
-- function says whether the mempool holds a transaction.
cachedRaw :: Confirmed n -> (TxHash -> Bool) -> [TxHash] -> IO [Either LeftOut ByteString]
cachedRaw confirmed inPool = overParts confirmed (\direct -> fmap concat . mapM (rawOf direct))
  where
    rawOf direct txid =
      fetched confirmed inPool direct txid (rawIn direct txid) >>= \case
        Fetched raw -> pure [Right raw]
        Absent -> pure []
        other -> pure [Left (leftOut txid other)]

-- | A raw transaction, as 'oneJson' gives the JSON.
oneRaw :: Confirmed n -> (TxHash -> Bool) -> TxHash -> IO (Maybe (Maybe ByteString))
oneRaw confirmed inPool = untilFetched confirmed $ \direct txid -> fetched confirmed inPool direct txid (rawIn direct txid)

-- | The bytes of the transaction of an id at its place.
rawIn :: Direct -> TxHash -> FetchPlace -> IO (Fetched ByteString)
rawIn direct txid place = do
  file <- placeField place InBlockFile
  withNodeFileOf direct BlockFile file (rawAt direct.fetch txid place)

-- | What the ids that are left give, at their places among what is there
-- already, or the failure of the first that has one: for one whose bytes
-- were not in memory, from the kernel once they are ('oneJson', 'oneRaw'),
-- and else from a reader in Haskell.
withOthers :: Index n -> (TxHash -> IO (Maybe (Maybe a))) -> (TxHash -> Lookup (Maybe a)) -> [Either LeftOut a] -> Lookup [a]
withOthers index fromKernel readOne items = joined items <$> inParallel index one (lefts items)
  where
    one LeftOut {txid, cold} = maybe (readOne txid) pure =<< if cold then lift (fromKernel txid) else pure Nothing
    joined (Right item : rest) found = item : joined rest found
    joined (Left _ : rest) (item : found) = maybe id (:) item (joined rest found)
    joined _ _ = []

-- | Gives the ids to a function in parts, on the free cores when there is
-- more than one part, and joins what it gives. A
-- part of 32 transactions takes some 150 µs, and a thread a few.
--
-- An index without the files for the kernels leaves every id.
overParts :: Confirmed n -> (Direct -> [TxHash] -> IO [Either LeftOut a]) -> [TxHash] -> IO [Either LeftOut a]
overParts confirmed part txids = case confirmed.index.direct of
  Nothing -> pure [Left LeftOut {txid, cold = False} | txid <- txids]
  Just direct -> concat <$> onFreeCores (chunks txids) (part direct)
  where
    chunks [] = []
    chunks ids = let (some, rest) = splitAt 32 ids in some : chunks rest

-- | What a call of the kernel for an id gives once what it reads is in
-- memory.
untilFetched :: Confirmed n -> (Direct -> TxHash -> IO (Fetched a)) -> TxHash -> IO (Maybe (Maybe a))
untilFetched confirmed call txid = case confirmed.index.direct of
  Nothing -> pure Nothing
  Just direct -> untilRead $ asked <$> call direct txid
  where
    asked = \case
      Fetched found -> Answered (Just found)
      Absent -> Answered Nothing
      Cold reads' -> Cold.Cold reads'
      Undecided -> Cold.Undecided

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
        Cold reads' -> pure (Cold reads')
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
    pieces :: ![Either LeftOut ByteString],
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
piecesOf :: Text -> [Either LeftOut ByteString]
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
