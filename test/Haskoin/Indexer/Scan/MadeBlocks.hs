{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | Blocks made at random with their undo records, for the properties
-- that hold the kernels in C to their definitions in Haskell: the scan
-- with records, and the writer of the JSON of transactions. The bytes of
-- an undo record are written here, by the rules of Bitcoin Core.
module Haskoin.Indexer.Scan.MadeBlocks
  ( Made (..),
    madeBlock,
    madeBlockWith,
    undoData,
    withChecksum,
  )
where

import Control.Monad (forM)
import Data.Bits (shiftR, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Bytewise (encode)
import Data.Maybe (fromMaybe)
import Data.Word (Word64)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Block.Merkle (buildMerkleRoot)
import Haskoin.Indexer.Node.UndoFiles (StoredOutput (..), StoredScript (..), undoChecksum)
import Haskoin.Indexer.Scan.RecordCases (Asked (..))
import Haskoin.Indexer.Scan.ScriptFields (anyScript, bytes)
import Haskoin.Network.Common (VarInt (..))
import Haskoin.Network.Data (Net (..))
import Haskoin.Transaction.Common (Satoshi (..), Tx (..), TxOut (..), encodeTx, txHash)
import Haskoin.Util.Arbitrary.Block (arbitraryBlockHash)
import Haskoin.Util.Arbitrary.Transaction (arbitraryTx)
import Test.QuickCheck (Gen, arbitrary, choose, discard, elements, frequency, oneof, vectorOf)

-- | An undo record: undo data, then its checksum for the block before.
-- The checksum is an input of the scan, which a test does not check.
withChecksum :: BlockHash -> ByteString -> ByteString
withChecksum previous undo = undo <> undoChecksum previous undo

-- | A generated block with its undo record: what a scan is asked, and the
-- outputs that the undo data was written from.
data Made = Made
  { asked :: Asked,
    spent :: [[StoredOutput]]
  }
  deriving (Show)

-- | A block of 1 to 10 transactions of the generators of haskoin-core,
-- with and without a witness, and undo data with a spent output for each
-- input of each transaction but the first.
--
-- A fair block is one that a scan must take: each spent output has a
-- height from 1 to the height of the block, and each transaction spends
-- at least what it pays. Else the heights start at 0 and pass the height
-- of the block, and the amounts are any.
madeBlock :: Bool -> Gen Made
madeBlock = madeBlockWith Nothing

-- | A block as 'madeBlock' makes it, whose outputs and spent outputs get
-- their script fields from a generator, when one is given: about half of
-- the outputs, and the spent outputs that the undo data stores whole.
madeBlockWith :: Maybe (Gen ByteString) -> Bool -> Gen Made
madeBlockWith fields fair = do
  count <- choose (1, 10)
  txs <- vectorOf count (arbitraryTx @'Btc >>= maybe pure withFields fields)
  blockHeight <- choose (1, 1000000)
  firstNumber <- choose (0, 4000000000)
  parentHash <- arbitraryBlockHash
  spent <- forM (drop 1 txs) $ \tx -> do
    outputs <- vectorOf (length tx.inputs) (storedOutput (fromMaybe anyScript fields) fair blockHeight)
    pure (if fair then paying tx outputs else outputs)
  -- Two equal transactions make a tree that is refused: another case
  headerRoot <- either (const discard) pure (buildMerkleRoot (map txHash txs))
  let asked =
        Asked
          { expectedTxs = count,
            blockHeight,
            firstNumber,
            parentHash,
            headerRoot,
            blockBytes = BS.replicate 80 0 <> encode (VarInt (fromIntegral count)) <> foldMap encodeTx txs,
            undoRecord = Just (withChecksum parentHash (undoData spent))
          }
  pure Made {asked, spent}
  where
    -- The first output gets what the transaction pays on top of its own
    -- amount, so the fee is never negative
    paying :: Tx n -> [StoredOutput] -> [StoredOutput]
    paying tx = \case
      first : rest ->
        let paid = sum [output.value.get | output <- tx.outputs]
         in StoredOutput first.height first.coinbase (first.amount + paid) first.script : rest
      [] -> []
    withFields field tx = do
      outputs <- forM tx.outputs $ \output -> oneof [pure output, TxOut output.value <$> field]
      pure Tx {version = tx.version, inputs = tx.inputs, outputs, witness = tx.witness, locktime = tx.locktime}

-- | A spent output of the undo data of a block of this height, with a
-- script in any of its stored forms, and a whole one from a generator.
storedOutput :: Gen ByteString -> Bool -> BlockHeight -> Gen StoredOutput
storedOutput whole fair height = do
  made <- if fair then choose (1, height) else frequency [(8, choose (1, height)), (1, pure 0), (1, choose (height + 1, height + 10))]
  coinbase <- arbitrary
  -- 21 million coins at most, as an amount of the chain
  amount <- if fair then choose (0, 2100000000000000) else oneof [choose (0, 2100000000000000), arbitrary]
  script <-
    oneof
      [ KeyHashForm <$> bytes 20,
        ScriptHashForm <$> bytes 20,
        PublicKeyForm <$> elements [2, 3, 4, 5] <*> bytes 32,
        WholeScript <$> whole
      ]
  pure StoredOutput {height = made, coinbase, amount, script}

-- | Undo data as Bitcoin Core writes it, from the outputs that each
-- transaction but the first spends: the count of entries, then for each
-- entry the count of its outputs and the outputs.
undoData :: [[StoredOutput]] -> ByteString
undoData entries = compactSize (length entries) <> foldMap entry entries
  where
    entry outputs = compactSize (length outputs) <> foldMap output outputs
    output :: StoredOutput -> ByteString
    output stored =
      varIntBytes (2 * fromIntegral stored.height + (if stored.coinbase then 1 else 0))
        -- A byte that means nothing follows a height that is not 0
        <> (if stored.height > 0 then BS.singleton 0 else BS.empty)
        <> varIntBytes (compressAmount stored.amount)
        <> script stored.script
    script = \case
      KeyHashForm hash -> BS.singleton 0 <> hash
      ScriptHashForm hash -> BS.singleton 1 <> hash
      PublicKeyForm form x -> BS.singleton form <> x
      WholeScript whole -> varIntBytes (fromIntegral (BS.length whole) + 6) <> whole
    compactSize :: Int -> ByteString
    compactSize = encode . VarInt . fromIntegral

-- | A number as a VARINT of Bitcoin Core: WriteVarInt of serialize.h.
-- Base 128, the most significant byte first, each byte but the last with
-- its high bit set, and one taken off before each byte but the last.
varIntBytes :: Word64 -> ByteString
varIntBytes number = BS.pack (go (number `shiftR` 7) [fromIntegral (number .&. 0x7f)])
  where
    go 0 written = written
    go left written = go ((left - 1) `shiftR` 7) ((fromIntegral ((left - 1) .&. 0x7f) .|. 0x80) : written)

-- | An amount in the compressed form of Bitcoin Core: CompressAmount of
-- compressor.cpp.
compressAmount :: Word64 -> Word64
compressAmount 0 = 0
compressAmount amount
  | zeros < 9 = 1 + (digits `div` 10 * 9 + digits `mod` 10 - 1) * 10 + zeros
  | otherwise = 1 + (digits - 1) * 10 + 9
  where
    (digits, zeros) = strip amount 0
    -- The amount without the zeros at its end, 9 at most, and their count
    strip left count
      | left `mod` 10 == 0 && count < 9 = strip (left `div` 10) (count + 1)
      | otherwise = (left, count)
