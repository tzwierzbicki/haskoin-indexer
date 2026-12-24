{-# LANGUAGE OverloadedStrings #-}

-- | The hex kernel: hashes in hex as a node prints them. The check
-- @cbits\/check\/hex_check.c@ compares its implementations with each other
-- and with printf.
module Haskoin.Indexer.Kernel.HexSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString.Internal (create)
import Data.ByteString.Short (toShort)
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.Kernel.Hex
import Test.Hspec

spec :: Spec
spec = do
  it "writes a hash between quotes, its last byte first" $
    create 66 (\place -> () <$ pokeHashHex (toShort genesis) place)
      `shouldReturn` "\"000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f\""
  it "writes the hashes of a list with a comma between two of them: 133 bytes for two" $ do
    -- 2 × 66 + 1
    hashesHexSize 2 `shouldBe` 133
    create 133 (\place -> () <$ pokeHashesHex (genesis <> second) place)
      `shouldReturn` "\"000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f\",\"00000000839a8e6886ab5951d76f411475428afc90947ee320161bbf18eb6048\""
  it "writes nothing for no hash" $
    hashesHexSize 0 `shouldBe` 0
  where
    -- The hashes of blocks 0 and 1 of Bitcoin, in the order of their bytes
    genesis, second :: ByteString
    genesis = hex "6fe28c0ab6f1b372c1a6a246ae63f74f931e8365e15a089c68d6190000000000"
    second = hex "4860eb18bf1b1620e37e9490fc8a427514416fd75159ab86688e9a8300000000"
