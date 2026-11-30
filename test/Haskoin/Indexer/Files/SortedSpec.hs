{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The blocks of a sorted file and its table of first keys: tables
-- written out in hex, the block of a key, the tables that are refused,
-- and generated files.
module Haskoin.Indexer.Files.SortedSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (toLazyByteString, word32BE)
import Data.ByteString.Lazy qualified as BL
import Data.Either (isLeft)
import Data.List (nub)
import Data.Text (Text)
import Haskoin.Indexer.Files.Sorted
import Haskoin.Indexer.Hex (hex)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, chooseInt, conjoin, counterexample, forAll, frequency, listOf1, (===))

spec :: Spec
spec = do
  describe "a table from the records of a file" $ do
    it "starts a block at the record that would take its block past 4,096 bytes" $
      -- 3,000 + 1,000 = 4,000 fit. The record of 200 bytes at offset
      -- 4,000 = 0xfa0 does not. The one of 5,000 bytes at 4,200 = 0x1068
      -- is a block alone, and the last one starts at 9,200 = 0x23f0.
      fmap storedKeys (tableOf 2 fiveRecords)
        `shouldBe` Right (foldMap hex ["0001000000000000", "0003000000000fa0", "0004000000001068", "00050000000023f0"])
    it "keeps in a block the record that ends at its byte 4,096" $
      -- 4,000 + 96 = 4,096: the third record starts a block at 0x1000
      fmap storedKeys (tableOf 1 [("aa", 4000), ("bb", 96), ("cc", 1)])
        `shouldBe` Right (foldMap hex ["aa000000000000", "cc000000001000"])
    it "starts a block at the first record of a key, when a later record of the key would pass 4,096 bytes" $
      -- The second record of key 02 ends at 4,000 + 90 + 90 = 4,180. The
      -- two records of key 02 are a block at 4,000 = 0xfa0, and the
      -- record of key 03 fits in it.
      fmap storedKeys (tableOf 1 [("01", 4000), ("02", 90), ("02", 90), ("03", 5)])
        `shouldBe` Right (foldMap hex ["01000000000000", "02000000000fa0"])
    it "keeps the records of one key in one block, even when they have more than 4,096 bytes" $
      -- Key 01 has 3 × 3,000 bytes: key 02 starts a block at 9,000 =
      -- 0x2328
      fmap storedKeys (tableOf 1 [("01", 3000), ("01", 3000), ("01", 3000), ("02", 10)])
        `shouldBe` Right (foldMap hex ["01000000000000", "02000000002328"])
    it "has no block for a file without a record" $
      fmap (\keys -> (keysBlockCount keys, keysEnd keys)) (tableOf 2 []) `shouldBe` Right (0, 0)
    it "knows the size of the file: the sum of the sizes of the records" $
      -- 3,000 + 1,000 + 200 + 5,000 + 10
      fmap keysEnd (tableOf 2 fiveRecords) `shouldBe` Right 9210
    it "refuses a record whose key is below the key before it" $
      tableOf 2 [("0002", 10), ("0001", 10)] `shouldSatisfy` isLeft
    it "refuses a key that is not of the size of the keys of the file" $
      tableOf 2 [("0001", 10), ("000002", 10)] `shouldSatisfy` isLeft
    it "refuses a record without a byte" $
      tableOf 2 [("0001", 0)] `shouldSatisfy` isLeft

  describe "blockOf" $ do
    it "finds the block of a key that is the first of its block" $
      fmap (`blockOf` hex "0003") (tableOf 2 fiveRecords) `shouldBe` Right (Just (Span 4000 200))
    it "finds the block of a key that is inside a block" $
      fmap (`blockOf` hex "0002") (tableOf 2 fiveRecords) `shouldBe` Right (Just (Span 0 4000))
    it "gives a block of one large record its whole size" $
      fmap (`blockOf` hex "0004") (tableOf 2 fiveRecords) `shouldBe` Right (Just (Span 4200 5000))
    it "ends the last block at the end of the file" $
      fmap (`blockOf` hex "0005") (tableOf 2 fiveRecords) `shouldBe` Right (Just (Span 9200 10))
    it "finds no block for a key below the first key of the file" $
      fmap (`blockOf` hex "0000") (tableOf 2 fiveRecords) `shouldBe` Right Nothing
    it "gives the last block for a key above the last key of the file" $
      fmap (`blockOf` hex "ffff") (tableOf 2 fiveRecords) `shouldBe` Right (Just (Span 9200 10))
    it "gives the block before for a key that is between two blocks and in neither" $
      -- 0003 is at 4,000 and 0005 at 9,200: a record of key 0004 would
      -- be in the block of 0003
      fmap (`blockOf` hex "0004") (tableOf 2 [("0001", 4000), ("0003", 5200), ("0005", 10)])
        `shouldBe` Right (Just (Span 4000 5200))
    it "finds no block in a file without a record" $
      fmap (`blockOf` hex "0001") (tableOf 2 []) `shouldBe` Right Nothing

  describe "fixedKeys" $ do
    it "starts a block every 341 records of 12 bytes, which are 4,092 bytes" $
      -- Records 0, 341 = 0x155 and 682 = 0x2aa, at offsets 0, 4,092 =
      -- 0xffc and 8,184 = 0x1ff8
      fmap storedKeys (fixedKeys 8 12 (foldMap numbered [0 .. 699]))
        `shouldBe` Right (foldMap hex ["0000000000000000000000000000", "0000000000000155000000000ffc", "00000000000002aa000000001ff8"])
    it "moves the start of a block back to the first record of a key that is on both sides of it" $
      -- Records 340, 341 and 342 have the key 340 = 0x154, so the second
      -- block starts at record 340, at offset 4,080 = 0xff0, and the
      -- third 341 records after it, at record 681 = 0x2a9 and 8,172 =
      -- 0x1fec
      fmap storedKeys (fixedKeys 8 12 (foldMap numbered ([0 .. 340] <> [340, 340] <> [343 .. 699])))
        `shouldBe` Right (foldMap hex ["0000000000000000000000000000", "0000000000000154000000000ff0", "00000000000002a9000000001fec"])
    it "keeps in one block the records of one key that have more than 4,096 bytes" $
      -- 400 records of key 7 are 4,800 bytes: the record of key 8 starts
      -- a block at 4,800 = 0x12c0
      fmap storedKeys (fixedKeys 8 12 (foldMap numbered (replicate 400 7 <> [8])))
        `shouldBe` Right (foldMap hex ["0000000000000007000000000000", "00000000000000080000000012c0"])
    it "leaves out the bytes after the last whole record" $
      fmap keysEnd (fixedKeys 8 12 (numbered 1 <> numbered 2 <> "seven b")) `shouldBe` Right 24
    it "refuses a key that is longer than the record" $
      fixedKeys 13 12 (numbered 1) `shouldSatisfy` isLeft
    prop "gives the table that the records give one by one" $
      forAll (listOf1 (frequency [(9, chooseInt (1, 3)), (1, pure 0)])) $ \steps ->
        -- Keys that rise, and stay the same once in ten
        let keys = scanl1 (+) steps
         in fixedKeys 8 12 (foldMap numbered keys) === tableOfKeys 8 [(BS.take 8 (numbered k), 12) | k <- keys]

  describe "concatKeys" $ do
    it "moves the blocks of the second part after the bytes of the first" $ do
      -- The first part has 9,210 bytes: the block of the second part is
      -- at 9,210 = 0x23fa, and the file has 9,210 + 100 bytes
      let parts = sequence [tableOf 2 fiveRecords, tableOf 2 [("0009", 100)]]
          whole = concatKeys 2 =<< parts
      fmap storedKeys whole
        `shouldBe` Right (foldMap hex ["0001000000000000", "0003000000000fa0", "0004000000001068", "00050000000023f0", "00090000000023fa"])
      fmap keysEnd whole `shouldBe` Right 9310
    it "counts the bytes of a part without a record" $
      fmap storedKeys (concatKeys 2 =<< sequence [tableOf 2 [("0001", 7)], tableOf 2 [], tableOf 2 [("0002", 5)]])
        `shouldBe` Right (foldMap hex ["0001000000000000", "0002000000000007"])
    it "refuses a part whose keys are not above those of the part before" $
      (concatKeys 2 =<< sequence [tableOf 2 [("0009", 100)], tableOf 2 fiveRecords]) `shouldSatisfy` isLeft
    it "refuses parts with keys of two sizes" $
      (concatKeys 2 =<< sequence [tableOf 2 [("0001", 7)], tableOf 1 [("02", 7)]]) `shouldSatisfy` isLeft

  describe "loadKeys" $ do
    it "gives the table back from its bytes and the size of the file" $
      (loadKeys 2 9210 . storedKeys =<< tableOf 2 fiveRecords) `shouldBe` tableOf 2 fiveRecords
    it "refuses bytes that do not end with an entry" $
      loadKeys 2 9210 (hex "000100000000000000") `shouldSatisfy` isLeft
    it "refuses a first block that is not at the start of the file" $
      loadKeys 2 9210 (hex "0001000000000001") `shouldSatisfy` isLeft
    it "refuses a block that starts at or after the end of the file" $
      loadKeys 2 4000 (foldMap hex ["0001000000000000", "0003000000000fa0"]) `shouldSatisfy` isLeft
    it "refuses keys that do not rise" $
      loadKeys 2 9210 (foldMap hex ["0003000000000000", "0003000000000fa0"]) `shouldSatisfy` isLeft
    it "refuses a table without a block for a file with bytes" $
      loadKeys 2 9210 "" `shouldSatisfy` isLeft

  describe "sortedStream" $ do
    it "gives the records in their order, then the table of the file" $
      -- Two records of 2,000 bytes fit in a block, and the third starts
      -- one at 4,000 = 0xfa0
      fmap (\(bytes, keys) -> (bytes, storedKeys keys, keysEnd keys)) (collect (sortedStream 1 threeRecords))
        `shouldBe` Right (BS.concat threeRecords, foldMap hex ["01000000000000", "03000000000fa0"], 6000)
    it "ends with the reason when the records are not sorted" $
      collect (sortedStream 1 (reverse threeRecords)) `shouldSatisfy` isLeft
    it "refuses a record that is shorter than a key" $
      collect (sortedStream 4 ["abc"]) `shouldSatisfy` isLeft

  describe "the blocks of a generated file" $ do
    prop "hold every record of a key in the block that blockOf gives for the key" $
      forAll recordSizes $ \records ->
        let placed = zip3 (map fst records) (scanl (+) 0 (map snd records)) (map snd records)
         in case tableOfKeys 4 records of
              Left problem -> counterexample problem False
              Right keys ->
                conjoin
                  [ counterexample (show (key, offset, size, block)) $
                      maybe False (\b -> b.offset <= offset && offset + size <= b.offset + b.size) block
                  | (key, offset, size) <- placed,
                    let block = blockOf keys key
                  ]
    prop "have 4,096 bytes at most, unless all their records have one key" $
      forAll recordSizes $ \records ->
        let placed = zip (map fst records) (scanl (+) 0 (map snd records))
         in case tableOfKeys 4 records of
              Left problem -> counterexample problem False
              Right keys ->
                conjoin
                  [ counterexample (show block) (block.size <= 4096 || length (nub held) == 1)
                  | Just block <- nub (map (blockOf keys . fst) records),
                    let held = [key | (key, offset) <- placed, offset >= block.offset, offset < block.offset + block.size]
                  ]

-- | Five records with keys of 2 bytes, as their key in hex and their size.
fiveRecords :: [(Text, Int)]
fiveRecords = [("0001", 3000), ("0002", 1000), ("0003", 200), ("0004", 5000), ("0005", 10)]

-- | Three records of 2,000 bytes: the byte 01, 02 or 03, which is the key,
-- then zeros.
threeRecords :: [ByteString]
threeRecords = [BS.cons k (BS.replicate 1999 0) | k <- [1, 2, 3]]

-- | The table of records that are given by the hex of their key and their
-- size, added one by one.
tableOf :: Int -> [(Text, Int)] -> Either String FirstKeys
tableOf keySize records = tableOfKeys keySize [(hex key, size) | (key, size) <- records]

-- | The table of records that are given by their key and their size,
-- added one by one.
tableOfKeys :: Int -> [(ByteString, Int)] -> Either String FirstKeys
tableOfKeys keySize = firstKeys . foldl (\filling (key, size) -> addRecord key size filling) (noRecords keySize)

-- | A record of 12 bytes: a number in 8 bytes, most significant first,
-- which is its key, then 4 bytes ee.
numbered :: Int -> ByteString
numbered k = BL.toStrict (toLazyByteString (word32BE 0 <> word32BE (fromIntegral k))) <> BS.replicate 4 0xee

-- | Records of a file, as a key of 4 bytes and a size: keys that rise,
-- and stay the same once in ten, and sizes from a few bytes to more than
-- a block.
recordSizes :: Gen [(ByteString, Int)]
recordSizes = do
  steps <- listOf1 (frequency [(9, chooseInt (1, 1000)), (1, pure 0)])
  sizes <- mapM (const (frequency [(20, chooseInt (5, 400)), (1, chooseInt (4000, 9000))])) steps
  pure (zip (map (BS.drop 4 . BS.take 8 . numbered) (scanl1 (+) steps)) sizes)
