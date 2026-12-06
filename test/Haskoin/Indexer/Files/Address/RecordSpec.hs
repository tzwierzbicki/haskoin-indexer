{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The record of an address: records written out in hex, the start of a
-- record, histories around the limit of a block of 1,024 numbers, the
-- records that are refused, and generated records.
module Haskoin.Indexer.Files.Address.RecordSpec (spec) where

import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Data.Vector.Unboxed qualified as VU
import Haskoin.Indexer.Files.Address.Cases
import Haskoin.Indexer.Files.Address.Record
import Haskoin.Indexer.Hex (hex)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (elements, forAll, (===))

spec :: Spec
spec = do
  describe "encodeRecord" $ do
    it "writes an address that was paid once and spent once in 23 bytes, with no balance and no table of blocks" $
      encodeRecord Base spentOnce `shouldBe` Right spentOnceBytes
    it "writes the balance and the unspent outputs, newest first, before the history" $
      encodeRecord Base twoUnspent `shouldBe` Right twoUnspentBytes
    it "writes in a recent file the count, the sum and the list of the outputs of the base that are spent" $
      encodeRecord Recent recentSpend `shouldBe` Right recentSpendBytes
    it "keeps the mark of the tokens in the amount of an unspent output, and sums the amounts without it" $
      encodeRecord Base withTokens `shouldBe` Right withTokensBytes
    it "keeps the mark of the tokens in the amount of a spent output of a recent record, and sums the amounts without it" $
      encodeRecord Recent recentTokenSpend `shouldBe` Right recentTokenSpendBytes
    it "writes in a recent file a count of 0, and no sum, for a record that spends nothing of the base" $
      -- The record of 23 bytes, with one more byte 00 after the amount
      -- received: 11 bytes follow the size
      encodeRecord Recent spentOnce
        `shouldBe` Right (foldMap hex ["aabbccddeeff001122334455", "0b", "02" <> "00", "899370", "00", "0000012c" <> "64"])
    it "writes a history of 1,024 transactions as one block, with no table of blocks" $
      encodeRecord Base (countdown 1024) `shouldBe` Right oneBlockBytes
    it "writes a history of 1,025 transactions as a block of 1, a block of 1,024, and a table of the two" $
      encodeRecord Base (countdown 1025) `shouldBe` Right twoBlocksBytes
    it "cuts the blocks from the oldest transaction, so that the newest block is the short one" $
      encodeRecord Base threeNewer `shouldBe` Right threeNewerBytes
    it "refuses a record without a transaction" $
      encodeRecord Base (withHistory []) `shouldSatisfy` isLeft
    it "refuses a history that does not fall" $
      encodeRecord Base (withHistory [200, 300]) `shouldSatisfy` isLeft
    it "refuses a history with the same transaction twice" $
      encodeRecord Base (withHistory [300, 300, 200]) `shouldSatisfy` isLeft
    it "refuses unspent outputs with the older transaction first" $
      encodeRecord Base (withUnspent [Output 900 0 5000, Output 1000 3 70000]) `shouldSatisfy` isLeft
    it "refuses two outputs of one transaction with the later position first" $
      encodeRecord Base (withUnspent [Output 1000 3 70000, Output 1000 2 5000]) `shouldSatisfy` isLeft
    it "refuses spent outputs in a record of the base" $
      encodeRecord Base recentSpend `shouldSatisfy` isLeft

  describe "decodeRecord" $ do
    it "reads an address that was paid once and spent once" $
      decodeRecord Base spentOnceBytes `shouldBe` Right (spentOnce, "")
    it "reads the unspent outputs and the history" $
      decodeRecord Base twoUnspentBytes `shouldBe` Right (twoUnspent, "")
    it "reads the spent outputs of a record of a recent file" $
      decodeRecord Recent recentSpendBytes `shouldBe` Right (recentSpend, "")
    it "reads one record and leaves the bytes after it" $
      decodeRecord Base (spentOnceBytes <> twoUnspentBytes) `shouldBe` Right (spentOnce, twoUnspentBytes)
    it "reads a history of 1,025 transactions through its two blocks" $
      decodeRecord Base twoBlocksBytes `shouldBe` Right (countdown 1025, "")
    it "refuses a record that is cut short" $
      decodeRecord Base (BS.init twoUnspentBytes) `shouldSatisfy` isLeft
    it "refuses a record whose table of blocks gives another size for a block" $
      -- The second entry of the table says 0x0404 bytes and not 0x0403
      decodeRecord Base (BS.take 29 twoBlocksBytes <> hex "04" <> BS.drop 30 twoBlocksBytes) `shouldSatisfy` isLeft
    it "refuses a history with a difference of 0" $
      -- The last byte of the record of 23 bytes is the difference
      decodeRecord Base (BS.init spentOnceBytes <> hex "00") `shouldSatisfy` isLeft
    it "refuses a history that passes below transaction 0" $
      -- 300 less 301 = 0x82 0x2d
      decodeRecord Base (foldMap hex ["aabbccddeeff001122334455", "0b", "02" <> "00", "899370", "0000012c" <> "822d"]) `shouldSatisfy` isLeft
    it "refuses a history that ends before the record does" $
      -- 11 bytes follow the size, and the lists take 10
      decodeRecord Base (foldMap hex ["aabbccddeeff001122334455", "0b", "02" <> "00", "899370", "0000012c" <> "64", "00"]) `shouldSatisfy` isLeft
    prop "reads back what encodeRecord wrote, in a base and in a recent file" $
      forAll (elements [Base, Recent]) $ \kind ->
        forAll (addressDatas kind) $ \address ->
          (decodeRecord kind =<< encodeRecord kind address) === Right (address, "")

  describe "decodeStart" $ do
    it "gives the counts, the balance and the place of each list of a record with unspent outputs" $
      -- The start has 21 bytes: 12 of key, 1 of size and 8 of numbers.
      -- The two outputs take 32 bytes, and there is no table of blocks.
      decodeStart Base twoUnspentBytes
        `shouldBe` Right
          Start
            { key = "0102030405060708090a0b0c",
              size = 60,
              txCount = 3,
              unspentCount = 2,
              received = 100000,
              balance = 75000,
              spentCount = 0,
              spentAmount = 0,
              unspentAt = 21,
              spentAt = 53,
              directoryAt = 53,
              historyAt = 53
            }
    it "gives a balance of 0 to a record without an unspent output" $
      fmap (\start -> (start.unspentCount, start.balance, start.received)) (decodeStart Base spentOnceBytes)
        `shouldBe` Right (0, 0, 150000)
    it "gives the count and the sum of the spent outputs of a record of a recent file" $
      -- The start has 19 bytes, the spent output 16, and the history is
      -- at byte 35
      fmap (\start -> (start.spentCount, start.spentAmount, start.spentAt, start.historyAt, start.size)) (decodeStart Recent recentSpendBytes)
        `shouldBe` Right (1, 5000, 19, 35, 39)
    it "places the history of 1,025 transactions after a table of two entries" $
      -- 18 bytes of start, then 12 of table
      fmap (\start -> (start.txCount, start.directoryAt, start.historyAt, start.size)) (decodeStart Base twoBlocksBytes)
        `shouldBe` Right (1025, 18, 30, 1061)
    it "needs the start of the record only, and not its lists" $
      fmap (\start -> start.balance) (decodeStart Base (BS.take 21 twoUnspentBytes)) `shouldBe` Right 75000
    it "refuses bytes that end inside the start" $
      decodeStart Base (BS.take 20 twoUnspentBytes) `shouldSatisfy` isLeft
    it "refuses a record with a count of 0 transactions" $
      decodeStart Base (foldMap hex ["aabbccddeeff001122334455", "03", "00" <> "00", "00"]) `shouldSatisfy` isLeft
    it "refuses a record whose unspent outputs do not fit in its size" $
      -- 10 bytes follow the size, and one output takes 16
      decodeStart Base (foldMap hex ["aabbccddeeff001122334455", "0a", "02" <> "01", "899370", "01", "0000012c" <> "64"]) `shouldSatisfy` isLeft

  describe "recentAsBase" $ do
    it "writes the base record of an address that the base does not have: its recent record without the count of spent outputs" $
      -- The record of 23 bytes, as a recent file has it: one more byte 00
      -- for the count of spent outputs, so 11 bytes follow the size
      recentAsBase (foldMap hex ["aabbccddeeff001122334455", "0b", "02" <> "00", "899370", "00", "0000012c" <> "64"])
        `shouldBe` Right spentOnceBytes
    it "writes the size in one byte when the recent record needs two" $
      -- 121 = 0x79 transactions, from 121 down to 1, and 1 received. The
      -- recent record has 128 bytes after its size, 8100: 4 of numbers
      -- and 124 of history. The base record has 127, 7f.
      recentAsBase (foldMap hex ["111111111111111111111111", "8100", "79" <> "00" <> "01" <> "00", "00000079"] <> BS.replicate 120 1)
        `shouldBe` Right (foldMap hex ["111111111111111111111111", "7f", "79" <> "00" <> "01", "00000079"] <> BS.replicate 120 1)
    it "refuses a recent record that spends an output of the base" $
      recentAsBase recentSpendBytes `shouldSatisfy` isLeft
    prop "writes the bytes that a first build writes for the address, whatever its lists" $
      forAll (addressDatas Recent) $ \address ->
        (recentAsBase =<< encodeRecord Recent address {spent = VU.empty}) === encodeRecord Base address {spent = VU.empty}

  describe "recordFrame" $
    it "gives the key and the size of the record, to step over it" $
      recordFrame (twoUnspentBytes <> spentOnceBytes) `shouldBe` Right (hex "0102030405060708090a0b0c", 60)

  describe "recordSizeAt" $ do
    it "gives the 60 bytes of the record at the start of the bytes, and the 23 of the one after it" $
      map (recordSizeAt (twoUnspentBytes <> spentOnceBytes)) [0, 60] `shouldBe` [60, 23]
    it "counts the two bytes of a size of 128 or more" $
      -- 12 of key, 2 of size, and the 143 that the size says: 810f
      recordSizeAt (hex "aabbccddeeff001122334455" <> hex "810f" <> BS.replicate 143 0) 0 `shouldBe` 157
    it "gives 0 at the end of the bytes" $
      recordSizeAt spentOnceBytes 23 `shouldBe` 0
    it "gives 0 when the bytes end inside the key" $
      recordSizeAt (BS.take 11 spentOnceBytes) 0 `shouldBe` 0
    it "gives 0 when the bytes end inside the size" $
      recordSizeAt (hex "aabbccddeeff001122334455" <> hex "81") 0 `shouldBe` 0

  describe "historyBlockLengths" $ do
    it "is one block for 1 to 1,024 transactions" $
      map historyBlockLengths [1, 1024] `shouldBe` [[1], [1024]]
    it "is a newest block of 1, then a block of 1,024, for 1,025 transactions" $
      historyBlockLengths 1025 `shouldBe` [1, 1024]
    it "is a newest block of 952, then two blocks of 1,024, for 3,000 transactions" $
      -- 3,000 = 2 × 1,024 + 952
      historyBlockLengths 3000 `shouldBe` [952, 1024, 1024]
  where
    withHistory numbers = AddressData {key = "aabbccddeeff001122334455", received = 150000, history = VU.fromList numbers, unspent = VU.empty, spent = VU.empty}
    withUnspent outputs = AddressData {key = "0102030405060708090a0b0c", received = 100000, history = VU.fromList [1000, 900, 5], unspent = VU.fromList outputs, spent = VU.empty}
