{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The totals of scans: how the totals of two sets of files combine.
-- What the totals of a file are is tested on the regtest chain in
-- "Haskoin.Indexer.Scan.ChainSpec".
module Haskoin.Indexer.Scan.TotalsSpec (spec) where

import Haskoin.Indexer.Kernel.Scan (Refusal (..), ScanError (..))
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.Scan.Totals
import Test.Hspec

spec :: Spec
spec = describe "Totals" $ do
  it "adds every count of two sets of files" $
    (later <> earlier) {failed = []}
      `shouldBe` Totals {files = 3, blocks = 30, txs = 300, witnessTxs = 200, inputs = 500, outputs = 700, bytes = 9000, baseBytes = 7000, amount = 18446744073709551616, failed = []}
  it "lists the failed blocks of two sets of files by height, whatever the order in which they are combined" $
    map (.height) (later <> earlier).failed `shouldBe` [5, 400]
  where
    -- Two sums that pass 64 bits together: 2^63 + 2^63 = 2^64 =
    -- 18,446,744,073,709,551,616
    earlier = Totals {files = 1, blocks = 10, txs = 100, witnessTxs = 50, inputs = 200, outputs = 300, bytes = 4000, baseBytes = 3000, amount = 9223372036854775808, failed = [failedAt 5]}
    later = Totals {files = 2, blocks = 20, txs = 200, witnessTxs = 150, inputs = 300, outputs = 400, bytes = 5000, baseBytes = 4000, amount = 9223372036854775808, failed = [failedAt 400]}
    failedAt height = FailedBlock height "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206" (Place 0 8 285) (Refused (ScanError Truncated 81))
