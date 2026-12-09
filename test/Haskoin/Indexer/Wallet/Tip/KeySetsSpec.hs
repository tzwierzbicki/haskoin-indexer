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
import Haskoin.Transaction.Common (OutPoint (..), txHash)
import System.Directory (listDirectory)
import Test.Hspec

spec :: Spec
spec = do
  describe "keySetsOf" $ do
    -- The coinbase of height 1 pays w0; its second transaction spends
    -- the coinbase of height 0, which paid x0, and pays w0 and w1
    it "gives the keys of the outputs of a block sorted, each once: w0, then w1" $ withFolderOf [] $ \folder -> do
      (outputs, _) <- keySetsOf folder paysW0Twice
      -- The first 12 bytes of the SHA-256 of the script of w0, then w1
      outputs `shouldBe` hex "2430a02ccf0ba3b02a9dfe73" <> hex "3b3a35ea5fe4a99e95f11d5f"
    it "gives the keys of the outputs that a block spends: x0" $ withFolderOf [] $ \folder -> do
      (_, spent) <- keySetsOf folder paysW0Twice
      spent `shouldBe` hex "44b5845034ed5c6d8f113637"
    it "leaves no file with a name in the folder" $ withFolderOf [] $ \folder -> do
      _ <- keySetsOf folder paysW0Twice
      listDirectory folder `shouldReturn` []

  describe "uniqueKeys" $
    it "leaves out a key that repeats the one before it" $
      uniqueKeys (BS.concat [a, a, b, b, b, c]) `shouldBe` BS.concat [a, b, c]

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
paysW0Twice = (madeChain kinds Map.empty genesisPrev 0 0 [[first], [coinbaseOf 1 0 "w0" 5000000000, spend]] !! 1).checked
  where
    kinds = addressKinds btcRegTest
    first = coinbaseOf 0 0 "x0" 5000000000
    spend = spending [OutPoint (txHash first) 0] [("w0", 1000000000), ("w1", 3999990000)]
