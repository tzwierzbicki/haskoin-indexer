{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The accounts that a wallet index keeps in its folder, and the chains
-- that it follows of them.
--
-- The names of the chains were computed apart from the indexer, by a
-- Python script of BIP 32 (the child key of each branch, then the
-- SHA-256 of its 33 bytes of public key and 32 bytes of chain code); the
-- same script gave the hash of the first public key of each receiving
-- chain that "Haskoin.Indexer.Wallet.DeriveSpec" gives, which checks it.
module Haskoin.Indexer.Wallet.KeptSpec (spec) where

import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Wallet.Descriptor (Descriptor)
import Haskoin.Indexer.Wallet.Index (ChainSetting (..))
import Haskoin.Indexer.Wallet.Kept
import Haskoin.Indexer.Wallet.TestKeys
import Haskoin.Network.Constants (btcRegTest)
import System.FilePath ((</>))
import System.Posix.Files (setFileMode)
import Test.Hspec

spec :: Spec
spec = do
  chainsSpec
  fileSpec
  givenSpec

-- | The first wpkh and the first pkh accounts of the test networks of the
-- wallet of hw.
testWpkh, testPkh :: Descriptor
testWpkh = parsed btcRegTest ("wpkh([0d434833/84h/1h/0h]" <> testWpkhKey <> "/<0;1>/*)")
testPkh = parsed btcRegTest ("pkh([0d434833/44h/1h/0h]" <> testPkhKey <> "/<0;1>/*)")

chainsSpec :: Spec
chainsSpec = describe "the chains of the accounts" $ do
  it "are the receiving chain then the change chain of each account, in the order of the accounts, named by type, branch and a hash of their key" $
    map (.label) (chainSettings btcRegTest [testWpkh, testPkh])
      `shouldBe` ["wpkh-0-03763f91cfb23cc0", "wpkh-1-653128e01f52f45e", "pkh-0-6dad315cb124a685", "pkh-1-a330b1adafef4889"]
  it "give the same names to an account written in another form, whose keys are the same" $
    map (.label) (chainSettings btcRegTest [parsed btcRegTest testWpkhVpub])
      `shouldBe` ["wpkh-0-03763f91cfb23cc0", "wpkh-1-653128e01f52f45e"]
  it "give the address keys of a range of a chain, each with its index" $
    -- The keys of DeriveSpec: SHA-256 of the scripts, first 12 bytes
    map (\chain -> chain.source 0 3) (take 1 (chainSettings btcRegTest [testWpkh]))
      `shouldBe` [[(0, "808973ea89640479adc237e9"), (1, "47fb1eb222594753ecc36d96"), (2, "7b84e0f901c9186fd0327d72")]]
  it "give the output script of an index of a chain" $
    map (\chain -> chain.scripts 0) (take 1 (chainSettings btcRegTest [testWpkh])) `shouldBe` [Just (hex "0014f083e85b0af2c8474fc8d3b42d2ff01a358bdb04")]

fileSpec :: Spec
fileSpec = describe "the file of the accounts" $ do
  it "holds a line of comment, then each descriptor with its checksum, one a line" $
    keptText btcRegTest [testPkh]
      `shouldBe` ("# The accounts of this wallet index, one output descriptor a line.\npkh([0d434833/44h/1h/0h]" <> testPkhKey <> "/<0;1>/*)#qk4k5905\n")
  it "gives back the accounts that it was written with" $
    inFolder $ \folder -> do
      writeKept btcRegTest folder [testWpkh, testPkh]
      readKept btcRegTest folder `shouldReturn` Right [testWpkh, testPkh]
  it "is refused when other users can read it, as the input is, and says which file of the index it is" $
    inFolder $ \folder -> do
      writeKept btcRegTest folder [testWpkh]
      setFileMode (folder </> "descriptors") 0o644
      readKept btcRegTest folder
        `shouldReturn` Left ("the file " <> folder <> "/descriptors of its accounts is refused: " <> folder <> "/descriptors is open to other users (mode 644), and it holds the keys of the wallet: they could read them, or change the accounts. Make it private with chmod 600, or give the descriptors on standard input.")
  it "is refused when it is not there" $
    inFolder $ \folder ->
      readKept btcRegTest folder `shouldReturn` Left ("the file " <> folder <> "/descriptors of its accounts is refused: " <> folder <> "/descriptors cannot be read (does not exist).")
  where
    inFolder = withFolderOf []

givenSpec :: Spec
givenSpec = describe "the accounts that a later start gives" $ do
  it "are followed when the index keeps them, in any form" $
    givenAgain [testWpkh, testPkh] [parsed btcRegTest testWpkhVpub] `shouldBe` Given {followed = [parsed btcRegTest testWpkhVpub], new = []}
  it "are new when the index does not keep them" $
    givenAgain [testWpkh] [testPkh, testWpkh] `shouldBe` Given {followed = [testWpkh], new = [testPkh]}
  it "go on when the index follows them all" $
    describeGiven Given {followed = [testWpkh], new = []} `shouldBe` Right "The accounts of --descriptors are those that the index follows already."
  it "refuse the start when one is new, and name it by its type and origin" $
    describeGiven Given {followed = [testWpkh], new = [testPkh]}
      `shouldBe` Left "The index follows the accounts of its first start, and this version cannot add one: pkh [0d434833/44h/1h/0h]. Start without --descriptors, or build a new index of every account in another folder with --dir."
