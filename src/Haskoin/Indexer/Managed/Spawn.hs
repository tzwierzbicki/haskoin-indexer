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
--
-- == The confinement
--
-- The same function confines the child before its @exec@, when the
-- t'Program' has a t'Confinement': Landlock lets it reach only the paths of
-- its rule, each with its t'Reach', and a filter of system calls refuses
-- it Unix sockets. The confinement holds for the program and for every
-- program that it starts. "Haskoin.Indexer.Managed.Confine" says why, and
-- makes the rule of a node. The C function maps each kind of path to the
-- rights of Landlock that the running kernel knows, so the rule here
-- names no right, and stays the same on every kernel.
--
-- 'probeHere' asks whether the system confines a child, from a child of
-- its own that makes the calls and ends: a filter of system calls around
-- the indexer that ends a process which makes them ends that child, not
-- the indexer.
module Haskoin.Indexer.Managed.Spawn
  ( -- * A child of the indexer
    Program (..),
    Child (..),
    startChild,

    -- * Its confinement
    Confinement (..),
    Grant (..),
    Reach (..),
    ConfineFailure (..),
    Probe (..),
    Call (..),
    How (..),
    probeHere,

    -- * The calls, for the tests
    spawnHere,
    waitHere,
  )
where

import Control.Concurrent (MVar, forkOS, newEmptyMVar, putMVar, takeMVar)
import Control.Exception (Exception (..), SomeException, throwIO, toException, try, uninterruptibleMask_)
import Data.Foldable (for_)
import Foreign.C.Error (Errno (..), errnoToIOError, getErrno)
import Foreign.C.String (CString, withCString)
import Foreign.C.Types (CInt (..))
import Foreign.Marshal.Alloc (alloca)
import Foreign.Marshal.Array (withArray, withArray0)
import Foreign.Marshal.Utils (withMany)
import Foreign.Ptr (Ptr, nullPtr)
import Foreign.Storable (peek)
import GHC.IO.Exception (IOException (..))
import System.Posix.Process (ProcessStatus)
import System.Posix.Process.Internals (decipherWaitStatus)
import System.Posix.Signals (Signal, sigSYS)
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
    deathSignal :: !(Maybe Signal),
    -- | how the child is confined, or 'Nothing' for not at all
    confinement :: !(Maybe Confinement)
  }
  deriving (Eq, Show)

-- | The confinement of a child, as this system gives it
-- ("Haskoin.Indexer.Managed.Confine").
data Confinement = Confinement
  { -- | the Landlock ABI of the running kernel, as 'probeHere' gives it
    abi :: !Int,
    -- | whether the filter of Unix sockets is set, which this build has
    -- for some processors only
    filtered :: !Bool,
    -- | the paths that the child may reach: nothing else
    rule :: ![Grant]
  }
  deriving (Eq, Show)

-- | A path of a rule, and what the child may do with it, and below it
-- for a folder.
data Grant = Grant
  { path :: !FilePath,
    reach :: !Reach
  }
  deriving (Eq, Show)

-- | What a confined child may do with a path: the kinds of
-- @haskoin_indexer_spawn.h@. A path that is a file takes the rights of
-- its kind that apply to a file.
data Reach
  = -- | read its files, list its folders
    ReadOnly
  | -- | that, and run its programs
    ReadRun
  | -- | read, write, truncate, make, remove, rename and link files and
    -- folders, but run nothing and make no device
    ReadWrite
  deriving (Eq, Show)

-- | A call of the confinement.
data Call
  = -- | the question of the Landlock ABI of the kernel
    Query
  | -- | the Landlock ruleset
    Ruleset
  | -- | the rule of a path
    Rule !FilePath
  | -- | no new privileges, which Landlock and the filter need
    Privileges
  | -- | the ruleset made the child's own
    Restrict
  | -- | the filter of Unix sockets
    Filter
  | -- | none: the child of the probe ended between two calls
    Between
  deriving (Eq, Show)

-- | How a call of the confinement failed.
data How
  = -- | the system refused it, with this reason
    Refused !String
  | -- | the system ended the process that made it, by this signal: a
    -- filter of system calls around the indexer does that
    Ended !Signal
  deriving (Eq, Show)

-- | A child that could not be confined, and so was not started: the call
-- that failed, and how.
data ConfineFailure = ConfineFailure !Call !How
  deriving (Eq, Show)

-- | A sentence after "The indexer cannot run PATH: ", or after "The node
-- did not start: ". It names @--node@: a node that the user runs is the
-- way to run one on such a system, and the indexer does not confine it.
instance Exception ConfineFailure where
  displayException (ConfineFailure call how) =
    "it cannot be confined: " <> describeCall <> " " <> describeHow <> ". To run a node yourself instead, give its folder with --node"
    where
      describeCall = case call of
        Query -> "the question of its Landlock ABI"
        Ruleset -> "landlock_create_ruleset"
        Rule path -> "the rule of " <> path
        Privileges -> "prctl(PR_SET_NO_NEW_PRIVS)"
        Restrict -> "landlock_restrict_self"
        Filter -> "the filter of Unix sockets"
        Between -> "the probe of the confinement"
      describeHow = case how of
        Refused why -> "failed (" <> why <> ")"
        Ended signal
          | signal == sigSYS -> "was ended by a filter of system calls (SIGSYS)"
          | otherwise -> "was ended by the signal " <> show signal

-- | What 'probeHere' found.
data Probe = Probe
  { -- | the Landlock ABI of the kernel, 0 when it gives none
    abi :: !Int,
    -- | whether this build has the filter of Unix sockets for this
    -- processor
    filterBuilt :: !Bool,
    -- | the first call that failed, or that the child of the probe ended
    -- in, and how
    stopped :: !(Maybe (Call, How))
  }
  deriving (Eq, Show)

-- | A child that runs, and the bound thread that waits for it.
data Child = Child
  { pid :: !ProcessID,
    -- | filled when the process has ended and has been reaped
    ended :: !(MVar ())
  }

-- | Starts a program from a bound thread of its own, which then waits
-- for its end: see the head of the module. Throws an t'IOError' when the
-- program does not run, with the call and the system's reason, or a
-- t'ConfineFailure' when it cannot be confined, once the child that
-- failed is reaped.
--
-- The answer comes once the program runs, or failed to: the wait for it
-- takes no interruption, so that no child is made that the caller does
-- not learn of. A program that runs has its arguments in
-- @\/proc\/PID\/cmdline@ by then, by which the indexer knows its node, or
-- has ended already (step 14 of @haskoin_indexer_spawn.h@).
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
          withMany withCString (map (.path) rule) $ \paths ->
            withArray paths $ \pathVector ->
              withArray (map reachOf rule) $ \reaches ->
                alloca $ \step -> alloca $ \failure -> alloca $ \which -> do
                  pid <- c_spawn path vector errors (maybe 0 id program.deathSignal) abi filtered (fromIntegral (length rule)) pathVector reaches step failure which
                  if pid > 0
                    then pure pid
                    else do
                      at <- peek step
                      errno <- peek failure
                      index <- peek which
                      throwIO (failureOf program at (Errno errno) (fromIntegral index))
  where
    rule = maybe [] (.rule) program.confinement
    abi = maybe 0 (fromIntegral . (.abi)) program.confinement
    filtered = maybe 0 (\confinement -> if confinement.filtered then 1 else 0) program.confinement
    reachOf :: Grant -> CInt
    reachOf grant = case grant.reach of
      ReadOnly -> 1
      ReadRun -> 2
      ReadWrite -> 3

-- | Waits for the end of a child of this process, from any thread, and
-- gives how it ended, or 'Nothing' when it is not a child that runs or
-- has ended unreaped. A @safe@ call: other threads run meanwhile.
waitHere :: ProcessID -> IO (Maybe ProcessStatus)
waitHere pid = alloca $ \status -> do
  waited <- c_wait pid status
  if waited == 0 then Just <$> (decipherWaitStatus =<< peek status) else pure Nothing

-- | Whether this system confines a child: see the head of the module,
-- and @haskoin_indexer_probe@. Throws an t'IOError' when it cannot make
-- the child that it asks.
probeHere :: IO Probe
probeHere =
  alloca $ \abi -> alloca $ \built -> alloca $ \step -> alloca $ \failure -> alloca $ \signal -> do
    made <- c_probe abi built step failure signal
    if made /= 0
      then getErrno >>= \errno -> ioError (errnoToIOError "createProcess: fork" errno Nothing Nothing)
      else do
        ended <- peek signal
        how <- if ended /= 0 then pure (Ended ended) else Refused . reason . Errno <$> peek failure
        call <- (`lookup` probeCalls) <$> peek step
        let stopped = if ended /= 0 then Just (maybe Between id call, how) else fmap (,how) call
        Probe <$> (fromIntegral <$> peek abi) <*> ((/= 0) <$> peek built) <*> pure stopped
  where
    -- The steps of haskoin_indexer_spawn.h that the probe makes. 0 says
    -- that every call worked, or, with a signal, that none was under way
    probeCalls :: [(CInt, Call)]
    probeCalls = [(7, Query), (8, Ruleset), (10, Privileges), (11, Restrict), (12, Filter)]

-- | The system's words for an error number, as @strerror@ gives them.
reason :: Errno -> String
reason errno = (errnoToIOError "" errno Nothing Nothing).ioe_description

-- | The error of a step of the start that failed, given the index of the
-- path of the rule for that step. A program that does not run is said
-- as the package @process@ said it, so that its message stays what it
-- was: the path, @createProcess: execvp@, and the reason.
failureOf :: Program -> CInt -> Errno -> Int -> SomeException
failureOf program step errno which = case step of
  1 -> toException (errnoToIOError "openFile" errno Nothing (Just "/dev/null"))
  2 -> toException (errnoToIOError "openBinaryFile" errno Nothing (Just program.errors))
  3 -> start "pipe"
  4 -> start "fork"
  5 -> start "the child before exec"
  8 -> confining Ruleset
  9 -> confining (Rule (maybe "" (\confinement -> (confinement.rule !! which).path) program.confinement))
  10 -> confining Privileges
  11 -> confining Restrict
  12 -> confining Filter
  _ -> start "execvp"
  where
    start call = toException (errnoToIOError ("createProcess: " <> call) errno Nothing (Just program.path))
    confining call = toException (ConfineFailure call (Refused (reason errno)))

-- | @haskoin_indexer_spawn@, in @cbits\/haskoin_indexer_spawn.c@.
-- @safe@: it forks, and waits for the @exec@ of the child.
foreign import capi safe "haskoin_indexer_spawn.h haskoin_indexer_spawn"
  c_spawn :: CString -> Ptr CString -> CString -> CInt -> CInt -> CInt -> CInt -> Ptr CString -> Ptr CInt -> Ptr CInt -> Ptr CInt -> Ptr CInt -> IO CPid

-- | @haskoin_indexer_wait@: @waitpid@ again after a signal.
foreign import capi safe "haskoin_indexer_spawn.h haskoin_indexer_wait"
  c_wait :: CPid -> Ptr CInt -> IO CInt

-- | @haskoin_indexer_probe@. @safe@: it forks, and waits for its child.
foreign import capi safe "haskoin_indexer_spawn.h haskoin_indexer_probe"
  c_probe :: Ptr CInt -> Ptr CInt -> Ptr CInt -> Ptr CInt -> Ptr CInt -> IO CInt
