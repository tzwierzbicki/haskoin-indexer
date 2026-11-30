{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The settled part of the answers about an address: how many unspent
-- outputs a page reads, and the check of each unspent output against its
-- transaction.
module Haskoin.Indexer.Settled.AddressesSpec (spec) where

import Haskoin.Indexer.Files.Address.Record (Output (..))
import Haskoin.Indexer.Hex (txHash)
import Haskoin.Indexer.RegtestIndex
import Haskoin.Indexer.Scan.RecordCases (keyOf)
import Haskoin.Indexer.Settled.Addresses
import Haskoin.Indexer.Settled.Confirmed (settledOnly)
import Haskoin.Indexer.Settled.Index (Failure (..), IndexFile (..), runLookup)
import Test.Hspec

spec :: Spec
spec = do
  groupsSpec
  unspentSpec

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

unspentSpec :: Spec
unspentSpec = aroundAll withRegtestIndex . describe "unspentTxs" $ do
  -- Tx 1 of block 121 is transaction 122. Its first output, output 1 of
  -- the block, pays 10 coins to mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx.
  it "gives an output of a record with its transaction, its index in it and its output" $ \regtest -> do
    found <- runLookup (unspentTxs (settledOnly regtest.index) mqxi [Output {tx = 122, position = 1, amount = 1000000000}])
    map (\unspent -> (unspent.txid, unspent.index, unspent.value)) <$> found
      `shouldBe` Right [(txHash "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81", 0, 1000000000)]
  it "refuses an output whose amount is not the one that its transaction pays" $ \regtest -> do
    found <- runLookup (unspentTxs (settledOnly regtest.index) mqxi [Output {tx = 122, position = 1, amount = 999999999}])
    addressDefect found `shouldBe` True
  it "refuses an output that its transaction pays to another address" $ \regtest -> do
    -- Output 6 of the block pays mnG2dfiJg7X23GFk2fLuwY6DN9wpijnB3X
    found <- runLookup (unspentTxs (settledOnly regtest.index) mqxi [Output {tx = 122, position = 6, amount = 3549990000}])
    addressDefect found `shouldBe` True
  it "refuses a position of the block before the outputs of the transaction" $ \regtest -> do
    -- Output 0 of the block is the output of its coinbase
    found <- runLookup (unspentTxs (settledOnly regtest.index) mqxi [Output {tx = 122, position = 0, amount = 5000000000}])
    addressDefect found `shouldBe` True
  where
    -- The key of the script of mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx
    mqxi = keyOf "76a9147290b1f3b73e06d05ba2ee5334b1a3e65e8e7cb388ac"
    addressDefect = \case
      Left (IndexDefect AddressFile _) -> True
      _ -> False
