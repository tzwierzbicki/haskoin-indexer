{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The bucket files of step 2, written and read back: the records of
-- several buffers, a file that is read by parts, and a file that is not
-- what its marker says.
module Haskoin.Indexer.Build.BucketRecordsSpec (spec) where

import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (toLazyByteString, word32BE, word64BE)
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Vector.Unboxed qualified as VU
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Ptr (castPtr)
import Haskoin.Indexer.Build.BucketRecords
import Haskoin.Indexer.Build.ScanFiles (RecordKind (..), ScanFolders (..), bucketFile)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Test.Hspec

spec :: Spec
spec = do
  describe "a bucket file" $ do
    it "gives back the records of its buffers, one buffer after the other, and its writer counts them" $
      written [(1, numbered 1 3), (0, numbered 4 4), (1, numbered 5 9)] $ \folders counts _ -> do
        counts `shouldBe` [1, 8]
        readBack folders 1 (65536, 8) `shouldReturn` Right (numbered 1 3 <> numbered 5 9)
        readBack folders 0 (65536, 1) `shouldReturn` Right (numbered 4 4)
    it "of a bucket with no record has no byte" $
      written [(1, numbered 1 3)] $ \folders _ sizes -> do
        take 1 sizes `shouldBe` [0]
        readBack folders 0 (65536, 0) `shouldReturn` Right ""
    it "gives back 200,000 records, which are more than one part of a file, to memory for 16,384 at a time" $
      -- 12 bytes for a record: 2.4 MB, and a part has 1.4 MB
      written [(0, numbered from (from + 9999)) | from <- [0, 10000 .. 190000]] $ \folders _ sizes -> do
        take 1 sizes `shouldSatisfy` all (> partBytes)
        readBack folders 0 (16384, 200000) `shouldReturn` Right (numbered 0 199999)
    it "holds a buffer of 20,000 records as a chunk of 16,384 and one of 3,616, so that a reader needs no more memory for larger buffers" $
      written [(0, numbered 1 20000)] $ \folders _ _ -> do
        file <- BS.readFile (bucketFile folders Histories 0)
        -- The count of the records is at byte 4 of a chunk, and its size
        -- at byte 0: 16,384 = 4000 and 3,616 = 0e20
        BS.take 4 (BS.drop 4 file) `shouldBe` "\x00\x40\x00\x00"
        BS.take 4 (BS.drop (littleEndian (BS.take 4 file) + 4) file) `shouldBe` "\x20\x0e\x00\x00"
        readBack folders 0 (16384, 20000) `shouldReturn` Right (numbered 1 20000)

  describe "a bucket file that is not what the marker says" $ do
    it "is refused when it has more records than the count of the marker" $
      written [(0, numbered 1 3), (0, numbered 4 5)] $ \folders _ _ -> do
        let path = bucketFile folders Histories 0
        size <- BS.length <$> BS.readFile path
        -- The second chunk has no room among 4 records. The first one has
        -- 13 + 3 × 11 + 4 = 50 bytes, for numbers in the first 4 bytes of
        -- the keys that take 1 byte, and transactions near each other
        readBack folders 0 (65536, 4) `shouldReturn` Left (path <> " is damaged at byte 50")
        size `shouldBe` 89
    it "is refused when it has fewer records than the count of the marker" $
      written [(0, numbered 1 3)] $ \folders _ _ ->
        readBack folders 0 (65536, 4) `shouldReturn` Left (bucketFile folders Histories 0 <> " holds 3 records, and the marker of the scan says 4")
    it "is refused when its last chunk is cut" $
      written [(0, numbered 1 3), (0, numbered 4 5)] $ \folders _ _ -> do
        let path = bucketFile folders Histories 0
        BS.writeFile path . BS.dropEnd 1 =<< BS.readFile path
        readBack folders 0 (65536, 5) `shouldReturn` Left (path <> " is damaged at byte 50")

-- | History records whose key starts with their number, for the numbers
-- from the first to the last, each of the transaction with its number.
numbered :: Int -> Int -> ByteString
numbered first end = BL.toStrict . toLazyByteString $ foldMap one [first .. end]
  where
    one number = word32BE (fromIntegral number) <> word64BE 0x1122334455667788 <> word32BE (fromIntegral number)

-- | Two bucket files of history records, written with these buffers, each
-- to a bucket, in this order. The action gets their counts of records and
-- of bytes.
written :: [(Int, ByteString)] -> (ScanFolders -> [Int] -> [Int] -> IO a) -> IO a
written buffers action = withFolderOf [] $ \out -> do
  let folders = ScanFolders {index = out, build = out}
  (counts, sizes) <- withBucketWriter folders Histories 2 $ \writer -> do
    let most = maximum (map (BS.length . snd) buffers)
    allocaBytes (chunkMemory most) $ \chunk ->
      forM_ buffers $ \(bucket, records) ->
        unsafeUseAsCStringLen records $ \(bytes, size) -> appendRecords writer chunk bucket (castPtr bytes) size
    writtenBuckets writer
  action folders (VU.toList counts) (VU.toList sizes)

-- | The records of a bucket file, read to memory for the first count at a
-- time, when the marker says the second count, or what is wrong.
readBack :: ScanFolders -> Int -> (Int, Int) -> IO (Either String ByteString)
readBack folders bucket (room, count) = do
  size <- BS.length <$> BS.readFile path
  parts <- newIORef []
  allocaBytes (16 * room) $ \memory -> do
    done <- readRecords Histories path size count (const (memory, room)) $ \records number -> do
      part <- BS.packCStringLen (castPtr records, 16 * number)
      modifyIORef' parts (part :)
    whole <- BS.concat . reverse <$> readIORef parts
    pure (whole <$ done)
  where
    path = bucketFile folders Histories bucket

-- | A number from its bytes, least significant byte first.
littleEndian :: ByteString -> Int
littleEndian = BS.foldr' (\byte number -> number * 256 + fromIntegral byte) 0
