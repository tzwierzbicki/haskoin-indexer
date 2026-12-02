{-# LANGUAGE OverloadedStrings #-}

-- | The reads and the writes of the steps of the first build: files
-- that are whole or not there, and flat files that are read and written
-- at a place.
module Haskoin.Indexer.Build.DriveSpec (spec) where

import Control.Exception (bracket, try)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Either (isLeft)
import Data.Word (Word8)
import Foreign.Marshal.Alloc (free)
import Foreign.Marshal.Array (allocaArray, peekArray)
import Foreign.Ptr (castPtr, ptrToWordPtr)
import Haskoin.Indexer.Build.Drive
import Haskoin.Indexer.RegtestData (withFolderOf)
import System.Directory (doesFileExist, listDirectory)
import System.FilePath ((</>))
import System.IO.Error (ioeGetErrorString, ioeGetFileName, isDoesNotExistError)
import System.Posix.IO (OpenMode (ReadOnly, WriteOnly), closeFd, defaultFileFlags, openFd)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck (choose, forAll, listOf)

spec :: Spec
spec = do
  describe "writeDurablyWith" $ do
    it "leaves the file with the bytes that the action wrote, and no other file" $
      withFolderOf [] $ \out -> do
        writeDurablyWith (out </> "table") (\file -> BS.hPut file "one" >> BS.hPut file "two")
        BS.readFile (out </> "table") `shouldReturn` "onetwo"
        listDirectory out `shouldReturn` ["table"]
    it "leaves the file that was there, and no other file, when the action fails" $
      withFolderOf [] $ \out -> do
        BS.writeFile (out </> "table") "before"
        failed <- try (writeDurablyWith (out </> "table") (\file -> BS.hPut file "half" >> ioError (userError "stop"))) :: IO (Either IOError ())
        failed `shouldBe` Left (userError "stop")
        BS.readFile (out </> "table") `shouldReturn` "before"
        listDirectory out `shouldReturn` ["table"]

    it "gives what the action gives" $
      withFolderOf [] $ \out ->
        writeDurablyWith (out </> "table") (\file -> BS.hPut file "one" >> pure (3 :: Int)) `shouldReturn` 3

  describe "readDecoded" $ do
    it "gives what the decoder gives for the bytes of the file" $
      withFolderOf [] $ \out -> do
        BS.writeFile (out </> "marker") "abc"
        readDecoded (Right . BS.length) (out </> "marker") `shouldReturn` Just 3
    it "gives nothing for a file that the decoder refuses" $
      withFolderOf [] $ \out -> do
        BS.writeFile (out </> "marker") "abc"
        readDecoded (const (Left "not a marker") :: BS.ByteString -> Either String Int) (out </> "marker") `shouldReturn` Nothing
    it "gives nothing for a file that is not there" $
      withFolderOf [] $ \out ->
        readDecoded (Right . BS.length) (out </> "marker") `shouldReturn` Nothing

  describe "removeIfThere" $ do
    it "removes a file" $
      withFolderOf [] $ \out -> do
        BS.writeFile (out </> "marker") "x"
        removeIfThere (out </> "marker")
        doesFileExist (out </> "marker") `shouldReturn` False
    it "does nothing for a file that is not there" $
      withFolderOf [] $ \out ->
        removeIfThere (out </> "marker") `shouldReturn` ()

  describe "createFlat" $ do
    it "creates a file of the size that is asked, which reads as zeros" $
      withFolderOf [] $ \out -> do
        createFlat (out </> "flat") 5
        BS.readFile (out </> "flat") `shouldReturn` BS.replicate 5 0
    it "does not write over a file that is there" $
      withFolderOf [] $ \out -> do
        BS.writeFile (out </> "flat") "there"
        failed <- try (createFlat (out </> "flat") 5) :: IO (Either IOError ())
        failed `shouldSatisfy` isLeft
        BS.readFile (out </> "flat") `shouldReturn` "there"

  describe "writeAt" $
    it "writes bytes at their place of a flat file, and leaves the other bytes" $
      withFolderOf [] $ \out -> do
        BS.writeFile (out </> "flat") "0123456789"
        bracket (openFd (out </> "flat") WriteOnly defaultFileFlags) closeFd $ \descriptor ->
          unsafeUseAsCStringLen "abc" (\(bytes, size) -> writeAt (out </> "flat") descriptor 4 (castPtr bytes) size)
        BS.readFile (out </> "flat") `shouldReturn` "0123abc789"

  describe "pageRanges" $ do
    it "puts places less than a page of 4 kB apart in one range" $
      -- the last place ends at 4000 + 4 = 4004
      pageRanges 4 [0, 100, 4000] `shouldBe` [(0, 4004)]
    it "starts a range at a place a whole page after the end of the range before" $
      -- 4100 - 4 = 4096 bytes lie between the first place and the second
      pageRanges 4 [0, 4100] `shouldBe` [(0, 4), (4100, 4)]
    it "starts a range at a place before the start of the range before" $
      pageRanges 4 [8192, 0] `shouldBe` [(8192, 4), (0, 4)]
    it "gives no range for no place" $
      pageRanges 4 [] `shouldBe` []
    prop "covers each place whole, whatever their order" $
      forAll ((,) <$> choose (1, 16) <*> listOf (choose (0, 20000))) $ \(size, places) ->
        let ranges = pageRanges size places
         in all (\at -> any (\(first, count) -> first <= at && at + size <= first + count) ranges) places

  describe "readAt" $ do
    it "reads the bytes at a place of a file" $
      withFolderOf [] $ \out -> do
        BS.writeFile (out </> "flat") "0123456789"
        readBytes (out </> "flat") 4 3 `shouldReturn` Right [0x34, 0x35, 0x36]
    it "says where a file of 10 bytes ends when 4 bytes are asked at byte 8" $
      withFolderOf [] $ \out -> do
        BS.writeFile (out </> "flat") "0123456789"
        read' <- readBytes (out </> "flat") 8 4
        read' `shouldBe` Left (out </> "flat" <> ": the file ends at byte 10, before the 4 bytes that were to be read at byte 8")

  describe "readFileStart" $ do
    it "reads the whole of a file of 10 bytes when 4,096 are asked" $
      withFolderOf [] $ \out -> do
        BS.writeFile (out </> "blocks") "0123456789"
        readStartOf (out </> "blocks") 4096 `shouldReturn` (10, "0123456789")
    it "reads the first 4 bytes of a file of 10 bytes when 4 are asked" $
      withFolderOf [] $ \out -> do
        BS.writeFile (out </> "blocks") "0123456789"
        readStartOf (out </> "blocks") 4 `shouldReturn` (4, "0123")
    it "reads a file of 5,000 bytes whole, more than one unit of 4,096" $
      withFolderOf [] $ \out -> do
        let bytes = BS.pack (take 5000 (cycle [0 .. 250]))
        BS.writeFile (out </> "blocks") bytes
        readStartOf (out </> "blocks") 5000 `shouldReturn` (5000, bytes)
    it "fails with the path of a file that is not there" $
      withFolderOf [] $ \out -> do
        failed <- try (readStartOf (out </> "blocks") 10)
        either (\e -> (isDoesNotExistError e, ioeGetFileName e)) (const (False, Nothing)) failed
          `shouldBe` (True, Just (out </> "blocks"))

  describe "mallocForReads" $
    it "gives memory at a multiple of 4,096 bytes" $
      bracket (mallocForReads 10) free (\memory -> pure (ptrToWordPtr memory `mod` 4096)) `shouldReturn` 0
  where
    -- The count of bytes that 'readFileStart' read, and these bytes
    readStartOf :: FilePath -> Int -> IO (Int, BS.ByteString)
    readStartOf path size =
      bracket (mallocForReads size) free $ \memory -> do
        got <- readFileStart path memory size
        (got,) . BS.pack <$> peekArray got memory

    -- The bytes of a file at a place, or the message of the failure
    readBytes :: FilePath -> Int -> Int -> IO (Either String [Word8])
    readBytes path at size =
      fmap (either (Left . ioeGetErrorString) Right) . try . bracket (openFd path ReadOnly defaultFileFlags) closeFd $ \descriptor ->
        allocaArray size (\memory -> readAt path descriptor at memory size >> peekArray size memory)
