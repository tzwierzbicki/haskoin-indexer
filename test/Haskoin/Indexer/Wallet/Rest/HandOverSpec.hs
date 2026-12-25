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

  describe "takeNext" $ do
    it "gives the next height at once, also while its turn has not come, which comes when the taker takes the lowest height" $ do
      handOver <- ahead 1 10
      present <- takeHeight handOver 99
      next <- takeNext handOver 99
      withAsync (waitForTurn handOver 11) $ \turn -> do
        waits <- blockedOnMVar (asyncThreadId turn)
        giveOutcome handOver 10 (Right "ten")
        _ <- takeOutcome handOver 10
        backstop "the turn of the next height" (wait turn)
        (present, next, waits) `shouldBe` (Just 10, Just 11, True)
    it "gives the lowest height its turn, whatever the other readers wait for" $ do
      -- Two readers: the first has 10, then 12 ahead; the second has 11,
      -- then 13 ahead, and waits for the turn of 13. The turn of 12 needs
      -- 10 taken, and nothing of the second reader
      handOver <- ahead 2 10
      _ <- replicateM 2 (takeHeight handOver 99)
      _ <- replicateM 2 (takeNext handOver 99)
      withAsync (waitForTurn handOver 13) $ \second' -> do
        giveOutcome handOver 10 (Right "ten")
        _ <- takeOutcome handOver 10
        backstop "the turn of 12" (waitForTurn handOver 12)
        blockedOnMVar (asyncThreadId second') `shouldReturn` True
    it "gives a height above the window no turn, while the turn of a lower height waits for its reader" $ do
      -- Three readers. The first has 10, then 11 ahead; the second has 12.
      -- Once 10 is taken, the window is 11 to 13. The third has 13, and the
      -- last two have 14 and 15 ahead, above the window. Nobody has come for
      -- the turn of 11 yet: it must not go to the reader of 15
      handOver <- ahead 3 10
      first' <- takeHeight handOver 99
      next <- takeNext handOver 99
      second' <- takeHeight handOver 99
      giveOutcome handOver 10 (Right "ten")
      _ <- takeOutcome handOver 10
      third <- takeHeight handOver 99
      others <- replicateM 2 (takeNext handOver 99)
      withAsync (waitForTurn handOver 15) $ \turn -> do
        waits <- blockedOnMVar (asyncThreadId turn)
        backstop "the turn of 11" (waitForTurn handOver 11)
        ([first', next, second', third], others, waits) `shouldBe` ([Just 10, Just 11, Just 12, Just 13], [Just 14, Just 15], True)
    it "gives no height above the top" $ do
      handOver <- ahead 2 10
      _ <- takeHeight handOver 11
      replicateM 2 (takeNext handOver 11) `shouldReturn` [Just 11, Nothing]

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
    it "gives each of 10,000 heights what its reader made of it, though the 6 readers take each next height before they give the present one" $ do
      handOver <- newHandOver 6 0 :: IO (HandOver () BlockHeight)
      let reader = takeHeight handOver 9999 >>= mapM_ readTaken
          readTaken height = do
            next <- takeNext handOver 9999
            giveOutcome handOver height (Right (height * 2))
            mapM_ (\one -> waitForTurn handOver one >> readTaken one) next
      outcomes <- backstop "10,000 heights" $ withAsync (mapConcurrently_ id (replicate 6 reader)) $ \readers ->
        mapM (takeOutcome handOver) [0 .. 9999] <* wait readers
      outcomes `shouldBe` map Right [0, 2 .. 19998]
  where
    ahead :: Int -> BlockHeight -> IO (HandOver String String)
    ahead = newHandOver
