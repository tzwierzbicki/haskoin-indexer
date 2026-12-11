{-# LANGUAGE OverloadedStrings #-}

module Haskoin.Indexer.Wallet.Follow.TipTxidsSpec (spec) where

import Data.Set qualified as Set
import Data.Vector.Storable qualified as VS
import Haskoin.Indexer.Hex (blockHash, hex, txHash)
import Haskoin.Indexer.Scan.Record (TxRecord (..))
import Haskoin.Indexer.Wallet.Follow.TipTxids
import Haskoin.Transaction.Common (TxHash)
import Test.Hspec

spec :: Spec
spec = do
  describe "blockTxids" $ do
    it "keeps the ids of a block in the byte order of the hash, sorted by those bytes, one after the other" $
      -- The hex that the node prints, reversed: one starts with 9b, three
      -- with dd, two with e3
      idsOf [two, one, three]
        `shouldBe` BlockTxids
          ( hex "9b4f0f81228079d8611b16a2ae3d752dc592c33d6ea5dd9f6941dbb9b9e828be"
              <> hex "ddbe02037174b3685b76f8a2378c10f68aacbf443e9a64d4603a63d28edf84ca"
              <> hex "e306d5a989190b392697746bee776cec90e4de39d263afcb27777af0dbfc4784"
          )
    it "keeps an id twice when the block holds it twice" $
      idsOf [one, one]
        `shouldBe` BlockTxids
          ( hex "9b4f0f81228079d8611b16a2ae3d752dc592c33d6ea5dd9f6941dbb9b9e828be"
              <> hex "9b4f0f81228079d8611b16a2ae3d752dc592c33d6ea5dd9f6941dbb9b9e828be"
          )

  describe "holdsTxid" $ do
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
    both = withBlockTxids second (idsOf [three]) (withBlockTxids first (idsOf [two, one]) emptyTipTxids)
    one = txHash "be28e8b9b9db41699fdda56e3dc392c52d753daea2161b61d8798022810f4f9b"
    two = txHash "8447fcdbf07a7727cbaf63d239dee490ec6c77ee6b749726390b1989a9d506e3"
    three = txHash "ca84df8ed2633a60d4649a3e44bfac8af6108c37a2f8765b68b374710302bedd"
    other = txHash "09434fd255387dfa955659b8af428306db809e48abe2553c258d875788d7e718"

-- | The ids of a block whose scan has transactions of these ids, in this
-- order; their other fields do not matter here.
idsOf :: [TxHash] -> BlockTxids
idsOf txids = blockTxids (VS.fromList [TxRecord txid 0 0 0 0 0 | txid <- txids])
