{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

module Haskoin.Indexer.Wallet.WindowSpec (spec) where

import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Wallet.KeyTable (packKeys)
import Haskoin.Indexer.Wallet.MadeChain (keyOfName, scriptOf, tokenPrefix)
import Haskoin.Indexer.Wallet.Window
import Haskoin.Network.Constants (bchRegTest, btcRegTest)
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
    it "names the keys that entered: those of indexes 10 to 13, all new" $
      (noteUses fresh [w 2]).entered `shouldBe` Entered {new = map w [10 .. 13], joined = []}
    it "names a key that another chain watched with the same script as joined when the window reaches it: w12" $
      (noteUses (newWindow settings [start, listed "w12"]) [w 2]).entered `shouldBe` Entered {new = map w [10, 11, 13], joined = [w 12]}
    it "counts no use of a key that addresses with different scripts share: a use of w1, which index 2 has too, leaves u at -1" $
      chainUsed (noteUses (newWindow settings [startWith [(2, "w1")]]) [w 1]).window 0 `shouldBe` (-1)
    it "forgets the use past the gap of a key that a growth makes shared: u reaches 5, not 8" $
      -- The use of w8 is past the gap of -1. The use of w2 grows the
      -- window to 13, and index 12 has the key of w8: no use of it counts
      -- any more. The use of w5 is within the gap 3 of 2, and 8 is not
      -- within that of 5 any more
      let used = foldl (\window key -> (noteUses window [key]).window) (newWindow settings [startWith [(12, "w8")]]) [w 8, w 2, w 5]
       in chainUsed used 0 `shouldBe` 5
    it "says that u moved, and only then" $
      ((noteUses fresh [w 2]).moved, (noteUses fresh [w 6]).moved, (noteUses fresh [w 20]).moved) `shouldBe` (True, False, False)
    it "never moves u down: a use of 1 after u is 2 leaves it at 2" $
      chainUsed (noteUses (noteUses fresh [w 2]).window [w 1]).window 0 `shouldBe` 2
    it "counts a use for every chain that watches the key" $
      let both = noteUses twoChains [w 1] in (chainUsed both.window 0, chainUsed both.window 1) `shouldBe` (1, 1)
  describe "addChains" $ do
    it "adds a chain after the others, from no use, with its first window: 0 to 9" $
      let added = fst (addChains fresh [startOf "v" []])
       in (chainUsed added 1, chainEnd added 1, map fst (chainKeys added 1)) `shouldBe` (-1, 9, [0 .. 9])
    it "watches the keys of the added chain: v0 to v9" $
      let added = fst (addChains fresh [startOf "v" []])
       in map snd (chainKeys added 1) `shouldBe` map v [0 .. 9]
    it "leaves the chains of the window as they were: u 2 and the end 13 of a chain that grew" $
      let added = fst (addChains (noteUses fresh [w 2]).window [startOf "v" []])
       in (chainUsed added 0, chainEnd added 0) `shouldBe` (2, 13)
    it "names no key joined when no address of the window had a key of the added chain" $
      snd (addChains fresh [startOf "v" []]) `shouldBe` []
    it "names joined a key that a chain of the window watched with the same script: w0, at index 0 of the added chain" $
      snd (addChains fresh [listed "w0"]) `shouldBe` [w 0]
    it "does not name joined a key that an added address shares with a watched address of another script: w3, at index 0 of the added chain" $
      snd (addChains fresh [startOf "v" [(0, "w3")]]) `shouldBe` []
  describe "chainKeysFrom" $ do
    it "lists the keys of a chain from an index on: 7 to 9 of a first window of 10" $
      chainKeysFrom fresh 0 7 `shouldBe` [(i, w i) | i <- [7 .. 9]]
    it "lists the keys that a growth added: 10 to 13 after u moved to 2" $
      chainKeysFrom (noteUses fresh [w 2]).window 0 10 `shouldBe` [(i, w i) | i <- [10 .. 13]]
    it "starts inside the keys that a growth added: 12 and 13" $
      chainKeysFrom (noteUses fresh [w 2]).window 0 12 `shouldBe` [(12, w 12), (13, w 13)]
  describe "ownersOf" $ do
    it "gives the chain and the index of a watched key" $
      ownersOf fresh (w 3) `shouldBe` [(0, 3)]
    it "gives every chain that derives a key" $
      ownersOf twoChains (w 1) `shouldMatchList` [(0, 1), (1, 1)]
    it "gives none for a key past the window" $
      ownersOf fresh (w 10) `shouldBe` []
  describe "isWatchedScript" $ do
    it "says that the script of a watched address pays the wallet" $
      isWatchedScript kinds fresh (scriptOf "w3") `shouldBe` True
    it "says that a stranger's script with the key of a watched address does not pay the wallet" $
      -- Index 3 has the key of the script of s: the key is watched
      (isWatched forced (keyOfName kinds "s"), isWatchedScript kinds forced (scriptOf "s")) `shouldBe` (True, False)
    it "takes the script after the token prefix of Bitcoin Cash: tokens paid to w3 pay the wallet" $
      isWatchedScript (addressKinds bchRegTest) fresh (tokenPrefix <> scriptOf "w3") `shouldBe` True
  describe "sharedAmong" $ do
    it "finds a key that two watched addresses with different scripts share: w1, the key of index 1 and 2" $
      sharedAmong (newWindow settings [startWith [(2, "w1")]]) [w 0, w 1] `shouldBe` [w 1]
    it "finds none in a key that two chains derive with the same script" $
      sharedAmong twoChains [w 0, w 1] `shouldBe` []
  where
    kinds = addressKinds btcRegTest
    settings = WindowSettings {lookahead = 10, gap = 3, growth = 4}
    fresh = newWindow settings [start]
    twoChains = newWindow settings [start, start]
    forced = newWindow settings [startWith [(3, "s")]]
    start = startWith []
    -- A chain whose index 0 is the address of a name, with its key and
    -- its script, and whose other indexes are names of its own
    listed name =
      let keyAt i = if i == 0 then keyOfName kinds name else keyOfName kinds ("l" <> show i)
       in ChainStart {source = \from count -> [(i, keyAt i) | i <- [from .. from + count - 1]], scripts = \i -> Just (scriptOf (if i == 0 then name else "l" <> show i)), used = -1, keys = packKeys [keyAt i | i <- [0 .. 9]]}
    -- The chain of the names w0, w1..., but the indexes of a list, which
    -- have the key of another name and keep their own script
    startWith = startOf "w"
    -- The same, of the names of a prefix and an index
    startOf prefix others =
      let keyAt i = maybe (keyOfName kinds (prefix <> show i)) (keyOfName kinds) (lookup i others)
       in ChainStart {source = \from count -> [(i, keyAt i) | i <- [from .. from + count - 1]], scripts = \i -> Just (scriptOf (prefix <> show i)), used = -1, keys = packKeys [keyAt i | i <- [0 .. 9]]}

-- | The key of the address of the name w and an index.
w :: Int -> AddressKey
w index = keyOfName (addressKinds btcRegTest) ("w" <> show index)

-- | The key of the address of the name v and an index.
v :: Int -> AddressKey
v index = keyOfName (addressKinds btcRegTest) ("v" <> show index)
