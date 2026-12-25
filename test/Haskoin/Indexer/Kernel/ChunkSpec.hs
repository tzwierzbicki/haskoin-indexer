{-# LANGUAGE OverloadedStrings #-}

-- | The chunk kernel: on records and chunks written out in hex, by going
-- there and back on generated records, and on chunks whose bytes changed.
-- The checksums of the chunks written out are from Python.
module Haskoin.Indexer.Kernel.ChunkSpec (spec) where

import Data.Bits (complementBit)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Haskoin.Indexer.Build.ScanFiles (RecordKind (..), kinds, recordSize)
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.Kernel.Chunk
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (Gen, chooseInt, counterexample, elements, forAll, frequency, vectorOf, (===))

spec :: Spec
spec = do
  describe "a chunk" $ do
    it "holds two spend records in 51 bytes: heights less the smaller one, a spender less the one before, and an index of 255 or more after a mark" $
      -- Heights 5 and 300, output 2 of the first and output 255 of the
      -- second, spenders 1,000 and 1,001, inputs 0 and 255
      chunkOf Spends (foldMap hex ["00000005" <> "1122334455667788" <> "00000002" <> "000003e8" <> "0000", "0000012c" <> "99aabbccddeeff00" <> "000000ff" <> "000003e9" <> "00ff"])
        `shouldBe` spendChunk
    it "holds two funding records in 59 bytes: an amount without its zero bytes, and a transaction, a position and a mark that are large in full" $
      -- Transactions 70,000 and 70,003, positions 1 and 65,535. The
      -- first amount is 3,000,000,000 with mark 1, 2^51; the second one
      -- is 0 with mark 31, 31 × 2^51
      chunkOf Fundings (foldMap hex ["0a0b0c0d" <> "1011121314151617" <> "00011170" <> "00000001" <> "00080000b2d05e00", "0a0b0c0f" <> "2021222324252627" <> "00011173" <> "0000ffff" <> "00f8000000000000"])
        `shouldBe` fundingChunk
    it "holds two history records in 49 bytes: keys that are far apart, and in full a transaction below the one before" $
      -- Transactions 9 and 8
      chunkOf Histories (foldMap hex ["0a0b0c0d" <> "1011121314151617" <> "00000009", "0b0b0c0d" <> "2021222324252627" <> "00000008"])
        `shouldBe` historyChunk

  describe "decodeChunks" $ do
    it "gives back the records of a chunk of each kind that is written out" $
      [recordsOfChunks Spends 2 spendChunk, recordsOfChunks Fundings 2 fundingChunk, recordsOfChunks Histories 2 historyChunk]
        `shouldBe` [ Just (foldMap hex ["00000005" <> "1122334455667788" <> "00000002" <> "000003e8" <> "0000", "0000012c" <> "99aabbccddeeff00" <> "000000ff" <> "000003e9" <> "00ff"]),
                     Just (foldMap hex ["0a0b0c0d" <> "1011121314151617" <> "00011170" <> "00000001" <> "00080000b2d05e00", "0a0b0c0f" <> "2021222324252627" <> "00011173" <> "0000ffff" <> "00f8000000000000"]),
                     Just (foldMap hex ["0a0b0c0d" <> "1011121314151617" <> "00000009", "0b0b0c0d" <> "2021222324252627" <> "00000008"])
                   ]
    it "gives the records of two chunks, one after the other" $
      BS.length <$> recordsOfChunks Histories 4 (historyChunk <> historyChunk) `shouldBe` Just 64
    prop "gives back the records of a chunk of any records" $
      forAll someRecords $ \(kind, records) ->
        recordsOfChunks kind (BS.length records `div` recordSize kind) (chunkOf kind records) === Just records
    prop "refuses a chunk with one bit changed, whichever it is" $
      forAll someRecords $ \(kind, records) ->
        let chunk = chunkOf kind records
         in forAll (chooseInt (0, 8 * BS.length chunk - 1)) $ \bit ->
              counterexample (show bit) $
                recordsOfChunks kind (BS.length records `div` recordSize kind) (changeBit bit chunk) === Nothing
    it "gives nothing for a chunk that is cut, at any byte" $
      [size | size <- [1 .. 50], recordsOfChunks Spends 2 (BS.take size spendChunk) /= Nothing] `shouldBe` []
    it "refuses a chunk of another kind of record" $
      [recordsOfChunks Fundings 2 spendChunk, recordsOfChunks Histories 2 fundingChunk, recordsOfChunks Spends 2 historyChunk]
        `shouldBe` [Nothing, Nothing, Nothing]
  where
    -- The bytes of the chunk, the count of its records, the smallest
    -- first number, the kind (0, 1 or 2) with the bytes that the others
    -- take, the records, the CRC-32C
    spendChunk =
      foldMap hex ["33000000", "02000000", "05000000", "02", "0000" <> "1122334455667788" <> "02" <> "e803" <> "00", "2701" <> "99aabbccddeeff00" <> "ff" <> "ff000000" <> "0100" <> "ff" <> "ff00", "670a1b1d"]
    -- 0c is 4 bytes of amount and the mark 1, 1 × 8 + 4; f8 is no byte
    -- of amount and 31 × 8, for a mark that follows
    fundingChunk =
      foldMap hex ["3b000000", "02000000", "0d0c0b0a", "11", "0c" <> "00" <> "1011121314151617" <> "ffff" <> "70110100" <> "0100" <> "005ed0b2", "f8" <> "02" <> "2021222324252627" <> "0300" <> "ffff" <> "ffff0000" <> "1f00", "6f90b1d7"]
    historyChunk =
      foldMap hex ["31000000", "02000000", "0d0c0b0a", "24", "00000000" <> "1011121314151617" <> "0900", "00000001" <> "2021222324252627" <> "ffff" <> "08000000", "d87eb8ed"]

-- | The bytes with one bit changed.
changeBit :: Int -> ByteString -> ByteString
changeBit bit bytes = BS.take at bytes <> BS.singleton (complementBit (BS.index bytes at) (bit `mod` 8)) <> BS.drop (at + 1) bytes
  where
    at = bit `div` 8

-- | From 1 to 20 records of a kind, whose bytes are often 0 or ff: so
-- numbers that are near each other, that are at a limit of the layout,
-- and that are far apart.
someRecords :: Gen (RecordKind, ByteString)
someRecords = do
  kind <- elements kinds
  count <- chooseInt (1, 20)
  records <- vectorOf (count * recordSize kind) (frequency [(6, pure 0), (3, pure 0xff), (1, elements [0 .. 0xff])])
  pure (kind, BS.pack records)
