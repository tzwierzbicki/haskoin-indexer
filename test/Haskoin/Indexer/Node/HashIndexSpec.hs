{-# LANGUAGE OverloadedStrings #-}

-- | The index of hashes, on a few made-up hashes.
module Haskoin.Indexer.Node.HashIndexSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Haskoin.Indexer.Node.HashIndex
import Test.Hspec

spec :: Spec
spec = do
  describe "firstRow" $ do
    it "finds each of three hashes at its row" $ do
      let index = indexHashes (hash 0xaa <> hash 0xbb <> hash 0xcc)
      map (firstRow index) [hash 0xaa, hash 0xbb, hash 0xcc] `shouldBe` [Just 0, Just 1, Just 2]
    it "finds no row for a hash that is not there" $
      firstRow (indexHashes (hash 0xaa <> hash 0xbb)) (hash 0xcc) `shouldBe` Nothing
    it "finds no row when there is no hash at all" $
      firstRow (indexHashes "") (hash 0xaa) `shouldBe` Nothing
    it "finds a hash that is there twice at its first row" $
      firstRow (indexHashes (hash 0xaa <> hash 0xbb <> hash 0xaa)) (hash 0xaa) `shouldBe` Just 0
    it "tells apart three hashes with the same first 8 bytes, and finds no row for a fourth" $ do
      -- Eight bytes ff, then 24 bytes that differ
      let sameStart byte = BS.replicate 8 0xff <> BS.replicate 24 byte
          index = indexHashes (sameStart 1 <> sameStart 2 <> sameStart 3)
      map (firstRow index . sameStart) [1, 2, 3, 4] `shouldBe` [Just 0, Just 1, Just 2, Nothing]
    it "finds each of 1,000 hashes at its row" $ do
      -- Hash k: the two bytes of k, then 30 zero bytes
      let numbered :: Int -> ByteString
          numbered k = BS.pack [fromIntegral (k `div` 256), fromIntegral (k `mod` 256)] <> BS.replicate 30 0
          index = indexHashes (BS.concat (map numbered [0 .. 999]))
      map (firstRow index . numbered) [0 .. 999] `shouldBe` map Just [0 .. 999]
    it "does not take the 31 bytes after the last whole hash for a hash" $
      firstRow (indexHashes (hash 0xaa <> BS.replicate 31 0xbb)) (hash 0xbb) `shouldBe` Nothing

  describe "hashAt" $
    it "gives the 32 bytes of the hash of a row" $
      hashAt (indexHashes (hash 0xaa <> hash 0xbb <> hash 0xcc)) 1 `shouldBe` hash 0xbb

-- | A made-up hash: 32 times this byte.
hash :: Word -> ByteString
hash = BS.replicate 32 . fromIntegral
