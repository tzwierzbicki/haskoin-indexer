{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The file of undo groups: records written out in hex, the place of a
-- record, the one read of a lookup, the number of the group of an entry,
-- and the file that the first build writes for the regtest chain, against
-- the undo data of the node read whole.
module Haskoin.Indexer.Files.UndoGroupsSpec (spec) where

import Control.Monad (forM)
import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Data.Map.Strict qualified as Map
import Data.Vector.Storable qualified as VS
import Haskoin.Indexer.CountedFile (countedFile)
import Haskoin.Indexer.Files.Manifest (GroupsFile (..), Manifest (..))
import Haskoin.Indexer.Files.UndoGroups
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.Kernel.Crc32c (crc32c)
import Haskoin.Indexer.Node.UndoFiles (checksumSize, decodeStored, groupOutputsOf, storedOutputsOf)
import Haskoin.Indexer.RegtestData (NodeBlock (..), loadUndoRecords)
import Haskoin.Indexer.RegtestIndex (Regtest (..), withRegtestIndex)
import Haskoin.Indexer.Scan.BuildRecord (UndoGroup (..))
import Haskoin.Indexer.Settled.Index (Index (..))
import System.FilePath ((</>))
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (arbitrary, forAll, (===))

spec :: Spec
spec = do
  recordSpec
  numberSpec
  regtestSpec

recordSpec :: Spec
recordSpec = do
  describe "encodeUndoGroup" $
    it "writes the offset of the first entry, then the CRC, least significant byte first" $
      encodeUndoGroup (UndoGroup 0x01020304 0x0a0b0c0d) `shouldBe` hex "040302010d0c0b0a"

  describe "decodeUndoGroup" $ do
    it "reads the two numbers of a record" $
      decodeUndoGroup (hex "040302010d0c0b0a") `shouldBe` Right (UndoGroup 0x01020304 0x0a0b0c0d)
    it "refuses 7 bytes" $
      decodeUndoGroup (hex "04030201000000") `shouldSatisfy` isLeft
    prop "reads back what encodeUndoGroup wrote" $
      forAll ((,) <$> arbitrary <*> arbitrary) $ \(offset, crc) ->
        decodeUndoGroup (encodeUndoGroup (UndoGroup offset crc)) === Right (UndoGroup offset crc)

  describe "undoGroupOffset" $
    it "puts the record of group 3 at byte 24" $
      undoGroupOffset 3 `shouldBe` 24

  describe "readUndoGroups" $ do
    it "reads the records of a group and of the next one with one read of their 16 bytes" $ do
      (file, asked) <- countedFile threeRecords
      readUndoGroups file 3 1 2 `shouldReturn` Right [UndoGroup 480 0x562341e2, UndoGroup 960 0x532955da]
      asked `shouldReturn` [(8, 16)]
    it "reads the last settled group alone, as no record of a settled group follows it" $ do
      -- The file has three records, and the manifest counts two
      (file, asked) <- countedFile threeRecords
      readUndoGroups file 2 1 2 `shouldReturn` Right [UndoGroup 480 0x562341e2]
      asked `shouldReturn` [(8, 8)]
    it "has no record, and reads nothing, for a number at the count of settled groups" $ do
      (file, asked) <- countedFile threeRecords
      readUndoGroups file 2 2 1 `shouldReturn` Right []
      asked `shouldReturn` []
    it "refuses a file that ends before the record of a settled group" $ do
      (file, _) <- countedFile threeRecords
      readUndoGroups file 4 3 1 >>= (`shouldSatisfy` isLeft)
  where
    -- The first three groups of block 131 of the regtest chain
    threeRecords = foldMap hex ["0300000001c9fb4e", "e0010000e2412356", "c0030000da552953"]

numberSpec :: Spec
numberSpec = do
  describe "firstGroups" $ do
    it "gives no group to a block with a coinbase only, and one group to each 16 entries or fewer of a block" $
      -- 1 transaction: no entry. 2: 1 entry, 1 group. 256: 255
      -- entries, 16 groups. 17: 16 entries, 1 group. 18: 17 entries, 2
      -- groups. Then the count of all the groups, 20.
      firstGroups 16 (VS.fromList [1, 2, 256, 17, 18, 1]) `shouldBe` VS.fromList [0, 0, 1, 17, 18, 20, 20]
    it "gives one group to each entry when a group holds one" $
      -- 0 + 1 + 255 + 16
      firstGroups 1 (VS.fromList [1, 2, 256, 17]) `shouldBe` VS.fromList [0, 0, 1, 256, 272]

  describe "groupOf" $ do
    -- A block of 256 transactions, whose first group is number 100: its
    -- 255 entries make groups 100 to 115
    it "puts the entry of transaction 1, the first after the coinbase, first in the first group of its block" $
      groupOf 16 100 256 1 `shouldBe` Just (GroupAt 100 0 False)
    it "puts the entry of transaction 16 last in the first group" $
      groupOf 16 100 256 16 `shouldBe` Just (GroupAt 100 15 False)
    it "puts the entry of transaction 17 first in the second group" $
      groupOf 16 100 256 17 `shouldBe` Just (GroupAt 101 0 False)
    it "puts the entry of transaction 255 at rank 14 of group 115, the last of the block, which holds 15 entries" $
      -- 254 = 15 × 16 + 14
      groupOf 16 100 256 255 `shouldBe` Just (GroupAt 115 14 True)
    it "gives the one group of a block of two transactions as the last of the block" $
      groupOf 16 7 2 1 `shouldBe` Just (GroupAt 7 0 True)
    it "gives no group to a coinbase, to a position past the block, or with groups of no entry" $
      [groupOf 16 100 256 0, groupOf 16 100 256 256, groupOf 0 100 256 1] `shouldBe` [Nothing, Nothing, Nothing]

regtestSpec :: Spec
regtestSpec = aroundAll withRegtestIndex . describe "the file of undo groups of the regtest build" $ do
  it "holds the 37 records that its manifest counts, of groups of 16 entries" $ \regtest -> do
    -- 255 entries of block 131 make 16 groups, and the 34 entries of 33
    -- other blocks 21: 33 of them have 1 or 3 entries, one group each
    bytes <- BS.readFile (regtest.folder </> "index" </> "undo-groups.dat")
    (BS.length bytes, regtest.index.manifest.undoGroups.groupSize, regtest.index.manifest.undoGroups.groups)
      `shouldBe` (296, 16, 37)
  it "gives every transaction of the chain but the coinbases the group of its undo entry, whose bytes have the CRC of the record, and in which the entry at its rank is the one that storedOutputsOf and decodeStored give on the whole undo data" $ \regtest -> do
    bytes <- BS.readFile (regtest.folder </> "index" </> "undo-groups.dat")
    records <- loadUndoRecords
    let size = regtest.index.manifest.undoGroups.groupSize
        groups = [group | at <- [0, undoGroupSize .. BS.length bytes - 1], Right group <- [decodeUndoGroup (BS.drop at bytes)]]
        firsts = firstGroups size (VS.fromList [fromIntegral block.txCount | block <- regtest.chain])
        spenders = [(block, position) | block <- regtest.chain, position <- [1 .. block.txCount - 1]]
    found <- forM spenders $ \(block, position) -> do
      let undo = BS.dropEnd checksumSize (records Map.! block.hash)
      Just at <- pure (groupOf size (firsts VS.! block.height) block.txCount position)
      let group = groups !! fromIntegral at.number
          end = if at.lastOfBlock then BS.length undo else fromIntegral (groups !! (fromIntegral at.number + 1)).offset
          part = BS.take (end - fromIntegral group.offset) (BS.drop (fromIntegral group.offset) undo)
      pure ((block.height, position), crc32c part == group.crc, groupOutputsOf at.rank part)
    expected <- forM spenders $ \(block, position) -> do
      let undo = BS.dropEnd checksumSize (records Map.! block.hash)
      Right (Just entry) <- pure (storedOutputsOf (position - 1) undo)
      Right entries <- pure (decodeStored undo)
      pure ((block.height, position), True, if entries !! (position - 1) == entry then Right entry else Left "storedOutputsOf and decodeStored differ")
    -- 530 transactions, of which 241 are coinbases
    (length found, found) `shouldBe` (289, expected)
