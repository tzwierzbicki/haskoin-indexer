{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The chain of a build that goes on: the one of the marker of step 2,
-- in the map of the regtest folder, whose best chain has 241 blocks.
-- Block 127 is the last block of the first block file.
module Haskoin.Indexer.Build.TipSpec (spec) where

import Data.Vector.Unboxed qualified as VU
import Haskoin.Block.Common (BlockHash)
import Haskoin.Indexer.Build.ScanFiles (Marker (..))
import Haskoin.Indexer.Build.Tip
import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Indexer.Node.BlocksFolder (Survey (..))
import Haskoin.Indexer.Node.ChainMap (ChainBlock (..), ChainMap, LinkedBlock (..), chainLength, chainTip)
import Haskoin.Indexer.RegtestData (blocksFolder)
import Haskoin.Indexer.RegtestReads (surveyOf)
import Test.Hspec

spec :: Spec
spec = beforeAll (surveyOf blocksFolder) $ do
  describe "markedChain" $ do
    it "gives the chain that ends with the block of the marker, block 127, and not the best chain of the files" $ \survey ->
      fmap ends (either (const Nothing) Just (markedChain (markerOf 127 block127) survey.tree survey.pairing))
        `shouldBe` Just (128, 127, block127)
    it "gives the best chain of the files when the marker names its tip" $ \survey ->
      fmap ends (either (const Nothing) Just (markedChain (markerOf 240 block240) survey.tree survey.pairing))
        `shouldBe` Just (241, 240, block240)
    it "gives no chain for a marker whose block is not in the files" $ \survey ->
      fmap ends (either (const Nothing) Just (markedChain (markerOf 240 unknown) survey.tree survey.pairing))
        `shouldBe` Nothing

  describe "buildChain" $ do
    it "is the chain of the marker when there is one: the build goes on to block 127, whatever the node has since" $ \survey ->
      ends (buildChain (Just (markerOf 127 block127)) survey.tree survey.pairing) `shouldBe` (128, 127, block127)
    it "is the best chain of the files when there is no marker: the build starts" $ \survey ->
      ends (buildChain Nothing survey.tree survey.pairing) `shouldBe` (241, 240, block240)
    it "is the best chain of the files when the block of the marker is not in the files any more" $ \survey ->
      ends (buildChain (Just (markerOf 240 unknown)) survey.tree survey.pairing) `shouldBe` (241, 240, block240)
  where
    -- The count of the blocks of a chain, and the height and the hash
    -- of its last block
    ends :: ChainMap -> (Int, Int, BlockHash)
    ends chain = (chainLength chain, fromIntegral (chainTip chain).block.height, (chainTip chain).block.hash)
    block127 = blockHash "649d7a86f77a1b73a21e530901d1d8efe9ec64bc65bab28a5263069222f7cda1"
    block240 = blockHash "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0"
    unknown = blockHash "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"
    -- A marker of a step 2 that ended with this block: only its tip is
    -- read
    markerOf height hash =
      Marker {tipHeight = height, tipHash = hash, transactions = 0, inputs = 0, outputs = 0, heightRanges = VU.fromList [0], spendCounts = VU.fromList [0], fundingCounts = VU.fromList [0], historyCounts = VU.fromList [0], idBuckets = 1}
