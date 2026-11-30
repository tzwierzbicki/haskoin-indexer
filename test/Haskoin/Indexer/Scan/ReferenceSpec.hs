-- | The reference scan of a block against what the regtest node says of
-- its blocks.
module Haskoin.Indexer.Scan.ReferenceSpec (spec) where

import Haskoin.Indexer.Scan.NodeCases
import Haskoin.Indexer.Scan.Reference
import Test.Hspec

spec :: Spec
spec = describe "scanBlock" $ againstTheNode (\txCount -> either (const Nothing) Just . scanBlock txCount)
