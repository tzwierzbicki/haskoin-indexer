{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Rest.Block
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- A block that wallet mode read through the REST interface of its node,
-- checked, with what wallet mode needs of it: the ids of its
-- transactions, the address key and the amount of each output, the
-- outpoint that each input spends, and the address key and the amount of
-- the output that each input spends (@docs\/design\/wallet\/rest.md@, "Reading through
-- REST").
--
-- == The problem
--
-- Wallet mode reads no file of the node: the node may delete its files,
-- and their formats are not public. It asks the node for the bytes of a
-- block (@\/rest\/block@) and for the outputs that the block spends
-- (@\/rest\/spenttxouts@). Nothing proves that these bytes are those of
-- the block that was asked, or that the spent outputs are those of its
-- inputs. A node that is confused, or a bug of the indexer, would then give
-- wrong answers forever, silently.
--
-- == The checks
--
-- 'checkBlock' refuses the bytes unless:
--
-- * the double SHA-256 of their first 80 bytes is the hash that was asked;
-- * the scanner of the whole index accepts them as a block
--   ('Haskoin.Indexer.Kernel.Scan.scanBlock', as it is): each transaction
--   whole, its id, the counts;
-- * the merkle root of the ids is the one of the header, so every id, and
--   every byte that an id covers, is the one that the header commits to;
-- * the spent outputs name as many transactions as the block has, none for
--   the coinbase, and for each other transaction one output for each of
--   its inputs, with no byte left.
--
-- The previous hash of the header is checked by the reader of a range of
-- blocks ("Haskoin.Indexer.Wallet.Rest.Range"), which knows the block
-- before. The spent outputs are not proven by any hash: the node is
-- trusted for them, as the whole index trusts its undo files, and the
-- counts make a shifted or a truncated list impossible to take.
--
-- == The same code as the whole index
--
-- Once the bytes are in memory, both modes read them with the same code:
-- the scanner gives the ids, the places and the counts, and the address
-- key of every script is the one of the scan of the whole index
-- (@haskoin_indexer_scan_address_key@ of the scanner kernel), which takes
-- the token prefix of Bitcoin Cash off. Only the outputs and the
-- outpoints are read here, at the places that the scan gives, which the
-- scanner has already checked: the scan of the whole index does not give
-- the scripts. The spent outputs have a format of their own, which this
-- module reads: for each transaction, its count of spent outputs, then
-- each as an amount of 8 bytes and a script with its length, as in a
-- transaction (Bitcoin Cash Node writes the token prefix inside the
-- script). The undo format that the whole index scans does not fit: it
-- is compressed, and a spent output there carries the height of its
-- block, which REST does not give.
--
-- == The walk in C
--
-- The outputs, the outpoints and the spent outputs are read by a walk in
-- C (@cbits\/haskoin_indexer_walk.h@), which writes their records
-- straight into the arrays of the block and calls the key function of the
-- scanner for each script: three calls for a block, and nothing allocated
-- for an output or an input. The walk in Haskell that it replaced, which
-- called the kernel once for each script, took 108 ns and allocated about
-- 1 kB for each output or input. The walk in C takes 48 ns for each, of
-- which the SHA-256 of the key takes 36: 0.4 to 0.8 ms for a block of
-- Bitcoin of 2017 to 2025, measured alone (@docs\/design\/wallet\/rest.md@, \"Reading
-- through REST\"). That walk in Haskell is now
-- "Haskoin.Indexer.Wallet.Rest.Reference", the definition that the tests
-- hold the walk in C to: the same records, and the same refusals with
-- the same words.
--
-- Nothing has checked the spent outputs when the walk reads them, and
-- the walk of the block trusts the counts of the scan only as far as it
-- checks them: the C tests every bound before it reads, as the walk in
-- Haskell does.
--
-- The calls are @safe@, as those of the scanner
-- ("Haskoin.Indexer.Kernel.Scan"): the walk of a block takes up to a
-- millisecond, and an @unsafe@ call would keep every other thread from a
-- collection all that time. So every pointer that they get is to pinned
-- memory: the bytes of a strict 'ByteString', the arrays of
-- 'Data.Vector.Storable.Mutable.unsafeNew', and 'alloca'.
--
-- == Memory
--
-- The facts are arrays of records of fixed size, t'BlockOutput' of 32
-- bytes and t'BlockInput' of 40, with the scripts left where they are in the
-- bytes of the answers: a block takes about twice the bytes that the node
-- sent, however many outputs it has. A value of haskoin-core for each
-- transaction would take ten times that.
--
-- The arrays are in a t'Room', which the reader of a range uses again for
-- a later block ('checkBytesIn', 'checkSpentIn'). 'checkBytes' and
-- 'checkSpent' take a new room each, and are pure.
module Haskoin.Indexer.Wallet.Rest.Block
  ( -- * A checked block
    CheckedBlock (..),
    BlockOutput (..),
    BlockInput (..),
    checkBlock,
    BlockFailure (..),
    describeBlockFailure,

    -- * In two steps
    ScannedBlock (..),
    checkBytes,
    checkBytesIn,
    largestSpent,
    largestPlaced,
    checkSpent,
    checkSpentIn,

    -- * Its transactions
    txCount,
    txIds,
    txBytes,
    outputsOf,
    inputsOf,
    outpointOf,
    outputScript,
    spentScript,

    -- * The spent outputs alone
    spentOutputs,

    -- * For the reference
    compactAt,
    littleEndian,
  )
where

import Control.Exception (evaluate)
import Control.Monad (forM_, unless, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), except, runExceptT, throwE, withExceptT)
import Data.Bifunctor (first)
import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short qualified as SBS
import Data.ByteString.Unsafe (unsafeIndex, unsafeUseAsCStringLen)
import Data.Bytewise (decode, encode)
import Data.Text qualified as T
import Data.Vector.Storable qualified as VS
import Data.Vector.Storable.Mutable qualified as VSM
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64, Word8)
import Foreign.C.Types (CSize (..))
import Foreign.Marshal.Alloc (alloca)
import Foreign.Marshal.Utils (copyBytes, fillBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import Foreign.Storable (Storable (..))
import Haskoin.Block.Common (BlockHash, BlockHeader (..), blockHashToHex)
import Haskoin.Indexer.Kernel.Scan (ScanError (..), scanBlockIn)
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds (..))
import Haskoin.Indexer.Kernel.Sha256 (doubleSha256)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), addressKeySize)
import Haskoin.Indexer.Scan.Record (BlockScan (..), TxRecord (..))
import Haskoin.Indexer.Wallet.Rest.Room (Memory, Room, memoryFor, newRoom)
import Haskoin.Indexer.Wallet.Rest.Room qualified as Room (Room (..))
import Haskoin.Transaction.Common (OutPoint, TxHash)
import System.IO.Unsafe (unsafePerformIO)
import Text.Printf (printf)

-- | A block whose bytes and spent outputs passed the checks of
-- 'checkBlock': of 'checkBytes', then of 'checkSpent', which alone makes
-- one.
data CheckedBlock = CheckedBlock
  { hash :: !BlockHash,
    header :: !BlockHeader,
    -- | the bytes of the block, as the node sent them
    bytes :: !ByteString,
    -- | the spent outputs, as the node sent them: the scripts of 'inputs'
    -- are there
    spentBytes :: !ByteString,
    -- | The scan of the block: for each transaction its id, its place in
    -- the bytes of the block, its sizes and its counts, in its order; the
    -- size without witnesses, and the sum of the amounts of its outputs.
    scan :: !BlockScan,
    -- | every output of the block, in the order of the block: the index of
    -- one is its position among the outputs of the block
    outputs :: !(VS.Vector BlockOutput),
    -- | every input of the block but the one of the coinbase, in the order
    -- of the block
    inputs :: !(VS.Vector BlockInput),
    -- | For each transaction, where its outputs start in 'outputs', and the
    -- count of all of them at the end.
    outputStarts :: !(VU.Vector Int),
    -- | the same for 'inputs': the coinbase has none there
    inputStarts :: !(VU.Vector Int)
  }

-- | An output: of a transaction of the block, or one that an input of the
-- block spends.
data BlockOutput = BlockOutput
  { -- | in satoshis
    value :: !Word64,
    -- | the address key of its script, or 'Nothing' for a script that has
    -- no address
    key :: !(Maybe AddressKey),
    -- | Whether an output with a key holds tokens of Bitcoin Cash: its
    -- script field starts with a token prefix, and its key is the one of
    -- the script after the prefix. False for an output without a key, as
    -- the whole index marks the tokens of outputs with an address only.
    tokens :: !Bool,
    -- | where its script field is: in the bytes of the block for an output
    -- of the block, in the spent outputs for a spent one
    scriptAt :: !Int,
    scriptSize :: !Int
  }
  deriving (Eq, Show)

-- | 32 bytes: the amount, the place and the size of the script, the key,
-- and a byte that says whether there is a key and whether the script
-- holds tokens (0: no key, 1: a key, 2: a key and tokens).
instance Storable BlockOutput where
  sizeOf _ = 32
  alignment _ = 8
  peek p = do
    value <- peekByteOff p 0
    scriptAt <- fromIntegral <$> (peekByteOff p 8 :: IO Word32)
    scriptSize <- fromIntegral <$> (peekByteOff p 12 :: IO Word32)
    kind <- peekByteOff p 28 :: IO Word8
    key <- if kind == 0 then pure Nothing else Just . AddressKey <$> SBS.packCStringLen (castPtr (p `plusPtr` 16), addressKeySize)
    pure BlockOutput {value, key, tokens = kind == 2, scriptAt, scriptSize}
  poke p output = do
    fillBytes p 0 32
    pokeByteOff p 0 output.value
    pokeByteOff p 8 (fromIntegral output.scriptAt :: Word32)
    pokeByteOff p 12 (fromIntegral output.scriptSize :: Word32)
    case output.key of
      Nothing -> pure ()
      Just (AddressKey key) -> do
        SBS.useAsCStringLen key $ \(bytes, size) -> copyBytes (castPtr (p `plusPtr` 16)) bytes (min size addressKeySize)
        pokeByteOff p 28 (if output.tokens then 2 else 1 :: Word8)

-- | An input after the coinbase: where the outpoint that it spends is, and
-- the output that it spends.
data BlockInput = BlockInput
  { -- | the place of its outpoint, 36 bytes, in the bytes of the block
    outpointAt :: !Int,
    spent :: !BlockOutput
  }
  deriving (Eq, Show)

-- | 40 bytes: the spent output, then the place of the outpoint.
instance Storable BlockInput where
  sizeOf _ = 40
  alignment _ = 8
  peek p = flip BlockInput <$> peek (castPtr p) <*> (fromIntegral <$> (peekByteOff p 32 :: IO Word32))
  poke p input = do
    poke (castPtr p) input.spent
    pokeByteOff p 32 (fromIntegral input.outpointAt :: Word32)
    pokeByteOff p 36 (0 :: Word32)

-- | Why the answers of the node are not a block and its spent outputs.
data BlockFailure
  = -- | the bytes are shorter than a header and a count of transactions
    NoHeader
  | -- | the 80 bytes of the header have another hash than the one asked:
    -- the hash that they have
    HashDiffers !BlockHash
  | -- | the scanner refuses the bytes
    ScanRefused !ScanError
  | -- | the merkle root of the ids is not the one of the header: a
    -- transaction is not the one that the header commits to
    RootDiffers
  | -- | The outputs or the inputs of the transaction at this position
    -- cannot be read, after the scanner took them: a fault of the indexer.
    TxUnreadable !Int !String
  | -- | the spent outputs are cut, or bytes follow them
    SpentUnreadable !String
  | -- | the spent outputs are those of so many transactions, and the block
    -- has so many
    SpentTxCount !Int !Int
  | -- | the transaction at this position has so many spent outputs, and so
    -- many inputs that spend one (none for the coinbase)
    SpentInputCount !Int !Int !Int
  deriving (Eq, Show)

-- | A sentence that says why the answers of the node for a block are
-- refused.
describeBlockFailure :: BlockFailure -> String
describeBlockFailure = \case
  NoHeader -> "The block is shorter than a header."
  HashDiffers hash -> "The header of the block is the one of block " <> T.unpack (blockHashToHex hash) <> ", not the one asked."
  ScanRefused refused -> printf "The block is refused by the scanner: %s at byte %d." (show refused.refusal) refused.offset
  RootDiffers -> "The transactions of the block are not those that its header commits to."
  TxUnreadable at why -> printf "Transaction %d of the block cannot be read: %s." at why
  SpentUnreadable why -> "The outputs that the block spends cannot be read: " <> why <> "."
  SpentTxCount given expected -> printf "The node gave the spent outputs of %d transactions, and the block has %d." given expected
  SpentInputCount at given expected -> printf "The node gave %d spent outputs for transaction %d of the block, which spends %d." given at expected

-- | A block from the answers of the node for a hash: the bytes of the
-- block and its spent outputs, checked as the head of the module says, with
-- the address keys of the scripts of a network: 'checkBytes', then
-- 'checkSpent'.
checkBlock :: AddressKinds -> BlockHash -> ByteString -> ByteString -> Either BlockFailure CheckedBlock
checkBlock kinds hash bytes spentBytes = checkBytes hash bytes >>= \scanned -> checkSpent kinds scanned spentBytes

-- | The bytes of a block, checked, before its spent outputs are asked:
-- what 'largestSpent' needs to know.
data ScannedBlock = ScannedBlock
  { hash :: !BlockHash,
    header :: !BlockHeader,
    bytes :: !ByteString,
    scan :: !BlockScan
  }

-- | The bytes of a block for a hash, checked: the hash of the header is
-- the hash, the scanner takes them, and the merkle root of the ids is the
-- one of the header.
checkBytes :: BlockHash -> ByteString -> Either BlockFailure ScannedBlock
checkBytes hash bytes = unsafePerformIO (newRoom >>= \room -> checkBytesIn room hash bytes)

-- | 'checkBytes' with the records of the transactions in a room. The
-- block is checked when it returns.
checkBytesIn :: Room -> BlockHash -> ByteString -> IO (Either BlockFailure ScannedBlock)
checkBytesIn room hash bytes = runExceptT $ do
  when (BS.length bytes < 81) (throwE NoHeader)
  let headerBytes = BS.take 80 bytes
  unless (doubleSha256 headerBytes == encode hash) $
    throwE (either (const NoHeader) HashDiffers (decode (doubleSha256 headerBytes)))
  header <- except (first (const NoHeader) (decode headerBytes))
  (count, _) <- maybe (throwE NoHeader) pure (compactAt bytes (BS.length bytes) 80)
  scan <- withExceptT ScanRefused (ExceptT (scanBlockIn (memoryFor room.txs) count bytes))
  unless (scan.merkleRoot == header.merkle) (throwE RootDiffers)
  lift (evaluate ScannedBlock {hash, header, bytes, scan})

-- | The largest answer of @\/rest\/spenttxouts@ that a block can have: 5
-- bytes for each count, the one of the transactions and one for each
-- transaction, and 10,300 bytes for each input after the coinbase. A
-- spent output has 8 bytes of amount, 3 of length, and a script field of
-- 10,289 bytes at most: a script that can be spent has 10,000 bytes at
-- most, and the token prefix of Bitcoin Cash before it, with its
-- commitment, less than 290.
--
-- One bound for all blocks would be too low for some: a block of Bitcoin
-- Cash of 32 MB can have about 780,000 inputs of 41 bytes, which can spend
-- outputs of 10,011 bytes each, 7.8 GB. With a bound for each block,
-- wallet mode asks for the spent outputs of any block, and refuses before
-- it reads them more bytes than its inputs can spend.
--
-- The bound never passes 'largestPlaced': 'checkSpent' refuses 4 GiB or
-- more, as a place in a record has 4 bytes, so an answer of that size is
-- refused before it is read into memory, not after. The inputs of a
-- block of 32 MB reach that only if they spend 5,500 bytes each on
-- average, where the spent outputs of both chains are a sixth of the
-- bytes of their blocks (@docs\/design\/wallet\/rest.md@, \"Reading through REST\").
largestSpent :: ScannedBlock -> Int
largestSpent scanned = min largestPlaced (5 * (VS.length txs + 1) + 10300 * VU.sum (VU.drop 1 (fst (txCounts txs))))
  where
    txs = scanned.scan.txs

-- | The most bytes of spent outputs that 'checkSpent' takes: one less
-- than 4 GiB, the last place that the 4 bytes of a record can name.
largestPlaced :: Int
largestPlaced = 4294967295

-- | A block whose bytes passed 'checkBytes', with its spent outputs,
-- checked: as many transactions as the block has, as many outputs for each
-- as it has inputs (none for the coinbase), and no byte after them.
--
-- Three calls of the walk in C, each only when the one before passed: the
-- form of the spent outputs, with their counts and no key, whose counts
-- are then compared with the scan's; the outputs and the outpoints of the
-- block; the spent outputs, with their keys, into the inputs.
checkSpent :: AddressKinds -> ScannedBlock -> ByteString -> Either BlockFailure CheckedBlock
checkSpent kinds scanned spentBytes = unsafePerformIO (newRoom >>= \room -> checkSpentIn room kinds scanned spentBytes)

-- | 'checkSpent' with the outputs and the inputs of the block in a room.
-- The block is checked, and its arrays are whole, when it returns.
checkSpentIn :: Room -> AddressKinds -> ScannedBlock -> ByteString -> IO (Either BlockFailure CheckedBlock)
checkSpentIn room kinds ScannedBlock {hash, header, bytes, scan} spentBytes = runExceptT $ do
  let (allInputCounts, outputCounts) = txCounts scan.txs
      blockTxs = VS.length scan.txs
      outputStarts = VU.scanl' (+) 0 outputCounts
      -- The coinbase spends no output
      inputCounts = VU.imap (\at count -> if at == 0 then 0 else count) allInputCounts
  form <- except (first SpentUnreadable (spentForm spentBytes blockTxs))
  unless (form.txCount == blockTxs) $ throwE (SpentTxCount form.txCount blockTxs)
  forM_ (VU.findIndex id (VU.zipWith (/=) form.counts inputCounts)) $ \at ->
    throwE (SpentInputCount at (form.counts VU.! at) (inputCounts VU.! at))
  (outputs, inputs) <- ExceptT (walkBlock room kinds bytes spentBytes scan.txs (VU.last outputStarts) form.outputCount)
  -- The fields are strict: every array is whole here
  lift $
    evaluate
      CheckedBlock
        { hash,
          header,
          bytes,
          spentBytes,
          scan,
          outputs,
          inputs,
          outputStarts,
          inputStarts = VU.scanl' (+) 0 inputCounts
        }

-- | The count of inputs and the count of outputs of each transaction of a
-- scan. They are read where the scanner wrote them, as numbers of 4
-- bytes, and no t'TxRecord' is built: reading a record copies its id,
-- which for the thousands of transactions of a block takes longer than
-- the walk in C of all their outputs. The places are those of the
-- 'Storable' instance of t'TxRecord': 13 numbers of 4 bytes for each
-- record, the count of inputs at byte 44 and the count of outputs at byte
-- 48.
txCounts :: VS.Vector TxRecord -> (VU.Vector Int, VU.Vector Int)
txCounts txs = (countAt 11, countAt 12)
  where
    numbers = VS.unsafeCast txs :: VS.Vector Word32
    countAt word = VU.generate (VS.length txs) (\at -> fromIntegral (numbers VS.! (13 * at + word)))

-- | What the walk of the form of the spent outputs gives.
data SpentForm = SpentForm
  { -- | the count of the transactions that the spent outputs are those of
    txCount :: !Int,
    -- | the count of the spent outputs of each transaction, for as many
    -- transactions as the room asked
    counts :: !(VU.Vector Int),
    -- | the count of all the spent outputs
    outputCount :: !Int
  }

-- | The form of an answer of @\/rest\/spenttxouts@, checked by the walk in
-- C with no key (@haskoin_indexer_walk_spent_form@), with the counts of
-- that many transactions at most: the room. Or the words of its refusal.
spentForm :: ByteString -> Int -> Either String SpentForm
spentForm bytes room = unsafePerformIO $ do
  counts <- VSM.unsafeNew room
  unsafeUseAsCStringLen bytes $ \(start, size) ->
    VSM.unsafeWith counts $ \countsAt ->
      alloca $ \txCountAt ->
        alloca $ \outputCountAt -> do
          refusal <- c_spentForm (castPtr start) (fromIntegral size) countsAt (fromIntegral room) txCountAt outputCountAt
          given <- fromIntegral <$> peek txCountAt
          outputCount <- fromIntegral <$> peek outputCountAt
          written <- VS.unsafeFreeze counts
          pure $
            if refusal /= ok
              then Left (refusalWords refusal)
              else Right SpentForm {txCount = given, counts = VU.generate (min room given) (fromIntegral . (written VS.!)), outputCount}

-- | The outputs of every transaction of a block, and the inputs of its
-- transactions but the coinbase, in the order of the block, written
-- straight into arrays of a room of so many outputs and inputs: the
-- outputs and the places of the outpoints by the walk of the block in C
-- (@haskoin_indexer_walk_block@), then the outputs that the inputs spend
-- by the walk of the spent outputs ('fillSpent'), whose form passed. The
-- scanner checked the bytes of the block, so the walk steps over the
-- fields that it counted; a field that ends past its transaction, or
-- another count than the scan's, is still refused.
walkBlock ::
  Room ->
  AddressKinds ->
  ByteString ->
  ByteString ->
  VS.Vector TxRecord ->
  Int ->
  Int ->
  IO (Either BlockFailure (VS.Vector BlockOutput, VS.Vector BlockInput))
walkBlock room kinds bytes spentBytes txs outputCount inputCount = do
  outputs <- arrayIn room.outputs outputCount
  inputs <- arrayIn room.inputs inputCount
  (refusal, refusedTx) <-
    unsafeUseAsCStringLen bytes $ \(start, size) ->
      VS.unsafeWith txs $ \records ->
        VSM.unsafeWith outputs $ \outputsAt ->
          VSM.unsafeWith inputs $ \inputsAt ->
            alloca $ \refusedAt -> do
              refusal <- c_walkBlock (castPtr start) (fromIntegral size) records (fromIntegral (VS.length txs)) (kindBits kinds) outputsAt (fromIntegral outputCount) inputsAt (fromIntegral inputCount) refusedAt
              (refusal,) . fromIntegral <$> peek refusedAt
  if refusal /= ok
    then pure (Left (TxUnreadable refusedTx (refusalWords refusal)))
    else do
      spent <- VSM.unsafeWith inputs $ \inputsAt -> fillSpent kinds spentBytes inputsAt inputCount
      -- Never a refusal: the form of these bytes passed
      if spent /= ok
        then pure (Left (SpentUnreadable (refusalWords spent)))
        else Right <$> ((,) <$> VS.unsafeFreeze outputs <*> VS.unsafeFreeze inputs)

-- | An array of so many values in the memory of a room.
arrayIn :: (Storable a) => Memory -> Int -> IO (VSM.IOVector a)
arrayIn memory count = (`VSM.unsafeFromForeignPtr0` count) <$> memoryFor memory count

-- | Writes the record of each output of an answer of
-- @\/rest\/spenttxouts@, with its key, to records that start with it, as
-- t'BlockOutput' and t'BlockInput' do, so many at most:
-- @haskoin_indexer_walk_spent_outputs@. Gives its refusal, or 'ok'.
--
-- A record smaller than an output is a defect of this program, not of
-- the bytes of the node: the walk refuses it before it writes, and this
-- raises an error, as the sort raises one for fields outside its records
-- ("Sediment.Sort"). A t'BlockFailure' would blame the
-- node.
fillSpent :: forall record. (Storable record) => AddressKinds -> ByteString -> Ptr record -> Int -> IO Word32
fillSpent kinds bytes records room = do
  refusal <-
    unsafeUseAsCStringLen bytes $ \(start, size) ->
      c_spentOutputs (castPtr start) (fromIntegral size) (kindBits kinds) (castPtr records) (fromIntegral stride) (fromIntegral room)
  when (refusal == strideRefused) $
    error ("the walk of spent outputs into records of " <> show stride <> " bytes, fewer than the 32 of an output")
  pure refusal
  where
    stride = sizeOf (undefined :: record)

-- | The outputs that each transaction of a block spends, from the answer of
-- @\/rest\/spenttxouts@: the count of the spent outputs of each
-- transaction, in the order of the block, and all of them in that order.
-- Each script is placed in these bytes.
--
-- A first walk of the form, with no room, gives the count of the
-- transactions; a second one their counts; a third one writes the
-- outputs into an array of their count.
spentOutputs :: AddressKinds -> ByteString -> Either String (VU.Vector Int, VS.Vector BlockOutput)
spentOutputs kinds bytes = do
  counted <- spentForm bytes 0
  form <- spentForm bytes counted.txCount
  outputs <- unsafePerformIO $ do
    records <- VSM.unsafeNew form.outputCount
    refusal <- VSM.unsafeWith records $ \at -> fillSpent kinds bytes at form.outputCount
    if refusal /= ok then pure (Left (refusalWords refusal)) else Right <$> VS.unsafeFreeze records
  pure (form.counts, outputs)

-- | The walk in C went to the end: @HASKOIN_INDEXER_WALK_OK@.
ok :: Word32
ok = 0

-- | The walk in C was given records smaller than an output:
-- @HASKOIN_INDEXER_WALK_STRIDE@, a defect of its caller ('fillSpent').
strideRefused :: Word32
strideRefused = 14

-- | The words of a refusal of the walk in C, a number of @enum
-- haskoin_indexer_walk_refusal@: the words of the walk in Haskell
-- ("Haskoin.Indexer.Wallet.Rest.Reference"), which the specs hold both
-- to.
refusalWords :: Word32 -> String
refusalWords = \case
  1 -> "the bytes end inside the count of transactions"
  2 -> "more transactions than bytes"
  3 -> "the bytes end inside a count of outputs"
  4 -> "the bytes end inside an output"
  5 -> "bytes follow the last transaction"
  6 -> "its count of inputs ends past it"
  7 -> "another count of inputs than the scan's"
  8 -> "more inputs than spent outputs"
  9 -> "an input ends past it"
  10 -> "another count of outputs than the scan's"
  11 -> "an output ends past it"
  12 -> "more outputs than the array holds"
  13 -> "the bytes are 4 GiB or more"
  other -> "the walk gave refusal " <> show other

-- | A compact size of Bitcoin at a place of the bytes, and the place after
-- it, if it ends before the end given. As
-- 'Haskoin.Indexer.Node.BlockFiles.compactSize', which reads it with
-- @bytewise@, it refuses a count that is not in its shortest form or is above
-- 33,554,432.
compactAt :: ByteString -> Int -> Int -> Maybe (Int, Int)
compactAt bytes end place
  | place >= end = Nothing
  | otherwise = case unsafeIndex bytes place of
      0xfd -> long 2 0xfd
      0xfe -> long 4 0x10000
      0xff -> long 8 0x100000000
      short -> Just (fromIntegral short, place + 1)
  where
    long width least
      | place + 1 + width > end = Nothing
      | count < least || count > 0x02000000 = Nothing
      | otherwise = Just (fromIntegral count, place + 1 + width)
      where
        count = littleEndian bytes (place + 1) width

-- | So many bytes at a place, least significant first.
littleEndian :: ByteString -> Int -> Int -> Word64
littleEndian bytes place width = go (width - 1) 0
  where
    go at acc
      | at < 0 = acc
      | otherwise = go (at - 1) (acc `shiftL` 8 .|. fromIntegral (unsafeIndex bytes (place + at)))

-- | The count of transactions of the block.
txCount :: CheckedBlock -> Int
txCount block = VS.length block.scan.txs

-- | The ids of the transactions of the block, in its order.
txIds :: CheckedBlock -> [TxHash]
txIds block = [tx.txid | tx <- VS.toList block.scan.txs]

-- | The bytes of the transaction at a position of the block, witness
-- included.
txBytes :: CheckedBlock -> Int -> ByteString
txBytes block at = let tx = block.scan.txs VS.! at in BS.take tx.size (BS.drop tx.offset block.bytes)

-- | The outputs of the transaction at a position of the block, in order.
outputsOf :: CheckedBlock -> Int -> VS.Vector BlockOutput
outputsOf block at = VS.slice start (block.outputStarts VU.! (at + 1) - start) block.outputs
  where
    start = block.outputStarts VU.! at

-- | The inputs of the transaction at a position of the block, in order:
-- none for the coinbase.
inputsOf :: CheckedBlock -> Int -> VS.Vector BlockInput
inputsOf block at = VS.slice start (block.inputStarts VU.! (at + 1) - start) block.inputs
  where
    start = block.inputStarts VU.! at

-- | The outpoint that an input of the block spends. The scanner read its 36
-- bytes, so they decode.
outpointOf :: CheckedBlock -> BlockInput -> OutPoint
outpointOf block input = either (error . ("an outpoint that the scanner read: " <>)) id (decode (BS.take 36 (BS.drop input.outpointAt block.bytes)))

-- | The script field of an output of the block, token prefix included.
outputScript :: CheckedBlock -> BlockOutput -> ByteString
outputScript block output = BS.take output.scriptSize (BS.drop output.scriptAt block.bytes)

-- | The script field of the output that an input of the block spends,
-- token prefix included.
spentScript :: CheckedBlock -> BlockInput -> ByteString
spentScript block input = BS.take input.spent.scriptSize (BS.drop input.spent.scriptAt block.spentBytes)

-- | The bits of the kinds of address, as the C takes them.
kindBits :: AddressKinds -> Word32
kindBits (AddressKinds bits) = bits

-- | @haskoin_indexer_walk_spent_form@: checks the form of the spent
-- outputs, and gives their counts.
foreign import ccall safe "haskoin_indexer_walk_spent_form"
  c_spentForm :: Ptr Word8 -> CSize -> Ptr Word32 -> CSize -> Ptr CSize -> Ptr CSize -> IO Word32

-- | @haskoin_indexer_walk_spent_outputs@: writes the records of the spent
-- outputs, a stride apart.
foreign import ccall safe "haskoin_indexer_walk_spent_outputs"
  c_spentOutputs :: Ptr Word8 -> CSize -> Word32 -> Ptr Word8 -> CSize -> CSize -> IO Word32

-- | @haskoin_indexer_walk_block@: writes the records of the outputs of a
-- block and the places of the outpoints of its inputs.
foreign import ccall safe "haskoin_indexer_walk_block"
  c_walkBlock :: Ptr Word8 -> CSize -> Ptr TxRecord -> CSize -> Word32 -> Ptr BlockOutput -> CSize -> Ptr BlockInput -> CSize -> Ptr CSize -> IO Word32
