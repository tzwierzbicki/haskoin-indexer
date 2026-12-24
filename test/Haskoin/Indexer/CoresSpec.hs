-- | The claims of the cores of the runtime: one at a time for each core.
module Haskoin.Indexer.CoresSpec (spec) where

import Control.Concurrent (getNumCapabilities)
import Control.Exception (bracket)
import Haskoin.Indexer.Cores (claim, claimOthers, release)
import Test.Hspec

spec :: Spec
spec = describe "the claims of the cores" $ do
  it "gives a core to one claim at a time, and to the next one once it is given back" $
    -- A core past those that the specs run on: no other example claims it
    ((,,) <$> claim 255 <*> claim 255 <*> (release 255 >> claim 255)) `andRelease` [255] `shouldReturn` (True, False, True)
  it "never claims a core past the 256 of GHC's runtime" $
    claim 256 `shouldReturn` False
  it "claims no more cores than asked, and none when none is asked" $
    bracket ((,) <$> claimOthers 0 0 <*> claimOthers 1 0) (\(none, some) -> mapM_ release (none <> some)) (\(none, some) -> pure (length none, length some <= 1))
      `shouldReturn` (0, True)
  it "never claims the core given as the caller's own" $ do
    cores <- getNumCapabilities
    bracket (claimOthers cores 0) (mapM_ release) (pure . elem 0) `shouldReturn` False
  where
    andRelease action cores = action <* mapM_ release cores
