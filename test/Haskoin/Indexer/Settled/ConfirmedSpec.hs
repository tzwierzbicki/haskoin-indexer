{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The facts of the confirmed chain that the readers ask, on the
-- settled files of the regtest chain: the transactions of one block whose
-- id starts with 8 given bytes, which a spend of a new block asks.
module Haskoin.Indexer.Settled.ConfirmedSpec (spec) where

import Haskoin.Indexer.Files.Txids (idPrefix)
import Haskoin.Indexer.Hex (txHash)
import Haskoin.Indexer.RegtestIndex
import Haskoin.Indexer.Settled.Confirmed (settledTxidsAt)
import Haskoin.Indexer.Settled.Index (runLookup)
import Haskoin.Transaction.Common (TxHash)
import Test.Hspec

spec :: Spec
spec = aroundAll withRegtestIndex . describe "settledTxidsAt" $ do
  it "gives the transaction of the block at a height whose id starts with the 8 bytes" $ \regtest ->
    -- Transaction 1 of block 121 is transaction 122 of the chain
    runLookup (settledTxidsAt regtest.index (idPrefix secondOf121) 121) `shouldReturn` Right [122]
  it "gives none for these 8 bytes in another block" $ \regtest ->
    runLookup (settledTxidsAt regtest.index (idPrefix secondOf121) 120) `shouldReturn` Right []
  it "reads the file of ids once for a settled block" $ \regtest -> do
    (index, readsSoFar) <- countedIndex regtest.index
    _ <- runLookup (settledTxidsAt index (idPrefix secondOf121) 121)
    length . (\noted -> noted.txids) <$> readsSoFar `shouldReturn` 1
  it "gives none above the last settled block, with no read of the file of ids" $ \regtest -> do
    (index, readsSoFar) <- countedIndex regtest.index
    runLookup (settledTxidsAt index (idPrefix secondOf121) 1000) `shouldReturn` Right []
    length . (\noted -> noted.txids) <$> readsSoFar `shouldReturn` 0

-- | Transaction 1 of block 121.
secondOf121 :: TxHash
secondOf121 = txHash "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81"
