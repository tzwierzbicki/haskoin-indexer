{-# LANGUAGE DuplicateRecordFields #-}

-- | The settled part of the answers about an address: how many unspent
-- outputs a page reads.
module Haskoin.Indexer.Settled.AddressesSpec (spec) where

import Haskoin.Indexer.Files.Address.Record (Output (..))
import Haskoin.Indexer.Settled.Addresses
import Test.Hspec

spec :: Spec
spec = groupsSpec

groupsSpec :: Spec
groupsSpec = describe "wholeGroups" $ do
  it "takes so many outputs when the next one is of another transaction" $
    wholeGroups 2 False [output 9 1, output 8 1, output 7 1] `shouldBe` Just [output 9 1, output 8 1]
  it "adds the other outputs of the transaction of the last one" $
    wholeGroups 2 False [output 9 1, output 8 1, output 8 2, output 7 1] `shouldBe` Just [output 9 1, output 8 1, output 8 2]
  it "needs more outputs when those given end inside the transaction of the last one" $
    wholeGroups 2 False [output 9 1, output 8 1, output 8 2] `shouldBe` Nothing
  it "takes a whole list that ends inside the transaction of the last one" $
    wholeGroups 2 True [output 9 1, output 8 1, output 8 2] `shouldBe` Just [output 9 1, output 8 1, output 8 2]
  it "takes all of a whole list that is shorter than asked" $
    wholeGroups 5 True [output 9 1] `shouldBe` Just [output 9 1]
  it "takes none when none is asked" $
    wholeGroups 0 False [output 9 1] `shouldBe` Just []
  where
    output tx position = Output {tx, position, amount = 1000}
