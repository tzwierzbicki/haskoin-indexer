{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Layers.Tip
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The tip layer: the summaries of the blocks above the last settled
-- block, in memory (@docs\/design\/layers.md@, "The three layers of an answer").
--
-- == The problem
--
-- The last 100 blocks can still leave the chain in a reorganisation, so
-- they are kept out of the settled files, which only grow. Between two
-- folds the layer holds from 100 to 243 blocks, and it answers what the
-- settled files answer for theirs: the entry of a block, the place of a
-- transaction, the transactions whose id starts with 8 given bytes, the
-- spender of an output, and the outputs that an address gains and
-- loses.
--
-- == The design
--
-- A t'Tip' is an immutable value. A new block, a reorganisation and a
-- fold each give a new value, and a question keeps the value that it
-- took when it started, whatever the chain does meanwhile.
--
-- For each block the layer keeps its entry, as the table of blocks would
-- hold it, its hash, and the place and the whole id of each of its
-- transactions. The other
-- facts of all its blocks are in four arrays of sorted records
-- ("Sediment.Packed"), whose formats are those of
-- "Haskoin.Indexer.Scan.Summary": one search finds the facts of a key in
-- all the blocks of the layer. Each fact carries the number of a
-- transaction of the layer, so the facts of the blocks above a height are
-- those of the transactions from a number on: a reorganisation keeps
-- those below, and a fold takes them.
module Haskoin.Indexer.Layers.Tip
  ( -- * The layer
    Below (..),
    belowOf,
    Tip,
    TipBlock (..),
    emptyTip,
    tipBelow,
    tipBlocks,
    tipHeight,
    tipHash,
    tipTxCount,
    tipOutputCount,

    -- * Changes
    addSummaries,
    dropAbove,
    Taken (..),
    takeOldest,
    tipFacts,

    -- * Lookups
    tipEntry,
    tipHashAt,
    tipHeightOfHash,
    tipHeightOfTx,
    tipTxPlaces,
    tipIds,
    tipIdBytes,
    tipSpenders,
    tipSpendsAny,
    tipTxids,
    tipFundings,
    tipSpent,
  )
where

import Data.Bits (shiftL, shiftR, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.List (mapAccumL)
import Data.Maybe (fromMaybe)
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Files.Address.Build (fundingSize)
import Haskoin.Indexer.Files.Address.Record (Output (..))
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), holdsTx)
import Haskoin.Indexer.Files.Spenders (SpendingInput (..))
import Haskoin.Indexer.Files.Txids (txidSize)
import Haskoin.Indexer.Kernel.Lookup (recordsOf)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..))
import Haskoin.Indexer.Scan.BuildRecord (IdPrefix (..), TxPlace, UndoGroup, WholeId)
import Haskoin.Indexer.Scan.Summary (Spent, Summary (..), decodeSpent, sharedBytes, spenderSize, spentSize)
import Sediment.Packed (Packed, joinRecords, keepRecords, noRecords, recordsFrom)

-- | The last settled block, which the first block of the layer extends.
data Below = Below
  { height :: !BlockHeight,
    hash :: !BlockHash,
    -- | the count of transactions up to it, the number of the first
    -- transaction of the layer
    txCount :: !Word32,
    -- | the count of outputs up to it
    outputCount :: !Word64
  }
  deriving (Eq, Show)

-- | The block that a block entry describes, at its height, as the block
-- below a layer.
belowOf :: BlockHeight -> BlockHash -> BlockEntry -> Below
belowOf height hash entry =
  Below
    { height,
      hash,
      txCount = entry.firstTx + entry.txCount,
      outputCount = entry.firstOutput + fromIntegral entry.outputCount
    }

-- | A block of the layer.
data TipBlock = TipBlock
  { hash :: !BlockHash,
    entry :: !BlockEntry,
    -- | the place of each transaction, as @txs.dat@ has it
    places :: !(VS.Vector TxPlace),
    -- | the whole id of each transaction, as @ids.dat@ has it, for the
    -- fold that settles the block
    wholeIds :: !(VS.Vector WholeId),
    -- | the groups of its undo entries, as @undo-groups.dat@ has them,
    -- for the fold that settles the block
    undoGroups :: !(VS.Vector UndoGroup)
  }

-- | The tip layer: see the head of the module.
data Tip = Tip
  { below :: !Below,
    -- | the blocks, from the one above the last settled block
    blocks :: !(V.Vector TipBlock),
    txids :: !Packed,
    spenders :: !Packed,
    fundings :: !Packed,
    spent :: !Packed
  }

-- | A layer of no block above the last settled block.
emptyTip :: Below -> Tip
emptyTip below =
  Tip
    { below,
      blocks = V.empty,
      txids = noRecords txidSize,
      spenders = noRecords spenderSize,
      fundings = noRecords fundingSize,
      spent = noRecords spentSize
    }

-- | The last settled block.
tipBelow :: Tip -> Below
tipBelow tip = tip.below

-- | The blocks of the layer, from the lowest.
tipBlocks :: Tip -> [TipBlock]
tipBlocks tip = V.toList tip.blocks

-- | The height of the best block: the last settled block when the layer
-- has none.
tipHeight :: Tip -> BlockHeight
tipHeight tip = tip.below.height + fromIntegral (V.length tip.blocks)

-- | The hash of the best block.
tipHash :: Tip -> BlockHash
tipHash tip = maybe tip.below.hash (\block -> block.hash) (topBlock tip)

-- | The highest block of the layer, if it has one.
topBlock :: Tip -> Maybe TipBlock
topBlock tip = snd <$> V.unsnoc tip.blocks

-- | The count of transactions up to the best block.
tipTxCount :: Tip -> Word32
tipTxCount tip = maybe tip.below.txCount (\block -> block.entry.firstTx + block.entry.txCount) (topBlock tip)

-- | The count of outputs up to the best block.
tipOutputCount :: Tip -> Word64
tipOutputCount tip = maybe tip.below.outputCount (\block -> block.entry.firstOutput + fromIntegral block.entry.outputCount) (topBlock tip)

-- | The layer with blocks above its best block, from the lowest, each by
-- its hash and its summary. Each block extends the one before it, and
-- its numbers follow those of the layer: the caller summarised it so.
-- The records of all the blocks are sorted into those of the layer at
-- once.
addSummaries :: [(BlockHash, Summary)] -> Tip -> Tip
addSummaries [] tip = tip
addSummaries added tip =
  Tip
    { below = tip.below,
      blocks = tip.blocks <> V.fromList [TipBlock {hash, entry = summary.entry, places = summary.places, wholeIds = summary.wholeIds, undoGroups = summary.undoGroups} | (hash, summary) <- added],
      txids = joinRecords tip.txids (BS.concat [summary.txids | (_, summary) <- added]),
      spenders = joinRecords tip.spenders (BS.concat [summary.spenders | (_, summary) <- added]),
      fundings = joinRecords tip.fundings (BS.concat [summary.fundings | (_, summary) <- added]),
      spent = joinRecords tip.spent (BS.concat [summary.spent | (_, summary) <- added])
    }

-- | The layer without its blocks above a height, as a reorganisation
-- leaves it before it adds the blocks of the new chain. A height below
-- the last settled block leaves no block.
dropAbove :: BlockHeight -> Tip -> Tip
dropAbove height tip = case V.toList (V.drop kept tip.blocks) of
  [] -> tip
  lowest : _ -> withBlocks (V.take kept tip.blocks) (fst (factsSplit lowest.entry.firstTx tip))
  where
    kept = if height <= tip.below.height then 0 else fromIntegral (height - tip.below.height)

-- | What a fold takes from the layer: its lowest blocks, and their facts.
data Taken = Taken
  { blocks :: ![TipBlock],
    -- | their facts, in the arrays of a layer: the ids of their
    -- transactions, the outputs that they spend with their spenders,
    -- their outputs that have an address, and the outputs with an address
    -- that they spend
    facts :: !Tip
  }

-- | The lowest blocks of the layer, so many of them, with their facts,
-- and the layer that is left, whose last settled block is the highest
-- of them. The spender of an output that they made stays in the layer
-- when a block left in it spends the output.
takeOldest :: Int -> Tip -> (Taken, Tip)
takeOldest count tip = case V.toList taken of
  [] -> (Taken {blocks = [], facts = emptyTip tip.below}, tip)
  blocks ->
    let top = last blocks
        (low, high) = factsSplit (top.entry.firstTx + top.entry.txCount) tip
        below = belowOf (tip.below.height + fromIntegral (length blocks)) top.hash top.entry
     in (Taken {blocks, facts = low}, withBelow below (withBlocks left high))
  where
    (taken, left) = V.splitAt count tip.blocks

-- | The facts of the transactions below a number, and those of the
-- others, each with all the blocks of the layer.
factsSplit :: Word32 -> Tip -> (Tip, Tip)
factsSplit cut tip = (part (< cut), part (>= cut))
  where
    part keep =
      Tip
        { below = tip.below,
          blocks = tip.blocks,
          txids = keepRecords (keep . numberAt 8 4) tip.txids,
          spenders = keepRecords (keep . numberAt 8 4) tip.spenders,
          fundings = keepRecords (keep . numberAt 12 4) tip.fundings,
          spent = keepRecords (keep . numberAt 28 4) tip.spent
        }

-- | The layer with other blocks.
withBlocks :: V.Vector TipBlock -> Tip -> Tip
withBlocks blocks tip = Tip {below = tip.below, blocks, txids = tip.txids, spenders = tip.spenders, fundings = tip.fundings, spent = tip.spent}

-- | The layer above another settled block.
withBelow :: Below -> Tip -> Tip
withBelow below tip = Tip {below, blocks = tip.blocks, txids = tip.txids, spenders = tip.spenders, fundings = tip.fundings, spent = tip.spent}

-- | A number of so many bytes at an offset of a record, most significant
-- byte first.
numberAt :: (Num a) => Int -> Int -> ByteString -> a
numberAt at width = fromIntegral . BS.foldl' (\n byte -> n `shiftL` 8 .|. fromIntegral byte) (0 :: Word64) . BS.take width . BS.drop at

-- | The arrays of facts of a layer, for a fold: the ids of the
-- transactions, the spenders, the outputs that have an address, and the
-- outputs with an address that are spent, each as packed records.
tipFacts :: Tip -> (Packed, Packed, Packed, Packed)
tipFacts tip = (tip.txids, tip.spenders, tip.fundings, tip.spent)

-- | The block of the layer at a height.
tipBlockAt :: Tip -> BlockHeight -> Maybe TipBlock
tipBlockAt tip height
  | height <= tip.below.height = Nothing
  | otherwise = tip.blocks V.!? fromIntegral (height - tip.below.height - 1)

-- | The entry of the block of the layer at a height.
tipEntry :: Tip -> BlockHeight -> Maybe BlockEntry
tipEntry tip height = (\block -> block.entry) <$> tipBlockAt tip height

-- | The hash of the block of the layer at a height.
tipHashAt :: Tip -> BlockHeight -> Maybe BlockHash
tipHashAt tip height = (\block -> block.hash) <$> tipBlockAt tip height

-- | The height of a block of the layer.
tipHeightOfHash :: Tip -> BlockHash -> Maybe BlockHeight
tipHeightOfHash tip hash = (\rank -> tip.below.height + 1 + fromIntegral rank) <$> V.findIndex (\block -> block.hash == hash) tip.blocks

-- | The height of the block of a transaction of the layer, by its number.
tipHeightOfTx :: Tip -> Word32 -> Maybe BlockHeight
tipHeightOfTx tip number =
  (\rank -> tip.below.height + 1 + fromIntegral rank)
    <$> V.findIndex (\block -> number >= block.entry.firstTx && number - block.entry.firstTx < block.entry.txCount) tip.blocks

-- | The places of transactions of the layer, from the one of this number,
-- so many at most, in its block.
tipTxPlaces :: Tip -> Word32 -> Int -> [TxPlace]
tipTxPlaces tip number count = fromMaybe [] $ do
  block <- tipBlockAt tip =<< tipHeightOfTx tip number
  pure (VS.toList (VS.take count (VS.drop (fromIntegral (number - block.entry.firstTx)) block.places)))

-- | The whole id of each transaction of the layer, by its number, in
-- the order of the numbers: 'Nothing' for a number that the layer does
-- not hold. The block of a number serves the numbers after it that it
-- holds, as the numbers of one block follow each other.
tipIds :: Tip -> [Word32] -> [Maybe WholeId]
tipIds tip = snd . mapAccumL idOf Nothing
  where
    idOf before number = case before of
      Just block | holdsTx block.entry number -> (before, idIn block number)
      _ -> case V.find (\block -> holdsTx block.entry number) tip.blocks of
        Nothing -> (before, Nothing)
        Just block -> (Just block, idIn block number)
    idIn block number = block.wholeIds VS.!? fromIntegral (number - block.entry.firstTx)

-- | The ids of so many transactions of one block of the layer, from the
-- one of a number: 32 bytes each, in the memory of the block. Fewer when
-- the block has fewer, none when no block of the layer holds the number.
tipIdBytes :: Tip -> Word32 -> Int -> ByteString
tipIdBytes tip first count = maybe BS.empty idsIn (V.find (\block -> holdsTx block.entry first) tip.blocks)
  where
    idsIn block = sharedBytes (VS.take count (VS.drop (fromIntegral (first - block.entry.firstTx)) block.wholeIds))

-- | The spenders that the layer gives outputs, from the one of this
-- number, so many of them: 'Nothing' for an output that no block of the
-- layer spends.
tipSpenders :: Tip -> Word64 -> Int -> [Maybe SpendingInput]
tipSpenders tip first count
  | count <= 0 = []
  | otherwise = walk first spent
  where
    end = first + fromIntegral count
    spent = spentFrom tip first
    -- Each output and the spent outputs from it, in one walk of both: a
    -- block of thousands of outputs asks for all of them at once
    walk output pairs
      | output >= end = []
      | otherwise = case pairs of
          (spentOutput, spender) : rest
            | spentOutput == output -> Just spender : walk (output + 1) rest
            | spentOutput < output -> walk output rest
          _ -> Nothing : walk (output + 1) pairs

-- | Whether a block of the layer spends one of so many outputs, from the
-- one of this number: 'tipSpenders' for a caller that wants no spender, and
-- so with no list of the outputs.
tipSpendsAny :: Tip -> Word64 -> Int -> Bool
tipSpendsAny tip first count = case spentFrom tip first of
  (output, _) : _ -> output < first + fromIntegral count
  [] -> False

-- | The outputs that the layer spends, from the one of this number, rising
-- as the records are, each with its spender.
spentFrom :: Tip -> Word64 -> [(Word64, SpendingInput)]
spentFrom tip first = [(numberAt 0 8 record, SpendingInput {tx = numberAt 8 4 record, input = numberAt 12 2 record}) | record <- recordsFrom (bigEndian first) tip.spenders]
  where
    -- No builder, which takes 4 kB for its 8 bytes
    bigEndian = fst . BS.unfoldrN 8 (\n -> Just (fromIntegral (n `shiftR` 56), n `shiftL` 8))

-- | The numbers of the transactions of the layer whose id starts with
-- these 8 bytes, newest first.
tipTxids :: Tip -> IdPrefix -> [Word32]
tipTxids tip (IdPrefix prefix) = reverse [numberAt 8 4 record | record <- recordsOf prefix tip.txids]

-- | The outputs of the layer that pay an address, oldest first.
tipFundings :: Tip -> AddressKey -> [Output]
tipFundings tip (AddressKey key) =
  [Output {tx = numberAt 12 4 record, position = numberAt 16 4 record, amount = numberAt 20 8 record} | record <- recordsOf key tip.fundings]

-- | The outputs of an address that the blocks of the layer spend, in the
-- order of their transactions.
tipSpent :: Tip -> AddressKey -> [Spent]
tipSpent tip (AddressKey key) = [spent | Right spent <- map decodeSpent (recordsOf key tip.spent)]
