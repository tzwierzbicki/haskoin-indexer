{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The gate of the questions: how many it admits, how many heavy ones
-- run at once, the light ones that run at once, the two turns of a huge
-- one, the order in which those that wait get room or a turn, and the
-- turn of a question that throws or is stopped, the thread and the core
-- that a question runs on; and the weight of a question. The questions are
-- actions that the test holds in their turn until it lets them end.
module Haskoin.Indexer.Web.GateSpec (spec) where

import Control.Concurrent (forkIO, forkOn, killThread, myThreadId, newEmptyMVar, putMVar, takeMVar, threadCapability, tryReadMVar)
import Control.Exception (ErrorCall (..), finally, throwIO, try)
import Control.Monad (forM_, void)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.Maybe (listToMaybe)
import Data.Text qualified as T
import Haskoin.Indexer.Backoff (backstop, backstopSeconds, hang, retrying, waitFor)
import Haskoin.Indexer.Cores (ownCore)
import Haskoin.Indexer.Cores qualified as Cores
import Haskoin.Indexer.Hex (txHash)
import Haskoin.Indexer.RegtestAddresses (named)
import Haskoin.Indexer.Web.AddressText (Named (..))
import Haskoin.Indexer.Web.Gate (Gate, Weight (..), countsOf, inTurn, newGate, weightOf)
import Haskoin.Indexer.Web.Limits (WebLimits (..), defaultLimits)
import Haskoin.Indexer.Web.Routes (Paging (..), Question (..))
import System.Mem (performMajorGC)
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec = do
  gateSpec
  weightSpec

weightSpec :: Spec
weightSpec = describe "the weight of a question" $ do
  it "weighs a question about one transaction as light" $
    weightOf (Transactions [aTx]) `shouldBe` Light
  it "weighs a question about two transactions as heavy" $
    weightOf (Transactions [aTx, aTx]) `shouldBe` Heavy
  it "weighs the history of an address by pages of 100 as light" $
    weightOf (AddressTxs anAddress (Paging {limit = 100, offset = 0, start = Nothing})) `shouldBe` Light
  it "weighs the history of an address as heavy when the page ends past the 100th item" $
    weightOf (AddressTxs anAddress (Paging {limit = 100, offset = 1, start = Nothing})) `shouldBe` Heavy
  it "weighs the history of an address by pages of 5,000 as heavy" $
    weightOf (AddressTxs anAddress (Paging {limit = 5000, offset = 0, start = Nothing})) `shouldBe` Heavy
  it "weighs the history of an address as huge when the page ends past the 5,000th item" $
    weightOf (AddressTxs anAddress (Paging {limit = 5000, offset = 1, start = Nothing})) `shouldBe` Huge
  it "weighs the history of an address with no limit, a limit of 0, as huge" $
    weightOf (AddressTxs anAddress (Paging {limit = 0, offset = 0, start = Nothing})) `shouldBe` Huge
  it "weighs the balances of 5,001 addresses as huge" $
    weightOf (Balances (replicate 5001 (Named anAddress (T.pack "mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx")))) `shouldBe` Huge
  it "weighs the unspent outputs of two addresses with no limit as heavy, by their count" $
    weightOf (Unspents [anAddress, anAddress] (Paging {limit = 0, offset = 0, start = Nothing})) `shouldBe` Heavy
  where
    -- the coinbase of block 240 of the regtest chain
    aTx = txHash (T.pack "61cbe72c4f3cc9e66fd6ae6c00ca0d646050409588381f4ee595cc697f1d43c0")
    anAddress = named "mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx"

gateSpec :: Spec
gateSpec = describe "the gate" $ do
  it "runs a question at once when a turn is free" $ do
    gate <- newGate 1
    inTurn (admitting 1) gate Heavy (pure "answered") `shouldReturn` Just "answered"
  it "admits a question beyond the turns to run: it waits in the gate" $ do
    gate <- newGate 1
    _ <- held gate (admitting 2)
    _ <- forkIO (void (inTurn (admitting 2) gate Heavy (pure ())))
    waitAdmitted gate 2
    -- 2 questions in the gate, of which 1 runs, and none at the door
    countsOf gate `shouldReturn` (2, 1, 0)
  it "refuses a question after the wait when the gate holds as many as it admits, those that wait included" $ do
    gate <- newGate 1
    _ <- held gate (admitting 2)
    _ <- forkIO (void (inTurn (admitting 2) gate Heavy (pure ())))
    waitAdmitted gate 2
    inTurn (admitting 2) gate Heavy (pure ()) `shouldReturn` Nothing
  it "runs a question that waited for room once a question leaves" $ do
    gate <- newGate 1
    release <- held gate (admitting 1)
    answer <- newEmptyMVar
    _ <- forkIO (inTurn (admitting 1) {wait = backstopSeconds * 1000000} gate Heavy (pure "answered") >>= putMVar answer)
    release
    takeMVar answer `shouldReturn` Just "answered"
  it "gives room to the questions at the door in the order in which they came" $ do
    gate <- newGate 1
    release <- held gate (admitting 1)
    order <- newIORef []
    ends <- newEmptyMVar
    let question name = forkIO (inTurn (admitting 1) {wait = backstopSeconds * 1000000} gate Heavy (atomicModifyIORef' order (\names -> (names <> [name], ()))) >> putMVar ends ())
    mapM_ (\(name, door) -> question name >> waitAtDoor gate door) [("second", 1), ("third", 2)]
    release
    mapM_ (const (takeMVar ends)) [1, 2 :: Int]
    readIORef order `shouldReturn` ["second", "third"]
  it "leaves no question at the door after it refused one" $ do
    gate <- newGate 1
    _ <- held gate (admitting 1)
    _ <- inTurn (admitting 1) gate Heavy (pure ())
    countsOf gate `shouldReturn` (1, 1, 0)
  it "runs the admitted questions that wait in the order in which they came" $ do
    gate <- newGate 1
    release <- held gate (admitting 4)
    order <- newIORef []
    ends <- newEmptyMVar
    let question name = forkIO (inTurn (admitting 4) gate Heavy (atomicModifyIORef' order (\names -> (names <> [name], ()))) >> putMVar ends ())
    mapM_ (\(name, admitted) -> question name >> waitAdmitted gate admitted) [("second", 2), ("third", 3), ("fourth", 4)]
    release
    mapM_ (const (takeMVar ends)) [1 .. 3 :: Int]
    readIORef order `shouldReturn` ["second", "third", "fourth"]
  it "runs a light question at once when every turn to run is taken" $ do
    gate <- newGate 1
    _ <- held gate (admitting 2)
    -- bounded, so that a light question that waits fails the test
    timeout (backstopSeconds * 1000000) (inTurn (admitting 2) gate Light (pure "answered")) `shouldReturn` Just (Just "answered")
  it "counts a light question that runs among those admitted" $ do
    gate <- newGate 1
    _ <- held gate (admitting 1)
    inTurn (admitting 1) gate Light (pure ()) `shouldReturn` Nothing
  it "runs a light question that waited at the door as soon as it gets room" $ do
    gate <- newGate 1
    release <- held gate (admitting 1)
    answer <- newEmptyMVar
    _ <- forkIO (inTurn (admitting 1) {wait = backstopSeconds * 1000000} gate Light (pure "answered") >>= putMVar answer)
    waitAtDoor gate 1
    release
    takeMVar answer `shouldReturn` Just "answered"
  it "runs two huge questions at once in four turns, and a third one waits" $ do
    gate <- newGate 4
    mapM_ (\_ -> heldAs Huge gate (admitting 3)) [1, 2 :: Int]
    _ <- forkIO (void (inTurn (admitting 3) gate Huge (pure ())))
    waitAdmitted gate 3
    -- 3 questions in the gate, whose 2 that run take 2 turns each
    countsOf gate `shouldReturn` (3, 4, 0)
  it "runs a heavy question at once in the turn that a huge one leaves free" $ do
    gate <- newGate 3
    _ <- heldAs Huge gate (admitting 2)
    -- bounded, so that a heavy question that waits fails the test
    timeout (backstopSeconds * 1000000) (inTurn (admitting 2) gate Heavy (pure "answered")) `shouldReturn` Just (Just "answered")
  it "runs a heavy question after a huge one that came before it and waits for its second turn" $ do
    gate <- newGate 2
    release <- held gate (admitting 3)
    order <- newIORef []
    ends <- newEmptyMVar
    let question (name, weight) = forkIO (inTurn (admitting 3) gate weight (atomicModifyIORef' order (\names -> (names <> [name], ()))) >> putMVar ends ())
    mapM_ (\(asked, admitted) -> question asked >> waitAdmitted gate admitted) [(("huge", Huge), 2), (("heavy", Heavy), 3)]
    release
    mapM_ (const (takeMVar ends)) [1, 2 :: Int]
    readIORef order `shouldReturn` ["huge", "heavy"]
  it "runs a huge question in a gate of one turn" $ do
    gate <- newGate 1
    timeout (backstopSeconds * 1000000) (inTurn (admitting 1) gate Huge (pure "answered")) `shouldReturn` Just (Just "answered")
  it "gives back the turn of a question that throws" $ do
    gate <- newGate 1
    _ <- try @ErrorCall (inTurn (admitting 1) gate Heavy (throwIO (ErrorCall "a failure in the question")))
    inTurn (admitting 1) gate Heavy (pure "answered") `shouldReturn` Just "answered"
  it "runs a light or heavy question on the thread that asks it, held on its core, and a huge one on a thread that no core holds" $ do
    gate <- newGate 4
    core <- freeCore
    seen <- newEmptyMVar
    _ <- forkOn core (mapM (\weight -> inTurn (admitting 4) gate weight (myThreadId >>= threadCapability)) [Light, Heavy, Huge] >>= putMVar seen)
    map (fmap snd) <$> takeMVar seen `shouldReturn` [Just True, Just True, Just False]
  it "runs a heavy question on another core when a heavy question runs on the core of the thread that asks it" $ do
    gate <- newGate 4
    core <- freeCore
    running <- newEmptyMVar
    released <- newEmptyMVar
    _ <- forkOn core (void (inTurn (admitting 4) gate Heavy (putMVar running () >> takeMVar released)))
    takeMVar running
    seen <- newEmptyMVar
    _ <- forkOn core (inTurn (admitting 4) gate Heavy ownCore >>= putMVar seen)
    other <- takeMVar seen
    putMVar released ()
    other `shouldSatisfy` maybe False (/= core)
  forM_ [("heavy", Heavy), ("huge", Huge)] $ \(name, weight) -> it ("stops a " <> name <> " question that waited for its turn and runs now when its asker is stopped, and frees its turn once it ended") $ do
    gate <- newGate 1
    release <- held gate (admitting 2)
    running <- newEmptyMVar
    ended <- newEmptyMVar
    asker <- forkIO (void (inTurn (admitting 2) gate weight ((putMVar running () >> hang) `finally` putMVar ended ())))
    waitAdmitted gate 2
    release
    takeMVar running
    killThread asker
    waitAdmitted gate 0
    -- the question ended before its turn came back
    tryReadMVar ended `shouldReturn` Just ()
    countsOf gate `shouldReturn` (0, 0, 0)
  it "gives the error of a question that waited for its turn to the thread that asked it, and its turn back" $ do
    gate <- newGate 1
    release <- held gate (admitting 2)
    outcome <- newEmptyMVar
    _ <- forkIO (try @ErrorCall (inTurn (admitting 2) gate Heavy (throwIO (ErrorCall "a failure in the question") :: IO ())) >>= putMVar outcome)
    waitAdmitted gate 2
    release
    takeMVar outcome `shouldReturn` Left (ErrorCall "a failure in the question")
    countsOf gate `shouldReturn` (0, 0, 0)
  it "stops the thread of a question whose asker is stopped while it runs, and frees its turns once that thread ended" $ do
    gate <- newGate 4
    running <- newEmptyMVar
    ended <- newEmptyMVar
    asker <- forkIO (void (inTurn (admitting 4) gate Huge ((putMVar running () >> hang) `finally` putMVar ended ())))
    takeMVar running
    killThread asker
    waitAdmitted gate 0
    -- the thread of the question ended before its turns came back
    tryReadMVar ended `shouldReturn` Just ()
    countsOf gate `shouldReturn` (0, 0, 0)
  it "gives the turn of a question stopped while it waits to the one after it" $ do
    gate <- newGate 1
    release <- held gate (admitting 3)
    stopped <- forkIO (void (inTurn (admitting 3) gate Heavy (pure ())))
    waitAdmitted gate 2
    answer <- newEmptyMVar
    _ <- forkIO (inTurn (admitting 3) gate Heavy (pure "answered") >>= putMVar answer)
    waitAdmitted gate 3
    killThread stopped
    -- the stopped question leaves in its own thread, after killThread
    waitAdmitted gate 2
    -- the stopped question left: 2 in the gate, of which 1 runs
    countsOf gate `shouldReturn` (2, 1, 0)
    release
    takeMVar answer `shouldReturn` Just "answered"
  it "gives the room of a question stopped at the door to the one after it" $ do
    gate <- newGate 1
    release <- held gate (admitting 1)
    stopped <- forkIO (void (inTurn (admitting 1) {wait = backstopSeconds * 1000000} gate Heavy (pure ())))
    waitAtDoor gate 1
    answer <- newEmptyMVar
    _ <- forkIO (inTurn (admitting 1) {wait = backstopSeconds * 1000000} gate Heavy (pure "answered") >>= putMVar answer)
    waitAtDoor gate 2
    killThread stopped
    waitAtDoor gate 1
    release
    takeMVar answer `shouldReturn` Just "answered"
  it "is empty when every question has ended" $ do
    gate <- newGate 1
    release <- held gate (admitting 3)
    ends <- newEmptyMVar
    mapM_ (\admitted -> forkIO (inTurn (admitting 3) gate Heavy (pure ()) >> putMVar ends ()) >> waitAdmitted gate admitted) [2, 3]
    release
    mapM_ (const (takeMVar ends)) [1, 2 :: Int]
    countsOf gate `shouldReturn` (0, 0, 0)

-- | A core that no heavy question works on. The questions that other
-- examples left in their turn hold their cores until a collection ends
-- them.
freeCore :: IO Int
freeCore = do
  performMajorGC
  backstop "a core that no question works on" . retrying $ do
    cores <- Cores.claimFree 1
    listToMaybe cores <$ mapM_ Cores.release cores

-- | The bounds of the routes with so many questions admitted, and a wait
-- for room of 1 ms.
admitting :: Int -> WebLimits
admitting count = defaultLimits {atOnce = count, wait = 1000}

-- | A heavy question that takes a turn and keeps it: the action that
-- lets it end, once it runs.
held :: Gate -> WebLimits -> IO (IO ())
held = heldAs Heavy

-- | A question of a weight that takes its turns and keeps them: the
-- action that lets it end, once it runs.
heldAs :: Weight -> Gate -> WebLimits -> IO (IO ())
heldAs weight gate limits = do
  running <- newEmptyMVar
  released <- newEmptyMVar
  _ <- forkIO (void (inTurn limits gate weight (putMVar running () >> takeMVar released)))
  takeMVar running
  pure (putMVar released ())

-- | Waits until a gate holds so many questions, those that run and those
-- that wait to run, or fails at the backstop.
waitAdmitted :: Gate -> Int -> IO ()
waitAdmitted gate count = waitUntil ("the gate never held " <> show count <> " questions") (\(admitted, _, _) -> admitted == count) gate

-- | Waits until so many questions wait for room at the door of a gate,
-- or fails at the backstop.
waitAtDoor :: Gate -> Int -> IO ()
waitAtDoor gate count = waitUntil (show count <> " questions never waited at the door") (\(_, _, door) -> door == count) gate

-- | Waits until the counts of a gate pass a test, which it reads again
-- with a growing pause ('waitFor'), or fails with a message.
waitUntil :: String -> ((Int, Int, Int) -> Bool) -> Gate -> IO ()
waitUntil message passes gate = void (waitFor message passes (countsOf gate))
