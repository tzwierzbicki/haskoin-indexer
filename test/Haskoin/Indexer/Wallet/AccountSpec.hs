{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | When two descriptors are the same account, and the accounts of the
-- descriptors of an input. The key written at another depth is the key of
-- BIP 380 with its depth byte changed (crafted by a Python script apart
-- from the indexer).
module Haskoin.Indexer.Wallet.AccountSpec (spec) where

import Data.Text (Text)
import Haskoin.Indexer.Wallet.Account
import Haskoin.Indexer.Wallet.Derive (chainScript)
import Haskoin.Indexer.Wallet.Descriptor (Branch (..), Descriptor, accountLabel)
import Haskoin.Indexer.Wallet.Descriptor.Refusal (InputRefusal (..), Refusal (..))
import Haskoin.Indexer.Wallet.TestKeys
import Haskoin.Network.Constants (btc, btcRegTest)
import Test.Hspec

spec :: Spec
spec = do
  describe "accountId" $ do
    it "gives a zpub and the wpkh descriptor of its xpub the same identity" $
      accountId (parsed btc bip84Zpub) `shouldBe` accountId (parsed btc ("wpkh(" <> bip84Xpub <> "/<0;1>/*)"))
    it "gives a vpub and the wpkh descriptor of its tpub the same identity" $
      accountId (parsed btcRegTest testWpkhVpub) `shouldBe` accountId testWpkh
    it "gives the same key the same identity through another origin, or none" $
      map (accountId . parsed btcRegTest) [wpkhOf "[0d434833/84h/1h/0h]" "/<0;1>/*", wpkhOf "[ffffffff/0h]" "/<0;1>/*", wpkhOf "" "/<0;1>/*"]
        `shouldBe` replicate 3 (accountId testWpkh)
    it "gives the same key written at another depth the same identity (crafted)" $
      accountId (parsed btc ("pkh(" <> depth3 <> "/<0;1>/*)")) `shouldBe` accountId (parsed btc ("pkh(" <> bip380Xpub <> "/<0;1>/*)"))
    it "derives the same addresses from the same key written at another depth (crafted)" $
      chainScript (chainOf Change (parsed btc ("pkh(" <> depth3 <> "/<0;1>/*)"))) 7
        `shouldBe` chainScript (chainOf Change (parsed btc ("pkh(" <> bip380Xpub <> "/<0;1>/*)"))) 7
    it "gives pkh and wpkh of the same key different identities" $
      accountId (parsed btcRegTest ("pkh(" <> testWpkhKey <> "/<0;1>/*)")) `shouldNotBe` accountId testWpkh
    it "gives wpkh and sh(wpkh) of the same key different identities" $
      accountId (parsed btcRegTest ("sh(wpkh(" <> testWpkhKey <> "/<0;1>/*))")) `shouldNotBe` accountId testWpkh
    it "gives two accounts of one seed different identities" $
      accountId (parsed btcRegTest ("pkh(" <> secondTestPkhKey <> "/<0;1>/*)")) `shouldNotBe` accountId testPkh
    it "shows an identity by its type only, never by its key" $
      show (accountId testWpkh) `shouldBe` "AccountId wpkh"
  describe "chainId" $ do
    it "gives the two chains of an account different identities" $
      chainId (chainOf Receiving testWpkh) `shouldNotBe` chainId (chainOf Change testWpkh)
    it "gives a chain the same identity in a line of both chains and in a line of its own" $
      chainId (chainOf Change (parsed btcRegTest (wpkhOf "" "/1/*"))) `shouldBe` chainId (chainOf Change testWpkh)
    it "gives the chains of pkh and wpkh of the same key different identities" $
      chainId (chainOf Receiving (parsed btcRegTest ("pkh(" <> testWpkhKey <> "/<0;1>/*)"))) `shouldNotBe` chainId (chainOf Receiving testWpkh)
  describe "accounts" $ do
    it "merges a line of each chain into one account of both chains" $
      accounts [(1, parsed btcRegTest (wpkhOf "[0d434833/84h/1h/0h]" "/0/*")), (2, parsed btcRegTest (wpkhOf "[0d434833/84h/1h/0h]" "/1/*"))]
        `shouldBe` Right [testWpkh]
    it "merges an account given twice, in two forms, into one" $
      fmap length (accounts [(1, parsed btc bip84Zpub), (2, parsed btc ("wpkh(" <> bip84Xpub <> "/<0;1>/*)"))]) `shouldBe` Right 1
    it "keeps the origin of the first form that gives one" $
      fmap
        (map accountLabel)
        (accounts [(1, parsed btc bip84Zpub), (2, parsed btc ("wpkh([73c5da0a/84h/0h/0h]" <> bip84Xpub <> "/<0;1>/*)")), (3, parsed btc ("wpkh([ffffffff/0h]" <> bip84Xpub <> "/<0;1>/*)"))])
        `shouldBe` Right ["wpkh [73c5da0a/84h/0h/0h]"]
    it "keeps the accounts in the order where each comes first" $
      fmap (map accountLabel) (accounts [(1, testWpkh), (2, testPkh), (3, parsed btcRegTest testWpkhVpub)])
        `shouldBe` Right ["wpkh [0d434833/84h/1h/0h]", "pkh [0d434833/44h/1h/0h]"]
    it "keeps pkh and wpkh of the same key as two accounts" $
      fmap length (accounts [(1, parsed btcRegTest ("pkh(" <> testWpkhKey <> "/<0;1>/*)")), (2, testWpkh)]) `shouldBe` Right 2
    it "refuses an account of which the input gives the receiving chain only, on its line" $
      accounts [(1, testPkh), (4, parsed btcRegTest (wpkhOf "" "/0/*"))] `shouldBe` Left [OnLine 4 (OneChain 0)]
    it "refuses an account of which the input gives the change chain only, on its line" $
      accounts [(7, parsed btcRegTest (wpkhOf "" "/1/*"))] `shouldBe` Left [OnLine 7 (OneChain 1)]
    it "gives no account for no descriptor" $
      accounts [] `shouldBe` Right []

-- | The first wpkh and pkh accounts of the test networks of the wallet of
-- hw.
testWpkh, testPkh :: Descriptor
testWpkh = parsed btcRegTest (wpkhOf "[0d434833/84h/1h/0h]" "/<0;1>/*")
testPkh = parsed btcRegTest ("pkh([0d434833/44h/1h/0h]" <> testPkhKey <> "/<0;1>/*)")

-- | The descriptor of the key of the first wpkh account of the test
-- networks, with an origin and a path.
wpkhOf :: Text -> Text -> Text
wpkhOf origin path = "wpkh(" <> origin <> testWpkhKey <> path <> ")"

-- | The key of BIP 380 written at depth 3 instead of 4 (crafted).
depth3 :: Text
depth3 = "xpub6CY2xt3vG5BhUS7krcphJprmHCh3jHYB1A8bxtJocU8NyQttKUCLp5izorV1wdXbp7XSSEcaFiKzUroEAL5tD1de8iAUeHP76byTWZu79SD"
