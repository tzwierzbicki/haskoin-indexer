{-# LANGUAGE OverloadedStrings #-}

-- | The checksum of BIP 380, on its test vectors and on a checksum that
-- Bitcoin Core 32.1 gives (@getdescriptorinfo@ on a scratch node).
module Haskoin.Indexer.Wallet.Descriptor.ChecksumSpec (spec) where

import Data.Text qualified as Text
import Haskoin.Indexer.Wallet.Descriptor.Checksum (checksum)
import Haskoin.Indexer.Wallet.TestKeys (testWpkhKey)
import Test.Hspec

spec :: Spec
spec = describe "checksum" $ do
  it "gives the checksum of the valid test vector of BIP 380" $
    checksum "raw(deadbeef)" `shouldBe` Just "89f8spxm"
  it "gives the checksum that Bitcoin Core gives a descriptor of an account" $
    checksum ("wpkh([0d434833/84h/1h/0h]" <> testWpkhKey <> "/<0;1>/*)") `shouldBe` Just "qvvkys3v"
  it "gives no checksum to a text with a character that BIP 380 does not know, as its test vector raw(Ü)" $
    checksum "raw(Ü)" `shouldBe` Nothing
  it "gives no checksum to a text with a character past the 7 bits of ASCII" $
    checksum (Text.pack "pkh(\128)") `shouldBe` Nothing
