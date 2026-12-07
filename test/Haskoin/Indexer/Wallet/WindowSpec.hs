{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

module Haskoin.Indexer.Wallet.WindowSpec (spec) where

import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Wallet.MadeChain (keyOfName)
import Haskoin.Indexer.Wallet.Window
import Haskoin.Network.Constants (btcRegTest)
import Test.Hspec

spec :: Spec
spec = do
  describe "newWindow" $
    it "watches indexes 0 to 9 of a new chain with a lookahead of 10" $
      (chainUsed fresh 0, chainEnd fresh 0, map fst (chainKeys fresh 0)) `shouldBe` (-1, 9, [0 .. 9])
  describe "noteUses" $ do
    it "moves u to a used index within the gap of u: 2" $
      chainUsed (noteUses fresh [w 2]).window 0 `shouldBe` 2
    it "leaves u below a used index past the gap: a use of 6 alone leaves u at -1" $
      chainUsed (noteUses fresh [w 6]).window 0 `shouldBe` (-1)
    it "moves u through a use past the gap once a use between them comes: 2 and 6, then 4, make u 6" $
      chainUsed (noteUses (noteUses fresh [w 2, w 6]).window [w 4]).window 0 `shouldBe` 6
    it "grows the window in whole steps of 4 to reach u + 10: u 2 makes it end at 13" $
      -- 2 + 10 = 12 is 3 past 9: one step of 4
      chainEnd (noteUses fresh [w 2]).window 0 `shouldBe` 13
    it "names the keys that entered: those of indexes 10 to 13" $
      (noteUses fresh [w 2]).entered `shouldBe` map w [10 .. 13]
    it "says that u moved, and only then" $
      ((noteUses fresh [w 2]).moved, (noteUses fresh [w 6]).moved, (noteUses fresh [w 20]).moved) `shouldBe` (True, False, False)
    it "never moves u down: a use of 1 after u is 2 leaves it at 2" $
      chainUsed (noteUses (noteUses fresh [w 2]).window [w 1]).window 0 `shouldBe` 2
    it "counts a use for every chain that watches the key" $
      let both = noteUses twoChains [w 1] in (chainUsed both.window 0, chainUsed both.window 1) `shouldBe` (1, 1)
  describe "ownersOf" $ do
    it "gives the chain and the index of a watched key" $
      ownersOf fresh (w 3) `shouldBe` [(0, 3)]
    it "gives every chain that derives a key" $
      ownersOf twoChains (w 1) `shouldMatchList` [(0, 1), (1, 1)]
    it "gives none for a key past the window" $
      ownersOf fresh (w 10) `shouldBe` []
  where
    settings = WindowSettings {lookahead = 10, gap = 3, growth = 4}
    fresh = newWindow settings [start]
    twoChains = newWindow settings [start, start]
    start = ChainStart {source = \from count -> [(i, w i) | i <- [from .. from + count - 1]], used = -1, keys = [(i, w i) | i <- [0 .. 9]]}

-- | The key of the address of the name w and an index.
w :: Int -> AddressKey
w index = keyOfName (addressKinds btcRegTest) ("w" <> show index)
