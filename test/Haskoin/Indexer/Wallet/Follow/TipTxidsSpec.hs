{-# LANGUAGE OverloadedStrings #-}

module Haskoin.Indexer.Wallet.Follow.TipTxidsSpec (spec) where

import Data.Set qualified as Set
import Haskoin.Indexer.Hex (blockHash, txHash)
import Haskoin.Indexer.Wallet.Follow.TipTxids
import Test.Hspec

spec :: Spec
spec = describe "holdsTxid" $ do
  it "holds every id of a block given, whatever their order" $
    map (holdsTxid both) [one, two, three] `shouldBe` [True, True, True]
  it "does not hold an id that no block gave" $
    holdsTxid both other `shouldBe` False
  it "holds no id of a block that it no longer keeps" $
    map (holdsTxid (keepBlocks (Set.singleton second) both)) [one, two, three] `shouldBe` [False, False, True]
  it "counts 32 bytes for each id it holds" $
    -- 3 ids of 32 bytes
    tipTxidsBytes both `shouldBe` 96
  where
    first = blockHash "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206"
    second = blockHash "3a8dd5cfd8cf0b8bc7ad8bbc1e8f7c1f4c9fc6cd85a5a6e0e8a0f5d8b0c7e6f1"
    both = withBlockTxids second [three] (withBlockTxids first [two, one] emptyTipTxids)
    one = txHash "be28e8b9b9db41699fdda56e3dc392c52d753daea2161b61d8798022810f4f9b"
    two = txHash "8447fcdbf07a7727cbaf63d239dee490ec6c77ee6b749726390b1989a9d506e3"
    three = txHash "ca84df8ed2633a60d4649a3e44bfac8af6108c37a2f8765b68b374710302bedd"
    other = txHash "09434fd255387dfa955659b8af428306db809e48abe2553c258d875788d7e718"
