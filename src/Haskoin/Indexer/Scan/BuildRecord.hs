{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Scan.BuildRecord
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The records that step 2 of the first build writes: what the scan of a
-- block with its undo record gives, as arrays of plain records of fixed
-- size.
--
-- == The problem
--
-- The index is built from seven facts about the chain, which the first
-- build must find for 1.5 billion transactions, 3.6 billion inputs and 4
-- billion outputs:
--
-- * t'TxPlace': where each transaction is in its block, and where its
--   outputs start among those of the block. For the file of transactions.
-- * t'IdPrefix': the start of the id of each transaction. For the file
--   that finds a transaction by its id.
-- * t'WholeId': the whole id of each transaction. For the table of ids,
--   which gives the id of a transaction by its number.
-- * t'SpendRecord': which output each input spends. For the file of
--   spenders.
-- * t'FundingRecord' and t'HistoryRecord': which outputs pay to each
--   address, and which transactions spend from it. For the address file.
-- * t'UndoGroup': where each group of entries of the undo data starts,
--   and the CRC of its bytes. For the file of undo groups.
--
-- A value on the Haskell heap for each would cost more than the scan
-- itself. So the scanner kernel in C writes them into arrays, the later
-- steps sort and write these arrays with calls that work on a whole
-- array, and Haskell never reads one record of the 11 billion.
--
-- == The design
--
-- Each record is the layout of a structure of
-- @cbits\/haskoin_indexer_scan.h@, which the C compiler checks against the
-- same numbers, and each array is a storable vector over the memory that
-- the kernel filled. Reading one record builds a value: this is for a
-- test, a request or a block of the tip.
--
-- A record names a transaction by its number in the chain, of 4 bytes,
-- and never by its id. The undo record of a block gives each output that
-- the block spends, with the height of the block that made it, so a
-- block and its undo record give all its records with no look at another
-- block: the files of the node are scanned in any order, on all cores.
--
-- == The bytes of a record
--
-- A spend, a funding and a history record go to bucket files, and the
-- sort kernel sorts each bucket by a key of bytes, compared as unsigned
-- bytes ("Sediment.Sort"). So the kernel writes every
-- number of these three records with its most significant byte first,
-- and puts what a record is sorted by at its start:
--
-- * a t'SpendRecord' is the height, the start of the id, the index of the
--   output and the spender: its first 12 bytes sort the spends of a range
--   of heights by block, then by id;
-- * a t'FundingRecord' is the address key, the transaction, the position
--   of the output and the amount: its first 20 bytes sort the outputs of
--   an address in the order of the chain;
-- * a t'HistoryRecord' is the first 16 bytes of a funding record, so one
--   sort by key and transaction serves both.
--
-- The first 4 bytes of each are the number that names its bucket: the
-- height, or the start of the address key
-- ("Haskoin.Indexer.Kernel.Route"). A pass over 11 billion records that
-- only turned their bytes is what this layout saves.
--
-- A t'TxPlace', a t'WholeId' and a t'UndoGroup' are not sorted: each is
-- the record of a flat file, with its numbers least significant byte
-- first, as the node writes its own.
--
-- A record is not a format of the index. The modules of the settled files
-- choose what they keep of it.
--
-- "Haskoin.Indexer.Kernel.ScanRecords" is the scan that fills the arrays,
-- and 'Haskoin.Indexer.Scan.Reference.scanRecords' the slow function that
-- says what is right. Both answer with t'BlockRecords', and a test
-- compares them with @==@.
module Haskoin.Indexer.Scan.BuildRecord
  ( -- * The records
    TxPlace (..),
    IdPrefix (..),
    idPrefixSize,
    WholeId (..),
    wholeIdSize,
    SpendRecord (..),
    FundingRecord (..),
    HistoryRecord (..),
    UndoGroup (..),
    groupCount,

    -- * The scan of a block
    BlockResult (..),
    BlockRecords (..),
  )
where

import Data.ByteString.Short (ShortByteString, fromShort, toShort)
import Data.ByteString.Short qualified as SBS
import Data.Maybe (fromMaybe)
import Data.String (IsString (..))
import Data.Vector.Storable qualified as VS
import Data.Word (Word16, Word32, Word64, byteSwap16, byteSwap32, byteSwap64)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, plusPtr)
import Foreign.Storable (Storable (..))
import GHC.ByteOrder (ByteOrder (..), targetByteOrder)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), addressKeySize)
import Haskoin.Util (decodeHex, encodeHex)

-- | The place of a transaction: the record of the file of transactions of
-- the index. @struct haskoin_indexer_scan_tx_place@, 8 bytes: two numbers
-- of 4 bytes, each with its least significant byte first.
data TxPlace = TxPlace
  { -- | the offset of the first byte of the transaction in its block
    offset :: !Word32,
    -- | The position of its first output among the outputs of its block:
    -- the count of the outputs of the transactions before it.
    firstOutput :: !Word32
  }
  deriving (Eq, Show)

instance Storable TxPlace where
  sizeOf _ = 8
  alignment _ = 1
  peek p = TxPlace <$> peekNumber LittleEndian p 0 <*> peekNumber LittleEndian p 4
  poke p place = pokeNumber LittleEndian p 0 place.offset >> pokeNumber LittleEndian p 4 place.firstOutput

-- | The first 8 bytes of the id of a transaction, in the byte order of
-- the hash, which is the order of an outpoint: the id as the node prints
-- it ends with these bytes, reversed. @struct haskoin_indexer_scan_tx_id@.
--
-- Two transactions can share them. Whoever finds a transaction by its
-- prefix reads the transaction and compares the whole id.
--
-- It shows and reads as the hex of its bytes. A literal that is not hex
-- is a mistake in the program and stops it.
newtype IdPrefix = IdPrefix ShortByteString
  deriving (Eq, Ord)

-- | The hex of the 8 bytes, in quotes.
instance Show IdPrefix where
  showsPrec _ (IdPrefix bytes) = shows (encodeHex (fromShort bytes))

-- | From the hex of the 8 bytes.
instance IsString IdPrefix where
  fromString hex = IdPrefix (toShort (fromMaybe (error ("not the hex of the start of an id: " <> hex)) (decodeHex (fromString hex))))

instance Storable IdPrefix where
  sizeOf _ = idPrefixSize
  alignment _ = 1
  peek p = IdPrefix <$> peekBytes p 0 idPrefixSize
  poke p (IdPrefix bytes) = pokeBytes p 0 idPrefixSize bytes

-- | Bytes of the start of an id that a record keeps.
idPrefixSize :: Int
idPrefixSize = 8

-- | The whole id of a transaction, 32 bytes in the byte order of the
-- hash: the bytes that an outpoint has, and the id as the node prints it
-- reversed. Its first 8 bytes are its t'IdPrefix'. The record of the
-- table of ids of the index ("Haskoin.Indexer.Files.IdTable"). @struct
-- haskoin_indexer_scan_whole_id@.
--
-- It shows and reads as the hex of its bytes, in their order. A literal
-- that is not hex is a mistake in the program and stops it.
newtype WholeId = WholeId ShortByteString
  deriving (Eq, Ord)

-- | The hex of the 32 bytes, in quotes.
instance Show WholeId where
  showsPrec _ (WholeId bytes) = shows (encodeHex (fromShort bytes))

-- | From the hex of the 32 bytes.
instance IsString WholeId where
  fromString hex = WholeId (toShort (fromMaybe (error ("not the hex of a whole id: " <> hex)) (decodeHex (fromString hex))))

instance Storable WholeId where
  sizeOf _ = wholeIdSize
  alignment _ = 1
  peek p = WholeId <$> peekBytes p 0 wholeIdSize
  poke p (WholeId bytes) = pokeBytes p 0 wholeIdSize bytes

-- | Bytes of a whole id.
wholeIdSize :: Int
wholeIdSize = 32

-- | An input that spends an output: which output, and who spends it.
-- @struct haskoin_indexer_scan_spend@, 22 bytes: the height, the start of
-- the id, the index of the output, the spender and the index of the
-- input in the spender, each number with its most significant byte
-- first. The input of a coinbase spends nothing and has no record.
--
-- The output is named by the start of the id of the transaction that made
-- it, as the input has it, and by the height of the block of that
-- transaction, which the undo data gives. Step 3 of the first build finds
-- the number of the output from both, with the ids of a few blocks in
-- memory, and with no search in the ids of the whole chain.
data SpendRecord = SpendRecord
  { -- | the start of the id of the transaction that made the output
    txid :: !IdPrefix,
    -- | The height of the block that made the output: above 0, and at
    -- most the height of the block of the input.
    height :: !BlockHeight,
    -- | the index of the output in the transaction that made it
    output :: !Word32,
    -- | the number of the transaction of the input
    spender :: !Word32,
    -- | The index of the input among the inputs of its transaction: the
    -- file of spenders keeps it ("Haskoin.Indexer.Files.Spenders" says
    -- why 2 bytes hold it).
    input :: !Word16
  }
  deriving (Eq, Show)

instance Storable SpendRecord where
  sizeOf _ = 22
  alignment _ = 1
  peek p = do
    height <- peekNumber BigEndian p 0
    txid <- peek (p `plusPtr` 4)
    output <- peekNumber BigEndian p 12
    spender <- peekNumber BigEndian p 16
    input <- peekNumber BigEndian p 20
    pure SpendRecord {txid, height, output, spender, input}
  poke p spend = do
    pokeNumber BigEndian p 0 spend.height
    poke (p `plusPtr` 4) spend.txid
    pokeNumber BigEndian p 12 spend.output
    pokeNumber BigEndian p 16 spend.spender
    pokeNumber BigEndian p 20 spend.input

-- | An output that pays to an address. @struct
-- haskoin_indexer_scan_funding@, 28 bytes: the address key, then the
-- transaction, the position and the amount, each number with its most
-- significant byte first.
data FundingRecord = FundingRecord
  { key :: !AddressKey,
    -- | the number of the transaction of the output
    tx :: !Word32,
    -- | The position of the output among the outputs of its block: the
    -- count of the outputs of the transactions before, plus its index in
    -- its transaction. With the number of the first output of the block,
    -- which the table of blocks holds, it gives the number of the output
    -- in the chain with no read of the file of transactions. The index of
    -- the output is this position less the one of the first output of its
    -- transaction, which its t'TxPlace' holds: the amount has it too, for
    -- the first 2,047 outputs of a transaction.
    position :: !Word32,
    -- | the amount, in satoshis, with the index of the output
    -- ("Haskoin.Indexer.Scan.OutputIndex"), and the mark of
    -- 'Haskoin.Indexer.Scan.Tokens.tokenMark' when the output holds
    -- tokens
    amount :: !Word64
  }
  deriving (Eq, Show)

instance Storable FundingRecord where
  sizeOf _ = 28
  alignment _ = 1
  peek p = FundingRecord <$> peekKey p <*> peekNumber BigEndian p 12 <*> peekNumber BigEndian p 16 <*> peekNumber BigEndian p 20
  poke p funding = do
    pokeKey p funding.key
    pokeNumber BigEndian p 12 funding.tx
    pokeNumber BigEndian p 16 funding.position
    pokeNumber BigEndian p 20 funding.amount

-- | A transaction that spends an output of an address. @struct
-- haskoin_indexer_scan_history@, 16 bytes: the address key, then the
-- transaction with its most significant byte first. An address that a
-- transaction spends from with several inputs has one record or more: the
-- scan leaves out a record that is one of the last 8 of its transaction,
-- and the step that writes the history of an address keeps one.
--
-- A transaction that pays to an address is in its history too, and has
-- no record of this kind: its t'FundingRecord' says so.
data HistoryRecord = HistoryRecord
  { key :: !AddressKey,
    -- | the number of the transaction of the input
    tx :: !Word32
  }
  deriving (Eq, Show)

instance Storable HistoryRecord where
  sizeOf _ = 16
  alignment _ = 1
  peek p = HistoryRecord <$> peekKey p <*> peekNumber BigEndian p 12
  poke p history = pokeKey p history.key >> pokeNumber BigEndian p 12 history.tx

-- | A group of entries of the undo data of a block: the record of the
-- file of undo groups of the index ("Haskoin.Indexer.Files.UndoGroups").
-- @struct haskoin_indexer_scan_undo_group@, 8 bytes: two numbers of 4
-- bytes, each with its least significant byte first.
--
-- The entries of a block, one for each transaction but the coinbase, are
-- cut into groups of the same count, from the first entry: the last
-- group of a block can have fewer ('groupCount').
data UndoGroup = UndoGroup
  { -- | the offset of the first entry of the group in the undo data of
    -- its block, which starts with the count of the entries
    offset :: !Word32,
    -- | The CRC-32C of the bytes of the group: from its first entry to
    -- the first entry of the next group of the block, or to the end of
    -- the undo data.
    crc :: !Word32
  }
  deriving (Eq, Show)

instance Storable UndoGroup where
  sizeOf _ = 8
  alignment _ = 1
  peek p = UndoGroup <$> peekNumber LittleEndian p 0 <*> peekNumber LittleEndian p 4
  poke p group = pokeNumber LittleEndian p 0 group.offset >> pokeNumber LittleEndian p 4 group.crc

-- | The count of the t'UndoGroup' of a block with this count of
-- transactions, in groups of this count of entries: a group for each
-- such count of transactions but the coinbase, and one for those left.
-- None for a group size of 0, which asks the scan for no group.
groupCount ::
  -- | the count of entries of a group
  Int ->
  -- | the count of transactions of the block
  Int ->
  Int
groupCount groupSize txCount
  | groupSize <= 0 || txCount <= 1 = 0
  | otherwise = (txCount - 1 + groupSize - 1) `div` groupSize

-- | A number of a record. It is read and written whole, with one load or
-- one store at any address, and never byte by byte: the passes of the
-- first build over the totals of a million blocks read 11 numbers of each.
class (Storable n) => RecordNumber n where
  -- | the number with its bytes in the other order
  swapBytes :: n -> n

instance RecordNumber Word16 where
  swapBytes = byteSwap16

instance RecordNumber Word32 where
  swapBytes = byteSwap32

instance RecordNumber Word64 where
  swapBytes = byteSwap64

-- | Reads the number at a place of a record. The flat files of the index
-- have the order of the node's files, which is 'LittleEndian'. The records
-- that are sorted have 'BigEndian', which a sort by bytes sorts as
-- numbers.
peekNumber :: (RecordNumber n) => ByteOrder -> Ptr a -> Int -> IO n
peekNumber order p at = inOrder order <$> peekByteOff p at

-- | Writes a number at a place of a record.
pokeNumber :: (RecordNumber n) => ByteOrder -> Ptr a -> Int -> n -> IO ()
pokeNumber order p at = pokeByteOff p at . inOrder order

-- | From the byte order of the processor to this one, and back.
inOrder :: (RecordNumber n) => ByteOrder -> n -> n
inOrder order
  | order == targetByteOrder = id
  | otherwise = swapBytes

-- | The address key at the start of a record.
peekKey :: Ptr a -> IO AddressKey
peekKey p = AddressKey <$> peekBytes p 0 addressKeySize

-- | Writes the address key at the start of a record.
pokeKey :: Ptr a -> AddressKey -> IO ()
pokeKey p (AddressKey bytes) = pokeBytes p 0 addressKeySize bytes

-- | This count of bytes at a place of a record.
peekBytes :: Ptr a -> Int -> Int -> IO ShortByteString
peekBytes p at size = SBS.packCStringLen (p `plusPtr` at, size)

-- | Writes bytes at a place of a record: this count, and never more.
-- Bytes that are fewer leave the rest of the place as it was.
pokeBytes :: Ptr a -> Int -> Int -> ShortByteString -> IO ()
pokeBytes p at size bytes = SBS.useAsCStringLen bytes $ \(source, given) -> copyBytes (p `plusPtr` at) source (min size given)

-- | The totals of the scan of one block with its undo record: what the
-- table of blocks of the index keeps of it, and the counts of its
-- records.
--
-- It has no merkle root: the scan compared the root of the ids with the
-- one of the header of the map of the chain, and refused the block when
-- they differ.
data BlockResult = BlockResult
  { -- | the sum of the amounts of the outputs, in satoshis
    amount :: !Word64,
    -- | The sum of the fees of the transactions but the coinbase, in
    -- satoshis: for each, the amounts of the outputs that it spends less
    -- the amounts of its outputs.
    fees :: !Word64,
    -- | The size of the block in bytes without the witness data. The
    -- weight of the block is three times this, plus its size.
    baseSize :: !Int,
    -- | the transactions, which is the count of the t'TxPlace', of the
    -- t'IdPrefix' and of the t'WholeId' of the block
    txCount :: !Int,
    -- | the transactions that have a witness (BIP 144)
    witnessTxCount :: !Int,
    -- | the inputs of all the transactions, those of the coinbase too
    inputCount :: !Int,
    outputCount :: !Int,
    -- | The t'SpendRecord' of the block: one for each input but those of
    -- its first transaction, which has one input in a block of a chain.
    spendCount :: !Int,
    -- | the t'FundingRecord' of the block
    fundingCount :: !Int,
    -- | the t'HistoryRecord' of the block
    historyCount :: !Int,
    -- | the sum of the amounts of the outputs of the first transaction,
    -- the coinbase, which is a part of the amount
    minted :: !Word64
  }
  deriving (Eq, Show)

-- | The totals of a block as the first build keeps them in a file until
-- it writes the table of blocks: 56 bytes, each number with its least
-- significant byte first. The amount and the fees are 8 bytes each, at
-- bytes 0 and 8, and the 8 counts follow in the order of the fields, 4
-- bytes each, then the 8 bytes of what the coinbase mints. A count that
-- does not fit in 4 bytes cannot be: a block has fewer than 2^32 bytes.
instance Storable BlockResult where
  sizeOf _ = 56
  alignment _ = 1
  peek p = do
    amount <- peekNumber LittleEndian p 0
    fees <- peekNumber LittleEndian p 8
    baseSize <- count 16
    txCount <- count 20
    witnessTxCount <- count 24
    inputCount <- count 28
    outputCount <- count 32
    spendCount <- count 36
    fundingCount <- count 40
    historyCount <- count 44
    minted <- peekNumber LittleEndian p 48
    pure BlockResult {amount, fees, baseSize, txCount, witnessTxCount, inputCount, outputCount, spendCount, fundingCount, historyCount, minted}
    where
      count at = fromIntegral <$> (peekNumber LittleEndian p at :: IO Word32)
  poke p totals = do
    pokeNumber LittleEndian p 0 totals.amount
    pokeNumber LittleEndian p 8 totals.fees
    count 16 totals.baseSize
    count 20 totals.txCount
    count 24 totals.witnessTxCount
    count 28 totals.inputCount
    count 32 totals.outputCount
    count 36 totals.spendCount
    count 40 totals.fundingCount
    count 44 totals.historyCount
    pokeNumber LittleEndian p 48 totals.minted
    where
      count at number = pokeNumber LittleEndian p at (fromIntegral number :: Word32)

-- | What the scan of one block with its undo record gives: its totals and
-- its records. The records of each array are in the order of the
-- transactions, then of their inputs or outputs.
--
-- After a scan by the kernel, the arrays can be parts of the memory of
-- the records of many blocks: see
-- 'Haskoin.Indexer.Kernel.ScanRecords.batchBlocks'.
data BlockRecords = BlockRecords
  { totals :: !BlockResult,
    -- | one for each transaction, in the order of the block
    txPlaces :: !(VS.Vector TxPlace),
    -- | one for each transaction, in the order of the block
    txIds :: !(VS.Vector IdPrefix),
    -- | one for each transaction, in the order of the block
    wholeIds :: !(VS.Vector WholeId),
    -- | one for each input but the one of the coinbase
    spends :: !(VS.Vector SpendRecord),
    -- | one for each output that has an address
    fundings :: !(VS.Vector FundingRecord),
    -- | One for each input, but the one of the coinbase, that spends an
    -- output that has an address, without most repeats of an address in
    -- one transaction: see t'HistoryRecord'.
    histories :: !(VS.Vector HistoryRecord),
    -- | the groups of the undo entries, as many as 'groupCount' gives
    undoGroups :: !(VS.Vector UndoGroup)
  }
  deriving (Eq, Show)
