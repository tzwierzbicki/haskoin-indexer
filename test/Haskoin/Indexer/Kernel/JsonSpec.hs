{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The writer of the JSON of transactions in C: the address of scripts
-- of every kind, against the test vectors of the specifications and
-- against haskoin-core on random scripts, and whole transactions with
-- random scripts and undo data, against the encoder in Haskell.
--
-- The vectors: BIP 173 and BIP 350 for the witness programs, the
-- specification of CashAddr for the hash 76a04053bda0a88bda5177b86a15c3b29f559873
-- in the four forms of an address of a hash of 20 bytes.
--
-- "Haskoin.Indexer.Web.TxsJsonSpec" compares the two on the transactions
-- of the regtest nodes.
module Haskoin.Indexer.Kernel.JsonSpec (spec) where

import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (toLazyByteString)
import Data.ByteString.Lazy qualified as L
import Data.Text (Text)
import Data.Text.Encoding (encodeUtf8)
import Data.Vector.Storable qualified as VS
import Haskoin.Address (Address, addrToText, scriptToAddressBS)
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.Kernel.Json
import Haskoin.Indexer.Kernel.Scan (scanBlock)
import Haskoin.Indexer.KernelTxs (kernelJson)
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.Node.UndoFiles (StoredOutput (..), StoredScript (..), entryBounds)
import Haskoin.Indexer.Scan.MadeBlocks (Made (..), madeBlock, madeBlockWith, undoData)
import Haskoin.Indexer.Scan.Record (BlockScan (..), TxRecord (..))
import Haskoin.Indexer.Scan.RecordCases (Asked (..))
import Haskoin.Indexer.Scan.ScriptFields (anyField, anyScript)
import Haskoin.Indexer.Settled.FullTxs (TxRun (..), decodedTx)
import Haskoin.Indexer.Web.Json (transactionJson)
import Haskoin.Network.Constants (KnownNetwork, bch, bchRegTest, btc, btcRegTest)
import Haskoin.Network.Data (Network)
import Haskoin.Store.Data (TxData (..), toTransactionWithId)
import Haskoin.Transaction.Common (Tx (..), TxOut (..))
import Haskoin.Util.Arbitrary.Transaction (arbitraryTxHash)
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck (Gen, Property, arbitrary, forAll, frequency, ioProperty, vectorOf, (===))

spec :: Spec
spec = do
  describe "the address of a script" $ do
    forM_ vectors $ \(what, network, script, address) ->
      it ("is " <> show address <> " for " <> what) $
        addressJson network (hex script) `shouldBe` address
    modifyMaxSuccess (const 5000) $ do
      prop "is the one of haskoin-core on Bitcoin, for a script of any kind" (sameAddress btc)
      prop "is the one of haskoin-core on the regtest network of Bitcoin" (sameAddress btcRegTest)
      prop "is the one of haskoin-core on Bitcoin Cash" (sameAddress bch)
      prop "is the one of haskoin-core on the regtest network of Bitcoin Cash" (sameAddress bchRegTest)

  describe "the JSON of a made transaction" $
    modifyMaxSuccess (const 500) $ do
      prop "is the one of the encoder in Haskell on Bitcoin; only a transaction that spends an uncompressed public key is left to that encoder" $
        forAll (madeRun btc (madeBlock True)) (sameJson btc spendsLongKey)
      prop "is the one of the encoder in Haskell on Bitcoin Cash; only a transaction that spends an uncompressed public key, has a script that starts as a token does, or has a witness is left to that encoder" $
        forAll (madeRun bch (madeBlockWith (Just anyField) True)) (sameJson bch (\tx spent -> spendsLongKey tx spent || hasTokenByte tx spent))
  where
    spendsLongKey _ spent = or [form >= 4 | StoredOutput {script = PublicKeyForm form _} <- spent]
    hasTokenByte tx spent = any ("\xef" `BS.isPrefixOf`) ([output.script | output <- tx.outputs] <> [script | StoredOutput {script = WholeScript script} <- spent])

-- | A script of each kind, in hex, with the text of its address in JSON.
vectors :: [(String, AddressRules, Text, ByteString)]
vectors =
  [ ("a public key hash on Bitcoin", bitcoin, "76a91476a04053bda0a88bda5177b86a15c3b29f55987388ac", "\"1BpEi6DfDAUFd7GtittLSdBeYJvcoaVggu\""),
    ("a public key hash of zeros, which are a digit 1 each", bitcoin, "76a914000000000000000000000000000000000000000088ac", "\"1111111111111111111114oLvT2\""),
    ("a script hash on Bitcoin", bitcoin, "a91476a04053bda0a88bda5177b86a15c3b29f55987387", "\"3CWFddi6m4ndiGyKqzYvsFYagqDLPVMTzC\""),
    ("a witness program of version 0 and 20 bytes", bitcoin, "0014751e76e8199196d454941c45d1b3a323f1433bd6", "\"bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4\""),
    ("a witness program of version 0 and 32 bytes", bitcoin, "00201863143c14c5166804bd19203356da136c985678cd4d27a1b8c6329604903262", "\"bc1qrp33g0q5c5txsp9arysrx4k6zdkfs4nce4xj0gdcccefvpysxf3qccfmv3\""),
    ("a Taproot output", bitcoin, "512079be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798", "\"bc1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqzk5jj0\""),
    ("a public key hash on Bitcoin Cash", bitcoinCash, "76a91476a04053bda0a88bda5177b86a15c3b29f55987388ac", "\"bitcoincash:qpm2qsznhks23z7629mms6s4cwef74vcwvy22gdx6a\""),
    ("a script hash on Bitcoin Cash", bitcoinCash, "a91476a04053bda0a88bda5177b86a15c3b29f55987387", "\"bitcoincash:ppm2qsznhks23z7629mms6s4cwef74vcwvn0h829pq\""),
    ("a script that pays to no address", bitcoin, "6a0161", "null"),
    ("an empty script", bitcoin, "", "null")
  ]
  where
    bitcoin = addressRules btc
    bitcoinCash = addressRules bch

-- | Whether the kernel writes the address that haskoin-core gives.
sameAddress :: (KnownNetwork n) => Network n -> Property
sameAddress network = forAll anyScript $ \script ->
  addressJson (addressRules network) script === either (const "null") (quoted . addrToText) (addressOn network script)
  where
    quoted text = "\"" <> encodeUtf8 text <> "\""
    addressOn :: (KnownNetwork n) => Network n -> ByteString -> Either String (Address n)
    addressOn _ = scriptToAddressBS

-- | A made block as the reads of a block give it, with a spender for
-- some of its outputs.
madeRun :: Network n -> Gen Made -> Gen (TxRun, [[StoredOutput]])
madeRun _ blocks = do
  made <- blocks
  scan <- either (error . show) pure (scanBlock made.asked.expectedTxs made.asked.blockBytes)
  let undo = undoData made.spent
  bounds <- either error pure (entryBounds undo)
  spenders <- vectorOf scan.outputCount (frequency [(1, pure NotSpent), (1, SpentBy <$> arbitraryTxHash <*> arbitrary)])
  time <- arbitrary
  let run =
        Run
          { bytes = made.asked.blockBytes,
            undo,
            txs = scan.txs,
            undoStarts = VS.fromList (0 : map fromIntegral bounds),
            firstOutputs = VS.fromList (scanl (+) 0 [fromIntegral tx.outputCount | tx <- VS.toList scan.txs]),
            spenders = VS.fromList spenders,
            firstPosition = 0,
            height = made.asked.blockHeight,
            time
          }
  pure (TxRun {run, blockPlace = nowhere, undoPlace = nowhere}, made.spent)
  where
    nowhere = Place {file = 0, offset = 0, size = 0}

-- | Whether the kernel writes each transaction of a made block as the
-- encoder does, and leaves to it those that a rule names from the
-- transaction and the outputs that it spends, those that haskoin-core
-- does not decode (one with a witness on Bitcoin Cash), and no other.
sameJson :: (KnownNetwork n) => Network n -> (Tx n -> [StoredOutput] -> Bool) -> (TxRun, [[StoredOutput]]) -> Property
sameJson network left (txs, spent) = ioProperty $ do
  written <- mapM (kernelJson network txs) ranks
  pure (written === zipWith expected ranks ([] : spent))
  where
    ranks = [0 .. VS.length txs.run.txs - 1]
    expected rank outputs = case decodedTx txs rank of
      Right (txid, found)
        | not (left found.tx outputs) -> Just (encoded (toTransactionWithId txid found))
      _ -> Nothing
    encoded = L.toStrict . toLazyByteString . transactionJson network
