-- | The reference scans of a block against what the regtest node says of
-- its blocks.
module Haskoin.Indexer.Scan.ReferenceSpec (spec) where

import Haskoin.Indexer.Scan.NodeCases
import Haskoin.Indexer.Scan.RecordCases
import Haskoin.Indexer.Scan.Reference
import Haskoin.Network.Constants (btcRegTest)
import Test.Hspec

spec :: Spec
spec = do
  describe "scanBlock" $ againstTheNode (\txCount -> either (const Nothing) Just . scanBlock txCount)
  describe "scanRecords" $ recordsAgainstTheNode (either (const Nothing) Just . referenceRecords btcRegTest)
