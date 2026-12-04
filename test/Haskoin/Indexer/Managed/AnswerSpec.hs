-- | What the user answers to the two questions of the indexer.
module Haskoin.Indexer.Managed.AnswerSpec (spec) where

import Haskoin.Indexer.Managed.Answer
import Test.Hspec

spec :: Spec
spec = do
  describe "an answer to a question with [y/N]" $ do
    it "is a yes for y and yes, in any case" $
      map saysYes ["y", "Y", "yes", "YES", " y "] `shouldBe` [True, True, True, True, True]
    it "is a no for anything else, the empty answer too" $
      map saysYes ["", "n", "N", "no", "yy", "ok"] `shouldBe` [False, False, False, False, False, False]
  describe "an answer to a question with [Y/n]" $ do
    it "is a yes for the Enter key alone" $
      map saysYesOrNothing ["", "  "] `shouldBe` [True, True]
    it "is a yes for y and yes, in any case" $
      map saysYesOrNothing ["y", "Y", "yes", "YES", " y "] `shouldBe` [True, True, True, True, True]
    it "is a no for n and no" $
      map saysYesOrNothing ["n", "N", "no", "NO"] `shouldBe` [False, False, False, False]
    it "is a no for what the indexer does not understand" $
      map saysYesOrNothing ["yy", "ok", "maybe"] `shouldBe` [False, False, False]
