{-# LANGUAGE DerivingVia #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE PatternSynonyms #-}
{-# LANGUAGE TypeFamilies #-}

-- |
-- Module      : Haskoin.Indexer.Node.UndoFiles
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The undo files of a node of Bitcoin Core or of Bitcoin Cash Node,
-- @rev*.dat@: where each undo record is, its checksum, and the outputs
-- that a block spends, decoded from its undo data.
--
-- == The problem
--
-- An input names the output it spends by the id of a transaction, and has
-- neither the amount nor the script of that output. To find them, an
-- indexer usually keeps every unspent output, and so reads the chain one
-- block after the other. The node has already done that work: when it
-- connects a block, it writes the outputs that the block spends to an undo
-- file, to be able to disconnect the block. With the undo data, each block
-- is complete by itself, and the blocks can be read in any order, on all
-- cores.
--
-- == The format, as Bitcoin Core 32.1 and Bitcoin Cash Node 29.2.0 write it
--
-- An undo file is a sequence of records, masked like a block file. A
-- record is the 4 magic bytes of the files of the network, the length of
-- the undo data in 4 bytes (little-endian), the undo data, and a checksum
-- of 32 bytes that the length does not count. The checksum is the double
-- SHA-256 of the hash of the block before, followed by the undo data.
--
-- The undo data of a block is a list, with one entry for each transaction
-- but the coinbase. An entry is the list of the outputs that the inputs of
-- the transaction spend, in the order of the inputs. The length of a list
-- is a compact size. A spent output is:
--
-- 1. @height × 2 + coinbase flag@, as a @VARINT@ of Bitcoin Core;
-- 2. when the height is not 0, one more @VARINT@, which is always 0 and
--    means nothing (see below);
-- 3. the amount, compressed, as a @VARINT@;
-- 4. the script: a @VARINT@ that is its form, then its bytes. Forms 0 to 5
--    are short forms of the three oldest kinds of script, and any other
--    value is the length of the script plus 6. See t'SpentOutput'.
--
-- Bitcoin Cash Node stores the script of an output that holds tokens with
-- its token data first, as the output has them in its block: the whole
-- field, always in the long form, never in forms 0 to 5. It has no short
-- form for a script hash of 32 bytes either. The decoder reads both as
-- any script of the long form, and gives the bytes of the field.
--
-- == What the format does not promise
--
-- This format is internal to Bitcoin Core. It is checked here against
-- files that Bitcoin Core 32.1 wrote (@test\/data\/regtest\/README.md@),
-- and files that Bitcoin Cash Node 29.2.0 wrote
-- (@test\/data\/bch-regtest\/README.md@). Three facts come from the
-- source of Bitcoin Core and not from that data:
--
-- * __Undo data of before version 0.15.__ Until 2017, the field of point 2
--   held the version of the transaction that made the output, and the
--   height and the flag were only written for the last output of a
--   transaction that a block spent: the others have a height of 0, a flag
--   of 0 and no field 2. The node never writes its undo files again, so a
--   data directory that was synced before 0.15 and not reindexed still
--   holds such records. 'decodeUndo' reads them, as the node does, and
--   then gives a height of 0. No output of height 0 can be spent, so a
--   height of 0 always means that the height is not known. A caller that
--   needs the height must refuse such a node.
-- * __A script above 10,000 bytes.__ The node reads one back as a single
--   byte, @OP_RETURN@. It cannot occur: such an output can never be spent.
--   'decodeUndo' gives the bytes that are in the file.
-- * __A point that is not on the curve__, in forms 4 and 5. The node only
--   uses these forms for a valid public key. 'decodeUndo' refuses one that
--   is not. 'decodeStored' leaves the script in its form and does not look
--   at the key.
--
-- == What this module refuses
--
-- 'checkUndo' refuses undo data whose checksum is wrong: a damaged record,
-- a record that the node is still writing, or the record of another block.
-- It cannot refuse the record of a block with the same parent, since the
-- checksum does not hold the block itself: see
-- "Haskoin.Indexer.Node.ChainMap". 'decodeUndo' refuses undo data that
-- ends early, that has bytes left over, or that holds a number too large
-- for its field. It never gives a part of a record.
--
-- The walk of an undo file is the one of a block file, and tolerates and
-- refuses the same things: see "Haskoin.Indexer.Node.BlockFiles".
module Haskoin.Indexer.Node.UndoFiles
  ( -- * Undo files
    UndoRecord (..),
    undoRecords,
    undoRecordsFrom,

    -- * The checksum
    checksumSize,
    undoChecksum,
    checkUndo,

    -- * The undo data of a block
    SpentOutput (..),
    decodeUndo,
    restoreOutput,

    -- * The undo data as it is stored
    StoredOutput (..),
    StoredScript (..),
    decodeStored,
    storedOutputsOf,
    entryOfBlock,
    entryBounds,
    entryOfGroup,
    entryOutputs,
    entryOffsets,
    groupOutputsOf,
    restoreScript,

    -- * The encodings of Bitcoin Core
    varInt,
    varIntAt,
    decompressAmount,

    -- * Undo records in an unboxed vector
    -- $unboxed

    -- "pattern" exports a constructor without its type, which is the
    -- vector type of the library
    pattern MV_UndoRecord,
    pattern V_UndoRecord,
  )
where

import Control.DeepSeq (NFData (..), rwhnf)
import Control.Monad (replicateM, unless, void, when, (>=>))
import Crypto.Secp256k1 (exportPubKey, importPubKey)
import Data.Bits (shiftL, shiftR, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe qualified as BS (unsafeIndex)
import Data.Bytewise (Get, encode, get, getByteString, remaining)
import Data.Vector.Generic qualified as VG
import Data.Vector.Generic.Mutable qualified as VGM
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64, Word8)
import Haskoin.Block.Common (BlockHash)
import Haskoin.Indexer.Kernel.Sha256 (doubleSha256Pieces)
import Haskoin.Indexer.Node.BlockFiles
import Haskoin.Network.Data (Network)
import Haskoin.Util.Helpers (runGetPure)

-- $unboxed
-- An t'UndoRecord' can be an element of a vector of "Data.Vector.Unboxed".
-- The two constructors that this needs are exported because the instances
-- name them, and serve nobody else.

-- | An undo record of an undo file, as far as a walk reads it.
data UndoRecord = UndoRecord
  { -- | where the undo data is. The checksum follows it.
    place :: !Place,
    -- | the count of entries: the transactions of the block, without the
    -- coinbase
    txCount :: !Int
  }
  deriving (Eq, Show)

-- | An undo record in an unboxed vector is its four numbers: the survey
-- of a node keeps a million of them until the blocks are linked. The five
-- declarations that follow are what "Data.Vector.Unboxed" asks for that.
-- | Every field is kept evaluated.
instance NFData UndoRecord where
  rnf = rwhnf

instance VU.IsoUnbox UndoRecord (Place, Int) where
  toURepr record = (record.place, record.txCount)
  fromURepr (place, txCount) = UndoRecord {place, txCount}

-- | Undo records in an unboxed vector that can change: four arrays of
-- numbers.
newtype instance VU.MVector s UndoRecord = MV_UndoRecord (VU.MVector s (Place, Int))

-- | Undo records in an unboxed vector: four arrays of numbers.
newtype instance VU.Vector UndoRecord = V_UndoRecord (VU.Vector (Place, Int))

deriving via (UndoRecord `VU.As` (Place, Int)) instance VGM.MVector VU.MVector UndoRecord

deriving via (UndoRecord `VU.As` (Place, Int)) instance VG.Vector VU.Vector UndoRecord

instance VU.Unbox UndoRecord

-- | The undo records of an undo file, in the order of the file, which is
-- the order in which the node first connected their blocks. At most 17
-- bytes are read for each: the frame and the count of entries.
--
-- The first argument packs the records: 'id' for the list of them, and
-- 'Data.Vector.Unboxed.fromList' for one array of numbers, which is what
-- the map of a whole node needs.
undoRecords ::
  (Monad m, Monoid records) =>
  ([UndoRecord] -> records) ->
  Network n ->
  XorKey ->
  Int ->
  File m ->
  m (Either FileError (Walk records))
undoRecords pack net key number = undoRecordsFrom pack net key number 0

-- | 'undoRecords' from the first record at an offset of the file.
undoRecordsFrom ::
  (Monad m, Monoid records) =>
  ([UndoRecord] -> records) ->
  Network n ->
  XorKey ->
  -- | the number in the name of the file
  Int ->
  -- | the offset of the first record to read
  Int ->
  File m ->
  m (Either FileError (Walk records))
undoRecordsFrom pack = walkRecords pack maxCompactSize checksumSize undoStart
  where
    undoStart place = either (const Nothing) (Just . UndoRecord place) . runGetPure compactSize

-- | Bytes of the checksum that follows the undo data.
checksumSize :: Int
checksumSize = 32

-- | The checksum of undo data: the double SHA-256 of the hash of the block
-- before, in the byte order of a block header, followed by the undo data.
undoChecksum ::
  -- | the hash of the block before the one that the undo data belongs to
  BlockHash ->
  -- | the undo data
  ByteString ->
  ByteString
undoChecksum previous undo = doubleSha256Pieces [encode previous, undo]

-- | The undo data of a record, when its checksum is right for the block
-- before. The record is given as it is read at its t'Place': the undo data,
-- then the 32 bytes of the checksum.
--
-- Every reader of an undo record must go through this: it is what finds a
-- record that was paired with the wrong block.
checkUndo ::
  -- | the hash of the block before the one that the record should belong to
  BlockHash ->
  -- | the undo data and its checksum
  ByteString ->
  Either String ByteString
checkUndo previous record
  | BS.length record <= checksumSize = Left "the undo record is shorter than its checksum"
  | undoChecksum previous undo == checksum = Right undo
  | otherwise = Left "the checksum of the undo record is wrong"
  where
    (undo, checksum) = BS.splitAt (BS.length record - checksumSize) record

-- | An output that an input spends, as the undo data gives it.
data SpentOutput = SpentOutput
  { -- | The height of the block that made the output. 0 when the undo data
    -- does not have it: see the head of the module.
    height :: !Word32,
    -- | whether the output is one of a coinbase
    coinbase :: !Bool,
    -- | the amount, in satoshis
    amount :: !Word64,
    -- | The whole output script. The undo data holds the three oldest
    -- kinds of script in a short form, and the script is built again from
    -- it. Any other script is in the undo data as it is. In both cases the
    -- script has memory of its own, and keeps the undo data alive no
    -- longer than its reader does: the decoder copies what it takes
    -- ('getByteString').
    script :: !ByteString
  }
  deriving (Eq, Show)

-- | The outputs that a block spends, from its undo data without the
-- checksum: one list for each transaction but the coinbase, in the order
-- of the block, with one output for each input, in the order of the
-- inputs.
decodeUndo :: ByteString -> Either String [[SpentOutput]]
decodeUndo = decodeStored >=> traverse (traverse restoreOutput)

-- | A spent output with its whole script, from its stored form. A reader
-- that needs the outputs of one transaction of a block decodes its entry
-- ('entryOutputs'), and builds the scripts of that transaction only.
restoreOutput :: StoredOutput -> Either String SpentOutput
restoreOutput stored = do
  script <- restoreScript stored.script
  pure SpentOutput {height = stored.height, coinbase = stored.coinbase, amount = stored.amount, script}

-- | An output that an input spends, with its script as the undo data
-- stores it: t'SpentOutput' before its script is built again.
--
-- Use it when the whole script is not needed. Whether a spent output has
-- an address shows in the stored form, and the form of a public key
-- costs a square root on the curve to turn into a script: the scan of the
-- first build reads 3.6 billion spent outputs and needs the address
-- only.
data StoredOutput = StoredOutput
  { -- | as the height of a t'SpentOutput'
    height :: !Word32,
    -- | whether the output is one of a coinbase
    coinbase :: !Bool,
    -- | the amount, in satoshis
    amount :: !Word64,
    script :: !StoredScript
  }
  deriving (Eq, Show)

-- | An output script as the undo data stores it: @ScriptCompression@ of
-- Bitcoin Core. The bytes are copies, and do not keep the undo data
-- alive.
data StoredScript
  = -- | Form 0: the 20 bytes of the hash of a public key, for a script
    -- that pays to that hash.
    KeyHashForm !ByteString
  | -- | Form 1: the 20 bytes of the hash of a script, for a script that
    -- pays to that hash.
    ScriptHashForm !ByteString
  | -- | Forms 2 to 5, with the form: the 32 bytes of the x of a public
    -- key, for a script that pays to that key. Forms 2 and 3 are a key of
    -- 33 bytes that starts with @02@ or @03@. Forms 4 and 5 are a key of
    -- 65 bytes whose y is even or odd.
    PublicKeyForm !Word8 !ByteString
  | -- | Any other script, as it is.
    WholeScript !ByteString
  deriving (Eq, Show)

-- | The outputs that a block spends, as 'decodeUndo' gives them, with
-- each script in its stored form. It refuses what 'decodeUndo' refuses,
-- but a public key of form 4 or 5 that is not a point of the curve, which
-- only 'restoreScript' can see.
decodeStored :: ByteString -> Either String [[StoredOutput]]
decodeStored = runGetPure (listOf (listOf storedOutput) <* end)
  where
    end = do
      left <- remaining
      unless (left == 0) (fail (show left <> " bytes follow the undo data"))

-- | The outputs that one transaction spends, from the undo data of its
-- block without the checksum: 'entryOfBlock', decoded.
storedOutputsOf :: Int -> ByteString -> Either String (Maybe [StoredOutput])
storedOutputsOf entry = entryOfBlock entry >=> traverse entryOutputs

-- | The bytes of the entry of one transaction, and those after it, from
-- the undo data of its block without the checksum: the entry of the
-- transaction at this index among those that are not the coinbase, 0 for
-- the first one after the coinbase. 'Nothing' for an index past the last
-- entry.
--
-- For a question about one transaction, which needs one entry of undo
-- data that holds thousands. The entries before it are stepped over by a
-- loop on the bytes that keeps nothing (@entryAt@), and those after it
-- are not read: 'decodeStored' builds them all, which took 3 ms for a
-- block of 8,000 inputs. So this does not check the end of the undo data,
-- as 'decodeStored' does.
entryOfBlock :: Int -> ByteString -> Either String (Maybe ByteString)
entryOfBlock entry undo = countAt undo 0 Left $ \count first ->
  if entry < 0 || entry >= count
    then pure Nothing
    else Just . (`BS.drop` undo) <$> entryAt undo entry first

-- | The offset of each entry of the undo data of a block, in their
-- order ('entryBounds'): where the groups of undo entries start
-- ("Haskoin.Indexer.Files.UndoGroups"). The scanner kernel cuts the
-- groups itself as it scans; this is for the reference of the scan, and
-- for a tool. It does not check the end of the undo data.
entryOffsets :: ByteString -> Either String [Int]
entryOffsets = fmap init . entryBounds

-- | The offset of each entry of the undo data of a block, in their
-- order, then where the last one ends, from one walk that reads each entry
-- as 'entryOfBlock' steps over it. Undo data with no entry gives where its
-- count ends.
entryBounds :: ByteString -> Either String [Int]
entryBounds undo = countAt undo 0 Left (\count first -> reverse <$> walk count first [])
  where
    walk :: Int -> Int -> [Int] -> Either String [Int]
    walk 0 at found = Right (at : found)
    walk left at found = entryAt undo 1 at >>= \next -> walk (left - 1) next (at : found)

-- | The outputs that one transaction spends, from the bytes of the group
-- of undo entries that holds its entry: 'entryOfGroup', decoded.
groupOutputsOf :: Int -> ByteString -> Either String [StoredOutput]
groupOutputsOf rank = entryOfGroup rank >=> entryOutputs

-- | The bytes of the entry of one transaction, and those after it, from
-- the bytes of the group of undo entries that holds it, which start with
-- the first entry of the group and have no count: the entry at this rank
-- in the group, 0 for the first.
--
-- A full transaction of the settled blocks reads only these bytes from
-- the undo file, a few kilobytes, and not the whole undo record of its
-- block, 248 kB on average on mainnet. The caller has checked the bytes
-- with the CRC of the group, as it would have checked the record with its
-- checksum.
entryOfGroup :: Int -> ByteString -> Either String ByteString
entryOfGroup rank group
  | rank < 0 = Left "a rank in a group of undo entries is below 0"
  | otherwise = (`BS.drop` group) <$> entryAt group rank 0

-- | The outputs of the entry that starts some bytes, which may go on
-- after it.
entryOutputs :: ByteString -> Either String [StoredOutput]
entryOutputs = runGetPure (listOf storedOutput)

-- | The offset of the entry at an index of undo data, from the offset of
-- the first entry, after their count. Each entry before it is read as
-- 'decodeStored' reads it, with the same refusals, and nothing is kept.
--
-- The decoder of 'decodeStored' made values of the heap for each number
-- that it read and dropped. On undo records of the last weeks of
-- mainnet, 248 kB on average, it took 400 to 440 µs to step to the middle
-- entry, and this loop takes 105 to 110 µs. The loop is as fast as the
-- same loop in C. The time is in the first pass over the bytes, whose
-- fields of varied lengths the processor cannot predict: the same record
-- walked again and again takes 23 µs.
entryAt :: ByteString -> Int -> Int -> Either String Int
entryAt bytes = entries
  where
    -- The count of entries left to step over, and the offset of the next
    entries :: Int -> Int -> Either String Int
    entries 0 !at = Right at
    entries left !at = countAt bytes at Left (outputs (left - 1))
    -- The same, with the count of outputs left in the current entry
    outputs :: Int -> Int -> Int -> Either String Int
    outputs left 0 !at = entries left at
    outputs left count !at =
      varInt32At bytes at Left $ \code next ->
        -- The field that 'storedOutput' reads and drops
        if code `shiftR` 1 > 0
          then varInt32At bytes next Left (\_ after -> amount after)
          else amount next
      where
        amount !at' =
          varIntAt bytes at' Left $ \_ next ->
            varInt32At bytes next Left $ \form after ->
              let end = after + formSize form
               in if end > BS.length bytes
                    then Left "the undo data ends inside a script"
                    else outputs left (count - 1) end

-- | The 'compactSize' at an offset of bytes, with the offset after it, to
-- the last function, or why it cannot be read, to the other. A count of
-- one byte, as almost every count of undo data is, makes no value of the
-- heap.
countAt :: ByteString -> Int -> (String -> r) -> (Int -> Int -> r) -> r
countAt bytes at refused found
  | at >= BS.length bytes = refused "the undo data ends before a count"
  | first < 0xfd = found (fromIntegral first) (at + 1)
  | otherwise = case runGetPure ((,) <$> compactSize <*> remaining) (BS.drop at bytes) of
      Left why -> refused why
      Right (count, left) -> found count (BS.length bytes - left)
  where
    first = BS.unsafeIndex bytes at
{-# INLINE countAt #-}

-- | A list that starts with its length as a compact size.
listOf :: Get a -> Get [a]
listOf item = compactSize >>= (`replicateM` item)

-- | One spent output: @TxInUndoFormatter@ of Bitcoin Core.
storedOutput :: Get StoredOutput
storedOutput = do
  code <- varInt32
  let height = code `shiftR` 1
  -- Always 0 since Bitcoin Core 0.15, and the version of a transaction
  -- before. The node reads a VARINT here, and so does this.
  when (height > 0) (void varInt32)
  amount <- decompressAmount <$> varInt
  script <- storedScript
  pure StoredOutput {height, coinbase = odd code, amount, script}

-- | A number in the @VARINT@ of Bitcoin Core, which is not the compact
-- size of the network protocol. The bytes are in base 128, the most
-- significant first, and each byte but the last has its high bit set. One
-- is added after each byte but the last, so that a number has only one
-- encoding. A number that does not fit in 64 bits is refused.
varInt :: Get Word64
varInt = go 0
  where
    go n = do
      byte <- get @Word8
      when (n > maxBound `shiftR` 7) tooLarge
      let n' = n `shiftL` 7 .|. fromIntegral (byte .&. 0x7f)
      if byte .&. 0x80 == 0
        then pure n'
        else when (n' == maxBound) tooLarge >> go (n' + 1)
    tooLarge = fail "a VARINT does not fit in 64 bits"

-- | A 'varInt' at an offset of bytes: the number and the offset after it,
-- to the last function, or why it cannot be read, to the other. It is
-- inlined where it is called, as 'Sediment.Vlq.vlqAt' is,
-- so that a loop that reads numbers makes no value of the heap for one.
--
-- 'varInt' reads the same numbers, and refuses the same bytes, in the
-- decoder of 'decodeStored'. Built on this function, through @ensure@ and
-- @skip@ of cereal, it made 'decodeStored' about 8% slower on mainnet: so
-- it keeps its own loop.
varIntAt :: ByteString -> Int -> (String -> r) -> (Word64 -> Int -> r) -> r
varIntAt bytes at refused found = go 0 at
  where
    -- The number so far, and the offset of its next byte
    go !n !next
      | next >= BS.length bytes = refused "the bytes end inside a VARINT"
      | n > maxBound `shiftR` 7 = refused tooLarge
      | byte .&. 0x80 == 0 = found n' (next + 1)
      | n' == maxBound = refused tooLarge
      | otherwise = go (n' + 1) (next + 1)
      where
        byte = BS.unsafeIndex bytes next
        n' = n `shiftL` 7 .|. fromIntegral (byte .&. 0x7f)
    tooLarge = "a VARINT does not fit in 64 bits"
{-# INLINE varIntAt #-}

-- | A 'varInt' in a field of 32 bits. The node refuses a number that does
-- not fit in the field, and so does this.
varInt32 :: Get Word32
varInt32 = do
  n <- varInt
  when (n > 0xffffffff) (fail "a VARINT does not fit in 32 bits")
  pure (fromIntegral n)

-- | 'varIntAt' for a field of 32 bits, as 'varInt32' reads it.
varInt32At :: ByteString -> Int -> (String -> r) -> (Word32 -> Int -> r) -> r
varInt32At bytes at refused found = varIntAt bytes at refused $ \n next ->
  if n > 0xffffffff then refused "a VARINT does not fit in 32 bits" else found (fromIntegral n) next
{-# INLINE varInt32At #-}

-- | The amount in satoshis, from its compressed form in the undo data:
-- @DecompressAmount@ of Bitcoin Core. The compressed form takes out the
-- zeros at the end of an amount, so that a round amount is a small number.
decompressAmount :: Word64 -> Word64
decompressAmount 0 = 0
decompressAmount compressed
  | zeros < 9 = (rest `div` 9 * 10 + rest `mod` 9 + 1) * 10 ^ zeros
  | otherwise = (rest + 1) * 10 ^ zeros
  where
    -- The count of zeros at the end of the amount, up to 9, then the
    -- digits before them
    (rest, zeros) = (compressed - 1) `divMod` 10

-- | An output script in its form of the undo data: a @VARINT@ that is
-- the form, then the bytes. Forms 0 to 5 are the short forms, and any
-- other value is the length of the script plus 6.
storedScript :: Get StoredScript
storedScript = do
  form <- varInt32
  bytes <- getByteString (formSize form)
  pure $ case form of
    0 -> KeyHashForm bytes
    1 -> ScriptHashForm bytes
    _
      | form < specialForms -> PublicKeyForm (fromIntegral form) bytes
      | otherwise -> WholeScript bytes

-- | The count of bytes that follow the form of a stored script: 20 for a
-- hash, 32 for the x of a public key, and the length of a whole script.
formSize :: Word32 -> Int
formSize form
  | form < 2 = 20
  | form < specialForms = 32
  | otherwise = fromIntegral (form - specialForms)

-- | The forms of a stored script below this one are the short forms.
specialForms :: Word32
specialForms = 6

-- | The whole output script from its stored form: @DecompressScript@ of
-- Bitcoin Core. It fails for a public key of form 4 or 5 that is not a
-- point of the curve, and for a 'PublicKeyForm' with another form than 2
-- to 5, which 'decodeStored' never gives.
restoreScript :: StoredScript -> Either String ByteString
restoreScript = \case
  KeyHashForm hash -> Right (payToPublicKeyHash hash)
  ScriptHashForm hash -> Right (payToScriptHash hash)
  PublicKeyForm 2 x -> Right (payToPublicKey (BS.cons 0x02 x))
  PublicKeyForm 3 x -> Right (payToPublicKey (BS.cons 0x03 x))
  PublicKeyForm 4 x -> payToPublicKey <$> uncompressed (BS.cons 0x02 x)
  PublicKeyForm 5 x -> payToPublicKey <$> uncompressed (BS.cons 0x03 x)
  PublicKeyForm form _ -> Left ("the undo data has no form " <> show form <> " of a public key")
  WholeScript script -> Right script

-- | @OP_DUP OP_HASH160@, the 20 bytes, @OP_EQUALVERIFY OP_CHECKSIG@.
payToPublicKeyHash :: ByteString -> ByteString
payToPublicKeyHash hash = BS.pack [0x76, 0xa9, 20] <> hash <> BS.pack [0x88, 0xac]

-- | @OP_HASH160@, the 20 bytes, @OP_EQUAL@.
payToScriptHash :: ByteString -> ByteString
payToScriptHash hash = BS.pack [0xa9, 20] <> hash <> BS.pack [0x87]

-- | The public key, of 33 or of 65 bytes, then @OP_CHECKSIG@.
payToPublicKey :: ByteString -> ByteString
payToPublicKey key = BS.cons (fromIntegral (BS.length key)) key <> BS.pack [0xac]

-- | The 65 bytes of a public key, from its 33 bytes: its x, and @02@ or
-- @03@ for a y that is even or odd. The y is a square root modulo the
-- prime of the curve, which libsecp256k1 computes, as it does for the
-- node.
--
-- The 33 bytes of forms 2 and 3 never come here: the node keeps them
-- without a check that they are a point of the curve.
uncompressed :: ByteString -> Either String ByteString
uncompressed compressed = case importPubKey compressed of
  Just key -> Right (exportPubKey False key)
  Nothing -> Left "a public key of the undo data is not a point of the curve"
