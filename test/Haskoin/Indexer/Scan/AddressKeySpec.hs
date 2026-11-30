-- | The address key of a script as haskoin-core decides it, on scripts
-- written out and on the outputs of the regtest node.
module Haskoin.Indexer.Scan.AddressKeySpec (spec) where

import Haskoin.Indexer.Scan.AddressKey
import Haskoin.Indexer.Scan.KeyCases
import Test.Hspec

spec :: Spec
spec = describe "addressKey" $ keysOfExamples addressKey
