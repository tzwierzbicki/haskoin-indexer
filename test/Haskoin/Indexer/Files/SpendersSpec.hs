{-# LANGUAGE OverloadedStrings #-}

-- | The file of spenders: records written out in hex, the spender that a
-- fold wrote before it completed, and the one read of a run of outputs.
-- A record is 6 bytes: the number of the transaction of the spender in
-- 4, then the index of its input in 2, each least significant byte
-- first.
module Haskoin.Indexer.Files.SpendersSpec (spec) where

import Data.Either (isLeft)
import Data.Word (Word8)
import Foreign.Marshal.Array (allocaArray, peekArray, withArray)
import Haskoin.Indexer.CountedFile (countedFile)
import Haskoin.Indexer.Files.Spenders
import Haskoin.Indexer.Hex (hex)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (arbitrary, forAll, suchThat, (===))

spec :: Spec
spec = do
  describe "encodeSpender" $ do
    it "writes the number of the spender, then the index of its input, each least significant byte first" $
      encodeSpender (Just (SpendingInput 0x01020304 0x0506)) `shouldBe` hex "040302010605"
    it "writes ffffffffffff for an output that nothing spends" $
      encodeSpender Nothing `shouldBe` hex "ffffffffffff"

  describe "decodeSpender" $ do
    it "reads the input of a settled spender" $
      decodeSpender 10 (hex "090000000300") `shouldBe` Right (Just (SpendingInput 9 3))
    it "reads the index of an input up to 65,535" $
      decodeSpender 10 (hex "09000000ffff") `shouldBe` Right (Just (SpendingInput 9 65535))
    it "reads ffffffffffff as no spender" $
      decodeSpender 10 (hex "ffffffffffff") `shouldBe` Right Nothing
    it "reads a number at the count of settled transactions as no spender, whatever its input" $
      -- Transaction 10 is not settled when 10 transactions are: a fold
      -- that did not complete wrote it
      decodeSpender 10 (hex "0a0000000200") `shouldBe` Right Nothing
    it "refuses 5 bytes" $
      decodeSpender 10 (hex "0900000003") `shouldSatisfy` isLeft
    prop "reads back the spender that encodeSpender wrote, when it is settled" $
      forAll ((,,) <$> arbitrary `suchThat` (> 0) <*> arbitrary <*> arbitrary) $ \(count, n, input) ->
        let spender = SpendingInput (n `mod` count) input
         in decodeSpender count (encodeSpender (Just spender)) === Right (Just spender)

  describe "spenderOffset" $ do
    it "puts the record of output 3 at byte 18" $
      spenderOffset 3 `shouldBe` 18
    it "puts the record of output 4,040,000,000, which 4 bytes count, at byte 24,240,000,000" $
      spenderOffset 4040000000 `shouldBe` 24240000000

  describe "readSpenders" $ do
    it "reads the spenders of a run of outputs with one read" $ do
      -- Outputs 1 to 3 of the five: bytes 6 to 23
      (file, asked) <- countedFile fiveRecords
      readSpenders file 100 1 3 `shouldReturn` Right [Nothing, Just (SpendingInput 7 0), Just (SpendingInput 99 300)]
      asked `shouldReturn` [(6, 18)]
    it "reads a spender that is not settled as no spender" $ do
      (file, _) <- countedFile fiveRecords
      readSpenders file 50 0 5 `shouldReturn` Right [Just (SpendingInput 5 1), Nothing, Just (SpendingInput 7 0), Nothing, Nothing]
    it "refuses a file that ends before the last output" $ do
      (file, _) <- countedFile fiveRecords
      readSpenders file 100 3 3 >>= (`shouldSatisfy` isLeft)

  describe "pokeSpender and peekSpender" $ do
    it "write the record of a spender at its rank among records in memory, as encodeSpender does" $
      -- Rank 1 of two records: bytes 6 to 11
      withArray (replicate 12 (0xff :: Word8)) (\records -> pokeSpender records 1 (SpendingInput 0x01020304 0x0506) >> peekArray 12 records)
        `shouldReturn` [0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x04, 0x03, 0x02, 0x01, 0x06, 0x05]
    it "read back the spender of a record that pokeSpender wrote" $
      allocaArray 12 (\records -> pokeSpender records 1 (SpendingInput 99 300) >> peekSpender records 1)
        `shouldReturn` Just (SpendingInput 99 300)
    it "read ffffffffffff as no spender" $
      withArray (replicate 6 (0xff :: Word8)) (`peekSpender` 0) `shouldReturn` Nothing

  describe "unspentAt" $ do
    it "says that the record ffffffffffff is of an output that nothing spends" $
      withArray (replicate 6 (0xff :: Word8)) (`unspentAt` 0) `shouldReturn` True
    it "says that a spender whose input is ffff spends its output: transaction 7, input 65,535" $
      withArray [7, 0, 0, 0, 0xff, 0xff :: Word8] (`unspentAt` 0) `shouldReturn` False
  where
    -- The spenders of five outputs: input 1 of 5, none, input 0 of 7,
    -- input 300 = 0x012c of 99 = 0x63, none
    fiveRecords = foldMap hex ["050000000100", "ffffffffffff", "070000000000", "630000002c01", "ffffffffffff"]
