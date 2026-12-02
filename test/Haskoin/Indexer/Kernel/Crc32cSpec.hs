{-# LANGUAGE OverloadedStrings #-}

-- | The CRC-32C kernel against the check value of the CRC, the examples
-- of RFC 3720 (iSCSI), and values that a computation bit by bit in
-- Python gives, with each implementation this processor runs.
module Haskoin.Indexer.Kernel.Crc32cSpec (spec) where

import Control.Exception (IOException, try)
import Control.Monad (forM_)
import Data.ByteString qualified as BS
import Haskoin.Indexer.Kernel.Crc32c
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (arbitrary, chooseInt, forAll, vectorOf, (===))

spec :: Spec
spec = do
  describe "implementations" $ do
    it "end with the portable implementation, which runs everywhere" $
      map show implementations `shouldEndWith` ["Portable"]
    it "start with the CRC32 instruction when the processor lists sse4_2" $ do
      cpuinfo <- try (readFile "/proc/cpuinfo") :: IO (Either IOException String)
      case cpuinfo of
        Right text
          | "sse4_2" `elem` words text ->
              map show implementations `shouldBe` ["Sse42", "Portable"]
        _ -> pendingWith "this processor does not list sse4_2"

  describe "crc32c" $
    it "gives e3069283 for the nine digits 123456789: the check value of CRC-32C" $
      crc32c "123456789" `shouldBe` 0xe3069283

  forM_ implementations $ \impl -> describe (show impl) $ do
    it "gives 0 for no byte" $
      crc32cWith impl "" `shouldBe` 0
    it "gives c1d04330 for the one byte a" $
      crc32cWith impl "a" `shouldBe` 0xc1d04330
    it "gives e3069283 for 123456789" $
      crc32cWith impl "123456789" `shouldBe` 0xe3069283
    it "gives 8a9136aa for 32 bytes 00: RFC 3720" $
      crc32cWith impl (BS.replicate 32 0) `shouldBe` 0x8a9136aa
    it "gives 62a8ab43 for 32 bytes ff: RFC 3720" $
      crc32cWith impl (BS.replicate 32 0xff) `shouldBe` 0x62a8ab43
    it "gives 46dd794e for the bytes 00 to 1f, in that order: RFC 3720" $
      crc32cWith impl (BS.pack [0 .. 31]) `shouldBe` 0x46dd794e
    it "gives 113fdb5c for the bytes 1f to 00, in that order: RFC 3720" $
      crc32cWith impl (BS.pack [31, 30 .. 0]) `shouldBe` 0x113fdb5c
    it "gives 1a318e30 for 1,000 bytes that count from 00 to ff and again" $
      crc32cWith impl (BS.pack (take 1000 (cycle [0 .. 255]))) `shouldBe` 0x1a318e30
    it "gives 9bf0411c for 100,000 bytes a" $
      crc32cWith impl (BS.replicate 100000 0x61) `shouldBe` 0x9bf0411c
    prop "gives what the portable implementation gives, on bytes of any length and at any offset of a buffer" $
      -- The offset moves the bytes off the alignment of 8 bytes of the
      -- buffer, as a group of undo entries starts anywhere
      forAll ((,) <$> chooseInt (0, 300) <*> chooseInt (0, 15)) $ \(size, offset) ->
        forAll (vectorOf (offset + size) arbitrary) $ \bytes ->
          let buffer = BS.drop offset (BS.pack bytes)
           in crc32cWith impl buffer === crc32cWith portable buffer
