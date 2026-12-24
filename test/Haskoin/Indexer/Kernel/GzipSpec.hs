{-# LANGUAGE OverloadedStrings #-}

-- | The gzip kernel, read back by zlib: a body of any kind and length
-- comes back as it was, in one member, with the same bytes however it is
-- cut. The kernel's own check in C, @cbits\/check\/gzip_check.c@, reads
-- many more bodies back under the sanitizers of the compiler.
module Haskoin.Indexer.Kernel.GzipSpec (spec) where

import Codec.Compression.GZip qualified as GZip
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as L
import Data.IORef (modifyIORef', newIORef, readIORef)
import Haskoin.Indexer.Kernel.Gzip
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (arbitrary, chooseInt, elements, forAll, ioProperty, oneof, vectorOf, (===))

spec :: Spec
spec = describe "gzipped" $ do
  it "gives an empty body back" $
    (GZip.decompress <$> compress []) `shouldReturn` ""
  it "ends with the CRC-32 of the body, cbf43926 for 123456789, and its length, 9, the lowest byte first" $
    (L.takeEnd 8 <$> compress ["123456789"]) `shouldReturn` L.pack [0x26, 0x39, 0xf4, 0xcb, 9, 0, 0, 0]
  it "makes 1,000,000 digits of hex without repeats, 4 bits each, at most 2 % longer than 500,000 bytes" $ do
    -- 500,000 × 1.02 = 510,000
    made <- compress [hexDigits 1000000]
    L.length made `shouldSatisfy` (<= 510000)
  it "adds at most 64 bytes for each 65,535 to bytes that do not compress" $ do
    -- 200,000 bytes are 4 blocks: 200,000 + 4 × 64 = 200,256
    made <- compress [noise 200000]
    (L.length made <= 200256, GZip.decompress made == L.fromStrict (noise 200000)) `shouldBe` (True, True)
  prop "gives back pieces of any kind and length, joined" $
    forAll pieces $ \body -> ioProperty $ do
      made <- compress body
      pure (GZip.decompress made === L.fromChunks body)
  prop "makes the same bytes of a body whole and in pieces" $
    forAll pieces $ \body -> ioProperty $
      (===) <$> compress body <*> compress [BS.concat body]
  where
    -- Up to 5 pieces of up to 40,000 bytes: some bodies take several
    -- blocks of 65,535 bytes. A piece is bytes of chance or few letters,
    -- repeated to its length
    pieces = chooseInt (0, 5) >>= \n -> vectorOf n $ do
      size <- chooseInt (0, 40000)
      unit <- chooseInt (1, 300) >>= \k -> oneof [vectorOf k arbitrary, vectorOf k (elements [97, 98, 99])]
      pure (BS.take size (BS.concat (replicate (size `div` length unit + 1) (BS.pack unit))))

-- | The body compressed by a new encoder.
compress :: [ByteString] -> IO L.ByteString
compress body = do
  encoder <- newEncoder
  made <- newIORef []
  gzipped encoder (\block -> modifyIORef' made (block :)) body
  L.fromChunks . reverse <$> readIORef made

-- | So many bytes with no order: the high bytes of a linear congruential
-- generator.
noise :: Int -> ByteString
noise size = fst (BS.unfoldrN size next 1)
  where
    next x = Just (fromIntegral (x `div` 65536), (x * 1103515245 + 12345) `mod` 2147483648 :: Int)

-- | So many digits of hex with no order.
hexDigits :: Int -> ByteString
hexDigits size = BS.map (\byte -> BS.index "0123456789abcdef" (fromIntegral byte `mod` 16)) (noise size)
