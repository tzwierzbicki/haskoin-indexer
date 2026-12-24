{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Tip
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- A block of the tip layer of wallet mode: which of its transactions the
-- wallet keeps, the keys that it pays and spends, its line of
-- @blocks.dat@, and what it changes for each watched address.
--
-- == The problem
--
-- Wallet mode reads every block of the chain through the REST interface
-- of its node ("Haskoin.Indexer.Wallet.Rest.Block") and keeps of it only
-- the transactions that concern the wallet, which it must find among
-- thousands with no value of the heap for each output. And a block of
-- the tip layer may have to be read again: when addresses start to be
-- watched, any block of the layer that pays or spends one of them is
-- read again, so the layer keeps, for each block, the keys of its
-- outputs and of the outputs that it spends (its __key sets__), on the
-- drive ("Haskoin.Indexer.Wallet.Tip.KeySets").
--
-- == The design
--
-- A __pass__ ('passBlock') looks at every transaction of a block and
-- gives each a kind: a wallet transaction when an output, or the output
-- that an input spends, pays a watched address; else a spender record
-- when an input spends an output of a wallet transaction; else none. The
-- outputs and the inputs are read where the scan of the block wrote
-- them, as bytes, with 'Haskoin.Indexer.Wallet.Window.watchedOutput'. An
-- output pays a watched address when its key is watched and its whole
-- script is the address's ("Haskoin.Indexer.Wallet.Window", "The whole
-- script"): the passes, the uses and the effects ask this one question,
-- so that a spend of an output is the wallet's exactly when the output
-- was.
-- Whether an input spends an output of a wallet transaction is asked of
-- the tables of the ids of the wallet transactions that the caller
-- gives (by their first 12 bytes: the store's and those of the other
-- blocks of the layer), then of the wallet transactions of the block
-- itself, by the whole id. A first 12 bytes that another transaction
-- shares can only make a spender record of a transaction that spends
-- nothing of the wallet: a record more, and no spender, which
-- 'effectsOf' finds by the whole id.
--
-- A pass first asks the match kernel in C whether the block may hold a
-- key of the wallet at all ("Haskoin.Indexer.Wallet.Tip.Match"): the
-- lookups of the keys and of the first 12 bytes of the ids above, for
-- the whole block in one call, with no question of the whole script.
-- Nearly every block holds none, and the pass then gives back the kinds
-- that it got without a look at its transactions; 'passBlock' proves that
-- the transaction by transaction pass ('exactPass') would give the same.
-- Any other block goes through 'exactPass', which stays what it was: the
-- kernel only spares the reads of blocks where that pass finds nothing.
--
-- A kind only rises from pass to pass (none, spender record, wallet
-- transaction, 'Haskoin.Indexer.Wallet.Record.higherKind'): the watched
-- keys and the wallet transactions only grow.
-- The caller runs passes until one changes no kind and moves no @u@: on
-- Bitcoin a parent comes before its child in a block and the second pass
-- finds nothing, on Bitcoin Cash a block is in the order of the ids, and
-- a child can come first.
--
-- The __effects__ of a block ('effectsOf') come from its records alone:
-- for each watched key, the outputs that the block pays it and the
-- outputs of it that the block spends, each with its spender, as the
-- address records of the whole index count them; and for each output of
-- a wallet transaction that the block spends, its spender. The number
-- and the place of the transaction of a spent output come from the
-- record of that transaction, which the caller looks up in the layer and
-- in the store ('fundingsWanted'). The records are decoded for this, and
-- a block of the layer keeps no other bytes: 243 blocks of 1.5 MB each
-- would hold 365 MB, and the 531 of a layer far behind the node 797 MB.
module Haskoin.Indexer.Wallet.Tip
  ( -- * A block of the tip layer
    TipBlock (..),
    blockEntryOf,
    holdsAny,

    -- * The passes
    Kinds,
    passBlock,
    exactPass,
    usesOf,
    recordsOf,

    -- * Effects
    Funding (..),
    Spending (..),
    Effects (..),
    noEffects,
    fundingsWanted,
    effectsOf,
  )
where

import Control.Monad (forM)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short qualified as SBS
import Data.Bytewise (encode)
import Data.Containers.ListUtils (nubOrd)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word8)
import Haskoin.Block.Common (BlockHash)
import Haskoin.Indexer.Files.Address.Fold (Changes (..))
import Haskoin.Indexer.Files.Address.Record (Output (..))
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds)
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), addressKeySize)
import Haskoin.Indexer.Scan.Record (BlockScan (..), TxRecord (..))
import Haskoin.Indexer.Scan.Tokens (marked)
import Haskoin.Indexer.Wallet.KeyTable (KeyTable, bytesWords, firstRank, vectorWords, wordsKey)
import Haskoin.Indexer.Wallet.Record (Record (..), RecordKind (..), higherKind, recordTx)
import Haskoin.Indexer.Wallet.Rest.Block (BlockInput (..), BlockOutput (..), CheckedBlock (..), inputsOf, spentScript, txBytes, txCount)
import Haskoin.Indexer.Wallet.Tip.Match (Match (..), blockMatch)
import Haskoin.Indexer.Wallet.Window (Window, watchedKeyOf, watchedOutput, watchedSpent, windowTable)
import Haskoin.Indexer.Work (headerWork)
import Haskoin.Network.Data (KnownChain, Network)
import Haskoin.Store.Data (Prev (..))
import Haskoin.Transaction.Common (OutPoint (..), Satoshi (..), Tx (..), TxHash, TxIn (..), TxOut (..))
import Sediment.Run (recordsBelow)

-- | A block of the tip layer.
data TipBlock = TipBlock
  { hash :: !BlockHash,
    height :: !Int,
    -- | its line of @blocks.dat@
    entry :: !BlockEntry,
    -- | the keys of its outputs, and of the outputs that it spends: 12
    -- bytes each, sorted, each key once, on the drive
    -- ("Haskoin.Indexer.Wallet.Tip.KeySets")
    outputKeys :: !ByteString,
    spentKeys :: !ByteString,
    -- | the kind of each transaction kept, by its index in the block
    kinds :: !Kinds,
    records :: ![Record],
    effects :: !Effects
  }

-- | The kind of each transaction of a block that the wallet keeps, by
-- its index in the block.
type Kinds = IntMap RecordKind

-- | The line of @blocks.dat@ of a block that follows a line (none for the
-- first block of the chain), with the counts and the sums of the whole
-- index ("Haskoin.Indexer.Files.Blocks"). The places in the node's files
-- mean nothing in wallet mode: the block file and its offset are 0, and
-- there is no undo data (its place is all zero); the size of the block
-- is kept, which the answer of a block gives.
blockEntryOf :: Maybe BlockEntry -> CheckedBlock -> BlockEntry
blockEntryOf before block =
  BlockEntry
    { header = block.header,
      block = Place {file = 0, offset = 0, size = BS.length block.bytes},
      undo = Nothing,
      firstTx = maybe 0 (\e -> e.firstTx + e.txCount) before,
      txCount = fromIntegral (txCount block),
      outputCount = fromIntegral scan.outputCount,
      inputCount = fromIntegral scan.inputCount,
      firstOutput = maybe 0 (\e -> e.firstOutput + fromIntegral e.outputCount) before,
      -- What the inputs spend, less what the transactions but the
      -- coinbase pay
      fees = VS.sum (VS.map (\input -> input.spent.value) block.inputs) - (scan.amount - coinbasePaid),
      outputValue = scan.amount,
      minted = coinbasePaid,
      weight = fromIntegral (3 * scan.baseSize + BS.length block.bytes),
      work
    }
  where
    !work = maybe 0 (\e -> e.work) before + headerWork block.header
    scan = block.scan
    coinbasePaid = VS.sum (VS.map (\output -> output.value) (VS.take (block.outputStarts VU.! 1) block.outputs))

-- | Whether a block of the layer pays or spends one of these keys.
holdsAny :: TipBlock -> [AddressKey] -> Bool
holdsAny block = any (\key -> inSet key block.outputKeys || inSet key block.spentKeys)
  where
    inSet (AddressKey short) set =
      let key = SBS.fromShort short
          at = recordsBelow addressKeySize key set
       in BS.take addressKeySize (BS.drop (at * addressKeySize) set) == key

-- | One pass over the transactions of a block: the kinds that the passes
-- before gave, raised where this pass finds more (see the head of the
-- module). The tables hold the first 12 bytes of the ids of the wallet
-- transactions outside the block. It gives exactly what 'exactPass'
-- gives, and asks the match kernel first.
--
-- Why the kinds before are the answer when the kernel says 'NoMatch' and
-- they hold no wallet transaction. In 'exactPass', a transaction is a
-- wallet transaction only when 'watchedOutput' or 'watchedSpent' holds
-- for one of its outputs or inputs, and both need a key byte that is not
-- 0 and a key of the window (@keyedAt@ of "Haskoin.Indexer.Wallet.Window"):
-- 'NoMatch' says that no output and no spent output has both, so no
-- transaction is found a wallet transaction. The set of the ids of the
-- wallet transactions of the block, @own@, starts with those of the
-- kinds before, none, and grows only by a transaction whose kind is then
-- a wallet transaction: a kind of the pass, of which there is none, or a
-- kind before, of which there is none; so it stays empty. An input then
-- spends from the wallet only when the first 12 bytes of its outpoint
-- are in a table, and 'NoMatch' says that none is. So the pass finds
-- nothing for any transaction, inserts no kind, and gives back the kinds
-- before. With a wallet transaction among the kinds before, an input may
-- spend it by its whole id, which no table holds: that block goes through
-- 'exactPass', as every block that the kernel may find something in.
passBlock :: Window -> [KeyTable] -> CheckedBlock -> Kinds -> Kinds
passBlock window tables block before
  | WalletTx `notElem` before && blockMatch (windowTable window) tables block == NoMatch = before
  | otherwise = exactPass window tables block before

-- | 'passBlock' transaction by transaction, with no kernel: the
-- definition of a pass, and the reference that the specs compare
-- 'passBlock' with.
exactPass :: Window -> [KeyTable] -> CheckedBlock -> Kinds -> Kinds
exactPass window tables block before = go 0 (Set.fromList [idBytes at | (at, WalletTx) <- IntMap.toList before]) before
  where
    outputs = VS.unsafeCast block.outputs :: VS.Vector Word8
    inputs = VS.unsafeCast block.inputs :: VS.Vector Word8
    -- The place of the outpoint of an input, read where the scan wrote it
    outpointAt :: Int -> Int
    outpointAt at = fromIntegral (VS.unsafeIndex (VS.unsafeCast block.inputs :: VS.Vector Word32) (10 * at + 8))
    count = txCount block
    idBytes at = encode (block.scan.txs VS.! at).txid
    go :: Int -> Set ByteString -> Kinds -> Kinds
    go !at own kinds
      | at >= count = kinds
      | otherwise =
          let o0 = block.outputStarts VU.! at
              o1 = block.outputStarts VU.! (at + 1)
              p0 = block.inputStarts VU.! at
              p1 = block.inputStarts VU.! (at + 1)
              wallet = any (watchedOutput window block.bytes outputs) [o0 .. o1 - 1] || any (watchedSpent window block.spentBytes inputs) [p0 .. p1 - 1]
              spendsWallet p =
                let place = outpointAt p
                    (a, b, c) = bytesWords block.bytes place
                 in any (\table -> firstRank table a b c >= 0) tables || (not (Set.null own) && Set.member (BS.take 32 (BS.drop place block.bytes)) own)
              found
                | wallet = Just WalletTx
                | any spendsWallet [p0 .. p1 - 1] = Just SpenderRecord
                | otherwise = Nothing
              kinds' = maybe kinds (\kind -> IntMap.insertWith higherKind at kind kinds) found
              own' = if IntMap.lookup at kinds' == Just WalletTx then Set.insert (idBytes at) own else own
           in go (at + 1) own' kinds'

-- | The watched keys that the wallet transactions of a block pay: its
-- uses of the window, which "Haskoin.Indexer.Wallet.Window.noteUses"
-- counts.
usesOf :: Window -> CheckedBlock -> Kinds -> [AddressKey]
usesOf window block kinds =
  nubOrd
    [ wordsKey (vectorWords outputs (32 * o + 16))
    | (at, WalletTx) <- IntMap.toList kinds,
      o <- [block.outputStarts VU.! at .. block.outputStarts VU.! (at + 1) - 1],
      watchedOutput window block.bytes outputs o
    ]
  where
    outputs = VS.unsafeCast block.outputs :: VS.Vector Word8

-- | The records of the transactions that a block keeps, by their index,
-- with copies of their bytes, so that they do not hold the block.
recordsOf :: BlockEntry -> CheckedBlock -> Kinds -> [Record]
recordsOf entry block kinds =
  [ Record
      { number = entry.firstTx + fromIntegral at,
        position = fromIntegral at,
        firstOutput = fromIntegral (block.outputStarts VU.! at),
        kind,
        txid = (block.scan.txs VS.! at).txid,
        raw = BS.copy (txBytes block at),
        prevs = [Prev {script = BS.copy (spentScript block input), value = Satoshi input.spent.value} | input <- VS.toList (inputsOf block at)]
      }
  | (at, kind) <- IntMap.toList kinds
  ]

-- | Where a transaction is, as its record gives it: its number, the
-- position of its first output in its block, and its kind.
data Funding = Funding
  { number :: !Word32,
    firstOutput :: !Word32,
    kind :: !RecordKind
  }
  deriving (Eq, Show)

-- | An output of a wallet transaction that an input spends: the number
-- of the transaction and the index of the output, then the number of
-- the spender and the index of its input.
data Spending = Spending
  { funding :: !Word32,
    output :: !Word32,
    spender :: !Word32,
    input :: !Word32
  }
  deriving (Eq, Ord, Show)

-- | What a block changes: for each watched key that it pays or spends
-- from, by rising key, its changes; and the spender of each output of a
-- wallet transaction that it spends, rising.
data Effects = Effects
  { changes :: ![Changes],
    spendings :: ![Spending]
  }
  deriving (Eq, Show)

-- | No change.
noEffects :: Effects
noEffects = Effects {changes = [], spendings = []}

-- | The ids of the transactions whose outputs the records spend, each
-- once: the caller gives 'effectsOf' where each one that the wallet
-- keeps is.
fundingsWanted :: forall n. (KnownChain n) => Network n -> [Record] -> Either String [TxHash]
fundingsWanted _ records = do
  txs <- mapM (recordTx @n) records
  pure (nubOrd [input.outpoint.hash | (record, tx) <- zip records txs, record.position > 0, input <- tx.inputs])

-- | The effects of the records of a block (see the head of the module),
-- given where each transaction that they spend from is, when the wallet
-- keeps it. An output of a watched key spent from a transaction that
-- the wallet does not keep is left out when the key is unknown: its
-- past is in folded blocks, and its record is never answered. For any
-- other key it is a defect, with the reason: the wallet kept every
-- transaction that paid it.
effectsOf ::
  forall n.
  (KnownChain n) =>
  Network n ->
  AddressKinds ->
  Window ->
  Set AddressKey ->
  Map TxHash Funding ->
  [Record] ->
  Either String Effects
effectsOf _ kinds window unknown fundings records = do
  perRecord <- forM records $ \record -> do
    tx <- recordTx @n record
    let paid =
          [ (key, Output {tx = record.number, position = record.firstOutput + vout, amount = marked tokens out.value.get})
          | record.kind == WalletTx,
            (vout, out) <- zip [0 ..] tx.outputs,
            Just (key, tokens) <- [watchedKeyOf kinds window out.script]
          ]
        inputs = if record.position == 0 then [] else zip3 [0 ..] tx.inputs record.prevs
    spent <- fmap catMaybes . forM inputs $ \(_, input, prev) -> case watchedKeyOf kinds window prev.script of
      Just (key, tokens) -> case Map.lookup input.outpoint.hash fundings of
        Just at -> pure (Just (key, (Output {tx = at.number, position = at.firstOutput + input.outpoint.index, amount = marked tokens prev.value.get}, record.number)))
        Nothing
          | Set.member key unknown -> pure Nothing
          | otherwise -> Left ("transaction " <> show record.number <> " spends an output of a watched address from a transaction that the wallet does not keep")
      Nothing -> pure Nothing
    let spendings =
          [ Spending {funding = at.number, output = input.outpoint.index, spender = record.number, input = index}
          | (index, input, _) <- inputs,
            Just at <- [Map.lookup input.outpoint.hash fundings],
            at.kind == WalletTx
          ]
    pure (paid, spent, spendings)
  let funded = Map.fromListWith (flip (<>)) [(key, [output]) | (paid, _, _) <- perRecord, (key, output) <- paid]
      spentBy = Map.fromListWith (flip (<>)) [(key, [one]) | (_, spent, _) <- perRecord, (key, one) <- spent]
      keys = Map.keys (Map.union (() <$ funded) (() <$ spentBy))
  pure
    Effects
      { changes = [Changes {key, funded = Map.findWithDefault [] key funded, spent = Map.findWithDefault [] key spentBy} | key <- keys],
        spendings = Set.toAscList (Set.fromList [s | (_, _, spendings) <- perRecord, s <- spendings])
      }
