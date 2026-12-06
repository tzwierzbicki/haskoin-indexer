-- | The reference scans of a block against what the regtest nodes say of
-- their blocks.
module Haskoin.Indexer.Scan.ReferenceSpec (spec) where

import Haskoin.Indexer.Scan.NodeCases
import Haskoin.Indexer.Scan.RecordCases
import Haskoin.Indexer.Scan.Reference
import Haskoin.Network.Constants (bchRegTest, btcRegTest)
import Test.Hspec

spec :: Spec
spec = do
  describe "scanBlock" $ againstTheNode (\txCount -> either (const Nothing) Just . scanBlock txCount)
  describe "scanRecords" $ do
    recordsAgainstTheNode (either (const Nothing) Just . referenceRecords btcRegTest)
    tokensAgainstTheNode (either (const Nothing) Just . referenceRecords bchRegTest)
