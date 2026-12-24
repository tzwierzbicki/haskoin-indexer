{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Settled.Rows
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The rows of a page of an address: its transactions, or its unspent
-- outputs, from what its records name to what an answer makes of them.
--
-- == The problem
--
-- The records of an address name transactions by their numbers, and
-- outputs by their positions in their blocks
-- ("Haskoin.Indexer.Settled.Addresses"). An answer of the wallet wants
-- ids, places in the chain, and for an unspent output its index in its
-- transaction, its script and its address. A page has up to 200,000 rows,
-- and a question up to some hundred addresses.
--
-- == The design
--
-- The id of a transaction comes from the table of ids, its place in the
-- chain from the table of blocks, in memory, and the index of an output
-- from its record ("Haskoin.Indexer.Scan.OutputIndex"). An output past the
-- first 2,047 of its transaction has no index there: it comes from where
-- the outputs of the transaction start, in the file of transactions. No transaction is read from the node's files: an address
-- can have millions of unspent outputs, and the transactions of a page of
-- 200,000 of them took most of its time.
--
-- The outputs of all the addresses of a question are first one list, in
-- the order of the answer ('mergeNewest'): the offset and the limit are
-- then two ranks of it, and transactions of different addresses that lie
-- near each other share their reads.
--
-- A page is cut into parts of some hundred rows, several at once. A part
-- fills one array of rows, and makes of it what the caller asks, on its own
-- thread: the JSON of the rows, or their values for a caller in Haskell. So
-- no row is a value of the heap on its way to the JSON, and nothing but the
-- JSON is kept until the page is done. The parts are the chunks that the
-- server sends.
--
-- The kernel fills the rows of a part, with their reads
-- ("Haskoin.Indexer.Kernel.Rows"): in Haskell, a read of one id cost four
-- times its call of the system. The kernel leaves a part that has a row it
-- does not decide: an id that is not in the memory of the system, a
-- transaction of the tip layer, an output whose record does not give its
-- index, and every defect. This module then fills the whole part: it takes
-- the transactions by runs of numbers near each other ('nearRunsIn'), with
-- one read of the ids for a run, and waits for the drive for several runs
-- at once.
--
-- == The script of an unspent output
--
-- It is the script of the address that the question asks. The record
-- holds the outputs whose script has the key of the address, the first 12
-- bytes of the SHA-256 of the script ("Haskoin.Indexer.Scan.AddressKey").
-- A script has a key only when haskoin-core gives it an address, and it is
-- then the script that haskoin-core makes of that address, byte for byte:
-- each kind of address of the Bitcoin networks is one form with the
-- shortest pushes, and the same form with longer pushes has no address. So
-- the script of every output of the record is the script of the address,
-- unless two scripts share the first 12 bytes of their SHA-256, which
-- takes about 2^48 tries to someone who makes both
-- (@docs\/design\/choices.md@, "Why these choices"). Each output was once
-- checked against its transaction, but that check compared the same 12
-- bytes, and found no such pair either.
--
-- On Bitcoin Cash, the script field of an output that holds tokens starts
-- with a token prefix, which the address does not give: haskoin-store
-- gives the whole field, and the wallet tells such an output by its
-- first byte. Its record has the mark of "Haskoin.Indexer.Scan.Tokens"
-- in its amount, and only an output with the mark has its transaction
-- read from the node's files, for its field (@docs\/design\/edge-cases.md@,
-- edge case 11).
module Haskoin.Indexer.Settled.Rows
  ( -- * The transactions of an address
    txParts,
    txRefsOf,

    -- * Unspent outputs
    Owner (..),
    ownerOf,
    OutputRows (..),
    unspentParts,
    unspentsOf,
    unspentValues,
  )
where

import Control.Monad (foldM)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), except)
import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short (fromShort)
import Data.ByteString.Unsafe (unsafeIndex, unsafeUseAsCString)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.Maybe (isJust)
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Vector.Storable.Mutable qualified as VSM
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word8)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Haskoin.Address (Address, scriptToAddressBS)
import Haskoin.Indexer.Files.Address.Record (Output (..), columnsOf)
import Haskoin.Indexer.Files.Blocks (TxSpan (..))
import Haskoin.Indexer.Files.IdTable (decodeIdRecord, idRecordSize)
import Haskoin.Indexer.Files.Manifest (Manifest (..))
import Haskoin.Indexer.Files.Txs (txPlaceSize)
import Haskoin.Indexer.Kernel.Rows
import Haskoin.Indexer.Networks (hasTokens)
import Haskoin.Indexer.Scan.BuildRecord (WholeId (..))
import Haskoin.Indexer.Scan.OutputIndex (indexOf)
import Haskoin.Indexer.Scan.Tokens (holdsTokens, withoutMark)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index
import Haskoin.Indexer.Settled.Txs (NearRun (..), SettledTx (..), joinsRun, nearRunsIn, pastChain, readTx)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (KnownChain, Net)
import Haskoin.Script.CashToken (splitTokenData)
import Haskoin.Store.Data (BlockRef (..), TxRef (..), Unspent (..))
import Haskoin.Transaction.Common (OutPoint (..), Satoshi (..), Tx (..), TxHash, TxOut (..))
import Haskoin.Util (eitherToMaybe)
import Sediment.CacheFirst (fromMemory)
import Text.Printf (printf)

-- | Transactions of the chain by their numbers, in the order of the
-- numbers, by parts: what a function makes of the rows of each part.
txParts :: Confirmed n -> (VS.Vector Row -> a) -> VU.Vector Word32 -> Lookup [a]
txParts confirmed make numbers = do
  allInChain confirmed numbers
  inParallel confirmed.index part (partsOf confirmed 256 numbers)
  where
    part ranks = do
      rows <- kernelOr ((.ids) <$> confirmed.index.direct) (`txRows` ofPart) (txRowsWaiting confirmed ofPart)
      make' =<< lift (VS.unsafeFreeze rows)
      where
        ofPart = sliceOf ranks numbers
    make' rows = pure $! make rows

-- | The rows of transactions that the kernel leaves: see the head of the
-- module.
txRowsWaiting :: Confirmed n -> VU.Vector Word32 -> Lookup (VSM.IOVector Row)
txRowsWaiting confirmed numbers = do
  let runs = nearRunsIn numbers
  ids <- readRuns confirmed.index (idsOfRun confirmed) runs
  fillRows confirmed numbers (zip runs ids) $ \run ofRun _ number block at -> do
    withRecord ofRun run number $ \txid -> pokeRow at txid 0 block.height (number - block.firstTx) 0 0 number False
    pure Nothing

-- | The rows of transactions as values.
txRefsOf :: VS.Vector Row -> [TxRef]
txRefsOf = map (\row -> TxRef {block = blockRefOf row, txid = txidOfRow row}) . VS.toList

-- | An address of a question, as its unspent outputs show it.
data Owner (n :: Net) = Owner
  { script :: !ByteString,
    -- | the address of the script
    address :: !(Maybe (Address n))
  }

-- | The owner of the outputs of a script.
ownerOf :: (KnownNetwork n) => ByteString -> Owner n
ownerOf script = Owner {script, address = eitherToMaybe (scriptToAddressBS script)}

-- | The unspent outputs of a part of a page: a row for each, and the
-- script field of each that holds tokens, by the rank of its row.
data OutputRows = OutputRows
  { rows :: !(VS.Vector Row),
    fields :: !(IntMap ByteString)
  }

-- | The unspent outputs of the chain of several addresses, newest first in
-- the order of haskoin-store, from the outputs of each one, after an
-- offset and up to a limit, by parts: what a function makes of the rows of
-- each part. The owner of a row is the rank of the list of its address.
--
-- The outputs of each address must be newest first, end with a whole
-- transaction, and be at least the offset and the limit together, or all
-- of them. haskoin-store orders the outputs of one transaction by the
-- bytes of their index, which the records do not give: so the page is cut
-- to whole transactions first, and to its rows once they are ordered.
--
-- An output whose position falls outside the outputs of its transaction,
-- or of its block when its record gives its index, is a defect of the
-- address file. Nothing else of its record is checked.
unspentParts :: (KnownChain n) => Confirmed n -> V.Vector (Owner n) -> (OutputRows -> a) -> Int -> Int -> [VU.Vector Output] -> Lookup [a]
unspentParts confirmed owners make offset limit lists = do
  allInChain confirmed numbers
  inParallel confirmed.index part (partsOf confirmed 128 numbers)
  where
    (outputs, ownersOf) = case [(rank, list) | (rank, list) <- zip [0 ..] lists, not (VU.null list)] of
      [(rank, list)] -> (list, \_ size -> VU.replicate size rank)
      _ -> let (merged, ranks) = mergeNewest pageEnd lists in (merged, \from size -> VU.unsafeSlice from size ranks)
    count = VU.length outputs
    -- The ranks of the page, then those of its transactions, whole
    pageStart = min offset count
    pageEnd = if limit > maxBound - offset then maxBound else offset + limit
    (ofAll, _, _) = columnsOf outputs
    wholeStart = until (startsTx ofAll) (subtract 1) pageStart
    wholeEnd = until (startsTx ofAll) (+ 1) (min pageEnd count)
    pageSize = if pageStart >= min pageEnd count then 0 else wholeEnd - wholeStart
    page = VU.unsafeSlice wholeStart pageSize outputs
    numbers = VU.unsafeSlice wholeStart pageSize ofAll
    tokens = hasTokens confirmed.index.network
    part ranks = do
      let ofPart = sliceOf ranks page
          from = wholeStart + ranks.from
          ownersOfPart = ownersOf from ranks.size
      filled <- kernelOr ((.ids) <$> confirmed.index.direct) (\ids -> outputRows ids ofPart ownersOfPart) (outputRowsWaiting confirmed ofPart ownersOfPart)
      lift (orderRows filled)
      -- The rows of the page among those of its transactions
      rows <- VS.take (pageEnd - max from pageStart) . VS.drop (pageStart - from) <$> lift (VS.unsafeFreeze filled)
      fields <- if tokens then tokenFields confirmed owners rows else pure IntMap.empty
      pure $! make OutputRows {rows, fields}

-- | The rows of outputs that the kernel leaves, given with the rank of the
-- owner of each: see the head of the module.
outputRowsWaiting :: Confirmed n -> VU.Vector Output -> VU.Vector Word32 -> Lookup (VSM.IOVector Row)
outputRowsWaiting confirmed outputs owners = do
  let (numbers, _, _) = columnsOf outputs
      runs = nearRunsIn numbers
  ids <- readRuns confirmed.index (\run -> (,) <$> idsOfRun confirmed run <*> placesOfRun run) runs
  fillRows confirmed numbers (zip runs ids) $ \run (ofRun, places) rank number block at -> do
    let output = VU.unsafeIndex outputs rank
    case maybe (indexIn run places number block output.position) (indexGiven number block output.position) (indexOf output.amount) of
      Left failure -> pure (Just failure)
      Right index -> do
        withRecord ofRun run number $ \txid ->
          pokeRow at txid (withoutMark output.amount) block.height (number - block.firstTx) index (VU.unsafeIndex owners rank) number (tokens && holdsTokens output.amount)
        pure Nothing
  where
    tokens = hasTokens confirmed.index.network
    -- Read only for an output whose record does not give its index
    placesOfRun run
      | VU.all (isJust . indexOf . (.amount)) (VU.unsafeSlice run.from run.size outputs) = pure BS.empty
      | otherwise = confirmed.placeRecords run.low (recordsOf run + 1)

-- | The unspent outputs of the script of an address, as values, in the
-- order of haskoin-store.
unspentsOf :: (KnownNetwork n) => Confirmed n -> ByteString -> [Output] -> Lookup [Unspent n]
unspentsOf confirmed script outputs = concat <$> unspentParts confirmed owners (unspentValues owners) 0 maxBound [VU.fromList outputs]
  where
    owners = V.singleton (ownerOf script)

-- | The rows of unspent outputs as values.
unspentValues :: V.Vector (Owner n) -> OutputRows -> [Unspent n]
unspentValues owners part = zipWith valueOf [0 ..] (VS.toList part.rows)
  where
    valueOf rank row =
      let owner = V.unsafeIndex owners (fromIntegral row.owner)
       in Unspent
            { block = blockRefOf row,
              outpoint = OutPoint {hash = txidOfRow row, index = row.index},
              value = Satoshi row.amount,
              script = IntMap.findWithDefault owner.script rank part.fields,
              address = owner.address
            }

-- | The index of an output that its record gives, if the outputs of the
-- block can have its position and that index together.
indexGiven :: Word32 -> TxSpan -> Word32 -> Word32 -> Either Failure Word32
indexGiven number block position index
  | index <= position && position < block.outputCount = Right index
  | otherwise = Left (IndexDefect AddressFile (printf "it gives output %d of the block to transaction %d, which does not have it" position number))
{-# INLINE indexGiven #-}

-- | The index of an output in its transaction, from its position among
-- the outputs of its block and the records of its run in the file of
-- transactions: the outputs of the transaction end where those of the next
-- one of the block start, or with the block.
indexIn :: NearRun -> ByteString -> Word32 -> TxSpan -> Word32 -> Either Failure Word32
indexIn run places number block position
  | not (has 0) = noRecord number
  | isLast || has 1 = if position >= first && position < end then Right (position - first) else Left (IndexDefect AddressFile (printf "it gives output %d of the block to transaction %d, which does not have it" position number))
  | otherwise = noRecord (number + 1)
  where
    isLast = number + 1 == block.firstTx + block.txCount
    first = firstOutput 0
    end = if isLast then block.outputCount else firstOutput 1
    -- The record of the transaction, or of one after it
    at next = txPlaceSize * (fromIntegral (number - run.low) + next)
    has next = at next + txPlaceSize <= BS.length places
    firstOutput next = word32At places (at next + 4)
    noRecord missing = Left (IndexDefect TxsFile (printf "it has no record for transaction %d" missing))
{-# INLINE indexIn #-}

-- | The number of 4 bytes, least significant first, at an offset that the
-- bytes have.
word32At :: ByteString -> Int -> Word32
word32At bytes at = byte 0 .|. byte 1 `shiftL` 8 .|. byte 2 `shiftL` 16 .|. byte 3 `shiftL` 24
  where
    byte n = fromIntegral (unsafeIndex bytes (at + n))
{-# INLINE word32At #-}

-- | The script field of each output that its row says holds tokens, by the
-- rank of the row, from its transaction in the node's files, which is read
-- once for all its outputs: a token prefix and the script of the address.
tokenFields :: (KnownChain n) => Confirmed n -> V.Vector (Owner n) -> VS.Vector Row -> Lookup (IntMap ByteString)
tokenFields confirmed owners rows = fst <$> foldM add (IntMap.empty, Nothing) [(rank, row) | (rank, row) <- zip [0 ..] (VS.toList rows), row.tokens]
  where
    add (fields, before) (rank, row) = do
      found <- case before of
        Just tx | tx.number == row.tx -> pure tx
        _ -> readTx confirmed AddressFile row.tx
      case drop (fromIntegral row.index) found.tx.outputs of
        held : _
          | Right (Just _, script) <- splitTokenData held.script,
            script == (V.unsafeIndex owners (fromIntegral row.owner)).script ->
              pure (IntMap.insert rank held.script fields, Just found)
        _ -> defect AddressFile (printf "it gives output %d of transaction %d tokens, which it does not hold" row.index row.tx)

-- | The place of a row in the chain.
blockRefOf :: Row -> BlockRef
blockRefOf row = BlockRef {height = row.height, position = row.position}

-- | The id of a row.
txidOfRow :: Row -> TxHash
txidOfRow row = case row.txid of
  WholeId bytes -> either (error . ("Haskoin.Indexer.Settled.Rows: " <>)) id (decodeIdRecord (fromShort bytes))

{- The parts of a page -}

-- | A defect of the address file for a number that no transaction of the
-- chain has: the files of a run must not be asked for it.
allInChain :: Confirmed n -> VU.Vector Word32 -> Lookup ()
allInChain confirmed numbers = maybe (pure ()) (except . Left . pastChain confirmed AddressFile) (VU.find (>= confirmed.txCount) numbers)

-- | Ranks that follow each other: the first one, and how many.
data Ranks = Ranks
  { from :: !Int,
    size :: !Int
  }

-- | The part of an array at ranks that it has.
sliceOf :: (VU.Unbox a) => Ranks -> VU.Vector a -> VU.Vector a
sliceOf ranks = VU.unsafeSlice ranks.from ranks.size

-- | Whether a transaction starts at a rank of the numbers of a page, whose
-- entries of one transaction are next to each other. The two ends of the
-- page count as such a rank.
startsTx :: VU.Vector Word32 -> Int -> Bool
startsTx numbers at = at <= 0 || at >= VU.length numbers || VU.unsafeIndex numbers (at - 1) /= VU.unsafeIndex numbers at

-- | The numbers of a page, which fall, cut into parts of so many rows, or
-- of a twelfth of a smaller page, that hold whole transactions: the work of
-- one thread at a time, and one chunk of the answer. A part is not smaller
-- than 64 rows, some 30 µs of the kernel, for which a thread costs more
-- than it gives. It goes on past these rows to where the next number is far
-- from the last, so that no read of the drive is cut in two, or to 1,024
-- rows. The transactions of the tip layer, which the kernel does not know,
-- come first, in parts of their own.
partsOf :: Confirmed n -> Int -> VU.Vector Word32 -> [Ranks]
partsOf confirmed most numbers = go 0 atTip <> go atTip count
  where
    count = VU.length numbers
    atTip = VU.length (VU.takeWhile (>= confirmed.index.manifest.txCount) numbers)
    rows = max 64 (min most (count `div` 12))
    go from end
      | from >= end = []
      | otherwise = let next = until (endsPart from end) (+ 1) (min end (from + rows)) in Ranks {from, size = next - from} : go next end
    endsPart from end at = at >= end || farBefore at || (at - from >= 1024 && startsTx numbers at)
    farBefore at = let before = VU.unsafeIndex numbers (at - 1) in not (joinsRun before before (VU.unsafeIndex numbers at))

-- | A read for each run of a part that the kernel left. They run one after
-- the other in the thread of the part, as long as their bytes are in memory:
-- a thread costs more than some tens of such reads. When one waits for the
-- drive, they run again, several at once.
readRuns :: Index n -> (NearRun -> Lookup a) -> [NearRun] -> Lookup [a]
readRuns index action runs = lift (fromMemory (runLookup (mapM action runs))) >>= maybe (inParallel index action runs) except

-- | How many records of a file a run spans.
recordsOf :: NearRun -> Int
recordsOf run = fromIntegral (run.high - run.low) + 1

-- | The records of the table of ids that a run spans.
idsOfRun :: Confirmed n -> NearRun -> Lookup ByteString
idsOfRun confirmed run = confirmed.idBytes run.low (recordsOf run)

-- | The record of a transaction among those of the table of ids that its
-- run spans.
withRecord :: ByteString -> NearRun -> Word32 -> (Ptr Word8 -> IO a) -> IO a
withRecord ids run number action = unsafeUseAsCString ids $ \start -> action (castPtr start `plusPtr` (idRecordSize * fromIntegral (number - run.low)))
{-# INLINE withRecord #-}

-- | An array with a row for each rank of runs, in their order, that an
-- action writes: it gets the run, what was read of it, the rank in the
-- page, the number of the transaction and its block. The block of a
-- transaction serves the ones after it that it holds: a page of a history
-- has many transactions of one block. The first failure ends the work.
fillRows :: Confirmed n -> VU.Vector Word32 -> [(NearRun, a)] -> (NearRun -> a -> Int -> Word32 -> TxSpan -> Ptr Row -> IO (Maybe Failure)) -> Lookup (VSM.IOVector Row)
fillRows confirmed numbers runs write = ExceptT $ do
  rows <- VSM.unsafeNew (sum (map (\(run, _) -> run.size) runs))
  VSM.unsafeWith rows $ \start ->
    let ofRuns !at !block = \case
          [] -> pure (Right rows)
          (run, ofRun) : more -> ofRanks run.from at block
            where
              ofRanks !rank !to !before
                | rank >= run.from + run.size = ofRuns to before more
                | holds before number = put before
                | otherwise = maybe (pure (Left (pastChain confirmed AddressFile number))) put (confirmed.blockOfTx number)
                where
                  number = VU.unsafeIndex numbers rank
                  put !own = write run ofRun rank number own to >>= maybe (ofRanks (rank + 1) (to `plusPtr` 64) own) (pure . Left)
     in ofRuns start TxSpan {height = 0, firstTx = 0, txCount = 0, outputCount = 0} runs
  where
    holds block number = number >= block.firstTx && number - block.firstTx < block.txCount
{-# INLINE fillRows #-}
