-- | The claims of the cores of the runtime: one at a time for each core.
module Haskoin.Indexer.CoresSpec (spec) where

import Control.Concurrent (getNumCapabilities)
import Control.Exception (bracket)
import Data.List (nub)
import Haskoin.Indexer.Cores (claim, claimFree, release)
import Test.Hspec

spec :: Spec
spec = describe "the claims of the cores" $ do
  it "gives a core to one claim at a time, and to the next one once it is given back" $
    -- A core past those that the specs run on: no other example claims it
    ((,,) <$> claim 255 <*> claim 255 <*> (release 255 >> claim 255)) `andRelease` [255] `shouldReturn` (True, False, True)
  it "never claims a core past the 256 of GHC's runtime" $
    claim 256 `shouldReturn` False
  it "claims no core when none is asked" $
    claimFree 0 `shouldReturn` []
  it "gives no core to two claims of free cores, one after the other" $ do
    cores <- getNumCapabilities
    bracket ((<>) <$> claimFree cores <*> claimFree cores) (mapM_ release) (\claimed -> pure (nub claimed == claimed)) `shouldReturn` True
  where
    andRelease action cores = action <* mapM_ release cores
