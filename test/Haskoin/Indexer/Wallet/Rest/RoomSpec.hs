{-# LANGUAGE OverloadedRecordDot #-}

-- | The memory of the blocks of a reading, used again: which use gets the
-- memory of one earlier it.
module Haskoin.Indexer.Wallet.Rest.RoomSpec (spec) where

import Data.Word (Word8)
import Foreign.ForeignPtr (ForeignPtr)
import Haskoin.Indexer.Wallet.Rest.Room
import Test.Hspec

spec :: Spec
spec = do
  describe "memoryFor" $ do
    it "gives a use that is not larger the memory of the use before it" $ do
      memory <- newMemory
      earlier <- bytes memory 1000
      bytes memory 600 `shouldReturn` earlier
    it "gives a use that does not fit larger memory, and the uses after it the same" $ do
      memory <- newMemory
      small <- bytes memory 1000
      -- More than the 65,536 bytes that a memory starts with
      large <- bytes memory 70000
      later <- bytes memory 66000
      (large == small, later) `shouldBe` (False, large)
    it "does not keep the memory of a use above 4 MiB: the next one gets that of the use before" $ do
      memory <- newMemory
      earlier <- bytes memory 1000
      -- 4 × 1,024 × 1,024 + 1
      large <- bytes memory 4194305
      later <- bytes memory 1000
      (large == earlier, later) `shouldBe` (False, earlier)

  describe "takeRoom" $ do
    it "gives the memory of a room that was given back" $ do
      rooms <- newRooms
      room <- takeRoom rooms
      earlier <- bytes room.bytes 1000
      giveRoom rooms room
      again <- takeRoom rooms
      bytes again.bytes 1000 `shouldReturn` earlier
    it "gives another memory while the room before is in use" $ do
      rooms <- newRooms
      room <- takeRoom rooms
      used <- bytes room.bytes 1000
      other <- takeRoom rooms
      given <- bytes other.bytes 1000
      (given == used) `shouldBe` False
  where
    bytes :: Memory -> Int -> IO (ForeignPtr Word8)
    bytes = memoryFor
