{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The descriptors that the indexer reads and the ones that it refuses,
-- and how it writes them back.
--
-- The checksums after @#@ are those of @getdescriptorinfo@ of Bitcoin Core
-- 32.1 on a scratch node, or of the reference code of BIP 380. The
-- refused forms marked BIP 380 or BIP 389 are test vectors of those
-- documents, put inside @pkh(...)@ where the vector is a key expression
-- alone. The keys marked crafted are the key of BIP 380 with bytes
-- changed, written by a Python script apart from the indexer: its version
-- bytes (@Zpub@, @Ltub@ of SLIP-132, @zprv@), its depth byte, or its
-- public key.
module Haskoin.Indexer.Wallet.DescriptorSpec (spec) where

import Control.Monad (forM_)
import Data.Text (Text)
import Data.Text qualified as Text
import Haskoin.Indexer.Wallet.Descriptor
import Haskoin.Indexer.Wallet.Descriptor.Refusal (Refusal (..))
import Haskoin.Indexer.Wallet.TestKeys
import Haskoin.Network.Constants (bch, bchRegTest, btc, btcRegTest, btcTest4)
import Haskoin.Network.Data (Network)
import Test.Hspec

spec :: Spec
spec = do
  describe "parseDescriptor" $ do
    accepted
    forM_ refused $ \(what, network, line, refusal) ->
      it ("refuses " <> what) $
        parseDescriptor network line `shouldBe` Left refusal
  describe "descriptorText" written
  describe "show" shown

-- | The first wpkh account of the test networks of the wallet of hw, as
-- Bitcoin Core writes it.
wpkhLine :: Text
wpkhLine = "wpkh([0d434833/84h/1h/0h]" <> testWpkhKey <> "/<0;1>/*)#qvvkys3v"

accepted :: Spec
accepted = do
  it "reads the type and the origin of a descriptor" $
    accountLabel (parsed btcRegTest wpkhLine) `shouldBe` "wpkh [0d434833/84h/1h/0h]"
  it "reads /<0;1>/* as both chains, receiving before change" $
    map (.branch) (parsed btcRegTest wpkhLine).chains `shouldBe` [Receiving, Change]
  it "reads /0/* as the receiving chain alone" $
    map (.branch) (parsed btcRegTest ("wpkh([0d434833/84h/1h/0h]" <> testWpkhKey <> "/0/*)#9z3pkqsu")).chains `shouldBe` [Receiving]
  it "reads /1/* as the change chain alone" $
    map (.branch) (parsed btcRegTest ("wpkh([0d434833/84h/1h/0h]" <> testWpkhKey <> "/1/*)#5k5qt4qy")).chains `shouldBe` [Change]
  it "reads ' in the origin as h" $
    parsed btcRegTest ("wpkh([0d434833/84'/1'/0']" <> testWpkhKey <> "/<0;1>/*)") `shouldBe` parsed btcRegTest wpkhLine
  it "reads a descriptor without its checksum as with it" $
    parsed btcRegTest ("wpkh([0d434833/84h/1h/0h]" <> testWpkhKey <> "/<0;1>/*)") `shouldBe` parsed btcRegTest wpkhLine
  it "reads a fingerprint in capitals as in small letters" $
    accountLabel (parsed btcRegTest ("wpkh([0D434833/84h/1h/0h]" <> testWpkhKey <> "/<0;1>/*)")) `shouldBe` "wpkh [0d434833/84h/1h/0h]"
  it "reads a descriptor without origin" $
    accountLabel (parsed btcRegTest ("wpkh(" <> testWpkhKey <> "/<0;1>/*)")) `shouldBe` "wpkh"
  it "takes the last hardened step of BIP 32, 2147483647h, in the origin" $
    accountLabel (parsed btc ("pkh([deadbeef/2147483647h/0]" <> bip380Xpub <> "/<0;1>/*)")) `shouldBe` "pkh [deadbeef/2147483647h/0]"
  it "reads pkh(...) as an account of pkh" $
    (parsed btcRegTest ("pkh([0d434833/44h/1h/0h]" <> testPkhKey <> "/<0;1>/*)#qk4k5905")).script `shouldBe` Pkh
  it "reads sh(wpkh(...)) as an account of sh(wpkh)" $
    (parsed btcRegTest ("sh(wpkh(" <> bip49Tpub <> "/<0;1>/*))#cr3yc9ng")).script `shouldBe` ShWpkh
  it "reads pkh(...) on Bitcoin Cash" $
    accountLabel (parsed bch ("pkh([0d434833/44h/145h/0h]" <> cashPkhKey <> "/<0;1>/*)#26tt6n7t")) `shouldBe` "pkh [0d434833/44h/145h/0h]"
  it "reads a zpub alone as both chains of an account of wpkh" $
    let descriptor = parsed btc bip84Zpub
     in (descriptor.script, map (.branch) descriptor.chains) `shouldBe` (Wpkh, [Receiving, Change])
  it "reads a ypub alone as an account of sh(wpkh)" $
    (parsed btc slip132Ypub).script `shouldBe` ShWpkh
  it "reads a vpub alone as an account of wpkh on a test network" $
    (parsed btcTest4 testWpkhVpub).script `shouldBe` Wpkh
  it "reads an upub alone as an account of sh(wpkh) on a test network" $
    (parsed btcRegTest bip49Upub).script `shouldBe` ShWpkh
  it "reads the origin before a key of SLIP-132 alone" $
    accountLabel (parsed btc ("[73c5da0a/84h/0h/0h]" <> bip84Zpub <> "/1/*")) `shouldBe` "wpkh [73c5da0a/84h/0h/0h]"
  it "reads one chain after a key of SLIP-132 alone" $
    map (.branch) (parsed btc ("[73c5da0a/84h/0h/0h]" <> bip84Zpub <> "/1/*")).chains `shouldBe` [Change]
  it "reads a zpub inside wpkh(...) as the xpub of the same key" $
    parsed btc ("wpkh(" <> bip84Zpub <> "/<0;1>/*)") `shouldBe` parsed btc ("wpkh(" <> bip84Xpub <> "/<0;1>/*)")
  it "takes a key at depth 253, whose addresses are at depth 255, the deepest of BIP 32 (crafted)" $
    map (.branch) (parsed btc ("pkh(" <> depth253 <> "/<0;1>/*)")).chains `shouldBe` [Receiving, Change]

written :: Spec
written = do
  it "writes a descriptor as Bitcoin Core does, with h in the origin and its checksum" $
    descriptorText btcRegTest (parsed btcRegTest ("pkh([0d434833/44'/1'/0']" <> testPkhKey <> "/<0;1>/*)"))
      `shouldBe` ("pkh([0d434833/44h/1h/0h]" <> testPkhKey <> "/<0;1>/*)#qk4k5905")
  it "writes the change chain alone with /1/*" $
    descriptorText btcRegTest (parsed btcRegTest ("wpkh([0d434833/84h/1h/0h]" <> testWpkhKey <> "/1/*)"))
      `shouldBe` ("wpkh([0d434833/84h/1h/0h]" <> testWpkhKey <> "/1/*)#5k5qt4qy")
  it "writes sh(wpkh(...)) with both its parentheses" $
    descriptorText btcRegTest (parsed btcRegTest ("sh(wpkh(" <> bip49Tpub <> "/<0;1>/*))"))
      `shouldBe` ("sh(wpkh(" <> bip49Tpub <> "/<0;1>/*))#cr3yc9ng")
  it "writes a zpub alone as the wpkh descriptor of its xpub" $
    descriptorText btc (parsed btc bip84Zpub) `shouldBe` ("wpkh(" <> bip84Xpub <> "/<0;1>/*)#3r0wrtd9")
  it "writes a vpub alone as the wpkh descriptor of its tpub" $
    descriptorText btcRegTest (parsed btcRegTest testWpkhVpub) `shouldBe` ("wpkh(" <> testWpkhKey <> "/<0;1>/*)#2ehzq4zn")
  it "writes a ypub alone as the sh(wpkh) descriptor of its xpub" $
    descriptorText btc (parsed btc slip132Ypub)
      `shouldBe` "sh(wpkh(xpub6C6nQwHaWbSrzs5tZ1q7m5R9cPK9eYpNMFesiXsYrgc1P8bvLLAet9JfHjYXKjToD8cBRswJXXbbFpXgwsswVPAZzKMa1jUp2kVkGVUaJa7/<0;1>/*))#j62klm6f"

shown :: Spec
shown = do
  it "shows a descriptor by its type and its origin, never by its key" $
    show (parsed btcRegTest wpkhLine) `shouldBe` "Descriptor wpkh [0d434833/84h/1h/0h]"
  it "shows a chain by its type and its branch, never by its key" $
    show (chainOf Change (parsed btcRegTest wpkhLine)) `shouldBe` "Chain wpkh Change"

-- | Each refused line: what it is, the network of the index, the line,
-- and the reason.
refused :: [(String, Network, Text, Refusal)]
refused =
  -- the checksum
  [ ("a missing checksum after # (BIP 380)", btc, "raw(deadbeef)#", ChecksumLength 0),
    ("a checksum of 9 characters (BIP 380)", btc, "raw(deadbeef)#89f8spxmx", ChecksumLength 9),
    ("a checksum of 7 characters (BIP 380)", btc, "raw(deadbeef)#89f8spx", ChecksumLength 7),
    ("an error in the payload (BIP 380)", btc, "raw(deedbeef)#89f8spxm", ChecksumWrong),
    ("the error in the checksum of BIP 380, which has two #", btc, "raw(deedbeef)##9f8spxm", SeveralChecksums),
    ("invalid characters in the payload (BIP 380)", btc, "raw(Ü)#00000000", ForeignCharacter),
    ("the descriptor of a wpkh account with the checksum of its pkh account", btcRegTest, "wpkh([0d434833/84h/1h/0h]" <> testWpkhKey <> "/<0;1>/*)#qk4k5905", ChecksumWrong),
    ("a descriptor whose key was changed after its checksum", btcRegTest, Text.replace "tpubDD7F3M" "tpubDD7F3N" wpkhLine, ChecksumWrong),
    -- the scripts
    ("the valid checksum of BIP 380 on raw(...), a script that the indexer does not follow", btc, "raw(deadbeef)#89f8spxm", OtherScript ["raw"]),
    ("a taproot account", btc, "tr(" <> bip380Xpub <> "/<0;1>/*)", Taproot),
    ("a taproot key alone", btc, "rawtr(" <> bip380Xpub <> "/<0;1>/*)", Taproot),
    ("a multisig account in sh(...)", btc, "sh(multi(2," <> bip380Xpub <> "/<0;1>/*," <> bip84Xpub <> "/<0;1>/*))", Multisig),
    ("a sorted multisig account in wsh(...)", btc, "wsh(sortedmulti(2," <> bip380Xpub <> "/<0;1>/*," <> bip84Xpub <> "/<0;1>/*))", Multisig),
    ("a Zpub of SLIP-132, which is a multisig account (crafted)", btc, zpubMultisig, Multisig),
    ("pk(...), whose script holds the key itself", btc, "pk(" <> bip380Xpub <> "/<0;1>/*)", OtherScript ["pk"]),
    ("sh(pkh(...))", btc, "sh(pkh(" <> bip380Xpub <> "/<0;1>/*))", OtherScript ["sh", "pkh"]),
    ("wsh(pkh(...))", btc, "wsh(pkh(" <> bip380Xpub <> "/<0;1>/*))", OtherScript ["wsh", "pkh"]),
    ("combo(...)", btc, "combo(" <> bip380Xpub <> "/<0;1>/*)", OtherScript ["combo"]),
    ("addr(...), one address", btc, "addr(bc1qcr8te4kr609gcawutmrza0j4xv80jy8z306fyu)", OtherScript ["addr"]),
    ("a parenthesis that does not close", btc, "pkh(" <> bip380Xpub <> "/<0;1>/*", UnclosedParenthesis),
    ("wpkh(...) on Bitcoin Cash", bch, "wpkh(" <> cashPkhKey <> "/<0;1>/*)", SegwitOnCash "bch"),
    ("sh(wpkh(...)) on Bitcoin Cash regtest", bchRegTest, "sh(wpkh(" <> testPkhKey <> "/<0;1>/*))", SegwitOnCash "bchreg"),
    ("a zpub alone on Bitcoin Cash", bch, bip84Zpub, SegwitOnCash "bch"),
    ("a zpub inside pkh(...)", btc, "pkh(" <> bip84Zpub <> "/<0;1>/*)", TypesDisagree "zpub" "wpkh" "pkh"),
    ("a ypub inside wpkh(...)", btc, "wpkh(" <> slip132Ypub <> "/<0;1>/*)", TypesDisagree "ypub" "sh(wpkh)" "wpkh"),
    -- the origin
    ("a children indicator in the origin (BIP 380)", btc, "pkh([deadbeef/0h/0h/0h/*]" <> bip380Xpub <> "/<0;1>/*)", BadOriginStep),
    ("a trailing slash in the origin (BIP 380)", btc, "pkh([deadbeef/0h/0h/0h/]" <> bip380Xpub <> "/<0;1>/*)", BadOriginStep),
    ("a fingerprint too short (BIP 380)", btc, "pkh([deadbef/0h/0h/0h]" <> bip380Xpub <> "/<0;1>/*)", BadFingerprint),
    ("a fingerprint too long (BIP 380)", btc, "pkh([deadbeeef/0h/0h/0h]" <> bip380Xpub <> "/<0;1>/*)", BadFingerprint),
    ("a fingerprint that is not hexadecimal (BIP 380)", btc, "pkh([gaaaaaaa]" <> bip380Xpub <> "/<0;1>/*)", BadFingerprint),
    ("the hardened indicator f (BIP 380)", btc, "pkh([deadbeef/0f/0f/0f]" <> bip380Xpub <> "/<0;1>/*)", BadOriginStep),
    ("the hardened indicator - (BIP 380)", btc, "pkh([deadbeef/-0/-0/-0]" <> bip380Xpub <> "/<0;1>/*)", BadOriginStep),
    ("the hardened indicator H (BIP 380)", btc, "pkh([deadbeef/0H/0H/0H]" <> bip380Xpub <> "/<0;1>/*)", BadOriginStep),
    ("a step of the origin out of range (BIP 380)", btc, "pkh([deadbeef/2147483648]" <> bip380Xpub <> "/<0;1>/*)", BadOriginStep),
    ("a step of the origin that is not a number (BIP 380)", btc, "pkh([deadbeef/1aa]" <> bip380Xpub <> "/<0;1>/*)", BadOriginStep),
    ("a multipath step in the origin (BIP 389)", btc, "pkh([deadbeef/<0;1>]" <> bip380Xpub <> "/<0;1>/*)", BadOriginStep),
    ("an origin that does not close", btc, "pkh([deadbeef/0h" <> bip380Xpub <> "/<0;1>/*)", OriginNotClosed),
    ("two origins (BIP 380)", btc, "pkh([aaaaaaaa][aaaaaaaa]" <> bip380Xpub <> "/<0;1>/*)", KeyDamaged),
    ("an origin without its start (BIP 380)", btc, "pkh(aaaaaaaa]" <> bip380Xpub <> "/<0;1>/*)", KeyDamaged),
    ("an origin without a key (BIP 380)", btc, "pkh([deadbeef])", KeyMissing),
    -- the key
    ("a compressed public key (BIP 380)", btc, "pkh(0260b2003c386519fc9eadf2b5cf124dd8eea4c4e68d5e154050a9346ea98ce600)", KeyNotExtended),
    ("an uncompressed public key (BIP 380)", btc, "pkh(04a34b99f22c790c4e36b2b3c2c35a36db06226e41c692fc82b8b56ac1c540c5bd5b8dec5235a0fa8722476c7709c02559e3aa73aa03918ba2d492eea75abea235)", KeyNotExtended),
    ("a compressed private key in WIF (BIP 380)", btc, "pkh(L4rK1yDtCWekvXuE6oXD9jCYfFNV2cWRpVuPLBcCU2z8TrisoyY1)", PrivateKey),
    ("an uncompressed private key in WIF (BIP 380)", btc, "pkh(5KYZdUEo39z3FPrtuX2QbbwGnNP5zTd7yyr2SC1j299sBCnWjss)", PrivateKey),
    ("an xprv (BIP 380)", btc, "pkh(xprvA1RpRA33e1JQ7ifknakTFpgNXPmW2YvmhqLQYMmrj4xJXXWYpDPS3xz7iAxn8L39njGVyuoseXzU6rcxFLJ8HFsTjSyQbLYnMpCqE2VbFWc/<0;1>/*)", PrivateKey),
    ("an xprv before two multipath steps, as a private key first (BIP 389)", btc, "pkh(xprv9s21ZrQH143K31xYSDQpPDxsXRTUcvj2iNHm5NUtrGiGG5e2DtALGdso3pGz6ssrdK4PFmM8NSpSBHNqPqm55Qn3LqFtT2emdEXVYsCzC2U/<0;1>/<2;3>)", PrivateKey),
    ("a zprv alone (crafted)", btc, "zprvAf6M2VNswNPMpK3zTJKhfzsNsL4PunumY4Nr79ZdV5i4dj91KXiZJ6JPkasx89Lzc1W7UrzzZrhZsRr5gj89sjEfU8NFmABkuGL81CwRQ7u", PrivateKey),
    ("an Ltub of Litecoin, whose version bytes the indexer does not know (crafted)", btc, "pkh(Ltub2arHHJmyMpAhaa2AV6HTUpjLADvZBoAmCLTzApvaeuKz8hUW1mCRRQo2vJGtLyLKM2NAfRxqMnBSGReewawd7MWzWVss1JSMQq5FU6xuG3b/<0;1>/*)", UnknownVersion),
    ("a key with one character changed", btc, "pkh(" <> Text.replace "LkBUH" "LkBUJ" bip380Xpub <> "/<0;1>/*)", KeyDamaged),
    ("a key longer than any extended key", btc, "pkh(" <> Text.replicate 200 "z" <> "/<0;1>/*)", KeyDamaged),
    ("a key whose public key is not on the curve (crafted)", btc, "pkh(xpub6ERApfZwUNrhLCkDtcHTcxd75RbzS1ed54G1LkBUHQVHQKqhMkhgbmJbZS6onkycapuNezWkbsYr2cX6UprqgtPv3DyHmzjjzgZdho7QAgn/<0;1>/*)", KeyInvalid),
    ("a key at depth 0 with a parent, which BIP 32 forbids (crafted)", btc, "pkh(xpub66tdPXVrdAAhu8EMkeSQNRZjtXxDd7CpoTkPqJgobf3fgg4TCcgKT2zCZ8fVipKCz2DzX2jSUbhoSSLJZFo12mKqtkghZHVVdQy7MXRkpey/<0;1>/*)", KeyInvalid),
    ("a key of mainnet on regtest", btcRegTest, "pkh(" <> mainPkhKey <> "/<0;1>/*)", KeyOfOtherNetwork True "btcreg"),
    ("a zpub on testnet4", btcTest4, bip84Zpub, KeyOfOtherNetwork True "btctest4"),
    ("a key of the test networks on mainnet", btc, "pkh(" <> testPkhKey <> "/<0;1>/*)", KeyOfOtherNetwork False "btc"),
    ("a key of the test networks on Bitcoin Cash", bch, "pkh(" <> testPkhKey <> "/<0;1>/*)", KeyOfOtherNetwork False "bch"),
    ("a key at depth 255, which has no children (crafted)", btc, "pkh(xpubENiBGeVBird5iLZDWH7E6ZWn7JiigFZRweJAwaSpnexBDT3GFBgKJ3hz8RJnW1UfTnnyVSfqbJjyzHnrxYY13jQcM4Pmt88UUYUecrPDQEC/<0;1>/*)", ChainUnderivable 0),
    ("a key at depth 254, whose addresses would be at depth 256 (crafted)", btc, "pkh(xpubELq3QryAWYx5rZvkUHeTnRkSK5omyXSyskAmZiaA7ibGnY6TCuAyWN8PNr2wm55CX6MprNi8LGXvJpJZ6BmhzKJgGQZrBnqGep9CZq4KbA2/<0;1>/*)", ChainUnderivable 0),
    -- a key without a type
    ("an xpub alone", btc, bip380Xpub, BareKey),
    ("a tpub alone", btcRegTest, testPkhKey, BareKey),
    ("an xpub alone with its origin and both chains", btc, "[deadbeef/0h/1h/2h]" <> bip380Xpub <> "/<0;1>/*", BareKey),
    -- the path after the key
    ("hardened steps after the key (BIP 380)", btc, "pkh(" <> bip380Xpub <> "/3h/4h/5h/*)", HardenedAfterKey),
    ("hardened children (BIP 380)", btc, "pkh(" <> bip380Xpub <> "/<0;1>/*h)", HardenedAfterKey),
    ("a chain hardened with '", btc, "pkh(" <> bip380Xpub <> "/0'/*)", HardenedAfterKey),
    ("steps before the chain (BIP 380)", btc, "pkh(" <> bip380Xpub <> "/3/4/5/*)", NotAccountPath),
    ("a key with no path in pkh(...), which is one address", btc, "pkh(" <> bip380Xpub <> ")", NotAccountPath),
    ("one address of a chain", btc, "pkh(" <> bip380Xpub <> "/0/7)", NotAccountPath),
    ("a third chain", btc, "pkh(" <> bip380Xpub <> "/2/*)", NotAccountPath),
    ("three chains in one multipath step", btc, "pkh(" <> bip380Xpub <> "/<0;1;2>/*)", NotAccountPath),
    ("the two chains in the other order", btc, "pkh(" <> bip380Xpub <> "/<1;0>/*)", NotAccountPath),
    ("an empty multipath step (BIP 389)", btc, "wpkh(" <> bip389Xpub <> "/<>/*)", NotAccountPath),
    ("a multipath step without its start (BIP 389)", btc, "wpkh(" <> bip389Xpub <> "/0>/*)", NotAccountPath),
    ("a multipath step without its end (BIP 389)", btc, "wpkh(" <> bip389Xpub <> "/<0/*)", NotAccountPath),
    ("a multipath step with a missing index (BIP 389)", btc, "wpkh(" <> bip389Xpub <> "/<0;>/*)", NotAccountPath)
  ]

-- | The key of BIP 380 at depth 253 (crafted).
depth253 :: Text
depth253 = "xpubEJwuZ5T9JFH5zoJHSJBhUHz6WrtqGoLXor3NBrhVSnENMd9eAcfdigYndGm728fjaPvgDJkR5EKrdLpFDq1QvuCkBkjvVTY4q5okWpe78gQ"

-- | The key of BIP 380 with the version bytes of a Zpub (crafted).
zpubMultisig :: Text
zpubMultisig = "Zpub74ynZEeDLhW2TNHqVzKgsD9v99w9XcKDDYx7poEnRC5T8i34dUR5w1UoQYdWEpTooZGBSqmXKHdf458RmJqA1PDSnWVeuqnHMWi4vf8xWkc"
