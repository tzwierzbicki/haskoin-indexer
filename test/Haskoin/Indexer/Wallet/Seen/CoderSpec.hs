{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The coder of the seen set: blocks written out by hand at each width,
-- with the gaps, the parameter and the bits of each code in a comment;
-- the edges of a block; the blocks that are refused; merges; and runs of
-- random fingerprints that come back whole. At 64 bits the coder has a
-- second path in C: each literal case of another width has its like at
-- 64 bits, with the edges of a merge there.
module Haskoin.Indexer.Wallet.Seen.CoderSpec (spec) where

import Data.Bits (shiftL, shiftR)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short (toShort)
import Data.List (group, nub, sort)
import Data.Maybe (fromJust)
import Data.Text (Text)
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..))
import Haskoin.Indexer.Wallet.Seen.Coder
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, chooseInt, chooseInteger, counterexample, elements, forAll, forAllBlind, listOf, oneof, vectorOf, (===))

spec :: Spec
spec = do
  describe "widthOfBits" $ do
    it "takes the widths of 48 to 96 bits in whole bytes" $
      map widthOfBits [48, 56, 64, 72, 80, 88, 96] `shouldBe` map Just widths
    it "refuses a width that is not whole bytes" $
      widthOfBits 60 `shouldBe` Nothing
    it "refuses a width below 48 bits" $
      widthOfBits 40 `shouldBe` Nothing
    it "refuses a width above 96 bits" $
      widthOfBits 104 `shouldBe` Nothing

  describe "defaultWidth" $
    it "is 64 bits" $
      widthBits defaultWidth `shouldBe` 64

  describe "fingerprint" $
    it "is the first bytes of an address key" $
      fingerprint (width 7) (AddressKey (toShort (hex "0102030405060708090a0b0c"))) `shouldBe` hex "01020304050607"

  describe "fingerprintsOf" $ do
    it "gives the fingerprints of keys of 12 bytes in order, with their duplicates" $
      fingerprintsOf (width 6) (hex "0900000000000000000000aa" <> hex "0100000000000000000000bb" <> hex "0900000000000000000000cc")
        `shouldBe` Right (hex "010000000000" <> hex "090000000000" <> hex "090000000000")
    it "gives the first 8 bytes of each key at 64 bits, in order" $
      -- The first and the third key differ from their 9th byte on only
      fingerprintsOf (width 8) (hex "09000000000000ffeeddccaa" <> hex "0100000000000001bbbbbbbb" <> hex "09000000000000ff000000cc")
        `shouldBe` Right (hex "0100000000000001" <> hex "09000000000000ff" <> hex "09000000000000ff")
    it "gives no fingerprint for no key at 64 bits" $
      fingerprintsOf (width 8) BS.empty `shouldBe` Right BS.empty
    it "refuses bytes that are not whole keys" $
      fingerprintsOf (width 6) (BS.replicate 13 0) `shouldBe` Left "the address keys of a fold are not whole keys"

  describe "encodeRun, the smallest and the largest fingerprint of a width" $
    -- Fingerprints 0 and 2^w - 1. The gap is d = 2^w - 1 - 0 - 1 = 2^w - 2.
    -- The count is 2, so the mean gap is m = 2^w / 2 = 2^(w-1), and the
    -- parameter is the largest k with 2^k <= 0.9624 m: k = w - 2. Then
    -- q = d >> k = 3 and the remainder is 2^(w-2) - 2. The code is 0001,
    -- then the w - 2 bits of the remainder: w - 3 bits of 1 and a 0. Its
    -- w + 2 bits are 0x1f, then w/8 - 1 bytes of 0xff, then 0x80.
    -- From 72 bits on, the remainder has more than 64 bits.
    mapM_
      smallestAndLargest
      [ -- k = 48 - 2 = 46 = 0x2e
        (48, "00022e" <> "1f" <> "ffffffffff" <> "80"),
        -- k = 54 = 0x36
        (56, "000236" <> "1f" <> "ffffffffffff" <> "80"),
        -- k = 62 = 0x3e
        (64, "00023e" <> "1f" <> "ffffffffffffff" <> "80"),
        -- k = 70 = 0x46: a remainder of 70 bits
        (72, "000246" <> "1f" <> "ffffffffffffffff" <> "80"),
        -- k = 78 = 0x4e
        (80, "00024e" <> "1f" <> "ffffffffffffffffff" <> "80"),
        -- k = 86 = 0x56
        (88, "000256" <> "1f" <> "ffffffffffffffffffff" <> "80"),
        -- k = 94 = 0x5e: a remainder of 94 bits
        (96, "00025e" <> "1f" <> "ffffffffffffffffffffff" <> "80")
      ]

  describe "encodeRun, one fingerprint" $
    -- The count is 1, so m = 2^w and k = w - 1: the block holds its count
    -- and its parameter, and no code. The fingerprint goes to the table.
    mapM_
      oneFingerprint
      [ (48, "00012f"),
        (56, "000137"),
        (64, "00013f"),
        (72, "000147"),
        (80, "00014f"),
        (88, "000157"),
        (96, "00015f")
      ]

  describe "encodeRun, other blocks by hand" $ do
    it "codes three fingerprints of 48 bits, one gap of each size" $
      -- Fingerprints 0, 5 and 2^48 - 1, count 3: m = 2^48 / 3 =
      -- 93,824,992,236,885, 0.9624 m = 9.03e13, 2^46 = 7.04e13 <= it <
      -- 2^47, so k = 46 = 0x2e. Gap 5 - 0 - 1 = 4: q = 0, code 1, then 46
      -- bits of 4 (43 bits of 0, then 100). Gap 2^48 - 1 - 5 - 1 = 2^48 - 7:
      -- q = 3, code 0001, then 46 bits of 2^46 - 7 (43 bits of 1, then
      -- 001). The 97 bits, in bytes: 80 00 00 00 00 08 3f ff ff ff ff fc 80.
      encodeRun (width 6) 0 (hex "000000000000" <> hex "000000000005" <> hex "ffffffffffff")
        `shouldBe` Right (Coded (block ("00032e" <> "80" <> "00000000" <> "08" <> "3f" <> "ffffffff" <> "fc" <> "80")) (hex "000000000000"))
    it "codes three fingerprints of 64 bits, one gap of each size" $
      -- Fingerprints 0, 5 and 2^64 - 1, count 3: m = 2^64 / 3 =
      -- 6,148,914,691,236,517,205, 0.9624 m = 5.92e18, 2^62 = 4.61e18 <= it
      -- < 2^63, so k = 62 = 0x3e. Gap 5 - 0 - 1 = 4: q = 0, code 1, then 62
      -- bits of 4 (59 bits of 0, then 100). Gap 2^64 - 1 - 5 - 1 = 2^64 - 7:
      -- q = 3, code 0001, then 62 bits of 2^62 - 7 (59 bits of 1, then
      -- 001). The 129 bits, in bytes: 80 000000000000 08 3f ffffffffffff fc
      -- 80.
      encodeRun (width 8) 0 (hex "0000000000000000" <> hex "0000000000000005" <> hex "ffffffffffffffff")
        `shouldBe` Right (Coded (block ("00033e" <> "80" <> "000000000000" <> "08" <> "3f" <> "ffffffffffff" <> "fc" <> "80")) (hex "0000000000000000"))
    it "codes a remainder whose only bit is above the 64th" $
      -- Fingerprints 0 and 2^80 + 1 of 96 bits, count 2: k = 94 = 0x5e. Gap
      -- 2^80: q = 0, code 1, then 94 bits of 2^80: 13 bits of 0, a 1, then
      -- 80 bits of 0. In bytes: 80 02, then bytes of 0.
      encodeRun (width 12) 0 (hex "000000000000000000000000" <> hex "000100000000000000000001")
        `shouldBe` Right (Coded (block ("00025e" <> "8002")) (hex "000000000000000000000000"))
    it "codes a fingerprint given twice once" $
      -- The count of 2 gives k = 56 - 2 = 54 = 0x36; one fingerprint
      encodeRun (width 7) 0 (hex "0a0b0c0d0e0f10" <> hex "0a0b0c0d0e0f10")
        `shouldBe` Right (Coded (block "000136") (hex "0a0b0c0d0e0f10"))
    it "codes a fingerprint of 64 bits given twice once" $
      -- The count of 2 gives k = 64 - 2 = 62 = 0x3e; one fingerprint
      encodeRun (width 8) 0 (hex "0a0b0c0d0e0f1011" <> hex "0a0b0c0d0e0f1011")
        `shouldBe` Right (Coded (block "00013e") (hex "0a0b0c0d0e0f1011"))
    it "codes no fingerprint in no block" $
      encodeRun (width 7) 0 BS.empty `shouldBe` Right (Coded BS.empty BS.empty)
    it "codes no fingerprint of 64 bits in no block" $
      encodeRun (width 8) 0 BS.empty `shouldBe` Right (Coded BS.empty BS.empty)
    it "refuses fingerprints that go down" $
      encodeRun (width 7) 0 (hex "0a0b0c0d0e0f10" <> hex "0a0b0c0d0e0f0f")
        `shouldBe` Left "fingerprints of the seen set that go down"
    it "refuses fingerprints of 64 bits that go down in their last byte" $
      encodeRun (width 8) 0 (hex "0a0b0c0d0e0f1011" <> hex "0a0b0c0d0e0f1010")
        `shouldBe` Left "fingerprints of the seen set that go down"

  describe "encodeRun, a block exactly full" $ do
    it "fills a block with 32,745 fingerprints of gap 0, the most of a block" $
      -- Fingerprints 0 to 32,744 of 56 bits, in a part of 40 bits fixed, so
      -- a range of 2^16 = 65,536: m = 65,536 / 32,745 = 2, 0.9624 m =
      -- 1.92 < 2^1, so k = 0. Each gap is 0, a code of one bit, 1: the
      -- 32,744 codes fill the 4,093 bytes after the header, 32,744 bits.
      -- The count is 32,745 = 0x7fe9.
      encodeRun (width 7) 40 (consecutive 7 0 32745 1)
        `shouldBe` Right (Coded (hex "7fe900" <> BS.replicate 4093 0xff) (hex "00000000000000"))
    it "opens a second block for one fingerprint more" $
      -- Fingerprint 32,745 does not fit: its block takes m from the block
      -- before, (32,745 - 0) / 32,745 = 1, so k = 0 again; count 1
      fmap (BS.drop 4096 . (.blocks)) (encodeRun (width 7) 40 (consecutive 7 0 32746 1))
        `shouldBe` Right (block "000100")
    it "fills a block with 32,745 fingerprints of 64 bits of gap 0" $
      -- As at 56 bits: a part of 48 bits fixed leaves a range of 2^16, so
      -- k = 0, and the count is 32,745 = 0x7fe9
      encodeRun (width 8) 48 (consecutive 8 0 32745 1)
        `shouldBe` Right (Coded (hex "7fe900" <> BS.replicate 4093 0xff) (hex "0000000000000000"))
    it "opens a second block for one fingerprint of 64 bits more" $
      -- m = (32,745 - 0) / 32,745 = 1, so k = 0; count 1
      fmap (BS.drop 4096 . (.blocks)) (encodeRun (width 8) 48 (consecutive 8 0 32746 1))
        `shouldBe` Right (block "000100")
    it "fills a block with 4,094 fingerprints of codes of 8 bits" $
      -- Fingerprints 0, 100, ..., 409,300 of 96 bits, in a part of 76 bits
      -- fixed, so a range of 2^20 = 1,048,576: m = 1,048,576 / 4,094 = 256,
      -- 0.9624 m = 246.4, so k = 7 (128 <= 246.4 < 256). Each gap is 99: q
      -- = 0, code 1, then 7 bits of 99 = 1100011: 0xe3. The 4,093 codes of 8
      -- bits fill the block. The count is 4,094 = 0x0ffe.
      encodeRun (width 12) 76 (consecutive 12 0 4094 100)
        `shouldBe` Right (Coded (hex "0ffe07" <> BS.replicate 4093 0xe3) (BS.replicate 12 0))
    it "gives the block after a full one the parameter of its mean gap" $
      -- The next block takes m = (409,400 - 0) / 4,094 = 100, 0.9624 m =
      -- 96.2, so k = 6 (64 <= 96.2 < 128); its first fingerprint is 409,400
      -- = 0x063f38
      encodeRun (width 12) 76 (consecutive 12 0 4095 100)
        `shouldBe` Right (Coded (hex "0ffe07" <> BS.replicate 4093 0xe3 <> block "000106") (BS.replicate 12 0 <> hex "000000000000000000063f38"))

    it "fills a block with 4,094 fingerprints of 64 bits of codes of 8 bits" $
      -- As at 96 bits: a part of 44 bits fixed leaves a range of 2^20, so
      -- m = 256, k = 7, and each gap of 99 is the code 0xe3
      encodeRun (width 8) 44 (consecutive 8 0 4094 100)
        `shouldBe` Right (Coded (hex "0ffe07" <> BS.replicate 4093 0xe3) (BS.replicate 8 0))
    it "gives the block of 64 bits after a full one the parameter of its mean gap" $
      -- m = 409,400 / 4,094 = 100, so k = 6; the first fingerprint of the
      -- next block is 409,400 = 0x063f38
      encodeRun (width 8) 44 (consecutive 8 0 4095 100)
        `shouldBe` Right (Coded (hex "0ffe07" <> BS.replicate 4093 0xe3 <> block "000106") (BS.replicate 8 0 <> hex "0000000000063f38"))

  describe "decodeBlock" $ do
    it "decodes the largest fingerprint of 96 bits after the smallest" $
      decodeBlock (width 12) (BS.replicate 12 0) (block ("00025e" <> "1f" <> "ffffffffffffffffffffff" <> "80"))
        `shouldBe` Right (BS.replicate 12 0 <> BS.replicate 12 0xff)
    it "decodes the largest fingerprint of 64 bits after the smallest" $
      -- The block of "encodeRun, the smallest and the largest" at 64 bits
      decodeBlock (width 8) (BS.replicate 8 0) (block ("00023e" <> "1f" <> "ffffffffffffff" <> "80"))
        `shouldBe` Right (BS.replicate 8 0 <> BS.replicate 8 0xff)
    it "decodes three fingerprints of 64 bits, one gap of each size" $
      -- The block of "codes three fingerprints of 64 bits"
      decodeBlock (width 8) (hex "0000000000000000") (block ("00033e" <> "80" <> "000000000000" <> "08" <> "3f" <> "ffffffffffff" <> "fc" <> "80"))
        `shouldBe` Right (hex "0000000000000000" <> hex "0000000000000005" <> hex "ffffffffffffffff")
    it "refuses a block of 4,095 bytes" $
      decodeBlock (width 7) (BS.replicate 7 0) (BS.take 4095 (block "000136"))
        `shouldBe` Left "a block of the seen set has 4095 bytes"
    it "refuses a first fingerprint of another width" $
      decodeBlock (width 7) (BS.replicate 6 0) (block "000136")
        `shouldBe` Left "the first fingerprint of a block is not of the width of the set"
    it "refuses a count of 0" $
      decodeBlock (width 7) (BS.replicate 7 0) (block "000036")
        `shouldBe` Left "a block of the seen set with a count of 0 or above the most"
    it "refuses a count above 32,745" $
      -- 32,746 = 0x7fea
      decodeBlock (width 7) (BS.replicate 7 0) (block "7fea00")
        `shouldBe` Left "a block of the seen set with a count of 0 or above the most"
    it "refuses a parameter of 56 at 56 bits" $
      -- 56 = 0x38
      decodeBlock (width 7) (BS.replicate 7 0) (block "000238")
        `shouldBe` Left "a block of the seen set with a parameter that is not below its width"
    it "refuses a code that does not end before the end of the block" $
      -- Two fingerprints, k = 0, and no bit of 1 for the unary part
      decodeBlock (width 7) (BS.replicate 7 0) (block "000200")
        `shouldBe` Left "a code of a block of the seen set passes the end of the block"
    it "refuses a fingerprint above the largest of the width" $
      -- The first is 2^56 - 1, and a gap of 0 (k = 0, code 1) gives 2^56
      decodeBlock (width 7) (BS.replicate 7 0xff) (block "00020080")
        `shouldBe` Left "a fingerprint of a block of the seen set passes the largest of its width"
    it "refuses a bit of 1 after the last code" $
      decodeBlock (width 7) (BS.replicate 7 0) (BS.take 4095 (block "000136") `BS.snoc` 1)
        `shouldBe` Left "a block of the seen set has bits after its last code"

  describe "decodeBlock at 64 bits" $ do
    it "refuses a count of 0" $
      decodeBlock (width 8) (BS.replicate 8 0) (block "00003e")
        `shouldBe` Left "a block of the seen set with a count of 0 or above the most"
    it "refuses a count above 32,745" $
      decodeBlock (width 8) (BS.replicate 8 0) (block "7fea00")
        `shouldBe` Left "a block of the seen set with a count of 0 or above the most"
    it "refuses a parameter of 64" $
      -- 64 = 0x40
      decodeBlock (width 8) (BS.replicate 8 0) (block "000240")
        `shouldBe` Left "a block of the seen set with a parameter that is not below its width"
    it "refuses a code that does not end before the end of the block" $
      decodeBlock (width 8) (BS.replicate 8 0) (block "000200")
        `shouldBe` Left "a code of a block of the seen set passes the end of the block"
    it "refuses a fingerprint above the largest after the largest" $
      -- The first is 2^64 - 1, and a gap of 0 (k = 0, code 1) gives 2^64
      decodeBlock (width 8) (BS.replicate 8 0xff) (block "00020080")
        `shouldBe` Left "a fingerprint of a block of the seen set passes the largest of its width"
    it "refuses a gap of 2^64 after the smallest" $
      -- Count 2, k = 63 = 0x3f, the code 001 then 63 bits of 0: q = 2 and a
      -- remainder of 0, so the gap is 2 × 2^63 = 2^64, and 0 + 2^64 + 1
      -- passes 2^64 - 1. Its bits after the code are all 0.
      decodeBlock (width 8) (BS.replicate 8 0) (block "00023f20")
        `shouldBe` Left "a fingerprint of a block of the seen set passes the largest of its width"
    it "refuses a bit of 1 after the last code" $
      decodeBlock (width 8) (BS.replicate 8 0) (BS.take 4095 (block "00013e") `BS.snoc` 1)
        `shouldBe` Left "a block of the seen set has bits after its last code"

  describe "decodeBlocks" $ do
    it "gives the fingerprints of blocks that follow one another, joined" $
      -- The block of the smallest and the largest fingerprint of 64 bits,
      -- then one of 9 alone (count 1, any parameter, no code)
      decodeBlocks (width 8) (BS.replicate 8 0 <> hex "0000000000000009") (block ("00023e" <> "1f" <> "ffffffffffffff" <> "80") <> block "00013e")
        `shouldBe` Right (BS.replicate 8 0 <> BS.replicate 8 0xff <> hex "0000000000000009")
    it "gives none for no block" $
      decodeBlocks (width 8) BS.empty BS.empty `shouldBe` Right BS.empty
    it "refuses blocks of which the second is refused" $
      -- A count of 0
      decodeBlocks (width 8) (BS.replicate 16 0) (block "00013e" <> block "00003e")
        `shouldBe` Left "a block of the seen set with a count of 0 or above the most"
    it "refuses the bytes of another count of blocks than of first fingerprints" $
      decodeBlocks (width 8) (BS.replicate 16 0) (block "00013e")
        `shouldBe` Left "2 blocks of the seen set have 4096 bytes"

  describe "mergeFingerprints" $ do
    it "merges sorted arrays into one, each fingerprint once" $
      mergeFingerprints (width 6) [hex "010000000000030000000000050000000000", hex "020000000000030000000000060000000000"]
        `shouldBe` Right (hex "010000000000020000000000030000000000050000000000060000000000")
    it "merges three arrays" $
      mergeFingerprints (width 6) [hex "030000000000", hex "010000000000", hex "020000000000030000000000"]
        `shouldBe` Right (hex "010000000000020000000000030000000000")
    it "refuses an array that goes down" $
      mergeFingerprints (width 6) [hex "030000000000010000000000", hex "020000000000"]
        `shouldBe` Left "fingerprints of the seen set that go down"
    it "refuses a descent while the other array still has a fingerprint" $
      -- 03 comes after 05, and 08 of the other array is not taken yet
      mergeFingerprints (width 6) [hex "000000000001" <> hex "000000000005" <> hex "000000000003" <> hex "000000000009", hex "000000000008"]
        `shouldBe` Left "fingerprints of the seen set that go down"

  describe "mergeFingerprints at 64 bits" $ do
    it "merges sorted arrays into one, each fingerprint once" $
      -- 0300000000000002 is in both; three differ in their last byte only
      mergeFingerprints (width 8) [hex "0100000000000000" <> hex "0300000000000000" <> hex "0300000000000002", hex "0200000000000000" <> hex "0300000000000001" <> hex "0300000000000002"]
        `shouldBe` Right (hex "0100000000000000" <> hex "0200000000000000" <> hex "0300000000000000" <> hex "0300000000000001" <> hex "0300000000000002")
    it "merges three arrays" $
      mergeFingerprints (width 8) [hex "0000000000000003", hex "0000000000000001", hex "0000000000000002" <> hex "0000000000000003"]
        `shouldBe` Right (hex "0000000000000001" <> hex "0000000000000002" <> hex "0000000000000003")
    it "refuses an array that goes down" $
      mergeFingerprints (width 8) [hex "0000000000000003" <> hex "0000000000000001", hex "0000000000000002"]
        `shouldBe` Left "fingerprints of the seen set that go down"
    it "keeps a single fingerprint of 0" $
      mergeFingerprints (width 8) [hex "0000000000000000"] `shouldBe` Right (hex "0000000000000000")
    it "keeps a fingerprint of 0 against an empty array" $
      mergeFingerprints (width 8) [hex "0000000000000000", BS.empty] `shouldBe` Right (hex "0000000000000000")
    it "keeps a fingerprint of 0 before one of the other array" $
      mergeFingerprints (width 8) [hex "0000000000000000", hex "0000000000000001"]
        `shouldBe` Right (hex "0000000000000000" <> hex "0000000000000001")
    it "gives the largest fingerprint of both arrays once" $
      mergeFingerprints (width 8) [hex "0000000000000001" <> hex "ffffffffffffffff", hex "ffffffffffffffff"]
        `shouldBe` Right (hex "0000000000000001" <> hex "ffffffffffffffff")
    it "gives a repeat once after the other array ended" $
      -- 02 ends its array before the two 05 of the other
      mergeFingerprints (width 8) [hex "0000000000000001" <> hex "0000000000000005" <> hex "0000000000000005", hex "0000000000000002"]
        `shouldBe` Right (hex "0000000000000001" <> hex "0000000000000002" <> hex "0000000000000005")
    it "refuses a descent after the other array ended" $
      mergeFingerprints (width 8) [hex "0000000000000001" <> hex "0000000000000005" <> hex "0000000000000004", hex "0000000000000002"]
        `shouldBe` Left "fingerprints of the seen set that go down"
    it "refuses a descent while the other array still has a fingerprint" $
      -- 03 comes after 05, and 08 of the other array is not taken yet
      mergeFingerprints (width 8) [hex "0000000000000001" <> hex "0000000000000005" <> hex "0000000000000003" <> hex "0000000000000009", hex "0000000000000008"]
        `shouldBe` Left "fingerprints of the seen set that go down"
    it "gives a repeat of a single array once" $
      mergeFingerprints (width 8) [hex "0000000000000001" <> hex "0000000000000005" <> hex "0000000000000005"]
        `shouldBe` Right (hex "0000000000000001" <> hex "0000000000000005")
    it "refuses a descent of a single array" $
      mergeFingerprints (width 8) [hex "0000000000000001" <> hex "0000000000000005" <> hex "0000000000000004"]
        `shouldBe` Left "fingerprints of the seen set that go down"
    it "gives nothing for no array" $
      mergeFingerprints (width 8) [] `shouldBe` Right BS.empty

  describe "mergeFingerprints of random arrays" $
    mapM_ mergesRandom widths

  describe "a run of random fingerprints" $
    mapM_ roundTrip widths

-- | The width of so many bytes.
width :: Int -> Width
width bytes = fromJust (widthOfBits (8 * bytes))

-- | A block from the hex of its first bytes, with bytes of 0 after them.
block :: Text -> ByteString
block start = let bytes = hex start in bytes <> BS.replicate (4096 - BS.length bytes) 0

-- | Fingerprints of a width from a first one, so many, at a distance.
consecutive :: Int -> Integer -> Int -> Integer -> ByteString
consecutive bytes first count step = BS.concat [bytesOfValue bytes (first + toInteger i * step) | i <- [0 .. count - 1]]

-- | The bytes of a fingerprint from its number, for the inputs of a test.
bytesOfValue :: Int -> Integer -> ByteString
bytesOfValue bytes value = BS.pack [fromIntegral (value `shiftR` (8 * i)) | i <- [bytes - 1, bytes - 2 .. 0]]

-- | The test of the smallest and the largest fingerprint of a width.
smallestAndLargest :: (Int, Text) -> Spec
smallestAndLargest (bits, start) =
  it ("codes them in one block at " <> show bits <> " bits") $
    encodeRun (width (bits `div` 8)) 0 (BS.replicate (bits `div` 8) 0 <> BS.replicate (bits `div` 8) 0xff)
      `shouldBe` Right (Coded (block start) (BS.replicate (bits `div` 8) 0))

-- | The test of one fingerprint at a width.
oneFingerprint :: (Int, Text) -> Spec
oneFingerprint (bits, start) =
  it ("codes it in a block of no code at " <> show bits <> " bits") $
    encodeRun (width (bits `div` 8)) 0 (BS.replicate (bits `div` 8) 0x5a)
      `shouldBe` Right (Coded (block start) (BS.replicate (bits `div` 8) 0x5a))

-- | Random sorted arrays of a width merge into their distinct values in
-- order, as "Data.List" sorts them: arrays with repeats inside and
-- between them, empty ones, a single one or none, with the smallest and
-- the largest fingerprint among them. A failure tells the sizes of the
-- arrays, never their bytes.
mergesRandom :: Width -> Spec
mergesRandom w =
  prop ("gives the sorted distinct values of random arrays at " <> show bits <> " bits") $
    forAllBlind arraysOf $ \arrays ->
      let merged = mergeFingerprints w (map (BS.concat . map (bytesOfValue bytes)) arrays)
          expected = BS.concat (map (bytesOfValue bytes) (concatMap (take 1) (group (sort (concat arrays)))))
       in counterexample ("the merge of arrays of " <> show (map length arrays) <> " fingerprints is not their sorted distinct values") (merged == Right expected)
  where
    bytes = widthBytes w
    bits = widthBits w
    top = 1 `shiftL` bits - 1 :: Integer
    arraysOf :: Gen [[Integer]]
    arraysOf = do
      count <- chooseInt (0, 6)
      vectorOf count (sort <$> arrayOf)
    arrayOf = do
      size <- oneof [pure 0, chooseInt (1, 3), chooseInt (0, 300)]
      -- Few values near 0 and near the top give repeats in an array and
      -- between arrays
      vectorOf size (oneof [elements [0, 1, top - 1, top], chooseInteger (0, 9), chooseInteger (top - 9, top), chooseInteger (0, top)])

-- | Fingerprints of a run, coded, then decoded, come back each once, in
-- order: random ones, dense ones whose gaps are all small, and ones in a
-- part of the range.
roundTrip :: Width -> Spec
roundTrip w =
  prop ("comes back whole at " <> show (widthBits w) <> " bits") $
    forAll runOf $ \(partBits, values) ->
      let fingerprints = BS.concat (map (bytesOfValue bytes) (sort values))
          decoded = do
            coded <- encodeRun w partBits fingerprints
            let blockAt i = BS.take blockBytes (BS.drop (i * blockBytes) coded.blocks)
                firstAt i = BS.take bytes (BS.drop (i * bytes) coded.firsts)
            BS.concat <$> traverse (\i -> decodeBlock w (firstAt i) (blockAt i)) [0 .. BS.length coded.blocks `div` blockBytes - 1]
       in decoded === Right (BS.concat (map (bytesOfValue bytes) (nub (sort values))))
  where
    bytes = widthBytes w
    bits = widthBits w
    runOf :: Gen (Int, [Integer])
    runOf = do
      partBits <- elements [0, 8, bits - 20]
      let range = 1 `shiftL` (bits - partBits) :: Integer
      -- Spreads of gaps: all the range, gaps below 2^12, and gaps of 0 or 1
      spread <- elements [range, 4096, 2]
      count <- oneof [chooseInt (0, 40), chooseInt (2000, 6000)]
      start <- chooseInteger (0, range - 1)
      gaps <- vectorOf count (chooseInteger (0, spread - 1))
      let values = takeWhile (< range) (scanl (+) start gaps)
      extra <- listOf (chooseInteger (0, range - 1))
      pure (partBits, values <> take 5 extra)
