{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The row kernel: the outputs of several addresses in one list, the
-- order of the outputs of a transaction, and the JSON of rows, written out
-- by hand. "Haskoin.Indexer.Settled.RowsSpec" compares its JSON with the
-- encoders on the pages of two chains.
module Haskoin.Indexer.Kernel.RowsSpec (spec) where

import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Haskoin.Indexer.Files.Address.Record (Output (..))
import Haskoin.Indexer.Kernel.Rows
import Test.Hspec

spec :: Spec
spec = do
  describe "mergeNewest" $ do
    it "gives the outputs of two addresses in one list, the newest transaction first, and in a transaction the first output of the block first" $
      merged 10 [[output 9 3, output 5 0], [output 9 1, output 7 4]]
        `shouldBe` [(9, 1, 1), (9, 3, 0), (7, 4, 1), (5, 0, 0)]
    it "stops once it has the outputs asked and the last transaction is whole" $
      merged 1 [[output 9 3, output 5 0], [output 9 1, output 7 4]]
        `shouldBe` [(9, 1, 1), (9, 3, 0)]
    it "names an address by its rank in the question, also after an address with no output" $
      merged 10 [[], [output 9 1], [], [output 8 0]] `shouldBe` [(9, 1, 1), (8, 0, 3)]
    it "gives none when none is asked, and none of no address" $ do
      merged 0 [[output 9 1], [output 8 0]] `shouldBe` []
      merged 10 [] `shouldBe` []
    it "keeps the order of the transactions up to the largest number, 2^32 - 1" $
      merged 10 [[output 0 0], [output 4294967295 7]] `shouldBe` [(4294967295, 7, 1), (0, 0, 0)]

  describe "orderRows" $
    it "puts output 256 of a transaction before its output 1, whose first byte is higher, and leaves the transactions in their order" $ do
      rows <- VS.thaw (VS.fromList [row {tx = 9, index} | index <- [0, 1, 256, 257]] <> VS.fromList [row {tx = 8, index = 0}])
      orderRows rows
      -- The bytes: 00 00, 00 01, 01 00, 01 01
      map (\one -> (one.tx, one.index)) . VS.toList <$> VS.freeze rows `shouldReturn` [(9, 0), (9, 256), (9, 1), (9, 257), (8, 0)]

  describe "txRowsJson" $ do
    it "writes a comma, the id as it is shown, last byte first, and the place in the chain" $
      txRowsJson (VS.singleton row)
        `shouldBe` ",{\"txid\":\"d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1\",\"block\":{\"height\":209,\"position\":1}}"
    it "writes the largest height and position, 2^32 - 1, in full" $
      txRowsJson (VS.singleton row {height = 4294967295, position = 4294967295})
        `shouldBe` ",{\"txid\":\"d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1\",\"block\":{\"height\":4294967295,\"position\":4294967295}}"
    it "writes nothing for no row" $
      txRowsJson VS.empty `shouldBe` ""

  describe "unspentRowsJson" $
    it "writes the two texts of the owner of each output around its place, its id and its index, then its amount and the end" $
      -- 2^64 - 1 is the largest amount
      unspentRowsJson (ownerTexts [("{A", "a"), ("{B", "b")] "}") (VS.fromList [row {owner = 1, index = 256, amount = 18446744073709551615}, row {position = 100, amount = 0, owner = 0}])
        `shouldBe` ",{B209,\"position\":1},\"txid\":\"d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1\",\"index\":256b18446744073709551615}\
                   \,{A209,\"position\":100},\"txid\":\"d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1\",\"index\":0a0}"
  where
    output tx position = Output {tx, position, amount = 1000}
    merged wanted lists =
      let (outputs, owners) = mergeNewest wanted (map VU.fromList lists)
       in [(one.tx, one.position, owner) | (one, owner) <- zip (VU.toList outputs) (VU.toList owners)]
    row = Row {txid = "d1936b04165deb3bae7337580c72d40a30a1900076f5aab17aea1588eb6178d2", amount = 5000, height = 209, position = 1, index = 0, owner = 0, tx = 7, tokens = False}
