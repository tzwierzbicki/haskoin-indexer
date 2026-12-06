{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The map of the chain, from the walks of the files of the regtest node,
-- against the chain that the node gives in @chain.json@, the blocks it
-- left in @stale.json@, and the places of @files.json@. The same, in
-- fewer cases, for the regtest node of Bitcoin Cash Node.
module Haskoin.Indexer.Node.ChainMapSpec (spec) where

import Control.DeepSeq (force)
import Control.Exception (evaluate)
import Control.Monad (forM, forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.List (sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromJust)
import Data.Serialize (encode)
import Data.Text (Text)
import Haskoin.Block.Common (BlockHash, BlockHeader (..), blockHashToHex, headerHash)
import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Indexer.Node.BlockFiles
import Haskoin.Indexer.Node.BlockTable (blockTable)
import Haskoin.Indexer.Node.BlocksFolder (Survey (..))
import Haskoin.Indexer.Node.ChainMap
import Haskoin.Indexer.Node.UndoFiles
import Haskoin.Indexer.RegtestData
import Haskoin.Indexer.RegtestReads
import Haskoin.Network.Constants (btc, btcRegTest)
import Haskoin.Network.Data (Network (..))
import Haskoin.Util (encodeHex)
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec = do
  describe "linkBlocks" $ do
    it "links the 250 blocks of the five block files: 241 of the main chain and 9 stale" $ do
      tree <- loadTree
      (linkedCount tree, length (unlinked tree), length (duplicates tree)) `shouldBe` (250, 0, 0)
    it "gives each block the height that the node gives" $ do
      tree <- loadTree
      described <- loadChainAndStale
      Map.fromList [(blockHashToHex b.hash, fromIntegral b.height) | b <- linkedBlocks tree]
        `shouldBe` Map.fromList [(b.hash, b.height) | b <- described]
    it "starts at the first block of regtest, at height 0" $ do
      tree <- loadTree
      let first = firstBlock tree
      (blockHashToHex first.hash, first.height, first.place)
        `shouldBe` ("0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206", 0, Place 0 8 285)
    it "refuses files without the first block of the network" $ do
      records <- loadAllBlockRecords
      fmap (const ()) (linkBlocks btcRegTest (blockTable (drop 1 records))) `shouldBe` Left NoFirstBlock
    it "refuses the files of another network" $ do
      records <- loadAllBlockRecords
      fmap (const ()) (linkBlocks btc (blockTable records)) `shouldBe` Left NoFirstBlock
    it "gives no height to a block whose parent is missing, nor to the blocks after it" $ do
      records <- loadAllBlockRecords
      chain <- loadChain
      let block100 = (chain !! 100).header
      Right tree <- pure (linkBlocks btcRegTest (blockTable [r | r <- records, encodeHex r.header /= block100]))
      -- Linked: heights 0 to 99 and the 4 stale blocks of heights 40 to
      -- 51. Not linked: heights 101 to 240 and the 5 stale blocks of
      -- heights 205 to 212.
      (linkedCount tree, length (unlinked tree)) `shouldBe` (104, 145)
    it "keeps the first place of a block that is in the files twice" $ do
      records <- loadAllBlockRecords
      -- Block 240, the last of blk00004.dat, once more in a later file
      let original = last records
          copy = BlockRecord (Place 5 8 252) original.header original.txCount
      Right tree <- pure (linkBlocks btcRegTest (blockTable (copy : records)))
      duplicates tree `shouldBe` [copy]
      (blockOf tree "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0").place
        `shouldBe` Place 4 3174 252

  describe "pairByOrder" $ do
    it "pairs the 21 records of rev00002.dat with blocks 128 to 130 and 132 to 149, though block 130 came first" $ do
      tree <- loadTree
      undo <- loadAllUndoRecords
      placed <- loadPlacedUndo
      fmap (undoByHash tree) (pairByOrder tree (blocksOfFile tree 2) (map fst (undo !! 2)))
        `shouldBe` Just (Map.filter ((== 2) . (.file)) placed)
    it "pairs the record of rev00001.dat with block 131, which came before blocks 128 to 130" $ do
      tree <- loadTree
      undo <- loadAllUndoRecords
      fmap (undoByHash tree) (pairByOrder tree (blocksOfFile tree 1) (map fst (undo !! 1)))
        `shouldBe` Just (Map.singleton (blockHash "2ebc434c515e8ca944f1366fc3d2380724f63d2a396bfaaf96a7668a36ecd9c2") (Place 1 8 7649))
    it "pairs the lowest blocks when the node has not connected the others yet" $ do
      tree <- loadTree
      undo <- loadAllUndoRecords
      chain <- loadChain
      -- The first 5 records of rev00002.dat, and blocks 128, 129, 130, 132
      -- and 133: block 131 is in another file
      Just pairing <- pure (pairByOrder tree (blocksOfFile tree 2) (take 5 (map fst (undo !! 2))))
      sort (map blockHashToHex (Map.keys (undoByHash tree pairing)))
        `shouldBe` sort [(chain !! height).hash | height <- [128, 129, 130, 132, 133]]
    it "does not decide for blk00000.dat and blk00003.dat, which hold blocks of two branches" $ do
      tree <- loadTree
      undo <- loadAllUndoRecords
      forM_ [0, 3] $ \number ->
        pairByOrder tree (blocksOfFile tree number) (map fst (undo !! number)) `shouldBe` Nothing
    it "does not decide when a record has not the count of entries of its block" $ do
      tree <- loadTree
      undo <- loadAllUndoRecords
      -- Without the record of block 128, which has one entry, the first
      -- record is the one of block 129, which has none
      pairByOrder tree (blocksOfFile tree 2) (drop 1 (map fst (undo !! 2))) `shouldBe` Nothing
    it "does not decide when the undo file has more records than the block file has blocks" $ do
      tree <- loadTree
      undo <- loadAllUndoRecords
      -- blk00004.dat has 13 blocks and rev00002.dat has 21 records, which
      -- start with the one of a block with a coinbase only
      pairByOrder tree (blocksOfFile tree 4) (drop 1 (map fst (undo !! 2))) `shouldBe` Nothing
    it "pairs nothing when the undo file has no record" $ do
      tree <- loadTree
      pairByOrder tree (blocksOfFile tree 0) [] `shouldBe` Just mempty

  describe "pairByChecksum" $ do
    it "gives each of the 246 records of the five files to the block that files.json gives it to" $ do
      undo <- loadPairedUndo
      placed <- loadPlacedUndo
      Map.size placed `shouldBe` 246
      Map.intersectionWith (,) undo placed `shouldBe` Map.map (\place -> (place, place)) placed
    it "gives block 40 and stale block 40 one each of their two records, which are the same bytes" $ do
      undo <- loadPairedUndo
      map (undo Map.!?) [blockHash block40, blockHash stale40]
        `shouldBe` [Just (Place 0 1607 1), Just (Place 0 1648 1)]
    it "gives stale block 210 and block 210 one each of their two records, which are the same bytes" $ do
      undo <- loadPairedUndo
      map (undo Map.!?) [blockHash stale210, blockHash block210]
        `shouldBe` [Just (Place 3 10049 27), Just (Place 3 10116 27)]
    it "gives no record to stale blocks 51 and 212, which the node never connected" $ do
      undo <- loadPairedUndo
      map (undo Map.!?) [blockHash stale51, blockHash stale212] `shouldBe` [Nothing, Nothing]
    it "gives stale block 50, never connected, the record of block 50: same parent, a coinbase only, so the same undo data" $ do
      undo <- loadPairedUndo
      chain <- loadChain
      map (undo Map.!?) [blockHash (chain !! 50).hash, blockHash stale50]
        `shouldBe` [Just (Place 0 2099 1), Just (Place 0 2099 1)]
    it "leaves no doubt and no record without a block in the regtest files" $ do
      pairing <- loadPairing
      (pairing.doubts, pairing.unmatched) `shouldBe` ([], [])
    it "reports as a doubt two blocks with the same parent and the same count of transactions whose records differ" $ do
      tree <- loadTree
      -- Stale block 210 and block 210 have 2 transactions each and the
      -- same parent. Two made-up records of 26 bytes that differ, each
      -- with the checksum of that parent.
      let rivals = [blockOf tree stale210, blockOf tree block210]
          parent = (blockOf tree block210).header.prev
          record offset undo = (UndoRecord (Place 3 offset (BS.length undo)) 1, undo <> undoChecksum parent undo)
      paired tree (pairByChecksum rivals [record 100 (BS.replicate 26 0xaa), record 200 (BS.replicate 26 0xbb)])
        `shouldBe` ( Map.fromList [(blockHash stale210, Place 3 100 26), (blockHash block210, Place 3 200 26)],
                     [Doubt [blockHash stale210, blockHash block210] [Place 3 100 26, Place 3 200 26]],
                     []
                   )
    it "reports a record that fits no block of the file" $ do
      tree <- loadTree
      undo <- loadAllUndoRecords
      -- The one block of blk00001.dat, and the first record of
      -- rev00002.dat with the record of that block
      paired tree (pairByChecksum (blocksOfFile tree 1) (take 1 (undo !! 2) <> (undo !! 1)))
        `shouldBe` ( Map.singleton (blockHash "2ebc434c515e8ca944f1366fc3d2380724f63d2a396bfaaf96a7668a36ecd9c2") (Place 1 8 7649),
                     [],
                     [Place 2 8 26]
                   )
    it "reports a record with one changed bit, and leaves its block without a record" $ do
      tree <- loadTree
      undo <- loadAllUndoRecords
      [(record, stored)] <- pure (undo !! 1)
      paired tree (pairByChecksum (blocksOfFile tree 1) [(record, BS.cons (BS.head stored + 1) (BS.drop 1 stored))])
        `shouldBe` (Map.empty, [], [Place 1 8 7649])
    it "reports the record of a block with a coinbase only whose parent is no block of the file, and gives it to no block" $ do
      let (blocks, records) = madeUpFile 3 []
          -- The byte 00 with the checksum of a parent that the file has not
          stray = (UndoRecord (Place 0 500 1) 0, "\NUL" <> undoChecksum (blockHash stale212) "\NUL")
      Right tree <- pure (linkBlocks btcRegTest (blockTable blocks))
      let pairing = pairByChecksum (blocksOfFile tree 0) (stray : records)
      -- Records 1 to 3 of the file are at offsets 8, 8 + 41 = 49 and
      -- 8 + 2 × 41 = 90
      [(b.height, place) | b <- linkedBlocks tree, Just place <- [undoPlace pairing.undo b]]
        `shouldBe` [(1, Place 0 8 1), (2, Place 0 49 1), (3, Place 0 90 1)]
      (pairing.doubts, pairing.unmatched) `shouldBe` ([], [Place 0 500 1])

    it "gives each of 100,000 made-up blocks with a coinbase only its record, and the record of its sibling to each of 3 rivals that the node never connected, within a minute" $ do
      let (blocks, records) = madeUpFile 100000 [25000, 50000, 75000]
      Right tree <- pure (linkBlocks btcRegTest (blockTable blocks))
      -- A step that grows with the square of the count of blocks took two
      -- minutes here, with optimisation. The right one takes seconds.
      Just pairing <- timeout 60000000 (evaluate (force (pairByChecksum (blocksOfFile tree 0) records)))
      (pairing.doubts, pairing.unmatched) `shouldBe` ([], [])
      let given = [(b.height, place) | b <- linkedBlocks tree, Just place <- [undoPlace pairing.undo b]]
      -- 100,000 blocks and 3 rivals. The record of the block of height k
      -- is record k of the file, at offset 8 + 41 × (k − 1), and a rival
      -- has the height of its sibling.
      length given `shouldBe` 100003
      [(height, place) | (height, place) <- given, place /= Place 0 (8 + 41 * (fromIntegral height - 1)) 1] `shouldBe` []
      -- 8 + 41 × 49,999 = 2,049,967 and 8 + 41 × 99,999 = 4,099,967
      [(height, place) | (height, place) <- given, height `elem` [1, 50000, 100000]]
        `shouldBe` [(1, Place 0 8 1), (50000, Place 0 2049967 1), (50000, Place 0 2049967 1), (100000, Place 0 4099967 1)]

  describe "replacePairing" $
    it "puts the new pairing of a file in the place of the old one, and keeps the other files" $ do
      tree <- loadTree
      let a = blockHash block40
          b = blockHash stale40
          c = blockHash block210
          old = Pairing (undoPlaces [(blockOf tree block40, Place 0 10 1), (blockOf tree stale40, Place 1 20 1)]) [Doubt [b] [Place 1 20 1]] [Place 0 30 1, Place 1 40 1]
          new = Pairing (undoPlaces [(blockOf tree block210, Place 1 50 1)]) [] [Place 1 60 1]
      paired tree (replacePairing 1 new old)
        `shouldBe` (Map.fromList [(a, Place 0 10 1), (c, Place 1 50 1)], [], [Place 1 60 1, Place 0 30 1])

  describe "bestChain" $ do
    it "gives the 241 blocks of chain.json, in height order, with their hash, header and count of transactions" $ do
      chainMap <- loadChainMap
      chain <- loadChain
      [(fromIntegral b.block.height, blockHashToHex b.block.hash, encodeHex (encode b.block.header), b.block.txCount) | b <- chainBlocks chainMap]
        `shouldBe` [(b.height, b.hash, b.header, b.txCount) | b <- chain]
    it "gives each block of the main chain the place that files.json has for it" $ do
      chainMap <- loadChainMap
      placed <- loadPlacedBlocks
      [b.block.place | b <- chainBlocks chainMap] `shouldBe` [placed Map.! b.block.hash | b <- chainBlocks chainMap]
    it "gives each block of the main chain but the first the undo record that files.json has for it" $ do
      chainMap <- loadChainMap
      placed <- loadPlacedUndo
      [b.undo | b <- chainBlocks chainMap] `shouldBe` Nothing : [Just (placed Map.! b.block.hash) | b <- drop 1 (chainBlocks chainMap)]
    it "ends at block 240" $ do
      chainMap <- loadChainMap
      [(b.block.height, blockHashToHex b.block.hash) | b <- drop 240 (chainBlocks chainMap)]
        `shouldBe` [(240, "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0")]
    it "gives the 9 blocks of stale.json as stale, and no block ahead of the best block" $ do
      chainMap <- loadChainMap
      stale <- loadStale
      length stale `shouldBe` 9
      sort [(fromIntegral b.height, blockHashToHex b.hash) | b <- staleBlocks chainMap] `shouldBe` sort [(b.height, b.hash) | b <- stale]
      aheadBlocks chainMap `shouldBe` []
    it "puts block 131 in blk00001.dat and blocks 128 to 130 after it in blk00002.dat, as they came" $ do
      chainMap <- loadChainMap
      [(b.block.place, b.undo) | b <- take 4 (drop 128 (chainBlocks chainMap))]
        `shouldBe` [ (Place 2 51097 8740, Just (Place 2 8 26)),
                     (Place 2 50828 261, Just (Place 2 74 1)),
                     (Place 2 8 50812, Just (Place 2 115 13003)),
                     (Place 1 8 49350, Just (Place 1 8 7649))
                   ]
    it "takes blocks 40 and 41 of the main chain, not the two rivals that replaced block 40 for a time" $
      hashesAt [40, 41] `shouldReturn` [block40, "4c572785906f1006aacb61dfea686cd5761fb6cd86c366e98cc8e80173f0362f"]
    it "takes blocks 50 and 51 of the main chain, not the two rivals that the node never connected" $
      hashesAt [50, 51]
        `shouldReturn` [ "5570e69f3f7afbee2c83b5f35ed883207fca8b9e8487c10c5f7ded0326b68060",
                         "2963f2a471465ad1d442cc63d07bed28a3f7ceb21fc540c046580b4409967209"
                       ]
    it "takes blocks 205 to 207 that replaced three connected blocks" $
      hashesAt [205, 206, 207]
        `shouldReturn` [ "68c4b79e66e7c36f67e0c04c3b820d04819dded6b3a2e963e53d601a2fb9a157",
                         "1ce3f24ce4a3c68451f315a8ca12ad1767ead0c9463f5229807956a6f9257372",
                         "06b8cf5a791e175dcf6be22b644cd90289ccba9cac99a2d1cabbb3e617a33da0"
                       ]
    it "takes block 210 that replaced a connected block, and block 212 that a rival never replaced" $
      hashesAt [210, 212] `shouldReturn` [block210, "74a570f50fca2b0e27934072be5225af44a9e52bf7b76e5c454cb203e7f73385"]
    it "ends at block 127 when the node has connected the blocks of the first file only, though the others are downloaded" $ do
      tree <- loadTree
      undo <- loadAllUndoRecords
      let chainMap = bestChain tree (pairByChecksum (blocksOfFile tree 0) (undo !! 0))
      [(b.block.height, blockHashToHex b.block.hash) | b <- drop 127 (chainBlocks chainMap)]
        `shouldBe` [(127, "649d7a86f77a1b73a21e530901d1d8efe9ec64bc65bab28a5263069222f7cda1")]
      -- Ahead: blocks 128 to 240 and the 5 stale blocks above 127. Stale:
      -- the 4 stale blocks of heights 40 to 51.
      (length (aheadBlocks chainMap), length (staleBlocks chainMap)) `shouldBe` (118, 4)
    it "ends at the first block when the node has connected nothing" $ do
      tree <- loadTree
      let chainMap = bestChain tree mempty
      [(b.block.height, b.undo) | b <- chainBlocks chainMap] `shouldBe` [(0, Nothing)]
      (length (aheadBlocks chainMap), length (staleBlocks chainMap)) `shouldBe` (249, 0)
    it "takes, of two chains with the same work, the one whose last block is first in the files" $ do
      tree <- loadTree
      undo <- loadAllUndoRecords
      -- The first 41 records of rev00000.dat: blocks 1 to 40, then stale
      -- block 40. Both blocks 40 have 40 blocks before them, and block 40
      -- is before its rival in blk00000.dat.
      let chainMap = bestChain tree (pairByChecksum (blocksOfFile tree 0) (take 41 (undo !! 0)))
      [(b.block.height, blockHashToHex b.block.hash) | b <- drop 40 (chainBlocks chainMap)] `shouldBe` [(40, block40)]

  describe "the map of the chain of Bitcoin Cash Node" $ do
    it "links the 137 blocks of its block file at the heights that the node gives: 131 of the main chain and 6 stale" $ do
      survey <- surveyAs cashRegtest.network (blocksFolderOf cashRegtest)
      described <- loadChainAndStaleFrom cashRegtest
      length (unlinked survey.tree) `shouldBe` 0
      Map.fromList [(blockHashToHex b.hash, fromIntegral b.height) | b <- linkedBlocks survey.tree]
        `shouldBe` Map.fromList [(b.hash, b.height) | b <- described]
    it "gives each of the 133 records of its undo file to the block that files.json gives it to" $ do
      survey <- surveyAs cashRegtest.network (blocksFolderOf cashRegtest)
      placed <- loadPlacedUndoFrom cashRegtest
      Map.size placed `shouldBe` 133
      Map.intersectionWith (,) (undoByHash survey.tree survey.pairing) placed `shouldBe` Map.map (\place -> (place, place)) placed
    it "gives no record to stale blocks 51 and 121, which the node never connected" $ do
      survey <- surveyAs cashRegtest.network (blocksFolderOf cashRegtest)
      map (undoByHash survey.tree survey.pairing Map.!?) [blockHash "5d05f449e4e8678e670508eae067e2d88329e8e47ab796d53c026870f8e7ff39", blockHash "62de612adbbb9f7abe70c8621cae4fd50b334eb5c7f72ecb4265697191409aff"]
        `shouldBe` [Nothing, Nothing]
    it "leaves no doubt and no record without a block" $ do
      survey <- surveyAs cashRegtest.network (blocksFolderOf cashRegtest)
      (survey.pairing.doubts, survey.pairing.unmatched) `shouldBe` ([], [])
    it "puts blocks 30 to 32 at their heights, at the places where they came in the file: 32 first" $ do
      chainMap <- chainAs cashRegtest.network (blocksFolderOf cashRegtest)
      [(b.block.height, b.block.place) | b <- take 3 (drop 30 (chainBlocks chainMap))]
        `shouldBe` [(30, Place 0 6778 185), (31, Place 0 6573 197), (32, Place 0 6378 187)]
    it "takes blocks 120 and 121 of the main chain, not stale block 120, which the node connected for a time, nor stale block 121, which it never connected" $ do
      chainMap <- chainAs cashRegtest.network (blocksFolderOf cashRegtest)
      [blockHashToHex b.block.hash | b <- take 2 (drop 120 (chainBlocks chainMap))]
        `shouldBe` ["71423dcfdd972165f68b0a7ff63521d36680fe3efea6f61ed5fbc1bb3b809965", "6ebc47513167db7a8317206948adce9302a79fe2ff994bf4a2dc8462759708d0"]

  describe "chainTo" $ do
    it "gives for the hash of block 240 the map that bestChain gives" $ do
      tree <- loadTree
      pairing <- loadPairing
      chainTo (blockHash "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0") tree pairing
        `shouldBe` Right (bestChain tree pairing)
    it "gives for stale block 41 the chain that the node had for a time: 42 blocks, through stale block 40" $ do
      tree <- loadTree
      pairing <- loadPairing
      Right chainMap <- pure (chainTo (blockHash stale41) tree pairing)
      chainLength chainMap `shouldBe` 42
      [(b.block.height, blockHashToHex b.block.hash, b.undo) | b <- drop 40 (chainBlocks chainMap)]
        `shouldBe` [(40, stale40, Just (Place 0 1648 1)), (41, stale41, Just (Place 0 1689 1))]
      -- Ahead of it, nothing. Stale: the 241 − 40 blocks of the main
      -- chain from height 40, and the 7 other stale blocks.
      (length (aheadBlocks chainMap), length (staleBlocks chainMap)) `shouldBe` (0, 208)
    it "refuses a best block that is not in the files" $ do
      tree <- loadTree
      pairing <- loadPairing
      let unknown = blockHash "000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f"
      chainTo unknown tree pairing `shouldBe` Left (UnknownTip unknown)
    it "describes a best block that is not in the files by its hash" $
      describeMapError (UnknownTip (blockHash "000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f"))
        `shouldBe` "Block 000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f is not in the node's block files, or does not link to the first block."
    it "describes a block of the chain without undo data by its hash, as one that the node has not written yet" $
      describeMapError (NoUndoRecord (blockHash "000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f"))
        `shouldBe` "Block 000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f has no undo data in the node's files: the node had not written it yet when they were read. Start again."
    it "refuses stale blocks 51 and 212 as best block, as the node never connected them" $ do
      tree <- loadTree
      pairing <- loadPairing
      forM_ [stale51, stale212] $ \stale ->
        chainTo (blockHash stale) tree pairing `shouldBe` Left (NoUndoRecord (blockHash stale))
    it "refuses block 240 as best block when the node has connected the first file only: block 128 has no undo record" $ do
      tree <- loadTree
      undo <- loadAllUndoRecords
      chain <- loadChain
      chainTo (blockHash (chain !! 240).hash) tree (pairByChecksum (blocksOfFile tree 0) (undo !! 0))
        `shouldBe` Left (NoUndoRecord (blockHash (chain !! 128).hash))

-- | A made-up block file and its undo file, as their walks give them: the
-- first block of regtest, then a chain of this count of blocks with a
-- coinbase only, with a rival of the block at each of these heights. The
-- node connected the chain and never the rivals: record k of the undo
-- file is the one of the block of height k. A block is 200 bytes, and an
-- undo record is the byte 00 and its checksum.
madeUpFile :: Int -> [Int] -> ([BlockRecord], [(UndoRecord, ByteString)])
madeUpFile count rivals = (zipWith block [0 ..] (btcRegTest.genesisHeader : concat headers), zipWith record [0 ..] parents)
  where
    (headers, parents) = unzip (chainFrom (headerHash btcRegTest.genesisHeader) 1)
    -- The blocks of each height from this one, with their parent
    chainFrom parent height
      | height > count = []
      | otherwise =
          let header = BlockHeader 1 parent "0000000000000000000000000000000000000000000000000000000000000000" (fromIntegral height) 0x207fffff
           in (header 0 : [header 1 | height `elem` rivals], parent) : chainFrom (headerHash (header 0)) (height + 1)
    block :: Int -> BlockHeader -> BlockRecord
    block k header = BlockRecord (Place 0 (8 + 208 * k) 200) (encode header) 1
    record :: Int -> BlockHash -> (UndoRecord, ByteString)
    record k parent = (UndoRecord (Place 0 (8 + 41 * k) 1) 0, "\NUL" <> undoChecksum parent "\NUL")

-- | The blocks of the five block files, as their walks give them.
loadAllBlockRecords :: IO [BlockRecord]
loadAllBlockRecords = concat <$> forM [0 .. 4] loadBlockRecords

-- | The records of each of the five undo files, as their walks give them,
-- each with its undo data and checksum.
loadAllUndoRecords :: IO [[(UndoRecord, ByteString)]]
loadAllUndoRecords = do
  regtestKey <- loadKey
  forM [0 .. 4] $ \number -> do
    masked <- loadUndoFile number
    Right walk <- pure (walkUndoBytes regtestKey number masked)
    let stored record = BS.take (record.place.size + checksumSize) (BS.drop record.place.offset (unmask regtestKey 0 masked))
    pure [(record, stored record) | record <- walk.records]

-- | The tree of the blocks of the five block files.
loadTree :: IO BlockTree
loadTree = either (fail . show) pure . linkBlocks btcRegTest . blockTable =<< loadAllBlockRecords

-- | The pairing of each of the five files by the checksums, as one.
loadPairing :: IO Pairing
loadPairing = do
  tree <- loadTree
  undo <- loadAllUndoRecords
  pure (mconcat [pairByChecksum (blocksOfFile tree number) records | (number, records) <- zip [0 ..] undo])

-- | The block of a tree with this hash, from its hex.
blockOf :: BlockTree -> Text -> LinkedBlock
blockOf tree hash = fromJust (findBlock (blockHash hash) tree)

-- | The place that a pairing gives for the undo record of each block of a
-- tree, by the hash of the block.
undoByHash :: BlockTree -> Pairing -> Map BlockHash Place
undoByHash tree pairing = Map.fromList [(b.hash, place) | b <- linkedBlocks tree, Just place <- [undoPlace pairing.undo b]]

-- | A pairing as three values to compare: the places of the undo records
-- by the hash of the block, the doubts and the records without a block.
paired :: BlockTree -> Pairing -> (Map BlockHash Place, [Doubt], [Place])
paired tree pairing = (undoByHash tree pairing, pairing.doubts, pairing.unmatched)

-- | What the pairing of the five files by the checksums gives each block,
-- by the hash of the block.
loadPairedUndo :: IO (Map BlockHash Place)
loadPairedUndo = undoByHash <$> loadTree <*> loadPairing

-- | The map of the regtest chain, with every file paired by the
-- checksums.
loadChainMap :: IO ChainMap
loadChainMap = bestChain <$> loadTree <*> loadPairing

-- | The hashes of the blocks of the main chain at these heights.
hashesAt :: [Int] -> IO [Text]
hashesAt heights = do
  chainMap <- loadChainMap
  pure [blockHashToHex (chainBlocks chainMap !! height).block.hash | height <- heights]
