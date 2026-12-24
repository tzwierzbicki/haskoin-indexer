{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Settled.FullTxs
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Whole transactions of the confirmed chain, as an answer needs them:
-- their bytes, the outputs that their inputs spend and the inputs that
-- spend their outputs, for one transaction ('fullTx') and for all those
-- of a block ('fullBlock').
--
-- == The problem
--
-- What haskoin-store keeps with a transaction, a t'TxData', is spread
-- over three places: the transaction is in its block, the outputs that it
-- spends are in the undo data of the block, and the inputs that spend its
-- outputs are in the file of spenders, as numbers of other transactions
-- and indexes of their inputs.
--
-- An answer needs all three only to write them as JSON. Made into values
-- first, a block of 9.5 MB of JSON took 82 MiB of memory, and a third of
-- its time in the garbage collector.
--
-- == The design
--
-- The readers here give a t'TxRun': the bytes as the node's files hold
-- them, checked, with the places of the transactions and of their undo
-- entries in them, and an array of the spenders. The kernel
-- "Haskoin.Indexer.Kernel.Json" writes the JSON from it
-- ("Haskoin.Indexer.Web.TxsJson"). 'decodedTx' makes the t'TxData' of a
-- transaction of a run: for the few that the kernel leaves to the encoder
-- in Haskell, and for a program that reads values. Both forms come from
-- the same reads and the same checks.
--
-- The server asks "Haskoin.Indexer.Settled.CachedTxs" first for settled
-- transactions asked by their ids, which does all this in C when the bytes
-- are in memory. What it leaves comes here: these readers wait for the
-- drive, join the tip layer and the mempool, and name each defect.
--
-- What is read, and how it is checked:
--
-- * a transaction alone: its bytes are found and checked by its id
--   ('findRaw'). A settled one reads the group of undo entries that holds
--   its entry, a few kilobytes, with one read of the file of undo groups
--   and one of the undo file ("Haskoin.Indexer.Files.UndoGroups"), and the
--   CRC of the group is checked. One of the tip layer reads the undo data
--   of its block whole, whose checksum is checked: the tip has no file of
--   undo groups, and its 100 blocks are those that a question reads the
--   least often.
-- * the transactions of a block: the block whole, with its merkle root
--   ('scannedBlock'), and its undo data whole, with its checksum.
-- * the spenders: one read of the file of spenders, then their ids from
--   the table of ids ('spendersFrom'). Nothing of a spender is read.
--
-- That an entry has one spent output for each input is checked where the
-- entry is read, by the kernel and by 'decodedTx'.
--
-- The spenders of the mempool join those of the chain here, in the array:
-- an output that no block spends may be spent by the mempool.
module Haskoin.Indexer.Settled.FullTxs
  ( -- * The reads
    TxRun (..),
    fullTx,
    fullBlock,

    -- * Transactions of an answer
    FoundTxs (..),
    decodedTx,
    transactionOf,
    foundTransactions,
  )
where

import Control.Monad (unless, when)
import Control.Monad.Trans.Class (lift)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.Maybe (catMaybes, fromMaybe)
import Data.Vector.Storable qualified as VS
import Data.Word (Word32)
import Haskoin.Block.Common (BlockHeader (..), BlockHeight)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Files.Manifest (GroupsFile (..), Manifest (..))
import Haskoin.Indexer.Files.Spenders (SpendingInput)
import Haskoin.Indexer.Files.UndoGroups (GroupAt (..), groupOf, readUndoGroups)
import Haskoin.Indexer.Kernel.Crc32c (crc32c)
import Haskoin.Indexer.Kernel.Json (Run (..), RunSpender (..))
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.Node.UndoFiles (SpentOutput (..), checkUndo, entryBounds, entryOfBlock, entryOfGroup, entryOutputs, restoreOutput)
import Haskoin.Indexer.Scan.BuildRecord (UndoGroup (..))
import Haskoin.Indexer.Scan.Record (TxRecord (..), outputCountAt, txidAt)
import Haskoin.Indexer.Settled.Blocks (scannedBlock)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index
import Haskoin.Indexer.Settled.Txs (Located (..), RawTx (..), decodeCounted, findRaw, spendersFrom)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (KnownChain)
import Haskoin.Store.Data (BlockRef (..), Prev (..), Spender (..), Transaction, TxData (..), toTransactionWithId)
import Haskoin.Transaction.Common (Satoshi (..), Tx (..), TxHash)
import Text.Printf (printf)

-- | Transactions of a block that follow each other in it, whole, with
-- the places that were read, which a failure names.
data TxRun = TxRun
  { run :: !Run,
    blockPlace :: !Place,
    undoPlace :: !Place
  }
  deriving (Show)

-- | The transaction of an id, whole, or 'Nothing' when no block of the
-- chain has it. The function gives the inputs of the mempool that spend
-- outputs of a transaction, by the index of the output.
fullTx :: Confirmed n -> (TxHash -> IntMap Spender) -> TxHash -> Lookup (Maybe TxRun)
fullTx confirmed pooled txid = findRaw confirmed txid >>= traverse whole
  where
    whole found = do
      let at = found.located
          txs = VS.singleton found.record
          firstOutputs = VS.fromListN 2 [0, fromIntegral at.outputs]
      ((undoPlace, undo), ofChain) <-
        together
          (undoOf confirmed.index at)
          (spenderArray confirmed (const Nothing) =<< confirmed.spenders (at.block.firstOutput + fromIntegral at.firstOutput) at.outputs)
      pure
        TxRun
          { run =
              Run
                { bytes = found.raw,
                  undo,
                  txs,
                  undoStarts = VS.fromListN 2 [0, fromIntegral (BS.length undo)],
                  firstOutputs,
                  spenders = withPooled pooled txs firstOutputs ofChain,
                  firstPosition = at.position,
                  height = at.height,
                  time = at.block.header.timestamp
                },
            blockPlace = at.place,
            undoPlace
          }

-- | The transactions of the block at a height, whole, in their order in
-- it, or 'Nothing' above the best block. As 'fullTx' takes the mempool.
fullBlock :: Confirmed n -> (TxHash -> IntMap Spender) -> BlockHeight -> Lookup (Maybe TxRun)
fullBlock confirmed pooled height = traverse whole (confirmed.entryAt height)
  where
    whole entry = do
      let txCount = fromIntegral entry.txCount
      ((bytes, txs), ((undo, undoStarts), spending)) <-
        togetherFor txCount (scannedBlock confirmed.index entry) . togetherFor txCount (undoOfBlock confirmed.index height entry) $
          confirmed.spenders entry.firstOutput (fromIntegral entry.outputCount)
      let -- The scan of the block has the ids of its own transactions
          inBlock number
            | number >= entry.firstTx && number - entry.firstTx < entry.txCount = Just (txidAt txs (fromIntegral (number - entry.firstTx)))
            | otherwise = Nothing
          firstOutputs = VS.scanl' (+) 0 (VS.generate txCount (fromIntegral . outputCountAt txs))
      ofChain <- spenderArray confirmed inBlock spending
      pure
        TxRun
          { run =
              Run
                { bytes,
                  undo,
                  txs,
                  undoStarts,
                  firstOutputs,
                  spenders = withPooled pooled txs firstOutputs ofChain,
                  firstPosition = 0,
                  height,
                  time = entry.header.timestamp
                },
            blockPlace = entry.block,
            undoPlace = fromMaybe entry.block entry.undo
          }

-- | The undo data of the block of a transaction, from the entry of the
-- transaction on, and the place that was read: see the head of the
-- module. No byte for a coinbase, which spends nothing.
undoOf :: Index n -> Located -> Lookup (Place, ByteString)
undoOf index at
  | at.position == 0 = pure (fromMaybe at.place at.block.undo, BS.empty)
  | otherwise = case at.block.undo of
      Nothing -> noUndo at.height
      Just place
        | at.height <= index.manifest.height -> (place,) <$> groupEntry index at place
        | otherwise -> do
            record <- nodeUndo index place
            entry <- orNodeDefect place (entryOfBlock (fromIntegral at.position - 1) =<< checkUndo at.block.header.prev record)
            maybe (nodeDefect place (printf "the undo data has no entry for transaction %d of the block" at.position)) (pure . (place,)) entry

-- | Ends a lookup: the table of blocks lacks the undo data of a block.
noUndo :: BlockHeight -> Lookup a
noUndo height = defect TableOfBlocks (printf "it gives no undo data to the block at height %d, which has transactions that spend" height)

-- | The undo data of a block whose place is given, from the entry of a
-- settled transaction that is not a coinbase to the end of its group: the
-- records of its group and of the next one in one read of the file of
-- undo groups, the bytes of the group in one read of the undo file, whose
-- CRC must be the one of the record, and the entries of the group before
-- the one of the transaction stepped over.
groupEntry :: Index n -> Located -> Place -> Lookup ByteString
groupEntry index at undo = do
  firstGroup <- maybe (defect TableOfBlocks (printf "it has no block at height %d" at.height)) pure (index.firstGroups VS.!? fromIntegral at.height)
  place <-
    maybe (defect TableOfBlocks (printf "it gives %d transactions to the block at height %d, which has transaction %d" at.block.txCount at.height at.position)) pure $
      groupOf index.manifest.undoGroups.groupSize firstGroup (fromIntegral at.block.txCount) (fromIntegral at.position)
  records <- orDefect UndoGroupsFile =<< lift (readUndoGroups index.undoGroups index.manifest.undoGroups.groups place.number (if place.lastOfBlock then 1 else 2))
  (group, end) <- case records of
    [group] | place.lastOfBlock -> pure (group, fromIntegral undo.size)
    [group, next] -> pure (group, next.offset)
    _ -> defect UndoGroupsFile (printf "it has no record for group %d" place.number)
  -- The undo data starts with the count of its entries
  when (group.offset == 0 || group.offset >= end || fromIntegral end > undo.size) $
    defect UndoGroupsFile (printf "the records of group %d do not give a place in the undo data of its block" place.number)
  let part = Place {file = undo.file, offset = undo.offset + fromIntegral group.offset, size = fromIntegral (end - group.offset)}
  bytes <- nodeUndoPart index part
  unless (crc32c bytes == group.crc) $
    nodeDefect part "the undo entries there do not have the CRC that the file of undo groups gives them"
  orNodeDefect part (entryOfGroup place.rank bytes)

-- | The undo data of a block, whose checksum must be the one of the
-- block, and the array 'undoStarts' of a run of all its transactions. No
-- byte for a block with a coinbase only that has none.
undoOfBlock :: Index n -> BlockHeight -> BlockEntry -> Lookup (ByteString, VS.Vector Word32)
undoOfBlock index height entry = case entry.undo of
  Nothing
    | entry.txCount == 1 -> pure (BS.empty, VS.replicate 2 0)
    | otherwise -> noUndo height
  Just place -> do
    record <- nodeUndo index place
    undo <- orNodeDefect place (checkUndo entry.header.prev record)
    bounds <- orNodeDefect place (entryBounds undo)
    unless (length bounds == fromIntegral entry.txCount) $
      nodeDefect place (printf "the undo data has %d transactions, and the block has %d with its coinbase" (length bounds - 1) entry.txCount)
    unless (last bounds == BS.length undo) $
      nodeDefect place (printf "%d bytes follow the undo data" (BS.length undo - last bounds))
    -- The coinbase has no entry
    pure (undo, VS.fromListN (fromIntegral entry.txCount + 1) (0 : map fromIntegral bounds))

-- | The spenders of outputs with the ids of their transactions, from the
-- inputs that the file of spenders gives, and the ids that the caller has
-- already ('spendersFrom').
spenderArray :: Confirmed n -> (Word32 -> Maybe TxHash) -> [Maybe SpendingInput] -> Lookup (VS.Vector RunSpender)
spenderArray confirmed known spending = do
  found <- spendersFrom confirmed known (catMaybes spending)
  pure (VS.fromListN (length spending) (inPlace spending found))
  where
    inPlace (Nothing : rest) found = NotSpent : inPlace rest found
    inPlace (Just _ : rest) (spender : found) = SpentBy spender.txid spender.index : inPlace rest found
    inPlace _ _ = []

-- | The spenders of the outputs of a run, with those of the mempool for
-- the outputs that no block spends, as haskoin-store joins them
-- (@withSpenders@).
withPooled :: (TxHash -> IntMap Spender) -> VS.Vector TxRecord -> VS.Vector Word32 -> VS.Vector RunSpender -> VS.Vector RunSpender
withPooled pooled txs firstOutputs ofChain
  | null ofPool = ofChain
  | otherwise = VS.accum join ofChain ofPool
  where
    ofPool =
      [ (fromIntegral (firstOutputs VS.! rank) + at, SpentBy spender.txid spender.index)
      | rank <- [0 .. VS.length txs - 1],
        (at, spender) <- IntMap.toList (pooled (txidAt txs rank)),
        at < outputCountAt txs rank
      ]
    join NotSpent spender = spender
    join spender _ = spender

-- | Transactions that an answer gives, in their order.
data FoundTxs n
  = -- | of a block, as the node's files hold them
    OfBlock !TxRun
  | -- | A value: a transaction of the mempool, or one that wallet mode
    -- keeps.
    Decoded !(Transaction n)

-- | The transaction at a rank of a run, with its id, as haskoin-store
-- keeps it: at its place in the main chain, never deleted nor
-- replaceable, with the time of its block. Refused: bytes that
-- haskoin-core does not decode, or an entry of the undo data that does
-- not have one output for each input.
decodedTx :: (KnownChain n) => TxRun -> Int -> Either Failure (TxHash, TxData n)
decodedTx TxRun {run, blockPlace, undoPlace} rank = do
  tx <- first (NodeDefect blockPlace) (decodeCounted record.outputCount (BS.take record.size (BS.drop record.offset run.bytes)))
  prevs <- if position == 0 then pure IntMap.empty else first (NodeDefect undoPlace) (prevsOf tx)
  pure
    ( record.txid,
      TxData
        { block = BlockRef {height = run.height, position},
          tx,
          prevs,
          deleted = False,
          rbf = False,
          timestamp = fromIntegral run.time,
          spenders = IntMap.fromList [(at, Spender {txid, index}) | (at, SpentBy txid index) <- zip [0 ..] (VS.toList (VS.take record.outputCount (VS.drop firstOutput run.spenders)))]
        }
    )
  where
    record = run.txs VS.! rank
    position = run.firstPosition + fromIntegral rank
    firstOutput = fromIntegral (run.firstOutputs VS.! rank)
    prevsOf tx = do
      stored <- entryOutputs (BS.take (undoAt (rank + 1) - undoAt rank) (BS.drop (undoAt rank) run.undo))
      unless (length stored == length tx.inputs) $
        Left (printf "the undo data of transaction %d of the block does not have one output for each of its %d inputs" position (length tx.inputs))
      spent <- traverse restoreOutput stored
      pure (IntMap.fromList (zip [0 ..] [Prev {script = output.script, value = Satoshi output.amount} | output <- spent]))
    undoAt at = fromIntegral (run.undoStarts VS.! at)

-- | The transaction at a rank of a run as an answer describes it, for the
-- addresses of a network.
transactionOf :: (KnownNetwork n) => TxRun -> Int -> Either Failure (Transaction n)
transactionOf txs rank = uncurry toTransactionWithId <$> decodedTx txs rank

-- | The values of the transactions of an answer: what the JSON of the
-- answer says.
foundTransactions :: (KnownNetwork n) => [FoundTxs n] -> Either Failure [Transaction n]
foundTransactions = fmap concat . traverse values
  where
    values = \case
      OfBlock txs -> traverse (transactionOf txs) [0 .. VS.length txs.run.txs - 1]
      Decoded tx -> Right [tx]
