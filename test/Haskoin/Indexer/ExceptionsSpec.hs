-- | The failures that the program catches, and the stops that it lets
-- through.
module Haskoin.Indexer.ExceptionsSpec (spec) where

import Control.Concurrent (forkIO, newEmptyMVar, putMVar, takeMVar, threadDelay, throwTo)
import Control.Exception (AsyncException (..), displayException, try)
import Haskoin.Indexer.Exceptions (trySync)
import Test.Hspec

spec :: Spec
spec = describe "trySync" $ do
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
