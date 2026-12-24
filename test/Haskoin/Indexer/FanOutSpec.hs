-- | The items of a question on the cores that no question works on, and
-- the rounds of those whose bytes are not in memory. The rules of the items
-- themselves, their order, their failures and their reads where the system
-- cannot say what is in memory, are in "Haskoin.Indexer.Settled.IndexSpec",
-- and answers from files that are not in memory in
-- "Haskoin.Indexer.Settled.ColdSpec".
module Haskoin.Indexer.FanOutSpec (spec) where

import Control.Concurrent (getNumCapabilities, myThreadId)
import Control.Exception (bracket)
import Control.Monad (when)
import Data.IORef (modifyIORef, newIORef, readIORef)
import Data.List (sort)
import Haskoin.Indexer.Backoff (backstop, meeting, waitFor)
import Haskoin.Indexer.Cold (ColdRead (..))
import Haskoin.Indexer.Cold qualified as Cold
import Haskoin.Indexer.Cores (claimFree, release)
import Haskoin.Indexer.FanOut (inParallel, onFreeCores)
import System.Mem (performMajorGC)
import Test.Hspec

spec :: Spec
spec = describe "the items of a question" $ do
  it "runs two of many items at once when a core is free" $ do
    -- The questions that other examples left end at a collection
    performMajorGC
    _ <- waitFor "a free core" (== 1) freeCore
    meet <- meeting 2
    backstop "two items to run at once" (inParallel 32 (\item -> Right item <$ when (item <= 2) meet) [1 .. 9 :: Int])
      `shouldReturn` Right @() [1, 2, 3, 4, 5, 6, 7, 8, 9]
  it "runs all of many items in the thread that asks them when every core is taken" $
    everyCoreTaken $ do
      caller <- myThreadId
      threads <- inParallel 32 (\_ -> Right <$> myThreadId) [1 .. 20 :: Int]
      fmap (all (== caller)) threads `shouldBe` Right @() True
  it "runs two large parts at once when a core is free, and gives what they give in their order" $ do
    performMajorGC
    _ <- waitFor "a free core" (== 1) freeCore
    meet <- meeting 2
    backstop "two parts to run at once" (onFreeCores ["one", "two"] (\part -> (part <> " done") <$ meet))
      `shouldReturn` ["one done", "two done" :: String]
  it "runs large parts in the thread that asks them when every core is taken" $
    everyCoreTaken $ do
      caller <- myThreadId
      onFreeCores [1, 2, 3 :: Int] (const myThreadId) `shouldReturn` [caller, caller, caller]
  it "runs each item that misses its bytes again once they were waited for, in the thread that asks, and gives the results in the order of the items" $ do
    caller <- myThreadId
    runs <- newRuns
    results <- inParallel 32 (\item -> Right . (item,) <$> (missing runs item 1 >> myThreadId)) [1, 2, 3 :: Int]
    results `shouldBe` Right @() [(1, caller), (2, caller), (3, caller)]
    sort <$> readIORef runs `shouldReturn` [1, 1, 2, 2, 3, 3]
  it "runs the other items before it waits for the bytes that the first one misses" $ do
    runs <- newRuns
    _ <- inParallel 32 (\item -> Right @() <$> missing runs item (if item == 1 then 1 else 0)) [1, 2, 3 :: Int]
    reverse <$> readIORef runs `shouldReturn` [1, 2, 3, 1]
  it "waits together for the bytes that the items of its items miss" $ do
    runs <- newRuns
    inner <- newRuns
    let item one = do
          modifyIORef runs (one :)
          inParallel 32 (\part -> Right (one + part) <$ missing inner (one + part) 1) [1, 2, 3 :: Int]
    inParallel 32 item [10, 20] `shouldReturn` Right @() [[11, 12, 13], [21, 22, 23]]
    -- Each of the two once with nothing in memory, and once with all of it
    reverse <$> readIORef runs `shouldReturn` [10, 20, 10, 20]
  it "gives the result of an item whose bytes leave the memory again after each wait" $ do
    runs <- newRuns
    backstop "an item that never finds its bytes" (inParallel 32 (\item -> Right item <$ missing runs item maxBound) [1, 2 :: Int])
      `shouldReturn` Right @() [1, 2]
  it "gives the failure of the first item that fails, after a wait too" $ do
    runs <- newRuns
    inParallel 32 (\item -> (if item >= 2 then Left item else Right ()) <$ missing runs item 1) [1, 2, 3 :: Int]
      `shouldReturn` Left 2
  where
    newRuns = newIORef ([] :: [Int])
    -- Notes a run of an item, which misses its bytes in so many first runs.
    -- The bytes are of no file: the wait for them ends at once.
    missing runs item times = do
      ran <- length . filter (== item) <$> readIORef runs
      modifyIORef runs (item :)
      when (ran < times) $ Cold.waitFor [ColdRead {file = -1, offset = 0, size = 1}]
    freeCore = bracket (claimFree 1) (mapM_ release) (pure . length)
    -- Every core claimed, once the questions of other examples have ended
    everyCoreTaken action = do
      performMajorGC
      cores <- getNumCapabilities
      taken <- newIORef []
      let claimAll = do
            more <- claimFree cores
            modifyIORef taken (more <>)
            length <$> readIORef taken
      bracket (waitFor "every core" (== cores) claimAll) (const (mapM_ release =<< readIORef taken)) (const action)
