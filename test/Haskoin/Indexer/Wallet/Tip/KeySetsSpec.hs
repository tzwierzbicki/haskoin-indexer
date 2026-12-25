{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Haskoin.Indexer.Wallet.Tip.KeySetsSpec (spec) where

import Control.Exception (bracket)
import Data.ByteString qualified as BS
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.OpenedFiles (filesOpenIn)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Wallet.MadeChain
import Haskoin.Indexer.Wallet.Tip.KeySets
import System.Directory (createDirectory, listDirectory, removeDirectory)
import Test.Hspec

spec :: Spec
spec = do
  describe "sortedKeySets" $ do
    -- The coinbase of height 1 pays w0; its second transaction spends
    -- the coinbase of height 0, which paid x0, and pays w0 and w1
    it "gives the keys of the outputs of a block sorted, each once: w0, then w1" $
      -- The first 12 bytes of the SHA-256 of the script of w0, then w1
      (sortedKeySets paysW0Twice).outputs `shouldBe` hex "2430a02ccf0ba3b02a9dfe73" <> hex "3b3a35ea5fe4a99e95f11d5f"
    it "gives the keys of the outputs that a block spends: x0" $
      (sortedKeySets paysW0Twice).spent `shouldBe` hex "44b5845034ed5c6d8f113637"
    it "leaves out an output with no address" $
      -- w0 by the coinbase, then w1; the output of OP_RETURN has no key
      (sortedKeySets paysNoAddress).outputs `shouldBe` hex "2430a02ccf0ba3b02a9dfe73" <> hex "3b3a35ea5fe4a99e95f11d5f"

  describe "mappedKeySets" $ do
    it "reads back from the drive the keys of the outputs, then those of the spent outputs" $ withRoom $ \_ room ->
      mappedKeySets room (sortedKeySets paysW0Twice)
        `shouldReturn` (hex "2430a02ccf0ba3b02a9dfe73" <> hex "3b3a35ea5fe4a99e95f11d5f", hex "44b5845034ed5c6d8f113637")
    it "leaves no file with a name in the folder" $ withRoom $ \folder room -> do
      _ <- mappedKeySets room (sortedKeySets paysW0Twice)
      listDirectory folder `shouldReturn` []

  describe "uniqueKeys" $ do
    it "leaves out a key that repeats the one before it" $
      uniqueKeys (BS.concat [a, a, b, b, b, c]) `shouldBe` BS.concat [a, b, c]
    it "gives no key for no keys" $
      uniqueKeys "" `shouldBe` ""

  describe "mappedBytes" $ do
    it "reads back the pieces one after the other" $ withRoom $ \_ room ->
      mappedBytes room ["abc", "", "de"] `shouldReturn` "abcde"
    it "gives no bytes, and makes no file, for no pieces" $ withRoom $ \folder room -> do
      mappedBytes room [] `shouldReturn` ""
      filesOpenIn folder `shouldReturn` []
    it "keeps the bytes of a block as they were when it writes those of the next" $ withRoom $ \_ room -> do
      first <- mappedBytes room ["the first block"]
      second <- mappedBytes room ["the second"]
      (first, second) `shouldBe` ("the first block", "the second")
    it "holds one file open for the bytes of three blocks" $ withRoom $ \folder room -> do
      mapM_ (mappedBytes room . pure) ["first", "second", "third"]
      length <$> filesOpenIn folder `shouldReturn` 1
    it "reads back bytes larger than a shared file, and the bytes before and after them" $ withRoom $ \folder room -> do
      earlier <- mappedBytes room ["earlier"]
      -- One byte more than the 16 MiB of a shared file
      large <- mappedBytes room [BS.replicate 16777217 7]
      later <- mappedBytes room ["later"]
      (earlier, BS.length large, BS.all (== 7) large, later) `shouldBe` ("earlier", 16777217, True, "later")
      -- The file that has no room left is closed
      length <$> filesOpenIn folder `shouldReturn` 1
    it "throws when it cannot make a file, and writes the bytes whole once it can" $ withRoom $ \folder room -> do
      removeDirectory folder
      mappedBytes room ["lost"] `shouldThrow` anyIOException
      createDirectory folder
      mappedBytes room ["kept"] `shouldReturn` "kept"

  describe "closeKeySetRoom" $
    it "leaves no file open, and the bytes given before readable" $
      withRoom $ \folder room -> do
        kept <- mappedBytes room ["kept"]
        closeKeySetRoom room
        filesOpenIn folder `shouldReturn` []
        kept `shouldBe` "kept"
  where
    a = BS.replicate 12 1
    b = BS.replicate 12 2
    c = BS.replicate 12 3

-- | An action with an empty folder, and a room for key sets in it.
withRoom :: (FilePath -> KeySetRoom -> IO a) -> IO a
withRoom action = withFolderOf [] $ \folder -> bracket (newKeySetRoom folder) closeKeySetRoom (action folder)
