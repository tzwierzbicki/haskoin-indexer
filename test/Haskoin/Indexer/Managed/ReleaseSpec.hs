{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The releases of Bitcoin Core and of Bitcoin Cash Node that the indexer
-- downloads.
module Haskoin.Indexer.Managed.ReleaseSpec (spec) where

import Haskoin.Indexer.Managed.Release
import Haskoin.Indexer.Networks (bitcoinCashNode, bitcoinCore)
import Test.Hspec

spec :: Spec
spec = do
  coreSpec
  cashNodeSpec
  describe "the size of an archive" $
    it "is told in MB of a million bytes, to the nearest" $
      -- 93,921,790, 89,188,396 and 91,705,950 bytes, the three archives of
      -- Bitcoin Core; 33,409,630 and 30,660,792, the two of Bitcoin Cash Node
      map megabytes [93921790, 89188396, 91705950, 33409630, 30660792] `shouldBe` [94, 89, 92, 33, 31]

coreSpec :: Spec
coreSpec = describe "the archive of Bitcoin Core" $ do
  it "is the one of 32.1 for Linux on x86-64, from bitcoincore.org, with the SHA-256 of its signed list and the size of that file" $
    archiveFor core "x86_64"
      `shouldBe` Just
        Archive
          { name = "bitcoin-32.1-x86_64-linux-gnu.tar.gz",
            url = "https://bitcoincore.org/bin/bitcoin-core-32.1/bitcoin-32.1-x86_64-linux-gnu.tar.gz",
            sha256 = "61545c17c3120fb7412f896d248b11993af04ec8817aad3649c55b2afb044963",
            size = 93921790,
            bitcoind = "bitcoin-32.1/bin/bitcoind"
          }
  it "is the one for Linux on 64-bit ARM on such a machine" $
    ((\archive -> (archive.name, archive.sha256)) <$> archiveFor core "aarch64")
      `shouldBe` Just ("bitcoin-32.1-aarch64-linux-gnu.tar.gz", "7ed37c7373eb6aa3e3f72842596a1afeba1b223717033cade9842b25773e1922")
  it "is none for a machine that the indexer knows no archive for" $
    archiveFor core "s390x" `shouldBe` Nothing
  it "is of a release that the indexer names Bitcoin Core 32.1, and keeps in a folder named after it" $
    (core.program, core.release, core.folder) `shouldBe` ("Bitcoin Core", "32.1", "bitcoin-core-32.1")
  where
    core = downloadOf bitcoinCore

cashNodeSpec :: Spec
cashNodeSpec = describe "the archive of Bitcoin Cash Node" $ do
  it "is the one of 29.2.0 for Linux on x86-64, from the release on GitHub, with the SHA-256 of its signed lists and the size of that file" $
    archiveFor cashNode "x86_64"
      `shouldBe` Just
        Archive
          { name = "bitcoin-cash-node-29.2.0-x86_64-linux-gnu.tar.gz",
            url = "https://github.com/bitcoin-cash-node/bitcoin-cash-node/releases/download/v29.2.0/bitcoin-cash-node-29.2.0-x86_64-linux-gnu.tar.gz",
            sha256 = "23bbe9ff749136a9b832a2a59023ce76a5391322c1ea2f4f24b5b91f035081bc",
            size = 33409630,
            bitcoind = "bitcoin-cash-node-29.2.0/bin/bitcoind"
          }
  it "is the one for Linux on 64-bit ARM on such a machine" $
    ((\archive -> (archive.name, archive.sha256)) <$> archiveFor cashNode "aarch64")
      `shouldBe` Just ("bitcoin-cash-node-29.2.0-aarch64-linux-gnu.tar.gz", "27e177e5a07dc78c2c0d18798ea2e3925111955509ecdc476e828e7ce8f46383")
  it "is none for Linux on 64-bit RISC-V, for which the release has none" $
    archiveFor cashNode "riscv64" `shouldBe` Nothing
  it "is of a release that the indexer names Bitcoin Cash Node 29.2.0, and keeps in a folder of its own" $
    (cashNode.program, cashNode.release, cashNode.folder) `shouldBe` ("Bitcoin Cash Node", "29.2.0", "bitcoin-cash-node-29.2.0")
  where
    cashNode = downloadOf bitcoinCashNode
