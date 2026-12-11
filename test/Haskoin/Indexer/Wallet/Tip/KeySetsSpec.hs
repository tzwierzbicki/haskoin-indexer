{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Haskoin.Indexer.Wallet.Tip.KeySetsSpec (spec) where

import Data.ByteString qualified as BS
import Data.Map.Strict qualified as Map
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Wallet.MadeChain
import Haskoin.Indexer.Wallet.Rest.Block (CheckedBlock)
import Haskoin.Indexer.Wallet.Tip.KeySets
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxIn (..), TxOut (..), txHash)
import System.Directory (listDirectory)
import Test.Hspec

spec :: Spec
spec = do
  describe "sortedKeySets" $ do
    -- The coinbase of height 1 pays w0; its second transaction spends
    -- the coinbase of height 0, which paid x0, and pays w0 and w1
    it "gives the keys of the outputs of a block sorted, each once: w0, then w1" $
      -- The first 12 bytes of the SHA-256 of the script of w0, then w1
      (sortedKeySets paysW0Twice).outputs `shouldBe` hex "2430a02ccf0ba3b02a9dfe73" <> hex "3b3a35ea5fe4a99e95f11d5f"
    it "gives the keys of the outputs that a block spends: x0" $
      (sortedKeySets paysW0Twice).spent `shouldBe` hex "44b5845034ed5c6d8f113637"
    it "leaves out an output with no address" $
      -- w0 by the coinbase, then w1; the output of OP_RETURN has no key
      (sortedKeySets paysNoAddress).outputs `shouldBe` hex "2430a02ccf0ba3b02a9dfe73" <> hex "3b3a35ea5fe4a99e95f11d5f"

  describe "mappedKeySets" $ do
    it "reads back from the drive the keys of the outputs, then those of the spent outputs" $ withFolderOf [] $ \folder ->
      mappedKeySets folder (sortedKeySets paysW0Twice)
        `shouldReturn` (hex "2430a02ccf0ba3b02a9dfe73" <> hex "3b3a35ea5fe4a99e95f11d5f", hex "44b5845034ed5c6d8f113637")
    it "leaves no file with a name in the folder" $ withFolderOf [] $ \folder -> do
      _ <- mappedKeySets folder (sortedKeySets paysW0Twice)
      listDirectory folder `shouldReturn` []

  describe "uniqueKeys" $ do
    it "leaves out a key that repeats the one before it" $
      uniqueKeys (BS.concat [a, a, b, b, b, c]) `shouldBe` BS.concat [a, b, c]
    it "gives no key for no keys" $
      uniqueKeys "" `shouldBe` ""

  describe "mappedBytes" $ do
    it "reads back the pieces one after the other" $ withFolderOf [] $ \folder ->
      mappedBytes folder ["abc", "", "de"] `shouldReturn` "abcde"
    it "gives no bytes for no pieces" $ withFolderOf [] $ \folder ->
      mappedBytes folder [] `shouldReturn` ""
  where
    a = BS.replicate 12 1
    b = BS.replicate 12 2
    c = BS.replicate 12 3

-- | Block 1 of a chain: its coinbase pays w0, and a transaction spends the
-- coinbase of block 0, which paid x0, and pays w0 and w1.
paysW0Twice :: CheckedBlock
paysW0Twice = secondBlock (spending [OutPoint (txHash firstCoinbase) 0] [("w0", 1000000000), ("w1", 3999990000)])

-- | Block 1 of a chain: its coinbase pays w0, and a transaction spends the
-- coinbase of block 0, which paid x0, with an output of @OP_RETURN@,
-- which has no address, and one to w1.
paysNoAddress :: CheckedBlock
paysNoAddress =
  secondBlock
    Tx
      { version = 2,
        inputs = [TxIn {outpoint = OutPoint (txHash firstCoinbase) 0, script = BS.empty, sequence = maxBound}],
        outputs = [TxOut {value = 0, script = BS.pack [0x6a]}, TxOut {value = 3999990000, script = scriptOf "w1"}],
        witness = [],
        locktime = 0
      }

-- | Block 1 of a chain whose block 0 has only 'firstCoinbase': its
-- coinbase pays w0, then a transaction.
secondBlock :: Tx -> CheckedBlock
secondBlock tx = (madeChain (addressKinds btcRegTest) Map.empty genesisPrev 0 0 [[firstCoinbase], [coinbaseOf 1 0 "w0" 5000000000, tx]] !! 1).checked

-- | The coinbase of block 0, which pays x0.
firstCoinbase :: Tx
firstCoinbase = coinbaseOf 0 0 "x0" 5000000000
