-- | The question before the first sync of wallet mode, for each kind of
-- node, and whether the indexer asks it.
module Haskoin.Indexer.Wallet.Mode.QuestionSpec (spec) where

import Data.List (isInfixOf)
import Data.Word (Word64)
import Haskoin.Indexer.Wallet.Mode.Question
import Test.Hspec

spec :: Spec
spec = do
  questionSpec
  askingSpec
  sizesSpec

-- | Two accounts of one wallet.
twoAccounts :: [String]
twoAccounts = ["wpkh 0d434833/84'/0'/0'", "tr 0d434833/86'/0'/0'"]

-- | The bytes of the whole chain: about 812 GB.
chainBytes :: Word64
chainBytes = 812345678901

questionSpec :: Spec
questionSpec = describe "the question before the first sync" $ do
  it "lists the accounts, says that the node of the indexer deletes each block once read, and what an account added later costs" $
    firstSyncQuestion QuestionFacts {accounts = twoAccounts, node = IndexersNode, chain = chainBytes}
      `shouldBe` "Wallet mode follows only these 2 accounts, and keeps the whole history of each:\n\
                 \  wpkh 0d434833/84'/0'/0'\n\
                 \  tr 0d434833/86'/0'/0'\n\
                 \The node deletes each block once the indexer has read it.\n\
                 \An account with transactions that you add after this first sync needs the whole chain downloaded again: about 812 GB, and as long as this first sync. An account never used can be added at any time.\n\
                 \Start the first sync with these 2 accounts? [y/N] "
  it "warns, on a node of the user's with prune=1, that the indexer deletes the blocks that the node keeps, for every program" $
    -- 9,876,543,210 bytes: about 10 GB
    firstSyncQuestion QuestionFacts {accounts = take 1 twoAccounts, node = PrunedNode "/data/bitcoin" 9876543210, chain = chainBytes}
      `shouldBe` "Wallet mode follows only this account, and keeps the whole history of it:\n\
                 \  wpkh 0d434833/84'/0'/0'\n\
                 \The node in /data/bitcoin keeps about 10 GB of blocks. Wallet mode deletes each block once it has read it; only a new download of the whole chain brings them back, and any other program that reads old blocks of this node stops working.\n\
                 \An account with transactions that you add after this first sync needs the whole chain downloaded again: about 812 GB, and as long as this first sync. An account never used can be added at any time.\n\
                 \Start the first sync with this account? [y/N] "
  it "says, on a node of the user's that keeps its blocks, that an account added later costs a read of the chain from it" $
    firstSyncText QuestionFacts {accounts = twoAccounts, node = KeptNode 50 80, chain = chainBytes}
      `shouldBe` "Wallet mode follows only these 2 accounts, and keeps the whole history of each:\n\
                 \  wpkh 0d434833/84'/0'/0'\n\
                 \  tr 0d434833/86'/0'/0'\n\
                 \An account with transactions that you add after this first sync needs the whole chain read again from your node: about 812 GB, about 50 to 80 minutes, while the indexer goes on answering. An account never used can be added at any time.\n"
  it "says nothing of deleted blocks on a node of the user's that keeps its blocks" $
    ("delete" `isInfixOf` firstSyncQuestion QuestionFacts {accounts = twoAccounts, node = KeptNode 50 80, chain = chainBytes}) `shouldBe` False
  it "gives a read of 2 hours or more in hours, rounded out" $
    -- 150 minutes from 2 hours, 250 minutes to 5 hours
    firstSyncText QuestionFacts {accounts = take 1 twoAccounts, node = KeptNode 150 250, chain = chainBytes}
      `shouldBe` "Wallet mode follows only this account, and keeps the whole history of it:\n\
                 \  wpkh 0d434833/84'/0'/0'\n\
                 \An account with transactions that you add after this first sync needs the whole chain read again from your node: about 812 GB, about 2 to 5 hours, while the indexer goes on answering. An account never used can be added at any time.\n"

askingSpec :: Spec
askingSpec = describe "whether the indexer asks before the first sync" $ do
  it "asks on a terminal" $
    asking True False `shouldBe` Ask
  it "cannot ask without a terminal" $
    asking False False `shouldBe` CannotAsk
  it "does not ask when the option said yes, with or without a terminal" $
    map (`asking` True) [True, False] `shouldBe` [Agreed, Agreed]

sizesSpec :: Spec
sizesSpec = describe "a size in the question" $ do
  it "is less than 1 MB below half a megabyte" $
    sizeText 499999 `shouldBe` "less than 1 MB"
  it "is in megabytes, rounded to the nearest, below 1,000 of them" $
    -- 1,499,999 bytes to 1 MB, 1,500,000 to 2 MB
    map sizeText [1499999, 1500000] `shouldBe` ["about 1 MB", "about 2 MB"]
  it "is 1 GB, and not 1000 MB, when the megabytes round to 1,000" $
    sizeText 999600000 `shouldBe` "about 1 GB"
  it "is in gigabytes, rounded to the nearest, from 1,000 megabytes" $
    -- 812,345,678,901 bytes to 812 GB, 812,500,000,000 to 813 GB
    map sizeText [812345678901, 812500000000] `shouldBe` ["about 812 GB", "about 813 GB"]
