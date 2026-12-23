-- | The exit code of the program for a failure of a run
-- ("Haskoin.Indexer.Run.Failure").
module Haskoin.Indexer.Run.FailureSpec (spec) where

import Haskoin.Indexer.Run.Failure (Failure (..), exitCodeOf, needsPerson)
import System.Exit (ExitCode (..))
import Test.Hspec

spec :: Spec
spec = describe "the exit code of a failure" $ do
  it "is 78 for a damaged file of an index, which a start cannot mend, and a person must act on" $
    (exitCodeOf (IndexDamaged "txids is damaged"), needsPerson (IndexDamaged "txids is damaged"))
      `shouldBe` (ExitFailure 78, True)
  it "is 1 for an end of the follower of the chain" $
    exitCodeOf (ChainNotFollowed "The node's chain parts from the index's") `shouldBe` ExitFailure 1
  it "is 1 for a run given less than one core" $
    exitCodeOf (TooFewCores 0) `shouldBe` ExitFailure 1
