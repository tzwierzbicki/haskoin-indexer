{-# LANGUAGE OverloadedStrings #-}

-- | Bytes in hex: examples, and the hex of bytestring on bytes that take
-- one buffer of a builder, several, or a part of one.
module Haskoin.Indexer.Kernel.BytesHexSpec (spec) where

import Data.ByteString qualified as B
import Data.ByteString.Builder (byteString, byteStringHex, toLazyByteString)
import Haskoin.Indexer.Kernel.BytesHex (bytesHex, hexOf)
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck (chooseInt, forAll, (===))

spec :: Spec
spec = describe "bytesHex" $ do
  it "writes each byte in two small letters or digits, the high half first" $
    toLazyByteString (bytesHex (B.pack [0x00, 0x09, 0x0a, 0x9f, 0xa0, 0xff])) `shouldBe` "00090a9fa0ff"
  it "writes nothing for no byte" $
    toLazyByteString (bytesHex "") `shouldBe` ""
  it "gives the same letters as bytes of their own" $ do
    hexOf (B.pack [0x00, 0x09, 0x0a, 0x9f, 0xa0, 0xff]) `shouldBe` "00090a9fa0ff"
    hexOf "" `shouldBe` ""
  modifyMaxSuccess (const 300) . prop "gives the hex of bytestring, after other bytes and across the buffers of a builder" $
    forAll ((,) <$> chooseInt (0, 5000) <*> chooseInt (0, 100000)) $ \(earlier, size) ->
      -- Bytes of all values, from a small generator
      let (bytes, _) = B.unfoldrN size (\x -> Just (fromIntegral (x `div` 65536), (x * 1103515245 + 12345) `mod` 2147483648)) size
          written hex = toLazyByteString (byteString (B.replicate earlier 0x2e) <> hex bytes)
       in written bytesHex === written byteStringHex
