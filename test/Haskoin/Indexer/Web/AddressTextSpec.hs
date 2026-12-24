{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The addresses that a request names: which texts are one, and the text
-- of each in the answer, by the examples of BIP 173 and BIP 350, and by
-- haskoin-core on any address of any network, in its own form and in
-- others.
module Haskoin.Indexer.Web.AddressTextSpec (spec) where

import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Address (Address, addrToText, textToAddr)
import Haskoin.Indexer.Web.AddressText (Named (..), readNamed)
import Haskoin.Network.Constants (KnownNetwork, SomeNetwork (..), allNets, bch, btc, btcTest4)
import Haskoin.Network.Data (Network)
import Haskoin.Util.Arbitrary.Address (arbitraryAddress)
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck (Gen, Property, chooseInt, elements, forAll, oneof, (===))

spec :: Spec
spec = describe "readNamed" $ do
  it "keeps the text of a SegWit address in small letters" $
    textIn btc "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4" `shouldBe` Just "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4"
  it "names a SegWit address in capitals by its text in small letters" $
    textIn btc "BC1QW508D6QEJXTDG4Y5R3ZARVARY0C5XW7KV8F3T4" `shouldBe` Just "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4"
  it "reads an address of version 1, in Bech32m" $
    textIn btc "bc1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqzk5jj0" `shouldBe` Just "bc1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqzk5jj0"
  it "refuses an address of version 1 with the checksum of Bech32" $
    textIn btc "bc1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqh2y7hd" `shouldBe` Nothing
  it "refuses an address of another network" $
    textIn btcTest4 "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4" `shouldBe` Nothing
  it "refuses a program of 16 bytes with version 0" $
    textIn btc "BC1QR508D6QEJXTDG4Y5R3ZARVARYV98GJ9P" `shouldBe` Nothing
  it "names an address of Bitcoin Cash in Base58 by its CashAddr" $
    textIn bch "1BpEi6DfDAUFd7GtittLSdBeYJvcoaVggu" `shouldBe` Just "bitcoincash:qpm2qsznhks23z7629mms6s4cwef74vcwvy22gdx6a"
  it "names an address of Bitcoin Cash without its prefix by its text with the prefix" $
    textIn bch "qpm2qsznhks23z7629mms6s4cwef74vcwvy22gdx6a" `shouldBe` Just "bitcoincash:qpm2qsznhks23z7629mms6s4cwef74vcwvy22gdx6a"
  modifyMaxSuccess (const 3000) . prop "reads what haskoin-core reads, and names it as haskoin-core writes it, for any address in any form, whole or with a character changed" $
    forAll (elements allNets) $ \(SomeNetwork network) -> asCore network
  where
    textIn :: (KnownNetwork n) => Network n -> Text -> Maybe Text
    textIn network asked = (.text) <$> readNamed network asked

-- | That a text made of an address of a network names the address that
-- haskoin-core reads, with the text that it writes.
asCore :: (KnownNetwork n) => Network n -> Property
asCore network =
  forAll (addressIn network >>= textLike . addrToText) $ \asked ->
    readNamed network asked === (named <$> textToAddr asked)
  where
    named address = Named {address, text = addrToText address}

addressIn :: Network n -> (KnownNetwork n) => Gen (Address n)
addressIn _ = arbitraryAddress

-- | The text of an address, or one close to it: in capitals, without its
-- prefix, cut short, or with a character changed.
textLike :: Text -> Gen Text
textLike text = oneof [pure text, pure (T.toUpper text), pure (T.takeWhileEnd (/= ':') text), T.dropEnd <$> chooseInt (1, 8) <*> pure text, changed]
  where
    changed = do
      at <- chooseInt (0, T.length text - 1)
      other <- elements "qpzry9x8gf2tvdw0s3jn54khce6mua7l1bioQP:é "
      pure (T.take at text <> T.singleton other <> T.drop (at + 1) text)
