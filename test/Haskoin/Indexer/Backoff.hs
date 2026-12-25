-- | How a spec waits for something that it cannot hear as an event: it
-- looks again, with a pause that starts at 20 ms and doubles up to
-- 250 ms, until what it waits for holds. A spec passes or fails on what
-- it sees, never on how long it took: the one clock here is a backstop
-- of 'backstopSeconds', whose end is always a failure, so that a wait
-- that never ends turns into a failure with a message instead of a hang.
-- The backstop is generous on purpose, for a slow or loaded machine.
--
-- The one module of the tests that calls 'threadDelay': a check of CI
-- refuses it, and any read of a clock, in every other file of the tests.
-- A pause that a spec needs comes from here, under a name that says why.
module Haskoin.Indexer.Backoff
  ( waitFor,
    waitUntil,
    retrying,
    backstop,
    backstopSeconds,
    blockedOnStm,
    blockedOnMVar,
    childOf,
    newChildOf,
    asleep,
    hang,
    stagger,
    meeting,
  )
where

import Control.Concurrent (ThreadId, threadDelay)
import Control.Concurrent.STM (atomically, check, modifyTVar', newTVarIO, readTVar)
import Control.Exception (IOException, try)
import Control.Monad (forever)
import GHC.Conc (BlockReason (..), ThreadStatus (..), threadStatus)
import GHC.Stack (HasCallStack)
import System.IO (readFile')
import System.Info (arch)
import System.Posix.Types (ProcessID)
import System.Timeout (timeout)
import Test.Hspec (expectationFailure)
import Text.Read (readMaybe)

-- | The seconds after which a wait that has not seen what it waits for
-- fails: never the expected end of a wait.
backstopSeconds :: Int
backstopSeconds = 300

-- | Runs an action, and fails with a message, at the line of the call,
-- if it has not ended after 'backstopSeconds'.
backstop :: (HasCallStack) => String -> IO a -> IO a
backstop what action =
  timeout (backstopSeconds * 1000000) action >>= \case
    Just value -> pure value
    -- The first one throws, with the line; the second gives the type
    Nothing -> expectationFailure why >> fail why
  where
    why = "A spec waited " <> show backstopSeconds <> " seconds for " <> what <> "."

-- | Runs an action again, with a pause between two runs that grows from
-- 20 ms to 250 ms, until it gives a value that meets a condition, and
-- gives that value; fails after 'backstopSeconds'.
waitFor :: (HasCallStack) => String -> (a -> Bool) -> IO a -> IO a
waitFor what holds action = backstop what (retrying ((\value -> if holds value then Just value else Nothing) <$> action))

-- | Runs an action again, with a pause between two runs that grows from
-- 20 ms to 250 ms, until it gives a value; with no backstop, for a wait
-- on another process that may hold a lock for as long as a spec runs.
retrying :: IO (Maybe a) -> IO a
retrying action = go 20000
  where
    go pause = action >>= maybe (threadDelay pause >> go (min 250000 (pause * 2))) pure

-- | 'waitFor' of a condition.
waitUntil :: (HasCallStack) => String -> IO Bool -> IO ()
waitUntil what condition = () <$ waitFor what id condition

-- | Waits until a thread waits in a transaction of STM for a change, or
-- has ended: whether it waits. A thread that waits for a lock of STM, as
-- a take of a room or a reader's hold does, waits there and nowhere else.
blockedOnStm :: (HasCallStack) => ThreadId -> IO Bool
blockedOnStm = blockedOn BlockedOnSTM

-- | 'blockedOnStm' for a thread that waits for an 'MVar'.
blockedOnMVar :: (HasCallStack) => ThreadId -> IO Bool
blockedOnMVar = blockedOn BlockedOnMVar

blockedOn :: (HasCallStack) => BlockReason -> ThreadId -> IO Bool
blockedOn reason thread = (== ThreadBlocked reason) <$> waitFor ("a thread to wait (" <> show reason <> ") or to end") settled (threadStatus thread)
  where
    settled status = status `elem` [ThreadBlocked reason, ThreadFinished, ThreadDied]

-- | A child process of a process now, if it has one, as the system names
-- it in @\/proc\/PID\/task\/PID\/children@; 'Nothing' too once the process
-- has ended.
childOf :: ProcessID -> IO (Maybe ProcessID)
childOf pid = do
  read' <- try @IOException (readFile' ("/proc/" <> show pid <> "/task/" <> show pid <> "/children"))
  pure $ case words <$> read' of
    Right (child : _) -> readMaybe child
    _ -> Nothing

-- | Waits until a process that runs a loop of short children, as the
-- shell of a stand-in node does (@while :; do sleep 0.1; done@), runs a
-- child that is not the one given: the shell has passed the end of a
-- command since. A shell runs the trap of a signal that came during a
-- command at its end, so a signal sent before the wait began has been
-- handled once this gives. 'Nothing' once the process has ended.
newChildOf :: (HasCallStack) => ProcessID -> Maybe ProcessID -> IO (Maybe ProcessID)
newChildOf pid seen = do
  let alive = doesExist ("/proc/" <> show pid <> "/cmdline")
  waitFor "a stand-in program to start a new child, or to end" (\(child, living) -> not living || (child /= Nothing && child /= seen)) ((,) <$> childOf pid <*> alive)
    >>= \(child, living) -> pure (if living then child else Nothing)
  where
    doesExist path = either (const False) (not . null) <$> try @IOException (readFile' path)

-- | Waits until a process sleeps in the call of the system that a
-- program of @sleep@ makes once it has started (@nanosleep@ or
-- @clock_nanosleep@, as @\/proc\/PID\/syscall@ names it by number), or
-- has ended: whether it sleeps. The start of the program, which reads
-- its locale and opens files, is then over.
asleep :: (HasCallStack) => ProcessID -> IO Bool
asleep pid = (== Just True) <$> waitFor "a program to sleep, or to end" (/= Just False) state
  where
    sleeps = case arch of
      "aarch64" -> ["101", "115"]
      _ -> ["35", "230"]
    -- Just whether it sleeps; Nothing once it has ended
    state = do
      read' <- try @IOException (readFile' ("/proc/" <> show pid <> "/syscall"))
      pure $ case words <$> read' of
        Right (number : _) -> Just (number `elem` sleeps)
        Right [] -> Nothing
        Left _ -> Nothing

-- | Waits for ever, until an exception from another thread ends the
-- wait: the body of a thread that a spec stops, or that must be stopped.
hang :: IO a
hang = forever (threadDelay 1000000)

-- | A pause of so many microseconds, in a job of a spec that runs jobs
-- at once, to change the order in which they end. It widens a race that
-- the spec looks for; the spec passes or fails on what the jobs give,
-- never on the pause.
stagger :: Int -> IO ()
stagger = threadDelay

-- | An action that returns once as many threads as the count run it:
-- threads that run it one after the other never all return.
meeting :: Int -> IO (IO ())
meeting count = do
  arrived <- newTVarIO 0
  pure $ do
    atomically (modifyTVar' arrived (+ 1))
    atomically (readTVar arrived >>= check . (>= count))
