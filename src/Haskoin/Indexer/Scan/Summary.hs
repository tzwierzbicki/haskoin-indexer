{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Scan.Summary
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What one block changes, from the bytes of the block and of its undo
-- data: the summary of a block of the tip layer (@architecture.md@, "The
-- three layers of an answer").
--
-- == The problem
--
-- A block of the tip layer must answer what a settled block answers from
-- the settled files: the id of each of its transactions, the place of
-- each in the block, the spender of each output, and what each address
-- gains and loses. A fold then writes the same facts into the settled
-- files, which the first build wrote from the same blocks: both must
-- agree to the byte, or an index that follows the chain answers
-- otherwise than an index built at once.
--
-- == The design
--
-- The scan with records of the first build reads the block
-- ('Haskoin.Indexer.Kernel.ScanRecords.scanBlockRecords'): the same
-- kernel gives the same places, the same funding records, the same spend
-- records and the same totals. The undo data, decoded here, gives the
-- amount and the address of each spent output, which a balance needs and
-- a spend record does not hold. The address key of each spent output is
-- checked against the history record of the kernel for the same input,
-- so that the two never disagree.
--
-- A spend record names the output that it spends by the first 8 bytes of
-- the id of its transaction, the height of its block and its index. The
-- number of that transaction and the place of the output in its block
-- need lookups, in the settled files or in the tip layer:
-- 'Haskoin.Indexer.Layers.summarise' makes them, and 'summaryOf' joins
-- what they found with the scan. This module is pure.
--
-- The facts of a summary are records of a few bytes, numbers most
-- significant byte first, which the tip layer keeps sorted
-- ("Haskoin.Indexer.Layers.Packed"):
--
-- * a transaction id: the record of the file of ids
--   ("Haskoin.Indexer.Files.Txids"), 12 bytes;
-- * a spender: the number of the output, 8 bytes, and of its spender, 4;
-- * an output with an address: the funding record of the first build, 28
--   bytes;
-- * a spent output with an address: its address key, the number of its
--   transaction, its position in its block, its amount and the number of
--   its spender, 32 bytes.
--
-- The places of the transactions, their whole ids and the groups of undo
-- entries are kept as the first build writes them to their flat files: a
-- fold appends them as they are.
module Haskoin.Indexer.Scan.Summary
  ( -- * A block and its scan
    BlockAt (..),
    Scanned (..),
    SpentOutput (..),
    scanSummary,
    Spend (..),
    spendsOf,
    txBytes,

    -- * The summary
    Found (..),
    Summary (..),
    summaryOf,

    -- * Its records
    storedBytes,
    storedRecords,
    spenderSize,
    spenderRecord,
    decodeSpenderRecord,
    spentSize,
    Spent (..),
    spentRecord,
    decodeSpent,
  )
where

import Control.Monad (unless)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Builder (Builder, shortByteString, toLazyByteString, word32BE, word64BE)
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Short (toShort)
import Data.List (mapAccumL)
import Data.Map.Strict qualified as Map
import Data.Serialize (runGet)
import Data.Serialize.Get (getWord32be, getWord64be)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Foreign.ForeignPtr (castForeignPtr)
import Foreign.Storable (Storable, sizeOf)
import Haskoin.Block.Common (BlockHeader (..), BlockHeight)
import Haskoin.Indexer.Files.Blocks (BlockEntry, blockEntry)
import Haskoin.Indexer.Files.Txids (encodeTxid)
import Haskoin.Indexer.Kernel.Scan (BlockPlace (..), ScanError (..))
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds, BlockJob (..), UndoPlace (..), addressKey, scanBlockRecords)
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.Node.UndoFiles (StoredOutput (..), StoredScript (..), checksumSize, decodeStored, restoreScript)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), addressKeySize)
import Haskoin.Indexer.Scan.BuildRecord (BlockRecords (..), BlockResult (..), HistoryRecord (..), SpendRecord (..), TxPlace (..), UndoGroup, WholeId)
import Text.Printf (printf)

-- | A block of the chain, as its summary needs it beside its bytes: its
-- header and places, and its place in the chain.
data BlockAt = BlockAt
  { header :: !BlockHeader,
    -- | where the block is in the node's files
    block :: !Place,
    -- | where its undo data is: 'Nothing' for the first block of a chain
    undo :: !(Maybe Place),
    height :: !BlockHeight,
    -- | the count of transactions that the block file gives the block
    txCount :: !Int,
    -- | the number of its first transaction
    firstTx :: !Word32,
    -- | the number of its first output
    firstOutput :: !Word64,
    -- | the work of the chain up to it, the block included
    work :: !Integer
  }
  deriving (Eq, Show)

-- | A block read by the kernel, before the outputs that it spends are
-- found.
data Scanned = Scanned
  { at :: !BlockAt,
    -- | the records of the scan, as the first build has them
    records :: !BlockRecords,
    -- | the output that each spend record spends, in the order of the
    -- spend records
    spent :: ![SpentOutput],
    -- | the bytes of the block, for the rare spend whose transaction
    -- shares the first 8 bytes of its id with another one
    bytes :: !ByteString
  }

-- | What the undo data says of an output that an input spends, beside
-- what its spend record holds.
data SpentOutput = SpentOutput
  { amount :: !Word64,
    -- | its address key, or 'Nothing' for a script that has no address
    key :: !(Maybe AddressKey)
  }
  deriving (Eq, Show)

-- | The scan of a block and of its undo data, the 32 bytes of its
-- checksum included, with its undo entries in groups of this size: what
-- 'scanBlockRecords' refuses, and undo data whose spent outputs are not
-- those of the spend records, end with the reason.
scanSummary :: AddressKinds -> Int -> BlockAt -> ByteString -> ByteString -> Either String Scanned
scanSummary kinds groupSize at bytes undo = do
  records <- first refused (scanBlockRecords kinds groupSize job bytes undo)
  stored <- case at.undo of
    Nothing -> pure []
    Just _ -> concat <$> decodeStored (BS.take (BS.length undo - checksumSize) undo)
  let spent = map spentOutput stored
  unless (length spent == VS.length records.spends) $
    Left (printf "the undo data has %d spent outputs, and the block %d inputs that spend" (length spent) (VS.length records.spends))
  -- The keys of the kernel are those of the address file: each spent
  -- output with a key here has the history record of its input there
  unless ([(key, spend.spender) | (SpentOutput {key = Just key}, spend) <- zip spent (VS.toList records.spends)] == [(history.key, history.tx) | history <- VS.toList records.histories]) $
    Left "the address keys of the spent outputs are not those of the scan"
  pure Scanned {at, records, spent, bytes}
  where
    job =
      BlockJob
        { block = BlockPlace 0 (BS.length bytes) at.txCount,
          undo = UndoPlace 0 (BS.length undo - checksumSize) <$ at.undo,
          height = at.height,
          firstTx = fromIntegral at.firstTx,
          previous = at.header.prev,
          merkleRoot = at.header.merkle
        }
    refused failure = printf "the scan refuses the block: %s at byte %d" (show failure.refusal) failure.offset
    -- A script in the form of a public key has no address, and is not
    -- built again: that costs a square root on the curve
    spentOutput output = SpentOutput {amount = output.amount, key = keyOf output.script}
    keyOf = \case
      PublicKeyForm _ _ -> Nothing
      script -> either (const Nothing) (addressKey kinds) (restoreScript script)

-- | An input of the block, by its spend record, and its index among the
-- inputs of its transaction.
data Spend = Spend
  { record :: !SpendRecord,
    input :: !Int
  }

-- | The inputs of a block that spend, in the order of the block. The
-- spend records of a transaction follow the order of its inputs, so the
-- index of an input is its rank among the records of its transaction.
spendsOf :: Scanned -> [Spend]
spendsOf scanned = snd (mapAccumL next Map.empty (VS.toList scanned.records.spends))
  where
    next seen record =
      let input = Map.findWithDefault 0 record.spender seen
       in (Map.insert record.spender (input + 1) seen, Spend {record, input})

-- | The bytes of a transaction of the block, by its position, and the
-- count of its outputs: from its place to the place of the next one.
txBytes :: Scanned -> Int -> Maybe (ByteString, Int)
txBytes scanned position
  | position < 0 || position >= VS.length places = Nothing
  | otherwise = Just (BS.take (end - offset) (BS.drop offset scanned.bytes), outputsEnd - fromIntegral place.firstOutput)
  where
    places = scanned.records.txPlaces
    place = places VS.! position
    offset = fromIntegral place.offset
    (end, outputsEnd)
      | position + 1 < VS.length places = let next = places VS.! (position + 1) in (fromIntegral next.offset, fromIntegral next.firstOutput)
      | otherwise = (BS.length scanned.bytes, scanned.records.totals.outputCount)

-- | The output that an input spends, found: the number of its
-- transaction, its position among the outputs of its block, and its
-- number in the chain.
data Found = Found
  { tx :: !Word32,
    position :: !Word32,
    output :: !Word64
  }
  deriving (Eq, Show)

-- | What one block changes, in the records that the tip layer keeps:
-- see the head of the module.
data Summary = Summary
  { -- | its entry in the table of blocks
    entry :: !BlockEntry,
    -- | the place of each transaction, as @txs.dat@ has it
    places :: !(VS.Vector TxPlace),
    -- | the whole id of each transaction, as @ids.dat@ has it
    wholeIds :: !(VS.Vector WholeId),
    -- | the groups of its undo entries, as @undo-groups.dat@ has them
    undoGroups :: !(VS.Vector UndoGroup),
    -- | the id of each transaction, as a record of the file of ids
    txids :: !ByteString,
    -- | each output that the block spends, with its spender
    spenders :: !ByteString,
    -- | each output of the block that has an address
    fundings :: !ByteString,
    -- | each output with an address that the block spends
    spent :: !ByteString
  }

-- | The summary of a scanned block, with the output that each of its
-- spend records spends, in their order.
summaryOf :: Scanned -> [Found] -> Summary
summaryOf scanned found =
  Summary
    { entry = blockEntry at.header at.block at.undo at.firstTx at.firstOutput at.work records.totals,
      places = records.txPlaces,
      wholeIds = records.wholeIds,
      undoGroups = records.undoGroups,
      txids = BS.concat [encodeTxid prefix number | (prefix, number) <- zip (VS.toList records.txIds) [at.firstTx ..]],
      spenders = run (mconcat [spenderRecord output.output spend.spender | (output, spend) <- zip found spends]),
      fundings = storedBytes records.fundings,
      spent =
        run . mconcat $
          [ spentRecord Spent {key, tx = output.tx, position = output.position, amount = what.amount, spender = spend.spender}
          | (output, spend, what) <- zip3 found spends scanned.spent,
            Just key <- [what.key]
          ]
    }
  where
    at = scanned.at
    records = scanned.records
    spends = VS.toList records.spends

-- | The bytes of a builder, in one string.
run :: Builder -> ByteString
run = BL.toStrict . toLazyByteString

-- | The bytes of a storable vector of records, as they are in memory: the
-- records of the kernel are the records of the files.
storedBytes :: forall a. (Storable a) => VS.Vector a -> ByteString
storedBytes records = BS.copy (BI.fromForeignPtr0 (castForeignPtr pointer) (count * sizeOf (undefined :: a)))
  where
    (pointer, count) = VS.unsafeToForeignPtr0 records

-- | A storable vector of records from their bytes, as 'storedBytes'
-- gives them: a copy, which keeps nothing of the bytes that it was cut
-- from. Bytes after the last whole record are left out. The records of
-- this library have an alignment of 1.
storedRecords :: forall a. (Storable a) => ByteString -> VS.Vector a
storedRecords bytes = VS.unsafeFromForeignPtr0 (castForeignPtr pointer) (size `div` sizeOf (undefined :: a))
  where
    (pointer, size) = BI.toForeignPtr0 (BS.copy bytes)

-- | Bytes of a spender record.
spenderSize :: Int
spenderSize = 12

-- | A spender record: the number of an output, and of the transaction
-- that spends it.
spenderRecord :: Word64 -> Word32 -> Builder
spenderRecord output spender = word64BE output <> word32BE spender

-- | The output and the spender of a spender record.
decodeSpenderRecord :: ByteString -> Either String (Word64, Word32)
decodeSpenderRecord = runGet ((,) <$> getWord64be <*> getWord32be)

-- | Bytes of a record of a spent output.
spentSize :: Int
spentSize = 32

-- | A spent output with an address.
data Spent = Spent
  { key :: !AddressKey,
    -- | the number of its transaction
    tx :: !Word32,
    -- | its position among the outputs of its block
    position :: !Word32,
    amount :: !Word64,
    -- | the number of the transaction that spends it
    spender :: !Word32
  }
  deriving (Eq, Show)

-- | The record of a spent output.
spentRecord :: Spent -> Builder
spentRecord spent = shortByteString (keyBytes spent.key) <> word32BE spent.tx <> word32BE spent.position <> word64BE spent.amount <> word32BE spent.spender
  where
    keyBytes (AddressKey bytes) = bytes

-- | A spent output from its record.
decodeSpent :: ByteString -> Either String Spent
decodeSpent bytes
  | BS.length bytes < spentSize = Left "a record of a spent output is cut short"
  | otherwise = runGet fields (BS.drop addressKeySize bytes)
  where
    key = AddressKey (toShort (BS.take addressKeySize bytes))
    fields = do
      tx <- getWord32be
      position <- getWord32be
      amount <- getWord64be
      spender <- getWord32be
      pure Spent {key, tx, position, amount, spender}
