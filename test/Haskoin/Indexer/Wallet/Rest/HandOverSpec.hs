-- | The hand-over of blocks from the threads that read them to the one that
-- takes them: the heights that the readers get, how far ahead they may go,
-- and the order in which the taker gets what they read. The outcomes are
-- plain words; the blocks are in "Haskoin.Indexer.Wallet.Rest.RangeSpec".
module Haskoin.Indexer.Wallet.Rest.HandOverSpec (spec) where

import Control.Concurrent.Async (asyncThreadId, mapConcurrently_, wait, withAsync)
import Control.Monad (forM_, replicateM)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Indexer.Backoff (backstop, blockedOnMVar)
import Haskoin.Indexer.Wallet.Rest.HandOver
import Test.Hspec

spec :: Spec
spec = do
  describe "takeHeight" $ do
    it "gives each height once, from the start on, and none above the top" $ do
      handOver <- ahead 4 10
      replicateM 4 (takeHeight handOver 12) `shouldReturn` [Just 10, Just 11, Just 12, Nothing]
    it "makes a reader wait once 3 heights are taken of the 3 that may be read ahead, until the taker takes the lowest" $ do
      handOver <- ahead 3 10
      taken <- replicateM 3 (takeHeight handOver 99)
      withAsync (takeHeight handOver 99) $ \fourth -> do
        waits <- blockedOnMVar (asyncThreadId fourth)
        giveOutcome handOver 10 (Right "ten")
        _ <- takeOutcome handOver 10
        next <- backstop "the fourth height" (wait fourth)
        (taken, waits, next) `shouldBe` ([Just 10, Just 11, Just 12], True, Just 13)
    it "gives no height after one that could not be read" $ do
      handOver <- ahead 4 10
      first' <- takeHeight handOver 99
      giveOutcome handOver 10 (Left "no block")
      second' <- takeHeight handOver 99
      (first', second') `shouldBe` (Just 10, Nothing)

  describe "takeOutcome" $ do
    it "gives the outcomes in the order of the heights, though the readers gave the highest first" $ do
      handOver <- ahead 3 10
      _ <- replicateM 3 (takeHeight handOver 99)
      forM_ [(12, "twelve"), (11, "eleven"), (10, "ten")] $ \(height, word) -> giveOutcome handOver height (Right word)
      mapM (takeOutcome handOver) [10, 11, 12] `shouldReturn` [Right "ten", Right "eleven", Right "twelve"]
    it "gives each of 10,000 heights what its reader made of it, with 6 readers at once" $ do
      handOver <- newHandOver 6 0 :: IO (HandOver () BlockHeight)
      let reader = takeHeight handOver 9999 >>= mapM_ (\height -> giveOutcome handOver height (Right (height * 2)) >> reader)
      outcomes <- backstop "10,000 heights" $ withAsync (mapConcurrently_ id (replicate 6 reader)) $ \readers ->
        mapM (takeOutcome handOver) [0 .. 9999] <* wait readers
      outcomes `shouldBe` map Right [0, 2 .. 19998]
  where
    ahead :: Int -> BlockHeight -> IO (HandOver String String)
    ahead = newHandOver
