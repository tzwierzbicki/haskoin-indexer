{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Layers
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The layers of an answer, joined: the settled files, the tip layer
-- above them and the mempool layer over both (@docs\/design\/layers.md@, "The
-- three layers of an answer"), the summaries of new blocks, whose inputs
-- spend outputs of the first two, and the outputs that unconfirmed
-- transactions spend, which may be in any of the three.
--
-- == The design
--
-- t'Layers' is one immutable value: the open index, the tip layer that
-- extends its last settled block, and the mempool of the chain of both
-- ("Haskoin.Indexer.Layers.Mempool"). A question takes one value and
-- answers from it alone, so its answer never mixes two states of the
-- chain, nor a block with a mempool that still has its transactions.
--
-- The value also holds where its chain switched to the one-minute blocks
-- of Bitcoin Cash, which the subsidy of a block and the report of
-- @\/health@ follow from ("Haskoin.Indexer.FasterBlocks"). It is a fact
-- of the chain, so the functions that make a value with another chain
-- find it ('chainLayers', 'setTip'), and a question reads it. The
-- constructor is not exported, so that no value is made without the
-- switch of its chain. A record update of the tip layer would still keep
-- the switch of the chain before: 'setTip' is the way to change it.
--
-- 'confirmed' gives the readers of "Haskoin.Indexer.Settled.Confirmed"
-- the facts of both layers: the facts of a settled block come from the
-- settled files, those of a block of the tip layer from memory, and the
-- spender of a settled output from the tip layer when a block of the
-- tip layer spends it.
--
-- 'summarise' makes the summaries of blocks that extend the best block of
-- the layers ("Haskoin.Indexer.Scan.Summary"). The kernel scans them, on
-- all the cores, and then each spend record is found: in the settled
-- files or the tip layer, through 'confirmed', or in a block of the same
-- call, which a block can spend from, its own block included, before or
-- after the spender (edge case 8 of @docs\/design\/edge-cases.md@). Blocks that are
-- summarised together are summarised from one value of the layers, so a
-- start that summarises 100 blocks sorts the records of the tip layer a
-- few times and not 100 times.
--
-- 'coinsOf' finds the outputs that unconfirmed transactions spend, for the
-- mempool layer: in the transactions themselves, which may spend each
-- other, in the mempool layer, or in the confirmed chain, each
-- transaction of which is read once, several at once.
module Haskoin.Indexer.Layers
  ( Layers (settled, tip, mempool, switched),
    settledLayers,
    chainLayers,
    setTip,
    setMempool,
    indexBelow,
    confirmed,
    NewBlock (..),
    summarise,
    blockTxsOf,
    coinsOf,
    tipHoldsTx,
  )
where

import Control.Applicative ((<|>))
import Control.Concurrent (getNumCapabilities)
import Control.DeepSeq (force)
import Control.Exception (evaluate)
import Control.Monad (unless, zipWithM)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), throwE)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short (fromShort, toShort)
import Data.Containers.ListUtils (nubOrd)
import Data.List (partition, sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Vector.Storable qualified as VS
import Data.Word (Word32)
import Haskoin.Block.Common (BlockHeader, BlockHeight)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), blockAt, blockHashAt, heightOfHash, heightOfTx, holdsTx, spanOfTx, txSpan)
import Haskoin.Indexer.Files.IdTable (decodeIdRecord)
import Haskoin.Indexer.Files.Manifest (GroupsFile (..), Manifest (..))
import Haskoin.Indexer.Files.Spenders (readSpenders)
import Haskoin.Indexer.Files.Txids (idPrefix)
import Haskoin.Indexer.Files.Txs (encodeTxPlace, readTxPlaces)
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds)
import Haskoin.Indexer.Layers.Mempool (Coin (..), Mempool, emptyMempool)
import Haskoin.Indexer.Layers.Mempool qualified as Mempool
import Haskoin.Indexer.Layers.Tip
import Haskoin.Indexer.Node.BlockFiles (Place)
import Haskoin.Indexer.Node.BlocksFolder (pooled)
import Haskoin.Indexer.Scan.BuildRecord (BlockRecords (..), BlockResult (..), IdPrefix (..), SpendRecord (..), TxPlace (..), WholeId (..))
import Haskoin.Indexer.Scan.Summary
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..), settledIdBytes, settledIds, settledPlaceRecords, settledTxids, settledTxidsAt, switchOfBlocks)
import Haskoin.Indexer.Settled.Index
import Haskoin.Indexer.Settled.Txs (Located (..), SettledTx (..), decodeSettledTx, findTx, idsOf, locateTx, txidOf)
import Haskoin.Network.Data (KnownChain, Net)
import Haskoin.Transaction.Common (OutPoint (..), Satoshi (..), Tx (..), TxHash (..), TxIn (..), TxOut (..), decodeTx)
import Haskoin.Util (encodeHex)
import Text.Printf (printf)

-- | The layers of an answer: see the head of the module.
data Layers (n :: Net) = Layers
  { settled :: !(Index n),
    -- | the tip layer, which extends the last settled block of the index
    tip :: !Tip,
    -- | the unconfirmed transactions, which spend outputs of the chain of
    -- the two other layers or of each other
    mempool :: !(Mempool n),
    -- | The height of the block that switched the chain of the first two
    -- layers to one-minute blocks, if it has, on Bitcoin Cash from May
    -- 2027: found when the chain changes, in the thread that changes it,
    -- so that no question searches it (the head of the module).
    switched :: !(Maybe BlockHeight)
  }

-- | The layers of an index with no block above its last settled block,
-- and no mempool.
settledLayers :: Index n -> Layers n
settledLayers index = chainLayers index (emptyTip (indexBelow index)) (emptyMempool index.network)

-- | The layers of an index, of a tip layer that extends its last settled
-- block and of a mempool, with the switch of their chain searched from
-- the times of its blocks ('Haskoin.Indexer.FasterBlocks.chainSwitch'):
-- at a start, and after a fold or a join, which open another index.
chainLayers :: Index n -> Tip -> Mempool n -> Layers n
chainLayers settled tip mempool = Layers {settled, tip, mempool, switched = switchOfBlocks settled.network (entryOf settled tip) Nothing (tipHeight tip)}

-- | The layers with another tip layer above the same settled block:
-- blocks left the chain, or joined it. The switch of the chain is kept
-- while the new chain holds the block that made it, and searched again
-- otherwise ('Haskoin.Indexer.FasterBlocks.switchAfter'): the highest
-- block that both chains hold is found here, from the hashes of the two
-- tip layers, so that no caller can name a wrong one.
setTip :: Tip -> Layers n -> Layers n
setTip tip layers = Layers {settled = layers.settled, tip, mempool = layers.mempool, switched}
  where
    switched = switchOfBlocks layers.settled.network (entryOf layers.settled tip) (Just (layers.switched, kept)) (tipHeight tip)
    kept = (tipBelow tip).height + fromIntegral (length (takeWhile id (zipWith (==) (hashes layers.tip) (hashes tip))))
    hashes = map (\block -> block.hash) . tipBlocks

-- | The layers with another mempool, over the same chain: nothing of the
-- chain is read.
setMempool :: Mempool n -> Layers n -> Layers n
setMempool mempool layers = Layers {settled = layers.settled, tip = layers.tip, mempool, switched = layers.switched}

-- | The entry of the block at a height of the chain of an index and of
-- the tip layer above it: from the table of blocks for a settled block,
-- from memory for a block of the tip layer.
entryOf :: Index n -> Tip -> BlockHeight -> Maybe BlockEntry
entryOf index tip height
  | height <= (tipBelow tip).height = blockAt index.blocks height
  | otherwise = tipEntry tip height

-- | The last settled block of an index, as the block below a tip layer.
indexBelow :: Index n -> Below
indexBelow index =
  Below
    { height = index.manifest.height,
      hash = index.manifest.hash,
      txCount = index.manifest.txCount,
      outputCount = index.manifest.outputCount
    }

-- | The confirmed chain of both layers: see the head of the module.
confirmed :: Layers n -> Confirmed n
confirmed layers =
  Confirmed
    { index,
      best = tipHeight tip,
      txCount = tipTxCount tip,
      switched = layers.switched,
      entryAt = entryOf index tip,
      heightOfHash = \hash -> tipHeightOfHash tip hash <|> heightOfHash index.blocks hash,
      hashAt = \height -> if height <= below.height then blockHashAt index.blocks height else tipHashAt tip height,
      heightOfTx = \number -> if number < below.txCount then heightOfTx index.blocks number else tipHeightOfTx tip number,
      blockOfTx = \number ->
        if number < below.txCount
          then spanOfTx index.blocks number
          else (\height -> txSpan height <$> tipEntry tip height) =<< tipHeightOfTx tip number,
      idBytes = joined below.txCount (settledIdBytes index) (idBytesAtTip tip),
      placeRecords = joined below.txCount (settledPlaceRecords index) (\first count -> pure (tipPlaceRecords tip first count)),
      txPlaces = \number count ->
        if number < below.txCount
          then orDefect TxsFile =<< lift (readTxPlaces index.txs below.txCount number count)
          else pure (tipTxPlaces tip number count),
      ids = \numbers -> do
        -- Those of settled transactions from the table, those of the tip
        -- layer from memory, then each in its place
        -- (all settled, as for any block below the tip: no split)
        if all (< below.txCount) numbers
          then settledIds index numbers
          else do
            let (low, high) = partition (< below.txCount) numbers
            settled <- if null low then pure [] else settledIds index low
            atTip <- zipWithM tipId high (tipIds tip high)
            pure (inTurn (< below.txCount) numbers settled atTip),
      spenders = \first count -> do
        settled <-
          if first < below.outputCount
            then orDefect SpendersFile =<< lift (readSpenders index.spenders below.txCount first count)
            else pure (replicate count Nothing)
        pure (zipWith (<|>) settled (tipSpenders tip first count)),
      txids = \prefix -> (tipTxids tip prefix <>) <$> settledTxids index prefix,
      txidsAt = \prefix height ->
        if height <= below.height
          then settledTxidsAt index prefix height
          else pure (maybe [] (\entry -> filter (holdsTx entry) (tipTxids tip prefix)) (tipEntry tip height)),
      heldAbove = not . null . tipTxids tip,
      spentAbove = tipSpendsAny tip
    }
  where
    index = layers.settled
    tip = layers.tip
    below = tipBelow tip

-- | Records of transactions that follow each other, from the one of a
-- number, so many of them: those of the settled ones, whose count is
-- given, from their file, and the others from the tip layer.
joined :: Word32 -> (Word32 -> Int -> Lookup ByteString) -> (Word32 -> Int -> Lookup ByteString) -> Word32 -> Int -> Lookup ByteString
joined settledCount settled atTip first count
  | count <= low = settled first count
  | low <= 0 = atTip first count
  | otherwise = (<>) <$> settled first low <*> atTip settledCount (count - low)
  where
    low = fromIntegral settledCount - fromIntegral first

-- | The ids of transactions of the tip layer that follow each other, as
-- the table of ids would hold them.
idBytesAtTip :: Tip -> Word32 -> Int -> Lookup ByteString
idBytesAtTip tip first count = BS.concat <$> from first count
  where
    -- The layer gives those of one block at a time, in its own memory
    from number left
      | left <= 0 = pure []
      | BS.null ids = noTipRecord number
      | otherwise = (ids :) <$> from (number + fromIntegral got) (left - got)
      where
        ids = tipIdBytes tip number left
        got = BS.length ids `div` 32

-- | The places of transactions of the tip layer that follow each other, as
-- the file of transactions would hold them: fewer at the end of the chain.
tipPlaceRecords :: Tip -> Word32 -> Int -> ByteString
tipPlaceRecords tip first count = BS.concat (map encodeTxPlace (from first count))
  where
    -- The layer gives those of one block at a time
    from number left = case tipTxPlaces tip number left of
      [] -> []
      places -> places <> from (number + fromIntegral (length places)) (left - length places)

-- | The defect of a transaction of the chain that the tip layer lacks.
noTipRecord :: Word32 -> Lookup a
noTipRecord number = defect TableOfIds (printf "the tip layer has no record for transaction %d" number)

-- | The id of a transaction of the tip layer, from its record in memory.
tipId :: Word32 -> Maybe WholeId -> Lookup TxHash
tipId number = \case
  Just (WholeId bytes) -> orDefect TableOfIds (decodeIdRecord (fromShort bytes))
  Nothing -> noTipRecord number

-- | The values of numbers, in the order of the numbers, from the values
-- of the numbers that pass a test and those of the others, each list in
-- the order of its numbers.
inTurn :: (Word32 -> Bool) -> [Word32] -> [a] -> [a] -> [a]
inTurn passes = go
  where
    go (number : rest) (one : others) failed | passes number = one : go rest others failed
    go (number : rest) passed (one : others) | not (passes number) = one : go rest passed others
    go _ _ _ = []

-- | A block that extends the chain, as the node's files hold it: its
-- header and place, the count of its transactions that the block file
-- gives, the work of its chain, its bytes, and each undo record whose
-- checksum fits it, by its place, with its bytes, the checksum included.
-- Two blocks with one parent can fit the same undo records: the scan
-- keeps the one that holds the spent outputs of the block.
data NewBlock = NewBlock
  { header :: !BlockHeader,
    place :: !Place,
    txCount :: !Int,
    work :: !Integer,
    bytes :: !ByteString,
    undo :: ![(Place, ByteString)]
  }

-- | The summaries of blocks that extend the best block of the layers, the
-- first one directly and each other one the block before it, in their
-- order: see the head of the module. 'summarise' numbers them: their
-- heights, their transactions and their outputs follow those of the
-- layers.
summarise :: (KnownChain n) => Layers n -> AddressKinds -> [NewBlock] -> Lookup [Summary]
summarise layers kinds blocks = do
  cores <- lift getNumCapabilities
  scans <- ExceptT (sequence <$> pooled cores (numbered blocks) scan)
  let counted = withOutputs (tipOutputCount layers.tip) scans
      batch = Map.fromList [(scanned.at.height, (scanned, ranksOf scanned)) | scanned <- counted]
  mapM (\scanned -> summaryOf scanned <$> foundSpends (confirmed layers) batch scanned) counted
  where
    -- The undo entries of a block are cut into the groups of the settled
    -- file of undo groups, to which a fold appends them
    groupSize = layers.settled.manifest.undoGroups.groupSize
    -- Each block at its height, with the number of its first transaction
    numbered = go (tipHeight layers.tip + 1) (tipTxCount layers.tip)
      where
        go _ _ [] = []
        go height firstTx (block : rest) =
          (block, \undo -> BlockAt {header = block.header, block = block.place, undo = Just undo, height, txCount = block.txCount, firstTx, firstOutput = 0, work = block.work})
            : go (height + 1) (firstTx + fromIntegral block.txCount) rest
    scan (block, at) = do
      tries <- mapM (\(place, undo) -> evaluate (scanSummary kinds groupSize (at place) block.bytes undo)) block.undo
      pure $ case ([scanned | Right scanned <- tries], [why | Left why <- tries]) of
        ([one], _) -> Right one
        (one : more, _) | all (\other -> other.at.undo == one.at.undo || sameUndo block one other) more -> Right one
        (_ : _ : _, _) -> Left (NodeDefect block.place "several undo records of the node's files fit the block and hold its spent outputs")
        ([], why : _) -> Left (NodeDefect block.place why)
        ([], []) -> Left (NodeDefect block.place "no undo record of the node's files fits the block")
    -- Two undo records with the same bytes: the node wrote one twice
    sameUndo block one other = lookup one.at.undo undos == lookup other.at.undo undos
      where
        undos = [(Just place, bytes) | (place, bytes) <- block.undo]
    -- The number of the first output of each block, from the count of
    -- outputs of the scan of the block before it
    withOutputs _ [] = []
    withOutputs firstOutput (scanned : rest) =
      let at = scanned.at
       in Scanned
            { at = BlockAt {header = at.header, block = at.block, undo = at.undo, height = at.height, txCount = at.txCount, firstTx = at.firstTx, firstOutput, work = at.work},
              records = scanned.records,
              spent = scanned.spent,
              bytes = scanned.bytes
            }
            : withOutputs (firstOutput + fromIntegral scanned.records.totals.outputCount) rest

-- | The ranks of the transactions of a scanned block, by the first 8
-- bytes of their ids, in their order: a spend finds the transaction that
-- it spends in a block of the batch with one search.
ranksOf :: Scanned -> Map IdPrefix [Int]
ranksOf scanned = Map.fromListWith (flip (<>)) [(prefix, [rank]) | (rank, prefix) <- zip [0 ..] (VS.toList scanned.records.txIds)]

-- | The output that each spend record of a scanned block spends, in their
-- order: in a block of the batch when the record names the height of one,
-- or else in the confirmed chain. Each block of the batch comes with the
-- ranks of its transactions ('ranksOf').
foundSpends ::
  forall n.
  (KnownChain n) =>
  Confirmed n ->
  Map BlockHeight (Scanned, Map IdPrefix [Int]) ->
  Scanned ->
  Lookup [Found]
foundSpends chain batch scanned = do
  let spends = VS.toList scanned.records.spends
      outside = nubOrd [(spend.txid, spend.height) | spend <- spends, Map.notMember spend.height batch]
  located <- Map.fromList . zip outside <$> inParallel chain.index (locatedAt chain) outside
  mapM (foundOf located) spends
  where
    foundOf located spend = case Map.lookup spend.height batch of
      Just (block, ranks) -> inBatch block ranks spend
      Nothing -> case Map.findWithDefault [] (spend.txid, spend.height) located of
        [one] -> outputOf one spend
        [] -> missing spend
        several -> do
          wanted <- spentTxid spend
          ids <- idsOf chain TxidsFile (map (\candidate -> candidate.number) several)
          case [candidate | (candidate, txid) <- zip several ids, txid == wanted] of
            candidate : _ -> outputOf candidate spend
            [] -> missing spend
    outputOf located spend = do
      unless (fromIntegral spend.output < located.outputs) $ beyond spend
      let position = located.firstOutput + spend.output
      pure Found {tx = located.number, position, output = located.block.firstOutput + fromIntegral position}
    -- A block of the batch: any of its transactions but the spender.
    -- One rule for every network: a block of Bitcoin Cash, in the order
    -- of the ids, may spend an output of a transaction after the spender.
    -- On Bitcoin, where a block spends only outputs of transactions
    -- before the spender, a later transaction with the same 8 bytes of id
    -- is told apart by the whole ids below. A transaction never spends
    -- its own outputs: its id is a hash of its inputs.
    inBatch block ranks spend = do
      let candidates =
            [ rank
            | rank <- Map.findWithDefault [] spend.txid ranks,
              block.at.firstTx + fromIntegral rank /= spend.spender
            ]
      rank <- case candidates of
        [one] -> pure one
        [] -> missing spend
        several -> do
          wanted <- spentTxid spend
          ids <- mapM (\rank -> (,) rank <$> txidIn block rank) several
          maybe (missing spend) pure (lookup wanted [(txid, rank) | (rank, txid) <- ids])
      (_, outputs) <- maybe (missing spend) pure (txBytes block rank)
      unless (fromIntegral spend.output < outputs) $ beyond spend
      let place = block.records.txPlaces VS.! rank
          position = place.firstOutput + spend.output
      pure Found {tx = block.at.firstTx + fromIntegral rank, position, output = block.at.firstOutput + fromIntegral position}
    -- The whole id of the transaction that an input spends, from the
    -- spender in the bytes of the block
    spentTxid spend = do
      let rank = fromIntegral (spend.spender - scanned.at.firstTx)
      tx <- fst <$> txIn scanned rank
      case drop (fromIntegral spend.input) tx.inputs of
        input : _ -> pure input.outpoint.hash
        [] -> nodeDefect scanned.at.block (printf "transaction %d of the block has no input %d" rank spend.input)
    txidIn block rank = snd <$> txIn block rank
    txIn :: Scanned -> Int -> Lookup (Tx n, TxHash)
    txIn block rank = case txBytes block rank of
      Just (raw, outputs) -> orNodeDefect block.at.block (decodeSettledTx outputs raw)
      Nothing -> nodeDefect block.at.block (printf "the block has no transaction %d" rank)
    -- No transaction of the chain fits what the block and its undo data
    -- say of a spent output. The merkle root proves the block, but the
    -- checksum of the undo data proves only the parent of its block: the
    -- record can be the one of a rival block of the same shape
    -- ("Haskoin.Indexer.Node.UndoFiles"). So when the spent output is in
    -- a settled block, the index or the undo data is wrong, and nothing
    -- here tells which.
    missing :: SpendRecord -> Lookup a
    missing spend
      | spend.height <= chain.index.manifest.height =
          throwE . Disagreement $
            printf
              "an input of the block at height %d spends a transaction whose id starts with %s, which the undo data places in the block at height %d, where the index has no such transaction. --check-database tells whether a sorted file of the index is damaged."
              scanned.at.height
              (prefixHex spend.txid)
              spend.height
      | otherwise =
          nodeDefect scanned.at.block $
            printf
              "an input of the block at height %d spends a transaction whose id starts with %s, which the undo data of the block places in the block at height %d, and that block holds no such transaction"
              scanned.at.height
              (prefixHex spend.txid)
              spend.height
    prefixHex (IdPrefix bytes) = T.unpack (encodeHex (fromShort bytes))
    beyond :: SpendRecord -> Lookup ()
    beyond spend =
      nodeDefect scanned.at.block $
        printf "an input spends output %d of a transaction of the block at height %d, which does not have it" spend.output spend.height

-- | The transactions of the confirmed chain whose id starts with these 8
-- bytes, in the block at this height: from the tip layer or from the one
-- file of ids that holds the block.
locatedAt :: Confirmed n -> (IdPrefix, BlockHeight) -> Lookup [Located]
locatedAt chain (prefix, height) = mapM (locateTx chain TxidsFile) =<< chain.txidsAt prefix height

-- | The transactions of a new block, with their ids, in their order, from
-- its bytes and the places that its summary gives: what the mempool layer
-- drops when the block joins the chain
-- ('Haskoin.Indexer.Layers.Mempool.afterBlock'). Each is decoded and
-- hashed again: the summary keeps 8 bytes of each id only.
blockTxsOf :: (KnownChain n) => NewBlock -> Summary -> Either String [(TxHash, Tx n)]
blockTxsOf block summary = mapM txAt (zip offsets (drop 1 offsets <> [BS.length block.bytes]))
  where
    offsets = [fromIntegral place.offset | place <- VS.toList summary.places]
    txAt (start, end) = do
      let raw = BS.take (end - start) (BS.drop start block.bytes)
      tx <- decodeTx raw
      txid <- txidOf raw tx
      pure (txid, tx)

-- | The output that each input of some transactions spends, by the output
-- that it names: found among the outputs that a lookup gives, those of
-- the transactions that come with them, which may spend each other, then
-- in the mempool layer, then in the confirmed chain. An output that none
-- of them has is missing from the map: its spender cannot join the
-- mempool.
--
-- An output in memory is read from the bytes of its transaction, with no
-- decode ('Haskoin.Indexer.Layers.Outputs.outputIn'): the children of a
-- parent of many outputs cost each a lookup, not a decode of the parent.
-- Each transaction of the chain that is spent from is read once, several
-- at once, its outputs walked once for all those that are spent, and
-- only those are kept of it.
coinsOf :: (KnownChain n) => Layers n -> (OutPoint -> Maybe Coin) -> [Tx n] -> Lookup (Map OutPoint Coin)
coinsOf layers given txs = do
  let outpoints = nubOrd [input.outpoint | tx <- txs, input <- tx.inputs]
      inMemory = Map.fromList [(outpoint, coin) | outpoint <- outpoints, Just coin <- [given outpoint <|> Mempool.outputOf layers.mempool outpoint]]
      parents = Map.fromListWith (<>) [(outpoint.hash, [outpoint.index]) | outpoint <- outpoints, Map.notMember outpoint inMemory]
  found <- inParallel layers.settled fromChain (Map.toList parents)
  pure (Map.union inMemory (Map.fromList (concat found)))
  where
    chain = confirmed layers
    fromChain (txid, wanted) =
      findTx chain txid >>= \case
        Nothing -> pure []
        Just found -> lift (evaluate (force [(OutPoint txid at, Coin {value = output.value.get, script = toShort output.script}) | (at, output) <- itemsAt wanted found.tx.outputs]))

-- | Whether a block of the tip layer holds the transaction of an id, from
-- memory: the ids of the layer that start with its first 8 bytes, each
-- whole. A transaction that a hint of the node names and that a block of
-- the tip layer holds is not asked of the node
-- ("Haskoin.Indexer.Follow.Node").
tipHoldsTx :: Tip -> TxHash -> Bool
tipHoldsTx tip txid = Just (WholeId txid.get.get) `elem` tipIds tip (tipTxids tip (idPrefix txid))

-- | The items of a list at some indexes, with their indexes, in the order
-- of the list: one walk of the list, which stops at the last index.
itemsAt :: [Word32] -> [a] -> [(Word32, a)]
itemsAt wanted = go 0 (nubOrd (sort wanted))
  where
    go at (next : later) (item : rest)
      | at == next = (at, item) : go (at + 1) later rest
      | otherwise = go (at + 1) (next : later) rest
    go _ _ _ = []
