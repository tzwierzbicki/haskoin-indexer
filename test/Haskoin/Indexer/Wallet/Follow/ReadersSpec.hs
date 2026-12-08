{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | What a reader of the follower of wallet mode gets while the follower
-- goes on: the state of one moment, whole, whose files stay readable
-- until the reader ends, through the follower's folds, merges and undos.
-- The follower runs its own steps, on blocks made in the test, with no
-- node ("Haskoin.Indexer.Wallet.Follow.FollowerRun").
module Haskoin.Indexer.Wallet.Follow.ReadersSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (async, poll, wait, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Monad (forM, forM_, unless)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT)
import Data.IORef (atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.Maybe (isNothing)
import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Wallet.Follow (closeFollower)
import Haskoin.Indexer.Wallet.Follow.FollowerRun
import Haskoin.Indexer.Wallet.Follow.Steps
import Haskoin.Indexer.Wallet.Index
import Haskoin.Indexer.Wallet.MadeChain
import Haskoin.Indexer.Wallet.Seen.Snapshot (seenAmong)
import Haskoin.Indexer.Wallet.View (addressTxRefs, addressUnspent, walletTransaction)
import Haskoin.Indexer.Wallet.WalletRun (orFail)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Store.Data (BlockRef (..), Transaction (..), TxRef (..))
import Haskoin.Transaction.Common (txHash)
import Test.Hspec

spec :: Spec
spec = do
  describe "a reader that holds the state of a moment" $ do
    it "keeps the answers of its moment while the follower folds and merges after it: w0 paid at height 0 only" $ do
      -- Block 0 and block 4 pay w0. The reader takes the state after
      -- block 2; the follower then reads blocks 3 to 20, which fold
      -- heights 0 to 17 in 6 folds of 3 blocks
      (earlier, during, later) <- withFolderOf [] $ \folder -> do
        let made = chainPaying (["w0", "x1", "x2", "x3", "w0"] <> ["x" <> show h | h <- [5 .. 20 :: Int]])
        run <- followerIn folder noLookups (\_ -> pure ()) (madeSource made)
        forM_ (take 3 made) (follows run . (.checked))
        answers <- withReader run.readers $ \held -> do
          earlier <- heightsOf held
          forM_ (drop 3 made) (follows run . (.checked))
          (earlier,) <$> heightsOf held
        later <- currentState run >>= heightsOf
        closeFollower run.readers
        pure (fst answers, snd answers, later)
      (earlier, during, later) `shouldBe` ([(0, 0)], [(0, 0)], [(4, 0), (0, 0)])
    it "makes the follower's undo of a folded block wait, and keeps the answers of its moment through it" $ do
      -- Block 2 pays w0. After block 5 the store holds blocks 0 to 2, and
      -- the tip layer 3 to 5: the fourth undo takes block 2 from the store
      held <- withFolderOf [] $ \folder -> do
        let made = chainPaying ["x0", "x1", "w0", "x3", "x4", "x5"]
        run <- followerIn folder noLookups (\_ -> pure ()) (madeSource made)
        forM_ made (follows run . (.checked))
        holding <- newEmptyMVar
        go <- newEmptyMVar
        reader <- async . withReader run.readers $ \follower -> do
          putMVar holding ()
          takeMVar go
          walletTransaction btcRegTest follower.wallet (txHash (coinbaseOf 2 0 "w0" 5000000000)) >>= orFail
        takeMVar holding
        undoing <- async (mapM_ (const (undoes run)) [1 .. 4 :: Int])
        threadDelay 100000
        waited <- isNothing <$> poll undoing
        putMVar go ()
        answer <- fmap (\tx -> tx.block) <$> wait reader
        wait undoing
        newest <- newestHeight . (\follower -> follower.wallet) <$> currentState run
        closeFollower run.readers
        pure (waited, answer, newest)
      held `shouldBe` (True, Just BlockRef {height = 2, position = 0}, 1)

  describe "readers that ask while the follower runs" $
    it "never fail a read through folds, merges, an undo below the folds and a rival branch" $ do
      failures <- withFolderOf [] $ \folder -> do
        -- 21 blocks that pay w0 to w3 and strangers, then the 6 newest
        -- leave (heights 15 to 20, of which 15 to 17 are folded), and a
        -- rival branch of 8 blocks takes heights 15 to 22
        let names = concat (replicate 6 ["w0", "x", "w1", "w2"]) <> ["w3"]
            made = chainPaying (take 21 names)
            rival = madeChain (addressKinds btcRegTest) mempty (made !! 14).hash 15 7 [[coinbaseOf h 7 name 5000000000] | (h, name) <- zip [15 ..] ["w3", "x", "w2", "w1", "x", "w0", "x", "w3"]]
        run <- followerIn folder noLookups (\_ -> pure ()) (madeSource (made <> rival))
        problems <- newIORef []
        moments <- newIORef (0 :: Int)
        stop <- newIORef False
        let note why = atomicModifyIORef' problems (\now -> (why : now, ()))
            ask = do
              done <- readIORef stop
              unless done $ do
                outcome <- withReader run.readers (runExceptT . answersOf)
                either note (\_ -> atomicModifyIORef' moments (\n -> (n + 1, ()))) outcome
                ask
        withAsync ask $ \reader -> do
          forM_ made (follows run . (.checked))
          mapM_ (const (undoes run)) [1 .. 6 :: Int]
          forM_ rival (follows run . (.checked))
          writeIORef stop True
          wait reader
        closeFollower run.readers
        (,) <$> readIORef problems <*> ((> 0) <$> readIORef moments)
      failures `shouldBe` ([], True)
  where
    heightsOf follower = do
      refs <- addressTxRefs follower.wallet (addressOfName btcRegTest "w0") >>= orFail
      pure [(ref.block.height, ref.block.position) | ref <- refs]
    answersOf follower = do
      let wallet = follower.wallet
      found <- forM ["w0", "w1", "w2", "w3"] $ \name -> do
        let address = addressOfName btcRegTest name
        refs <- ExceptT (addressTxRefs wallet address)
        _ <- ExceptT (addressUnspent btcRegTest wallet address)
        forM refs (\ref -> ExceptT (walletTransaction btcRegTest wallet ref.txid))
      seen <- ExceptT (seenAmong (walletSeen wallet) [keyOfName (addressKinds btcRegTest) name | name <- ["w0", "x"]])
      pure (length found, length seen)
