{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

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
-- the output that each input spends (@architecture.md@, "Reading through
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
-- key of every script is 'Haskoin.Indexer.Kernel.ScanRecords.outputKey',
-- which takes the token prefix of Bitcoin Cash off. Only the outputs and
-- the outpoints are read here, at the places that the scan gives, which
-- the scanner has already checked: the scan of the whole index does not
-- give the scripts. The spent outputs have a format of their own, which
-- this module reads: for each transaction, its count of spent outputs,
-- then each as an amount of 8 bytes and a script with its length, as in a
-- transaction (Bitcoin Cash Node writes the token prefix inside the
-- script). The undo format that the whole index scans does not fit: it
-- is compressed, and a spent output there carries the height of its
-- block, which REST does not give.
--
-- == Memory
--
-- The facts are arrays of records of fixed size, t'BlockOutput' of 32
-- bytes and t'BlockInput' of 40, with the scripts left where they are in the
-- bytes of the answers: a block takes about twice the bytes that the node
-- sent, however many outputs it has. A value of haskoin-core for each
-- transaction would take ten times that.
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
    largestSpent,
    checkSpent,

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
  )
where

import Control.Monad (forM_, unless, when)
import Control.Monad.ST (runST)
import Data.Bifunctor (first)
import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short qualified as SBS
import Data.ByteString.Unsafe qualified as BS (unsafeDrop, unsafeIndex, unsafeTake)
import Data.Serialize (decode, encode)
import Data.Text qualified as T
import Data.Vector.Storable qualified as VS
import Data.Vector.Storable.Mutable qualified as VSM
import Data.Vector.Unboxed qualified as VU
import Data.Vector.Unboxed.Mutable qualified as VUM
import Data.Word (Word32, Word64, Word8)
import Foreign.Marshal.Utils (copyBytes, fillBytes)
import Foreign.Ptr (castPtr, plusPtr)
import Foreign.Storable (Storable (..))
import Haskoin.Block.Common (BlockHash, BlockHeader (..), blockHashToHex)
import Haskoin.Indexer.Kernel.Scan (ScanError (..), scanBlock)
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds, outputKey)
import Haskoin.Indexer.Kernel.Sha256 (doubleSha256)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), addressKeySize)
import Haskoin.Indexer.Scan.Record (BlockScan (..), TxRecord (..))
import Haskoin.Transaction.Common (OutPoint, TxHash)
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
checkBytes hash bytes = do
  when (BS.length bytes < 81) (Left NoHeader)
  let headerBytes = BS.take 80 bytes
  unless (doubleSha256 headerBytes == encode hash) $
    Left (either (const NoHeader) HashDiffers (decode (doubleSha256 headerBytes)))
  header <- first (const NoHeader) (decode headerBytes)
  (count, _) <- maybe (Left NoHeader) Right (compactAt bytes (BS.length bytes) 80)
  scan <- first ScanRefused (scanBlock count bytes)
  unless (scan.merkleRoot == header.merkle) (Left RootDiffers)
  pure ScannedBlock {hash, header, bytes, scan}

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
-- wallet mode takes the spent outputs of any block, and refuses before it
-- reads them more bytes than its inputs can spend.
largestSpent :: ScannedBlock -> Int
largestSpent scanned = 5 * (VS.length txs + 1) + 10300 * VS.sum (VS.map (.inputCount) (VS.drop 1 txs))
  where
    txs = scanned.scan.txs

-- | A block whose bytes passed 'checkBytes', with its spent outputs,
-- checked: as many transactions as the block has, as many outputs for each
-- as it has inputs (none for the coinbase), and no byte after them.
checkSpent :: AddressKinds -> ScannedBlock -> ByteString -> Either BlockFailure CheckedBlock
checkSpent kinds ScannedBlock {hash, header, bytes, scan} spentBytes = do
  let txs = scan.txs
      outputStarts = VU.scanl' (+) 0 (VU.generate (VS.length txs) (\at -> (txs VS.! at).outputCount))
      -- The coinbase spends no output
      inputCounts = VU.generate (VS.length txs) (\at -> if at == 0 then 0 else (txs VS.! at).inputCount)
  (counts, spent) <- first SpentUnreadable (spentOutputs kinds spentBytes)
  unless (VU.length counts == VS.length txs) $ Left (SpentTxCount (VU.length counts) (VS.length txs))
  forM_ (VU.findIndex id (VU.zipWith (/=) counts inputCounts)) $ \at ->
    Left (SpentInputCount at (counts VU.! at) (inputCounts VU.! at))
  (outputs, outpoints) <- walkBlock kinds bytes txs (VU.last outputStarts) (VS.length spent)
  pure
    CheckedBlock
      { hash,
        header,
        bytes,
        spentBytes,
        scan,
        outputs,
        inputs = VS.generate (VS.length spent) (\at -> BlockInput (outpoints VU.! at) (spent VS.! at)),
        outputStarts,
        inputStarts = VU.scanl' (+) 0 inputCounts
      }

-- | The outputs of every transaction of a block, and the places of the
-- outpoints of its inputs but the one of the coinbase, in the order of the
-- block, written straight into arrays of so many outputs and inputs. A
-- block of Bitcoin has thousands of each: a parser of @cereal@ with lists
-- took more than half of the processor time of a reading of testnet4,
-- this walk none of it. The scanner checked these bytes already, so the walk steps
-- over the fields that it counted; a field that ends past its transaction,
-- or another count than the scan's, is still refused.
walkBlock :: AddressKinds -> ByteString -> VS.Vector TxRecord -> Int -> Int -> Either BlockFailure (VS.Vector BlockOutput, VU.Vector Int)
walkBlock kinds bytes txs outputCount inputCount = runST $ do
  outputs <- VSM.unsafeNew outputCount
  outpoints <- VUM.unsafeNew inputCount
  let eachTx at output input
        | at == VS.length txs = Right <$> ((,) <$> VS.unsafeFreeze outputs <*> VU.unsafeFreeze outpoints)
        | otherwise = case compactAt bytes end afterVersion of
            Just (ins, place)
              | ins /= tx.inputCount -> refused "another count of inputs than the scan's"
              | at > 0 && input + ins > inputCount -> refused "more inputs than spent outputs"
              | otherwise -> eachInput ins place input
            Nothing -> refused "its count of inputs ends past it"
        where
          tx = txs VS.! at
          end = tx.offset + tx.size
          -- The marker and the flag of a transaction with witnesses (BIP
          -- 144), which its size without witnesses leaves out
          afterVersion = tx.offset + 4 + (if tx.size /= tx.baseSize then 2 else 0)
          refused = pure . Left . TxUnreadable at
          -- An input: the outpoint, 36 bytes, the script and the sequence
          eachInput 0 place input' = case compactAt bytes end place of
            Just (outs, next) | outs == tx.outputCount -> eachOutput 0 next input'
            _ -> refused "another count of outputs than the scan's"
          eachInput left place input' = case compactAt bytes end (place + 36) of
            Just (size, script)
              | script + size + 4 <= end -> do
                  -- The coinbase spends no outpoint
                  when (at > 0) (VUM.unsafeWrite outpoints input' place)
                  eachInput (left - 1) (script + size + 4) (if at > 0 then input' + 1 else input')
            _ -> refused "an input ends past it"
          eachOutput done place input'
            | done == tx.outputCount = eachTx (at + 1) (output + done) input'
            | otherwise = case outputAt kinds bytes end place of
                Just (paid, next) -> VSM.unsafeWrite outputs (output + done) paid >> eachOutput (done + 1) next input'
                Nothing -> refused "an output ends past it"
  eachTx 0 0 0

-- | The outputs that each transaction of a block spends, from the answer of
-- @\/rest\/spenttxouts@: the count of the spent outputs of each
-- transaction, in the order of the block, and all of them in that order.
-- Each script is placed in these bytes.
--
-- A first walk checks the form and counts the outputs; a second one
-- writes them into an array of that size.
spentOutputs :: AddressKinds -> ByteString -> Either String (VU.Vector Int, VS.Vector BlockOutput)
spentOutputs kinds bytes = do
  (count, start) <- maybe (Left "the bytes end inside the count of transactions") Right (compactAt bytes size 0)
  when (count > size) (Left "more transactions than bytes")
  counts <- runST $ do
    counts <- VUM.unsafeNew count
    let eachTx at place
          | at == count = if place == size then Right <$> VU.unsafeFreeze counts else pure (Left "bytes follow the last transaction")
          | otherwise = case compactAt bytes size place of
              Just (outs, next) -> VUM.unsafeWrite counts at outs >> maybe (pure (Left "the bytes end inside an output")) (eachTx (at + 1)) (stepOver outs next)
              Nothing -> pure (Left "the bytes end inside a count of outputs")
    eachTx 0 start
  pure (counts, fill counts start)
  where
    size = BS.length bytes
    -- The place after so many outputs
    stepOver :: Int -> Int -> Maybe Int
    stepOver 0 place = Just place
    stepOver left place = do
      (scriptSize, script) <- compactAt bytes size (place + 8)
      if script + scriptSize <= size then stepOver (left - 1) (script + scriptSize) else Nothing
    -- The first walk took every field: these reads cannot fail
    fill counts start = runST $ do
      outputs <- VSM.unsafeNew (VU.sum counts)
      let eachTx at place written
            | at == VU.length counts = VS.unsafeFreeze outputs
            | otherwise = case compactAt bytes size place of
                Just (outs, next) -> eachOutput outs next written >>= \(place', written') -> eachTx (at + 1) place' written'
                Nothing -> error "spentOutputs: a count that the first walk read"
          eachOutput 0 place written = pure (place, written)
          eachOutput left place written = case outputAt kinds bytes size place of
            Just (paid, next) -> VSM.unsafeWrite outputs written paid >> eachOutput (left - 1 :: Int) next (written + 1)
            Nothing -> error "spentOutputs: an output that the first walk read"
      eachTx (0 :: Int) start (0 :: Int)

-- | The output at a place of the bytes, as a transaction and the spent
-- outputs have it: its amount in 8 bytes, least significant first, then
-- its script field with its length; and the place after it. 'Nothing' when
-- it ends past the end given.
outputAt :: AddressKinds -> ByteString -> Int -> Int -> Maybe (BlockOutput, Int)
outputAt kinds bytes end place = do
  (size, script) <- compactAt bytes end (place + 8)
  if script + size > end
    then Nothing
    else
      -- A slice of the bytes, not a copy
      let (key, tokens) = maybe (Nothing, False) (first Just) (outputKey kinds (BS.unsafeTake size (BS.unsafeDrop script bytes)))
       in Just (BlockOutput {value = word64At bytes place, key, tokens, scriptAt = script, scriptSize = size}, script + size)

-- | A compact size of Bitcoin at a place of the bytes, and the place after
-- it, if it ends before the end given. As
-- 'Haskoin.Indexer.Node.BlockFiles.compactSize', which reads it with
-- @cereal@, it refuses a count that is not in its shortest form or is above
-- 33,554,432.
compactAt :: ByteString -> Int -> Int -> Maybe (Int, Int)
compactAt bytes end place
  | place >= end = Nothing
  | otherwise = case BS.unsafeIndex bytes place of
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

-- | The 8 bytes at a place, least significant first.
word64At :: ByteString -> Int -> Word64
word64At bytes place = littleEndian bytes place 8

-- | So many bytes at a place, least significant first.
littleEndian :: ByteString -> Int -> Int -> Word64
littleEndian bytes place width = go (width - 1) 0
  where
    go at acc
      | at < 0 = acc
      | otherwise = go (at - 1) (acc `shiftL` 8 .|. fromIntegral (BS.unsafeIndex bytes (place + at)))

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
