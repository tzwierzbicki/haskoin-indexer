{-# LANGUAGE CApiFFI #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Managed.Spawn
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : Linux
--
-- The start of the node that the indexer runs, and the wait for its end.
--
-- == The problem
--
-- The node of the whole index outlives an indexer that was killed, on
-- purpose: its files are safe, and the next start takes it again
-- ("Haskoin.Indexer.Managed.Node"). The node of wallet mode must not: the
-- indexer alone deletes its blocks once it has read them, and a node that
-- runs on without it keeps every new block until the drive is full. So
-- that node asks the system for SIGTERM at the end of its parent
-- (@prctl(PR_SET_PDEATHSIG)@), on which it stops cleanly, as on its
-- command @stop@. The call must come in the child, between @fork@ and
-- @exec@, where the package @process@ has no hook.
--
-- == The design
--
-- One function in C, @haskoin_indexer_spawn@, starts the node of either
-- mode: @cbits\/haskoin_indexer_spawn.h@ gives its steps and their order.
-- The whole index passes no signal, and its node is what it was with
-- @process@: the same arguments, environment, folder, session and
-- streams, but for its standard input, @\/dev\/null@ instead of a closed
-- descriptor, which a node does not read.
--
-- The system sends the signal when the /thread/ that made the child ends,
-- not only the process. 'startChild' therefore makes each child from a
-- bound thread of its own ('forkOS'), which then waits for the child's
-- end in a @safe@ call, masked against every exception, and that nothing
-- can cancel: no 'Control.Concurrent.ThreadId' of it leaves this module.
-- The end of the wait fills the child's 'ended'.
--
-- Rejected: the package @process@ with a wrapper program that sets the
-- signal and then runs the node (@setpriv --pdeathsig@). The signal would
-- follow the wrapper's parent, the thread of @process@, which ends; and
-- @setpriv@ does not check that the parent still lives.
module Haskoin.Indexer.Managed.Spawn
  ( -- * A child of the indexer
    Program (..),
    Child (..),
    startChild,

    -- * The calls, for the tests
    spawnHere,
    waitHere,
  )
where

import Control.Concurrent (MVar, forkOS, newEmptyMVar, putMVar, takeMVar)
import Control.Exception (SomeException, throwIO, try, uninterruptibleMask_)
import Data.Foldable (for_)
import Foreign.C.Error (Errno (..), errnoToIOError)
import Foreign.C.String (CString, withCString)
import Foreign.C.Types (CInt (..))
import Foreign.Marshal.Alloc (alloca)
import Foreign.Marshal.Array (withArray0)
import Foreign.Marshal.Utils (withMany)
import Foreign.Ptr (Ptr, nullPtr)
import Foreign.Storable (peek)
import System.Posix.Process.Internals (decipherWaitStatus)
import System.Posix.Process (ProcessStatus)
import System.Posix.Signals (Signal)
import System.Posix.Types (CPid (..), ProcessID)

-- | A program to start as a child of the indexer.
data Program = Program
  { -- | its path, as @execv@ takes it: the @PATH@ is not searched
    path :: !FilePath,
    -- | its arguments, after its path, which is its first
    arguments :: ![String],
    -- | the file of its standard output and error, truncated first
    errors :: !FilePath,
    -- | the signal that it gets at the end of the thread that made it,
    -- or 'Nothing'
    deathSignal :: !(Maybe Signal)
  }
  deriving (Eq, Show)

-- | A child that runs, and the bound thread that waits for it.
data Child = Child
  { pid :: !ProcessID,
    -- | filled when the process has ended and has been reaped
    ended :: !(MVar ())
  }

-- | Starts a program from a bound thread of its own, which then waits
-- for its end: see the head of the module. Throws an 'IOError' when the
-- program does not run, with the call and the system's reason, once the
-- child that failed is reaped.
--
-- The answer comes once the program runs, or failed to: the wait for it
-- takes no interruption, so that no child is made that the caller does
-- not learn of.
startChild :: Program -> IO Child
startChild program = do
  answer <- newEmptyMVar
  ended <- newEmptyMVar
  -- Masked from the first instruction of the thread: an exception would
  -- end it, and with it the child that it made
  _ <- uninterruptibleMask_ . forkOS $ do
    made <- try @SomeException (spawnHere program)
    putMVar answer made
    for_ made $ \pid -> waitHere pid >> putMVar ended ()
  uninterruptibleMask_ (takeMVar answer) >>= either throwIO (\pid -> pure Child {pid, ended})

-- | Starts a program as a child of the calling thread, with the steps of
-- @haskoin_indexer_spawn@. With a death signal, the child gets it when
-- the calling thread ends: call it from a bound thread that lives as long
-- as the child, as 'startChild' does.
spawnHere :: Program -> IO ProcessID
spawnHere program =
  withMany withCString (program.path : program.arguments) $ \strings ->
    withArray0 nullPtr strings $ \vector ->
      withCString program.path $ \path ->
        withCString program.errors $ \errors ->
          alloca $ \step -> alloca $ \failure -> do
            pid <- c_spawn path vector errors (maybe 0 id program.deathSignal) step failure
            if pid > 0
              then pure pid
              else do
                at <- peek step
                errno <- peek failure
                throwIO (failureOf program at (Errno errno))

-- | Waits for the end of a child of this process, from any thread, and
-- gives how it ended, or 'Nothing' when it is not a child that runs or
-- has ended unreaped. A @safe@ call: other threads run meanwhile.
waitHere :: ProcessID -> IO (Maybe ProcessStatus)
waitHere pid = alloca $ \status -> do
  waited <- c_wait pid status
  if waited == 0 then Just <$> (decipherWaitStatus =<< peek status) else pure Nothing

-- | The error of a step of the start that failed. A program that does not
-- run is said as the package @process@ said it, so that its message
-- stays what it was: the path, @createProcess: execvp@, and the reason.
failureOf :: Program -> CInt -> Errno -> IOError
failureOf program step errno = case step of
  1 -> errnoToIOError "openFile" errno Nothing (Just "/dev/null")
  2 -> errnoToIOError "openBinaryFile" errno Nothing (Just program.errors)
  3 -> start "pipe"
  4 -> start "fork"
  5 -> start "the child before exec"
  _ -> start "execvp"
  where
    start call = errnoToIOError ("createProcess: " <> call) errno Nothing (Just program.path)

-- | @haskoin_indexer_spawn@, in @cbits\/haskoin_indexer_spawn.c@.
-- @safe@: it forks, and waits for the @exec@ of the child.
foreign import capi safe "haskoin_indexer_spawn.h haskoin_indexer_spawn"
  c_spawn :: CString -> Ptr CString -> CString -> CInt -> Ptr CInt -> Ptr CInt -> IO CPid

-- | @haskoin_indexer_wait@: @waitpid@ again after a signal.
foreign import capi safe "haskoin_indexer_spawn.h haskoin_indexer_wait"
  c_wait :: CPid -> Ptr CInt -> IO CInt
