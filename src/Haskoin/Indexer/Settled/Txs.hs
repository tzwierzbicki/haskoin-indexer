{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Settled.Txs
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The transactions of the confirmed chain, read from the node's files by
-- their number or by their id, with what an answer adds to them: the
-- output that each input spends, and the input that spends each output.
-- The facts of the chain come from a t'Confirmed': the settled files
-- alone, or with the tip layer joined, whose transactions are read in
-- the node's files as the settled ones are.
--
-- == The problem
--
-- Inside the index a transaction is a number, and the wallet asks for it
-- by its id, or for the transactions of an address, which the address
-- file gives as numbers. The transaction itself is in a block file of the
-- node, and nowhere else. What haskoin-store keeps with a transaction,
-- a t'TxData', is spread over three places: the outputs that its inputs
-- spend are in the undo data of its block, and the inputs that spend its
-- outputs are in the file of spenders, as numbers of other transactions.
--
-- == The design
--
-- 'readTx' turns a number into a transaction with two reads of the disk:
-- the table of blocks, in memory, gives its block; one read of 16 bytes of
-- the file of transactions gives where it starts and where the next one
-- starts; one read of the block file gives its bytes. 'findTx' first
-- reads the candidates of an id in the file of ids, and keeps the one
-- whose id is the one asked: the file holds 8 bytes of each id only
-- (@architecture.md@, edge case 7). 'findRaw' finds it the same way but
-- keeps its bytes as they are: the scanner kernel checks them and gives
-- the id, and nothing is decoded.
--
-- 'idsOf' gives the ids of transactions by their numbers from the table
-- of ids, with no read of the node's files and no hash: one read for
-- each run of numbers near each other. A history of an address, the ids
-- of a block and the spenders of a transaction need only the id of a
-- transaction they list. 'placesOf' gives the records of the file of
-- transactions of a run of numbers with one read, which say where the
-- outputs of each are among the outputs of its block: an unspent output
-- of an address needs only these two and the record of the address file.
--
-- 'fullTx' adds the two other places, read at once: the entry of the
-- transaction in the undo data of its block, and the spenders of the
-- outputs, with one read, then of each spender its id from the table of
-- ids and its bytes, whose inputs say which of them spends the output
-- ('spendersFrom'). A settled transaction
-- reads the group of undo entries that holds its entry, a few kilobytes,
-- with one read of the file of undo groups and one of the undo file
-- ("Haskoin.Indexer.Files.UndoGroups"). A transaction of the tip layer
-- reads the undo data of its block whole: the tip has no file of undo
-- groups, and its 100 blocks are those that a question reads the least
-- often. Every lookup that reads a transaction checks what it read
-- against the index:
--
-- * the bytes from one record to the next are one whole transaction;
-- * it has as many outputs as the file of transactions gives it;
-- * read by an id, its id is the id asked, and the 8 bytes of its id
--   are those that the file of ids gives it;
-- * the group of undo entries has the CRC that the file of undo groups
--   gives it, or the whole undo data the checksum of its block, and the
--   entry has one spent output for each input;
-- * the transaction that the file of spenders names spends the output:
--   one of its inputs has the id and the index of the output.
--
-- A lookup by a number cannot check that the bytes are the transaction of
-- that number: only the hash of the block covers its transactions, and
-- that costs a read of the whole block. A node that the user reindexed
-- writes its blocks at other places, and the bytes would be another
-- transaction, or none. 'Haskoin.Indexer.Settled.Index.withIndex'
-- checks the place of the last settled block, which finds most of these
-- nodes, and the checks above find the rest of them, but for a
-- transaction that would have the same count of outputs at the same
-- place.
--
-- The answer is a t'TxData' and not a t'Haskoin.Store.Data.Transaction':
-- the mempool layer of build-order step 5 can spend the outputs of a
-- confirmed transaction, and its spenders are to join those of the
-- confirmed chain before the transaction is built.
module Haskoin.Indexer.Settled.Txs
  ( -- * A transaction
    SettledTx (..),
    readTx,
    findTx,
    RawTx (..),
    findRaw,
    decodeSettledTx,
    decodeCounted,
    txidOf,

    -- * Where a transaction is
    Located (..),
    locateTx,
    settledTx,

    -- * Ids and places by number
    idsOf,
    inChain,
    placesOf,
    nearRuns,

    -- * What an answer adds to it
    fullTx,
    settledTxData,
    blockUndo,
    prevsOf,
    restorePrevs,
    spendersOf,
    spendersFrom,
    inputsSpending,
  )
where

import Control.Monad (forM, unless, when)
import Control.Monad.Trans.Class (lift)
import Data.Bifunctor qualified as Bifunctor
import Data.Bits (shiftL, shiftR, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short qualified as SBS
import Control.DeepSeq (force)
import Control.Exception (evaluate)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.IntSet qualified as IntSet
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Maybe (fromMaybe)
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Serialize (decode, encode)
import Data.Word (Word32)
import Haskoin.Block.Common (BlockHeader (..), BlockHeight)
import Haskoin.Crypto.Hash (Hash256 (..))
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Files.Manifest (GroupsFile (..), Manifest (..))
import Haskoin.Indexer.Files.Txids (idPrefix)
import Haskoin.Indexer.Files.UndoGroups (GroupAt (..), groupOf, readUndoGroups)
import Haskoin.Indexer.Kernel.Crc32c (crc32c)
import Haskoin.Indexer.Kernel.Scan (ScanError (..), scanTx)
import Haskoin.Indexer.Kernel.Sha256 (doubleSha256)
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.Node.UndoFiles (SpentOutput (..), StoredOutput, checkUndo, decodeStored, groupOutputsOf, restoreOutput, storedOutputsOf)
import Haskoin.Indexer.Scan.BuildRecord (TxPlace (..), UndoGroup (..))
import Haskoin.Indexer.Scan.Record (TxRecord (..))
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index
import Haskoin.Store.Data (BlockRef (..), Prev (..), Spender (..), TxData (..))
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxHash (..), TxIn (..), decodeTx, txHashToHex)
import Text.Printf (printf)

-- | A transaction of a settled block, as it was read.
data SettledTx = SettledTx
  { -- | its number: its rank in the main chain
    number :: !Word32,
    -- | the height of its block
    height :: !BlockHeight,
    -- | its block, as the table of blocks has it
    block :: !BlockEntry,
    -- | its index in its block
    position :: !Word32,
    -- | the position of its first output among the outputs of its block
    firstOutput :: !Word32,
    -- | its bytes, as they are in its block
    raw :: !ByteString,
    tx :: !Tx,
    txid :: !TxHash
  }

-- | The transaction of a number, with a read of the file of transactions
-- and one of a block file.
--
-- The number comes from a file of the index, which the failure names
-- when the number is past the settled transactions.
readTx :: Confirmed -> IndexFile -> Word32 -> Lookup SettledTx
readTx confirmed source number = do
  located <- locateTx confirmed source number
  settledTx located =<< nodeBlock confirmed.index located.place

-- | Where a transaction is in the node's files, as the index gives it.
data Located = Located
  { number :: !Word32,
    height :: !BlockHeight,
    block :: !BlockEntry,
    position :: !Word32,
    firstOutput :: !Word32,
    -- | its place in a block file
    place :: !Place,
    -- | its count of outputs
    outputs :: !Int
  }

-- | Where a transaction is, with one read of the file of transactions:
-- its record, and the record of the next transaction of its block, which
-- says where it ends. See 'readTx'.
locateTx :: Confirmed -> IndexFile -> Word32 -> Lookup Located
locateTx confirmed source number = do
  height <- maybe (defect source (printf "it names transaction %d, and the chain has %d" number confirmed.txCount)) pure (confirmed.heightOfTx number)
  entry <- maybe (defect TableOfBlocks (printf "it has no block at height %d" height)) pure (confirmed.entryAt height)
  let position = number - entry.firstTx
      isLast = position + 1 == entry.txCount
  places <- confirmed.txPlaces number (if isLast then 1 else 2)
  (start, end, outputsEnd) <- case places of
    [start] | isLast -> pure (start, fromIntegral entry.block.size, entry.outputCount)
    [start, next] -> pure (start, next.offset, next.firstOutput)
    _ -> defect TxsFile (printf "it has no record for transaction %d" number)
  when (start.offset >= end || fromIntegral end > entry.block.size || start.firstOutput >= outputsEnd) $
    defect TxsFile (printf "the records of transaction %d do not give a place in its block" number)
  pure
    Located
      { number,
        height,
        block = entry,
        position,
        firstOutput = start.firstOutput,
        place = Place {file = entry.block.file, offset = entry.block.offset + fromIntegral start.offset, size = fromIntegral (end - start.offset)},
        outputs = fromIntegral (outputsEnd - start.firstOutput)
      }

-- | The transaction at a place, from the bytes there.
settledTx :: Located -> ByteString -> Lookup SettledTx
settledTx located raw = do
  (tx, txid) <- orNodeDefect located.place (decodeSettledTx located.outputs raw)
  pure SettledTx {number = located.number, height = located.height, block = located.block, position = located.position, firstOutput = located.firstOutput, raw, tx, txid}

-- | A transaction and its id, from its bytes in a block and the count of
-- outputs that the index gives it: see 'decodeCounted' and 'txidOf'.
decodeSettledTx :: Int -> ByteString -> Either String (Tx, TxHash)
decodeSettledTx outputs raw = do
  tx <- decodeCounted outputs raw
  txid <- txidOf raw tx
  pure (tx, txid)

-- | A transaction from its bytes in a block and the count of outputs
-- that the index gives it. Refused: bytes that are not one whole
-- transaction, and another count of outputs.
decodeCounted :: Int -> ByteString -> Either String Tx
decodeCounted outputs raw = do
  tx <- decodeTx raw
  unless (length tx.outputs == outputs) $
    Left (printf "the transaction has %d outputs, and the index gives it %d" (length tx.outputs) outputs)
  pure tx

-- | The id of a transaction from its bytes: the hash of the bytes without
-- the witness. The bytes of a transaction with no witness are hashed as
-- they are, and the others are written again without it. The hash is the
-- kernel of SHA-256 in C: haskoin-core hashes without the instructions of
-- the processor.
txidOf :: ByteString -> Tx -> Either String TxHash
txidOf raw tx = decode (doubleSha256 (if hasMarker then encode withoutWitness else raw))
  where
    -- The marker of BIP 144, a zero where the count of inputs would be
    hasMarker = BS.length raw > 4 && BS.index raw 4 == 0
    withoutWitness = Tx {version = tx.version, inputs = tx.inputs, outputs = tx.outputs, witness = [], locktime = tx.locktime}

-- | The settled transaction of an id, or 'Nothing' when the settled
-- blocks have none.
--
-- The file of ids gives the numbers of the transactions whose ids start
-- with the same 8 bytes, newest first, and each is read until one has the
-- whole id. The newest first: for the two pairs of coinbases of mainnet
-- that have the same id (@architecture.md@, edge case 6), the answer is
-- the later one, as in haskoin-store.
findTx :: Confirmed -> TxHash -> Lookup (Maybe SettledTx)
findTx = findWith settledTx (\found -> found.txid)

-- | A transaction of the chain as its block holds it: where it is, its
-- bytes, and its id. Nothing is decoded.
data RawTx = RawTx
  { located :: !Located,
    -- | its bytes, as they are in its block
    raw :: !ByteString,
    txid :: !TxHash
  }

-- | The bytes of the settled transaction of an id, as 'findTx' finds it,
-- but not decoded: for @\/transactions\/raw@, whose answer is these bytes
-- in hex, and for a question that wants only where a transaction is.
--
-- The scanner kernel checks the bytes and gives the id
-- ('Haskoin.Indexer.Kernel.Scan.scanTx'): one pass over the bytes, where
-- haskoin-core builds a value for each input and output, and writes a
-- transaction with a witness again to hash it. For a transaction of
-- 7,607 outputs, 198 kB, on testnet4, the raw transaction takes 0.46 ms
-- through HTTP, and took 2.8 ms decoded; haskoin-store takes 1.2 ms
-- (@architecture.md@, "Against haskoin-store").
findRaw :: Confirmed -> TxHash -> Lookup (Maybe RawTx)
findRaw = findWith rawTx (\found -> found.txid)

-- | The transaction at a place, from its bytes: checked by the scanner
-- kernel, with as many outputs as the index gives it.
rawTx :: Located -> ByteString -> Lookup RawTx
rawTx located raw = do
  record <- orNodeDefect located.place (Bifunctor.first refused (scanTx raw))
  unless (record.outputCount == located.outputs) $
    nodeDefect located.place (printf "the transaction has %d outputs, and the index gives it %d" record.outputCount located.outputs)
  pure RawTx {located, raw, txid = record.txid}
  where
    refused (ScanError refusal at) = printf "the bytes are not one transaction: %s at byte %d" (show refusal) at

-- | The transaction of an id, read at its place by a reader that gives
-- its id: see 'findTx'.
findWith :: (Located -> ByteString -> Lookup a) -> (a -> TxHash) -> Confirmed -> TxHash -> Lookup (Maybe a)
findWith readAt idOf confirmed txid = firstOf =<< confirmed.txids (idPrefix txid)
  where
    firstOf [] = pure Nothing
    firstOf (number : others) = do
      located <- locateTx confirmed TxidsFile number
      found <- readAt located =<< nodeBlock confirmed.index located.place
      checked number others (idOf found) found
    checked number others foundId found
      | foundId == txid = pure (Just found)
      -- Another id that starts with the same 8 bytes: edge case 7
      | idPrefix foundId == idPrefix txid = firstOf others
      | otherwise = defect TxidsFile (printf "it gives transaction %d for the id %s, and the id of that transaction does not start with the same 8 bytes" number (show (txHashToHex txid)))

-- | The ids of transactions by their numbers, in the order of the
-- numbers: from the table of ids for the settled ones, and from the tip
-- layer for the others, with nothing read from the node's files and no
-- hash. The numbers come from a file of the index, which the failure
-- names when a number is past the transactions of the chain.
--
-- Numbers near each other in the list share one read ('nearRuns'), and
-- the reads run several at once.
idsOf :: Confirmed -> IndexFile -> [Word32] -> Lookup [TxHash]
idsOf confirmed source numbers = do
  inChain confirmed source numbers
  concat <$> inParallel confirmed.index confirmed.ids (nearRuns numbers)

-- | Nothing when every number is one of a transaction of the chain, and
-- else a defect of the file that gave the numbers.
inChain :: Confirmed -> IndexFile -> [Word32] -> Lookup ()
inChain confirmed source numbers = case filter (>= confirmed.txCount) numbers of
  beyond : _ -> defect source (printf "it names transaction %d, and the chain has %d" beyond confirmed.txCount)
  [] -> pure ()

-- | The numbers of a list cut into runs, each read with one read of the
-- table of ids, in the order of the list: a number joins the run of the
-- number before it when it is at most 128 records, 4 kB, from the
-- records of the run, and the run then spans 1,024 records, 32 kB, at
-- most. A list in any order gives the ids of its numbers; a list in the
-- order of the numbers, rising or falling, as a history or the spenders
-- of a transaction are, gives the fewest reads.
--
-- On mainnet, for the 200,000 newest transactions of the largest record
-- of the address file, on 4 cores and warm: one read for each number took
-- 72 ms; runs of numbers that follow each other, 85,275 reads, 47 ms;
-- runs with gaps of 8 to 512 records, 34 to 37 ms, with any span from 256
-- to 4,096 records. A gap of 128 records is a page of the system, so a
-- run reads a page at most more than reads of its numbers apart would.
nearRuns :: [Word32] -> [[Word32]]
nearRuns = \case
  [] -> []
  first : rest -> grow first first [first] rest
  where
    gap = 128 :: Int
    widest = 1024 :: Int
    grow low high taken = \case
      number : rest
        | near high number && near number low && records (min low number) (max high number) <= widest ->
            grow (min low number) (max high number) (number : taken) rest
      rest -> reverse taken : nearRuns rest
    -- Whether the second number is before the first one, or after it by
    -- the gap at most
    near a b = fromIntegral b - fromIntegral a <= gap + 1
    records :: Word32 -> Word32 -> Int
    records a b = fromIntegral b - fromIntegral a + 1

-- | The records of the file of transactions of a run of transaction
-- numbers ('nearRuns'), in the order of the numbers, each with the record
-- of the number after it: where its outputs start among the outputs of
-- its block, and where the outputs of the next transaction of the block
-- start. The next record is 'Nothing' after the last transaction of the
-- chain.
--
-- One read of one record more than the numbers span; the records of the
-- tip layer come from memory. The numbers come from a file of the index,
-- which the failure names when a number is past the transactions of the
-- chain.
placesOf :: Confirmed -> IndexFile -> [Word32] -> Lookup [(TxPlace, Maybe TxPlace)]
placesOf _ _ [] = pure []
placesOf confirmed source run = do
  records <- V.fromList <$> from low (fromIntegral (maximum run - low) + 2)
  -- Each record evaluated out of the records of the run, which are then
  -- not kept: a run reads up to 129 records for each number asked
  let taken at = case records V.!? at of
        Just !place -> Just place
        Nothing -> Nothing
  forM run $ \number -> do
    let at = fromIntegral (number - low)
        !next = taken (at + 1)
    place <- maybe (defect source (printf "it names transaction %d, and the chain has %d" number confirmed.txCount)) pure (taken at)
    pure (place, next)
  where
    low = minimum run
    -- So many records from a number, or fewer past the last transaction
    -- of the chain: the settled ones and each block of the tip layer come
    -- apart
    from first count
      | count <= 0 = pure []
      | otherwise = do
          got <- confirmed.txPlaces first count
          if null got then pure [] else (got <>) <$> from (first + fromIntegral (length got)) (count - length got)

-- | A transaction with the output that each of its inputs spends and the
-- input that spends each of its outputs: two reads at once, then two for
-- each transaction that spends an output.
fullTx :: Confirmed -> SettledTx -> Lookup TxData
fullTx confirmed found = do
  (prevs, spenders) <- together (prevsOf confirmed.index found) (spendersOf confirmed found)
  pure (settledTxData found prevs spenders)

-- | What haskoin-store keeps of a transaction of a block: at its place in
-- the main chain, never deleted nor replaceable, with the time of its
-- block.
settledTxData :: SettledTx -> IntMap Prev -> IntMap Spender -> TxData
settledTxData found prevs spenders =
  TxData
    { block = BlockRef {height = found.height, position = found.position},
      tx = found.tx,
      prevs,
      deleted = False,
      rbf = False,
      timestamp = fromIntegral found.block.header.timestamp,
      spenders
    }

-- | The outputs that the transactions of a block spend, as the undo data
-- of the block stores them: one list for each transaction but the
-- coinbase. One read of the whole undo data, whose checksum must be the
-- one of the block. None for the first block of the chain.
blockUndo :: Index -> BlockEntry -> Lookup [[StoredOutput]]
blockUndo index entry = case entry.undo of
  Nothing -> pure []
  Just place -> do
    record <- nodeUndo index place
    stored <- orNodeDefect place (decodeStored =<< checkUndo entry.header.prev record)
    unless (length stored + 1 == fromIntegral entry.txCount) $
      nodeDefect place (printf "the undo data has %d transactions, and the block has %d with its coinbase" (length stored) entry.txCount)
    pure stored

-- | The output that each input of a transaction spends, by the index of
-- the input, from its entry of the undo data of its block, of which only
-- that entry is decoded. A settled transaction reads the group of undo
-- entries that holds its entry, with its record in the file of undo
-- groups. A transaction of the tip layer reads the whole undo data,
-- whose checksum must be the one of the block. None for a coinbase.
prevsOf :: Index -> SettledTx -> Lookup (IntMap Prev)
prevsOf index found
  | found.position == 0 = pure IntMap.empty
  | otherwise = case found.block.undo of
      Nothing -> defect TableOfBlocks (printf "it gives no undo data to the block at height %d, which has transactions that spend" found.height)
      Just place
        | found.height <= index.manifest.height -> restorePrevs found . Just =<< groupEntry index found place
        | otherwise -> do
            record <- nodeUndo index place
            restorePrevs found =<< orNodeDefect place (storedOutputsOf (fromIntegral found.position - 1) =<< checkUndo found.block.header.prev record)

-- | The entry of a settled transaction that is not a coinbase, from the
-- undo data of its block at this place: the records of its group and of
-- the next one in one read of the file of undo groups, the bytes of the
-- group in one read of the undo file, whose CRC must be the one of the
-- record, and the entries of the group before the one of the
-- transaction stepped over.
groupEntry :: Index -> SettledTx -> Place -> Lookup [StoredOutput]
groupEntry index found undo = do
  first <- maybe (defect TableOfBlocks (printf "it has no block at height %d" found.height)) pure (index.firstGroups VS.!? fromIntegral found.height)
  at <- maybe (defect TableOfBlocks (printf "it gives %d transactions to the block at height %d, which has transaction %d" found.block.txCount found.height found.position)) pure $
    groupOf index.manifest.undoGroups.groupSize first (fromIntegral found.block.txCount) (fromIntegral found.position)
  records <- orDefect UndoGroupsFile =<< lift (readUndoGroups index.undoGroups index.manifest.undoGroups.groups at.number (if at.lastOfBlock then 1 else 2))
  (group, end) <- case records of
    [group] | at.lastOfBlock -> pure (group, fromIntegral undo.size)
    [group, next] -> pure (group, next.offset)
    _ -> defect UndoGroupsFile (printf "it has no record for group %d" at.number)
  -- The undo data starts with the count of its entries
  when (group.offset == 0 || group.offset >= end || fromIntegral end > undo.size) $
    defect UndoGroupsFile (printf "the records of group %d do not give a place in the undo data of its block" at.number)
  let part = Place {file = undo.file, offset = undo.offset + fromIntegral group.offset, size = fromIntegral (end - group.offset)}
  bytes <- nodeUndoPart index part
  unless (crc32c bytes == group.crc) $
    nodeDefect part "the undo entries there do not have the CRC that the file of undo groups gives them"
  orNodeDefect part (groupOutputsOf at.rank bytes)

-- | The output that each input of a transaction that is not a coinbase
-- spends, from its entry of the undo data of its block: one output for
-- each input, with its script built again.
restorePrevs :: SettledTx -> Maybe [StoredOutput] -> Lookup (IntMap Prev)
restorePrevs found = \case
  Just stored | length stored == length found.tx.inputs -> do
    spent <- orNodeDefect undoPlace (traverse restoreOutput stored)
    pure (IntMap.fromList (zip [0 ..] [Prev {script = output.script, value = output.amount} | output <- spent]))
  _ -> nodeDefect undoPlace (printf "the undo data of transaction %d of the block does not have one output for each of its %d inputs" found.position (length found.tx.inputs))
  where
    undoPlace = fromMaybe found.block.block found.block.undo

-- | The input that spends each output of a transaction, by the index of
-- the output: one read of the file of spenders, then the transaction of
-- each spender. An output that no settled transaction spends has none.
spendersOf :: Confirmed -> SettledTx -> Lookup (IntMap Spender)
spendersOf confirmed found = do
  let outputs = length found.tx.outputs
  numbers <- confirmed.spenders (found.block.firstOutput + fromIntegral found.firstOutput) outputs
  let spent = [(at, spender) | (at, Just spender) <- zip [0 ..] numbers]
  IntMap.fromList . zip (map fst spent) <$> spendersFrom confirmed (const Nothing) [(OutPoint found.txid (fromIntegral at), spender) | (at, spender) <- spent]

-- | The input that spends each output, in the order of the outputs,
-- from the number of the transaction that spends it, which the file of
-- spenders gives: its id, and the index of the input that spends the
-- output.
--
-- The caller may have some spenders already, decoded: the transactions
-- of the block that it reads whole. Of each of the others, the id comes
-- from the table of ids ('idsOf'), and its inputs from its bytes in its
-- block file, walked with no value of the transaction built and no hash,
-- up to the input that spends the last output asked ('inputsSpending').
-- The check stays: an input of the spender spends the output.
--
-- A payout of mainnet has 1,298 spenders, 56 MB. Read, decoded and
-- hashed, they took 46 ms and 163 ms of processor time on 4 cores, warm;
-- the decoder alone 124 ms of processor time, the hash 15 ms and the read
-- 54 ms. Read and walked, with their ids from the table, 11 ms and 35 ms
-- of processor time: the read is most of it. A read of the first 4 kB of
-- each spender, then of the rest when its inputs go on, was slower, warm
-- and cold: 873 of its spenders have inputs past 4 kB.
--
-- Of each spender, only its id and the index of each input that spends
-- an output asked are kept, as soon as it is read: a payout of 4,000
-- outputs has 2,500 spenders, some of 100 kB. The inputs of a spender are
-- walked once, for all the outputs that it spends: a walk for each output
-- would cost the product of the two counts.
spendersFrom :: Confirmed -> (Word32 -> Maybe SettledTx) -> [(OutPoint, Word32)] -> Lookup [Spender]
spendersFrom confirmed known spent = do
  let wanted = IntMap.fromListWith Set.union [(fromIntegral number, Set.singleton outpoint) | (outpoint, number) <- spent]
      inMemory = IntMap.mapMaybeWithKey (\number outpoints -> (\spender -> (spender.txid, decodedInputs spender outpoints)) <$> known (fromIntegral number)) wanted
      outside = IntMap.toList (IntMap.difference wanted inMemory)
  (ids, inputs) <- together (idsOf confirmed SpendersFile (map (fromIntegral . fst) outside)) (inParallel confirmed.index walkedInputs outside)
  let found = IntMap.union inMemory (IntMap.fromList (zip (map fst outside) (zip ids inputs)))
  forM spent $ \(outpoint, number) -> case IntMap.lookup (fromIntegral number) found of
    Nothing -> defect SpendersFile (printf "transaction %d was not read" number)
    Just (txid, byOutpoint) -> case Map.lookup outpoint byOutpoint of
      Just input -> pure Spender {txid, index = input}
      Nothing -> defect SpendersFile (printf "it names transaction %d as the spender of output %d of %s, which none of its inputs spends" number outpoint.index (show (txHashToHex outpoint.hash)))
  where
    -- The index of each input of a decoded spender that spends one of
    -- the outputs
    decodedInputs spender outpoints = Map.fromList [(input.outpoint, at) | (at, input) <- zip [0 ..] spender.tx.inputs, input.outpoint `Set.member` outpoints]
    -- The same from the bytes of a spender, of which nothing is kept:
    -- the inputs are found before the lookup ends
    walkedInputs (number, outpoints) = do
      located <- locateTx confirmed SpendersFile (fromIntegral number)
      raw <- nodeBlock confirmed.index located.place
      inputs <- orNodeDefect located.place (inputsSpending (Set.toList outpoints) raw)
      lift (evaluate (force (Map.fromList inputs)))

-- | The index of the input of a transaction that spends each of some
-- outpoints, from the bytes of the transaction, with no value of it
-- built: 'spendersFrom' walks a spender this way. An outpoint that no
-- input spends has no index.
--
-- The walk reads the outpoint of each input in place: the id of the
-- transaction, in the byte order of the hash, then the index of the
-- output, least significant byte first. It looks the 36 bytes up among
-- the outpoints not found yet only when one of them has that index, and
-- in a map: a spender asked for thousands of its inputs costs a lookup
-- for each, not a pass over those left. Of a script it reads only the
-- size. It stops at the input that spends the last outpoint: the bytes
-- after it are not looked at.
--
-- Of 4,169 spenders of 2,000 transactions at random heights of mainnet,
-- half end the walk by byte 184 and nine in ten by byte 13,897, where
-- half have 665 bytes and one in ten more than 65,738. Their walk took
-- 1.6 µs and 1.9 kB for each transaction, one at a time with the bytes in
-- memory, where a list of the outpoints of all the inputs, matched
-- afterwards through a map of their bytes, took 7.1 µs and 66 kB. Asked
-- for each of their inputs, the 20 spenders of that sample with the
-- most, 1,466 to 5,569, took 0.76 ms each, the list 1.2 ms, and a pass
-- over the outpoints left at each input 26 ms (2026-12-05).
--
-- Refused: bytes that end inside an input walked, and a marker of
-- BIP 144 with another flag than 1.
inputsSpending :: [OutPoint] -> ByteString -> Either String [(OutPoint, Word32)]
inputsSpending wanted raw = do
  -- The version, then the marker of BIP 144 and its flag, if any
  start <- case BS.indexMaybe raw 4 of
    Just 0 | BS.indexMaybe raw 5 == Just 1 -> Right 6
    Just 0 -> Left "the transaction has a marker of BIP 144 with a flag that is not 1"
    _ -> Right 4
  compactSize start (Left insideInputs) $ \count first ->
    inputs count 0 first (Map.fromList [(outpointBytes outpoint, outpoint) | outpoint <- wanted]) []
  where
    insideInputs = "the transaction ends inside its inputs"
    -- The indexes of the outputs asked: the outpoint of an input of
    -- another index is not looked up
    indexes = IntSet.fromList [fromIntegral outpoint.index | outpoint <- wanted]
    inputs :: Int -> Int -> Int -> Map.Map ByteString OutPoint -> [(OutPoint, Word32)] -> Either String [(OutPoint, Word32)]
    inputs count !rank !at left found
      | Map.null left || rank >= count = Right found
      | otherwise = do
          next <- inputEnd rank at
          let bytes = BS.take 36 (BS.drop at raw)
          case if littleEndian (at + 32) 4 `IntSet.member` indexes then Map.lookup bytes left else Nothing of
            Nothing -> inputs count (rank + 1) next left found
            Just outpoint -> inputs count (rank + 1) next (Map.delete bytes left) ((outpoint, fromIntegral rank) : found)
    -- The offset after the input at an offset: its outpoint, the script
    -- after its size, and the sequence
    inputEnd :: Int -> Int -> Either String Int
    inputEnd rank at = compactSize (at + 36) (Left insideInputs) $ \scriptSize script ->
      if scriptSize < 0 || scriptSize > BS.length raw - script - 4
        then Left (printf "the transaction ends inside input %d" rank)
        else Right (script + scriptSize + 4)
    -- The 36 bytes of an outpoint in an input. Not 'encode', which
    -- allocates kilobytes for each
    outpointBytes OutPoint {hash = TxHash hash, index} = SBS.fromShort hash.get <> BS.pack [fromIntegral (index `shiftR` bits) | bits <- [0, 8, 16, 24]]
    -- A number of the compact form of Bitcoin at an offset, given with
    -- the offset after it to a continuation, or the value past the bytes:
    -- no pair is built for each input
    compactSize :: Int -> r -> (Int -> Int -> r) -> r
    compactSize at past continue = case BS.indexMaybe raw at of
      Nothing -> past
      Just 0xfd -> wide 2
      Just 0xfe -> wide 4
      Just 0xff -> wide 8
      Just small -> continue (fromIntegral small) (at + 1)
      where
        wide width
          | at + width >= BS.length raw = past
          | otherwise = continue (littleEndian (at + 1) width) (at + 1 + width)
    {-# INLINE compactSize #-}
    -- A number of some bytes at an offset, least significant byte first,
    -- in a loop from the last byte: a fold over a list of the offsets
    -- allocated the list at each call
    littleEndian :: Int -> Int -> Int
    littleEndian at width = go (at + width - 1) 0
      where
        go i !n
          | i < at = n
          | otherwise = go (i - 1) (n `shiftL` 8 .|. fromIntegral (BS.index raw i))
