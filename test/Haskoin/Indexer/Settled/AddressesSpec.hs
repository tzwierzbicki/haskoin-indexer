{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The settled part of the answers about an address: how many unspent
-- outputs a page reads, and each unspent output as haskoin-store answers
-- it, from the index alone.
module Haskoin.Indexer.Settled.AddressesSpec (spec) where

import Haskoin.Indexer.Files.Address.Record (Output (..))
import Haskoin.Indexer.Hex (hex, txHash)
import Haskoin.Indexer.RegtestAddresses (named)
import Haskoin.Indexer.RegtestIndex
import Haskoin.Indexer.Settled.Addresses
import Haskoin.Indexer.Settled.Confirmed (settledOnly)
import Haskoin.Indexer.Settled.Index (Failure (..), IndexFile (..), runLookup)
import Haskoin.Store.Data (BlockRef (..), Unspent (..))
import Haskoin.Transaction.Common (OutPoint (..))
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
unspentSpec = aroundAll withRegtestIndex . describe "unspentsOf" $ do
  -- Tx 1 of block 121 is transaction 122, the last of its block. Its six
  -- outputs are outputs 1 to 6 of the block: the first pays 10 coins to
  -- mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx, the last 35.4999 coins to
  -- mnG2dfiJg7X23GFk2fLuwY6DN9wpijnB3X.
  it "gives an output of a record as haskoin-store does: the place and the id of its transaction, its index, its amount, the script of the address and the address" $ \regtest ->
    runLookup (unspentsOf (settledOnly regtest.index) mqxiScript [Output {tx = 122, position = 1, amount = 1000000000}])
      `shouldReturn` Right
        [ Unspent
            { block = BlockRef 121 1,
              outpoint = OutPoint (txHash "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81") 0,
              value = 1000000000,
              script = mqxiScript,
              address = Just (named "mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx")
            }
        ]
  it "gives an output its index in its transaction: output 6 of the block is output 5 of a transaction whose outputs start at 1" $ \regtest ->
    fmap (map (\unspent -> unspent.outpoint.index)) <$> runLookup (unspentsOf (settledOnly regtest.index) mnG2Script [Output {tx = 122, position = 6, amount = 3549990000}])
      `shouldReturn` Right [5]
  it "refuses a position of the block before the outputs of the transaction" $ \regtest -> do
    -- Output 0 of the block is the output of its coinbase
    found <- runLookup (unspentsOf (settledOnly regtest.index) mqxiScript [Output {tx = 122, position = 0, amount = 5000000000}])
    addressDefect found `shouldBe` True
  it "refuses a position after the outputs of the last transaction of its block" $ \regtest -> do
    -- Block 121 has 7 outputs, 0 to 6
    found <- runLookup (unspentsOf (settledOnly regtest.index) mqxiScript [Output {tx = 122, position = 7, amount = 1000000000}])
    addressDefect found `shouldBe` True
  it "refuses a position after the outputs of a transaction that the next one of its block follows" $ \regtest -> do
    -- Transaction 410 is the coinbase of block 133, with outputs 0 and 1;
    -- transaction 411 has output 2
    found <- runLookup (unspentsOf (settledOnly regtest.index) mqxiScript [Output {tx = 410, position = 2, amount = 499999223}])
    addressDefect found `shouldBe` True
  where
    mqxiScript = hex "76a9147290b1f3b73e06d05ba2ee5334b1a3e65e8e7cb388ac"
    mnG2Script = hex "76a91449f6432bcd4b9ea228756810bd715be31273105688ac"
    addressDefect = \case
      Left (IndexDefect AddressFile _) -> True
      _ -> False
