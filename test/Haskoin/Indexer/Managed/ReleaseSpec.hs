{-# LANGUAGE OverloadedRecordDot #-}

-- | The release of Bitcoin Core that the indexer downloads.
module Haskoin.Indexer.Managed.ReleaseSpec (spec) where

import Haskoin.Indexer.Managed.Release
import Test.Hspec

spec :: Spec
spec = describe "the archive of Bitcoin Core" $ do
  it "is the one of 32.1 for Linux on x86-64, from bitcoincore.org, with the SHA-256 of its signed list and the size of that file" $
    archiveFor "x86_64"
      `shouldBe` Just
        Archive
          { release = "32.1",
            name = "bitcoin-32.1-x86_64-linux-gnu.tar.gz",
            url = "https://bitcoincore.org/bin/bitcoin-core-32.1/bitcoin-32.1-x86_64-linux-gnu.tar.gz",
            sha256 = "61545c17c3120fb7412f896d248b11993af04ec8817aad3649c55b2afb044963",
            size = 93921790,
            bitcoind = "bitcoin-32.1/bin/bitcoind"
          }
  it "is the one for Linux on 64-bit ARM on such a machine" $
    ((\archive -> (archive.name, archive.sha256)) <$> archiveFor "aarch64")
      `shouldBe` Just ("bitcoin-32.1-aarch64-linux-gnu.tar.gz", "7ed37c7373eb6aa3e3f72842596a1afeba1b223717033cade9842b25773e1922")
  it "is none for a machine that the indexer knows no archive for" $
    archiveFor "s390x" `shouldBe` Nothing
  it "has a size that is told in MB of a million bytes, to the nearest" $
    -- 93,921,790, 89,188,396 and 91,705,950 bytes, the three archives
    map megabytes [93921790, 89188396, 91705950] `shouldBe` [94, 89, 92]
  it "is kept in a folder named after the release" $
    releaseFolder `shouldBe` "bitcoin-core-32.1"
