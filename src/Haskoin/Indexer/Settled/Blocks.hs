{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Settled.Blocks
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The blocks of the confirmed chain as haskoin-store describes them,
-- each a t'BlockData', and the transactions of a block: the settled
-- blocks, and the blocks of the tip layer when the t'Confirmed' joins it.
-- A block of the tip layer is read as a settled one is, with its entry
-- and its places from memory.
--
-- == The problem
--
-- The table of blocks, in memory, holds all that an answer about a block
-- shows, but for the ids of its transactions: the header, the hash, the
-- size, the weight, the work, the fees, the sum of the outputs, and the
-- part of that sum that the coinbase pays, which haskoin-store leaves
-- out. haskoin-store lists the id of the coinbase even in a block without
-- its transactions.
--
-- The subsidy is not in the table. It follows from the height of
-- the block, and, on Bitcoin Cash from May 2027, from the height at which
-- its chain switched to one-minute blocks
-- ("Haskoin.Indexer.FasterBlocks"). The answer computes it, with the
-- function of haskoin-core that Haskoin Store uses, from the switch that
-- the t'Confirmed' holds: no block is read for it, and the table needs
-- no field for a number that two heights give.
--
-- == The design
--
-- A block is a t'ChainBlock': its entry of the table, its hash, and the
-- ids that it lists, as the bytes that hold them. It costs one read of
-- the table of ids: the record of its coinbase ('CoinbaseOnly'), or the
-- records of all its transactions, which are next to each other
-- ('EveryTx'). A block of the tip layer costs no read. The ids of the
-- coinbases of all the blocks would take 31 MB of memory on mainnet, to
-- save a read of 32 bytes.
--
-- Until 2026-12-24 the coinbase was read from the file of the node and
-- hashed, for its id and for the sum of its outputs. That read also
-- compared the header in the node's file with the one of the table, and
-- the id with the table of ids. An answer that needs no byte of the
-- node's files no longer looks at them; the table of ids is trusted as
-- every record of the index is (@docs\/design\/choices.md@, "Why these
-- choices").
--
-- The transactions of a block read the whole block, which the kernel of
-- the scan cuts into transactions with their ids. The merkle root of the
-- ids is compared with the header: every id, and every byte that an id
-- covers, is then the one of the main chain. They add the undo data of
-- the block, with one read, and the spenders of all its outputs, with
-- one read, then, for each transaction that spends an output and is not
-- in the block, its id from the table of ids and its inputs from its
-- block file ('spendersFrom'). These three reads run at once.
module Haskoin.Indexer.Settled.Blocks
  ( TxList (..),
    ChainBlock (..),
    blockData,
    settledBlock,
    storeBlock,
    blockTxs,
    wholeBlock,
  )
where

import Control.Monad (unless)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.IntMap.Strict qualified as IntMap
import Data.List (mapAccumL)
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHash, BlockHeader (..), BlockHeight, headerFromBytes)
import Haskoin.Crypto.Hash (hash256FromBytes)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Files.IdTable (idRecordSize)
import Haskoin.Indexer.Kernel.Scan (ScanError (..), scanBlock)
import Haskoin.Indexer.Node.BlockFiles (Place (..), headerSize)
import Haskoin.Indexer.Scan.Record (BlockScan (..), TxRecord (..))
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index
import Haskoin.Indexer.Settled.Txs
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (KnownChain, Network)
import Haskoin.Network.Ticks (blockSubsidy)
import Haskoin.Store.Data (BlockData (..), TxData)
import Haskoin.Transaction.Common (Satoshi (..), Tx (..), TxHash (..))
import Text.Printf (printf)

-- | Which ids of transactions a block lists.
data TxList
  = -- | The id of its coinbase only, as haskoin-store answers a question
    -- with @notx@.
    CoinbaseOnly
  | -- | the ids of all its transactions
    EveryTx
  deriving (Eq, Show)

-- | A block of the chain, with what an answer shows of it: see the head
-- of the module. The encoder of the answers writes its JSON from it
-- ("Haskoin.Indexer.Web.Json"), and 'storeBlock' gives the value of
-- haskoin-core.
data ChainBlock = ChainBlock
  { height :: !BlockHeight,
    hash :: !BlockHash,
    -- | its entry of the table of blocks
    entry :: !BlockEntry,
    -- | the ids that it lists, 32 bytes each, in the byte order of the
    -- hash
    ids :: !ByteString,
    -- | the sum of its outputs but those of the coinbase, in satoshis
    outputs :: !Word64,
    -- | what a block of its height may mint, in satoshis
    subsidy :: !Word64
  }
  deriving (Eq, Show)

-- | The block at a height, or 'Nothing' when the chain has no block
-- there. See the head of the module for its reads.
blockData :: (KnownNetwork n) => Confirmed n -> TxList -> BlockHeight -> Lookup (Maybe ChainBlock)
blockData confirmed list height = case (,) <$> confirmed.entryAt height <*> confirmed.hashAt height of
  Nothing -> pure Nothing
  Just (entry, hash) -> do
    let count = case list of
          CoinbaseOnly -> 1
          EveryTx -> fromIntegral entry.txCount
    ids <- confirmed.idBytes entry.firstTx count
    unless (BS.length ids == idRecordSize * count) $
      defect TableOfIds (printf "it has %d records for the %d transactions of the block at height %d" (BS.length ids `div` idRecordSize) entry.txCount height)
    Just <$> orDefect TableOfBlocks (settledBlock confirmed.index.network confirmed.switched height hash entry ids)

-- | A block, from the height at which its chain switched to one-minute
-- blocks, if it has ("Haskoin.Indexer.FasterBlocks"), its height, its
-- hash, its entry of the table of blocks and the ids that it lists.
-- Refused: a coinbase whose outputs are more than all the outputs of the
-- block.
--
-- As in haskoin-store, the sum of its outputs leaves out those of the
-- coinbase, and its subsidy is the one of its ticks
-- ('blockSubsidy'): a one-minute block of Bitcoin Cash pays a tenth of a
-- ten-minute block, and a block of a chain that has not switched, or of
-- Bitcoin, what its height alone gives.
settledBlock ::
  (KnownNetwork n) =>
  Network n ->
  Maybe BlockHeight ->
  BlockHeight ->
  BlockHash ->
  BlockEntry ->
  ByteString ->
  Either String ChainBlock
settledBlock network switched height hash entry ids
  | entry.minted > entry.outputValue =
      Left (printf "the outputs of the block at height %d sum to %d, less than the %d of its coinbase" height entry.outputValue entry.minted)
  | otherwise = Right ChainBlock {height, hash, entry, ids, outputs = entry.outputValue - entry.minted, subsidy = blockSubsidy network switched height}

-- | A block as haskoin-core describes it, for a caller that wants its
-- values and not its JSON. As in haskoin-store, the block is in the main
-- chain, and its weight is 0 on a network without SegWit.
storeBlock :: Network n -> ChainBlock -> BlockData n
storeBlock network block =
  BlockData
    { height = block.height,
      main = True,
      work = block.entry.work,
      header = block.entry.header,
      size = fromIntegral block.entry.block.size,
      weight = if network.segWit then block.entry.weight else 0,
      txs = [TxHash id' | at <- [0, idRecordSize .. BS.length block.ids - 1], Just id' <- [hash256FromBytes (BS.take idRecordSize (BS.drop at block.ids))]],
      outputs = Satoshi block.outputs,
      fee = Satoshi block.entry.fees,
      subsidy = Satoshi block.subsidy
    }

-- | Checks that bytes read from the first byte of a block start with the
-- header that the table of blocks has for it.
checkHeader :: Place -> BlockEntry -> ByteString -> Lookup ()
checkHeader place entry bytes =
  unless (headerFromBytes (BS.take headerSize bytes) == Just entry.header) $
    nodeDefect place "the block at this place is not the block that the table of blocks names"

-- | A whole block, read and cut into transactions by the kernel of the
-- scan, with its merkle root checked against its header: the bytes, and
-- the record of each transaction.
scannedBlock :: Index n -> BlockEntry -> Lookup (ByteString, [TxRecord])
scannedBlock index entry = do
  bytes <- nodeBlock index entry.block
  checkHeader entry.block entry bytes
  scan <- either (nodeDefect entry.block . refused) pure (scanBlock (fromIntegral entry.txCount) bytes)
  unless (scan.merkleRoot == entry.header.merkle) $
    nodeDefect entry.block "the merkle root of the transactions of the block is not the one of its header"
  unless (scan.outputCount == fromIntegral entry.outputCount) $
    defect TableOfBlocks (printf "it gives %d outputs to the block, which has %d" entry.outputCount scan.outputCount)
  pure (bytes, VS.toList scan.txs)
  where
    refused failure = printf "the scan refuses the block: %s at byte %d" (show failure.refusal) failure.offset

-- | The bytes of a transaction of a block.
slice :: TxRecord -> ByteString -> ByteString
slice record = BS.take record.size . BS.drop record.offset

-- | The transactions of a settled block, read whole: see @scannedBlock@.
-- Their ids are those of the scan, which the merkle root proves.
wholeBlock :: (KnownChain n) => Index n -> BlockHeight -> BlockEntry -> Lookup [SettledTx n]
wholeBlock index height entry = do
  (bytes, records) <- scannedBlock index entry
  let firstOutputs = snd (mapAccumL (\first record -> (first + fromIntegral record.outputCount, first)) 0 records)
  sequence
    [ do
        tx <- orNodeDefect entry.block (decodeCounted record.outputCount raw)
        pure SettledTx {number = entry.firstTx + position, height, block = entry, position, firstOutput, raw, tx, txid = record.txid}
    | (position, firstOutput, record) <- zip3 [0 ..] firstOutputs records,
      let raw = slice record bytes
    ]

-- | The transactions of a settled block, in their order in it, each with
-- its id, the output that each input spends and the input that spends
-- each output.
-- 'Nothing' when the index settles no block at the height.
blockTxs :: (KnownChain n) => Confirmed n -> BlockHeight -> Lookup (Maybe [(TxHash, TxData n)])
blockTxs confirmed height = case confirmed.entryAt height of
  Nothing -> pure Nothing
  Just entry -> do
    let txCount = fromIntegral entry.txCount
    (txs, (undo, numbers)) <-
      togetherFor txCount (wholeBlock confirmed.index height entry) . togetherFor txCount (blockUndo confirmed.index entry) $
        confirmed.spenders entry.firstOutput (fromIntegral entry.outputCount)
    prevs <- sequence (zipWith restore txs (Nothing : map Just undo))
    let byNumber = IntMap.fromList [(fromIntegral found.number, found) | found <- txs]
        -- An array, as each transaction takes its outputs at its own place:
        -- with the list, the walk to each place made a block of 12,000
        -- outputs cost 40 ms
        spenderOf = V.fromList numbers
        spent =
          [ ((found.position, at), spender)
          | found <- txs,
            (at, Just spender) <- zip [0 :: Int ..] (V.toList (V.take (length found.tx.outputs) (V.drop (fromIntegral found.firstOutput) spenderOf)))
          ]
    spenders <- spendersFrom confirmed (\number -> (\found -> found.txid) <$> IntMap.lookup (fromIntegral number) byNumber) (map snd spent)
    let spendersOfTx = IntMap.fromListWith IntMap.union [(fromIntegral position, IntMap.singleton at spender) | ((position, at), spender) <- zip (map fst spent) spenders]
    pure (Just [(found.txid, settledTxData found prevsOfTx (IntMap.findWithDefault IntMap.empty (fromIntegral found.position) spendersOfTx)) | (found, prevsOfTx) <- zip txs prevs])
  where
    restore found stored
      | found.position == (0 :: Word32) = pure IntMap.empty
      | otherwise = restorePrevs found stored
