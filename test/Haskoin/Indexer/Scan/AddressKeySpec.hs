{-# LANGUAGE OverloadedStrings #-}

-- | The address key of a script as haskoin-core decides it, on scripts
-- written out and on the outputs of the regtest node.
module Haskoin.Indexer.Scan.AddressKeySpec (spec) where

import Data.ByteString.Short (toShort)
import Haskoin.Address (Address, scriptToAddressBS)
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.RegtestAddresses (namedAs)
import Haskoin.Indexer.Scan.AddressKey
import Haskoin.Indexer.Scan.KeyCases
import Haskoin.Network.Constants (KnownNetwork, SomeNetwork (..), allNets, btc)
import Haskoin.Network.Data (Network)
import Haskoin.Util.Arbitrary.Address (arbitraryAddress)
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck (Gen, elements, forAll, (===))

spec :: Spec
spec = do
  describe "addressKey" $ keysOfExamples addressKey
  describe "keyOfAddress" $ do
    -- The first 12 bytes of the SHA-256 of the script of the address, as
    -- Python's hashlib gives them
    it "gives an address of a public key hash the key of its script 76a914...88ac" $
      keyOfAddress (namedAs btc "1BpEi6DfDAUFd7GtittLSdBeYJvcoaVggu") `shouldBe` Just (AddressKey (toShort (hex "934ca89c56a6d97fa89a0015")))
    it "gives a SegWit address the key of its script 0014..." $
      keyOfAddress (namedAs btc "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4") `shouldBe` Just (AddressKey (toShort (hex "8838f796bf4970b148779c05")))
    modifyMaxSuccess (const 1000) . prop "gives any address of any network the key of its output script, and none to an address without one" $
      forAll (elements allNets) $ \(SomeNetwork network) ->
        forAll (addressIn network) $ \address ->
          keyOfAddress address === (scriptKey <$> addressScript address)
  describe "addressScript" $
    -- The answers name the owner of an output by the address of the question
    modifyMaxSuccess (const 1000) . prop "gives an address of any network a script whose address is that address" $
      forAll (elements allNets) $ \(SomeNetwork network) ->
        forAll (addressIn network) $ \address ->
          maybe (Right address) scriptToAddressBS (addressScript address) === Right address
  where
    addressIn :: (KnownNetwork n) => Network n -> Gen (Address n)
    addressIn _ = arbitraryAddress
