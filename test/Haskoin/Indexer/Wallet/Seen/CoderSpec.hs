{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The coder of the seen set: blocks written out by hand at each width,
-- with the gaps, the parameter and the bits of each code in a comment;
-- the edges of a block; the blocks that are refused; and runs of random
-- fingerprints that come back whole.
module Haskoin.Indexer.Wallet.Seen.CoderSpec (spec) where

import Data.Bits (shiftL, shiftR)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short (toShort)
import Data.List (nub, sort)
import Data.Maybe (fromJust)
import Data.Text (Text)
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..))
import Haskoin.Indexer.Wallet.Seen.Coder
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, chooseInt, chooseInteger, elements, forAll, listOf, oneof, vectorOf, (===))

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
    mapM_ smallestAndLargest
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
    mapM_ oneFingerprint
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
    it "codes no fingerprint in no block" $
      encodeRun (width 7) 0 BS.empty `shouldBe` Right (Coded BS.empty BS.empty)
    it "refuses fingerprints that go down" $
      encodeRun (width 7) 0 (hex "0a0b0c0d0e0f10" <> hex "0a0b0c0d0e0f0f")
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

  describe "decodeBlock" $ do
    it "decodes the largest fingerprint of 96 bits after the smallest" $
      decodeBlock (width 12) (BS.replicate 12 0) (block ("00025e" <> "1f" <> "ffffffffffffffffffffff" <> "80"))
        `shouldBe` Right (BS.replicate 12 0 <> BS.replicate 12 0xff)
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
