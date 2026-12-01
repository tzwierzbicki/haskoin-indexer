module Haskoin.Indexer.Follow.JoinSpec (spec) where

import Haskoin.Indexer.Follow.Join (joinThreads)
import Test.Hspec

spec :: Spec
spec = describe "the threads of a join" $ do
  it "are one for each 4 cores of the program" $ do
    joinThreads 8 `shouldBe` 2
    joinThreads 12 `shouldBe` 3
  it "are one on the 4 cores of the server by default" $
    joinThreads 4 `shouldBe` 1
  it "are one at least, on fewer than 4 cores" $ do
    joinThreads 1 `shouldBe` 1
    joinThreads 3 `shouldBe` 1
  it "are four at most, on many cores" $
    joinThreads 24 `shouldBe` 4
