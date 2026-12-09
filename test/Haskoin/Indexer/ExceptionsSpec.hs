-- | The failures that the program catches, and the stops that it lets
-- through.
module Haskoin.Indexer.ExceptionsSpec (spec) where

import Control.Concurrent (forkIO, newEmptyMVar, putMVar, takeMVar, threadDelay, throwTo)
import Control.Exception (AsyncException (..), IOException, displayException, try)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Haskoin.Indexer.Exceptions (closeEach, finallyEach, trySync)
import Test.Hspec

spec :: Spec
spec = do
  describe "trySync" $ do
    it "gives the failure that the action throws itself" $
      either displayException (const "no failure") <$> trySync (ioError (userError "no room"))
        `shouldReturn` "user error (no room)"
    it "lets through a stop that another thread throws, as on Ctrl-C" $ do
      inside <- newEmptyMVar
      outcome <- newEmptyMVar
      thread <- forkIO $ do
        ended <- try (trySync (putMVar inside () >> threadDelay 10000000))
        putMVar outcome (either (\(stop :: AsyncException) -> show stop) (const "caught by trySync") ended)
      takeMVar inside
      throwTo thread UserInterrupt
      takeMVar outcome `shouldReturn` "user interrupt"
  describe "closeEach" $ do
    it "runs each close once, also those after a close that fails: 1, 2 and 3" $ do
      ran <- newIORef []
      let close n = modifyIORef' ran (n :)
      _ <- try @IOException (closeEach [close 1 >> ioError (userError "no room"), close 2, close (3 :: Int)])
      reverse <$> readIORef ran `shouldReturn` [1, 2, 3]
    it "throws the failure of the first close that fails" $
      either (\(failure :: IOException) -> displayException failure) (const "no failure")
        <$> try (closeEach [pure (), ioError (userError "no room"), ioError (userError "busy")])
        `shouldReturn` "user error (no room)"
  describe "finallyEach" $ do
    it "runs each close after an action that fails, and throws the action's failure, not the failure of a close" $ do
      ran <- newIORef []
      let close n = modifyIORef' ran (n :)
      outcome <- try (ioError (userError "the action failed") `finallyEach` [close 1 >> ioError (userError "no room"), close (2 :: Int)])
      (,) (either (\(failure :: IOException) -> displayException failure) (const "no failure") outcome) . reverse <$> readIORef ran
        `shouldReturn` ("user error (the action failed)", [1, 2])
    it "runs each close after a stop that another thread throws, and lets the stop through" $ do
      inside <- newEmptyMVar
      outcome <- newEmptyMVar
      closed <- newIORef False
      thread <- forkIO $ do
        ended <- try ((putMVar inside () >> threadDelay 10000000) `finallyEach` [modifyIORef' closed (const True)])
        putMVar outcome (either (\(stop :: AsyncException) -> show stop) (const "no stop") ended)
      takeMVar inside
      throwTo thread UserInterrupt
      (,) <$> takeMVar outcome <*> readIORef closed `shouldReturn` ("user interrupt", True)
    it "gives the action's value after its closes" $ do
      ran <- newIORef []
      value <- pure (7 :: Int) `finallyEach` [modifyIORef' ran ("closed" :)]
      (,) value <$> readIORef ran `shouldReturn` (7, ["closed"])
    it "throws the failure of the first close that fails after an action that did not fail" $
      either (\(failure :: IOException) -> displayException failure) (const "no failure")
        <$> try (pure () `finallyEach` [ioError (userError "no room"), ioError (userError "busy")])
        `shouldReturn` "user error (no room)"
