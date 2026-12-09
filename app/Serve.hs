{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The server of the program, in both modes: it answers the routes
-- beside the work that keeps its answers up to date, the follower of the
-- mode, until a signal, or until that work ends on a failure.
--
-- __Stopping.__ A signal closes the server: it stops taking connections,
-- and gives the requests that run five seconds to end. The work is then
-- halted as its mode halts it ('Work'): the follower of the whole index
-- is cancelled where it is, a fold included, and the follower of wallet
-- mode is told to stop, and waited for. A failure of the work that no
-- later call can mend closes the server, with its line in the log.
module Serve
  ( Listen (..),
    Work (..),
    serveBeside,
  )
where

import Control.Concurrent (forkOnWithUnmask, newEmptyMVar, putMVar, readMVar, threadDelay)
import Control.Concurrent.Async (Async, withAsync)
import Control.Exception (catch)
import Control.Monad (forever, join, void, when)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.String (fromString)
import GHC.IO.Exception (IOException (..))
import Lines (Log, failWith, logLine, stoppingThen)
import Network.Wai (Application)
import Network.Wai.Handler.Warp qualified as Warp
import System.Mem (performMajorGC)

-- | Where the server listens, and what it says once it does.
data Listen = Listen
  { host :: !String,
    port :: !Int,
    -- | the lines that say that it serves
    ready :: IO ()
  }

-- | The work beside the server.
data Work = Work
  { -- | Runs until it is halted, which gives 'Nothing', or until a
    -- failure that lasts, which it has written in the log: its line.
    run :: IO (Maybe String),
    -- | Halts the work once the server is closed. The work is cancelled
    -- after it, if it still runs.
    halt :: Async () -> IO ()
  }

-- | Serves an application beside a work, given what sets the action of a
-- signal, until a signal, or until the work fails: the line of its
-- failure then. See the head of the module.
serveBeside :: Log -> Listen -> (IO () -> IO ()) -> Work -> Application -> IO (Maybe String)
serveBeside logs listen onSignal work app = do
  turn <- newIORef 0
  -- What closes the server, once it listens
  closer <- newEmptyMVar
  stopped <- newIORef Nothing
  let address = listen.host <> ":" <> show listen.port
      settings =
        Warp.setHost (fromString listen.host)
          . Warp.setPort listen.port
          . Warp.setBeforeMainLoop listen.ready
          . Warp.setInstallShutdownHandler (\close -> putMVar closer close >> onSignal (stoppingThen close))
          . Warp.setGracefulShutdownTimeout (Just 5)
          . Warp.setFork (connectionsInTurn turn)
          -- Warp's own handler writes the same line on the standard
          -- error, outside the log: a full one held the thread of the
          -- connection, a broken one ended it
          . Warp.setOnException (\_ e -> when (Warp.defaultShouldDisplayException e) (logLine logs (show e)))
          $ Warp.defaultSettings
      -- Ends with the line of a failure, and closes the server: a stop of
      -- the server halts it instead
      beside =
        work.run >>= mapM_ (\why -> do
          writeIORef stopped (Just why)
          -- Not `finally`: a stop cancels this thread, whose wait for the
          -- closer would then hold the stop when the server never
          -- listened
          join (readMVar closer))
  withAsync beside $ \running -> do
    withAsync freeReceiveBuffers $ \_ ->
      Warp.runSettings settings app `catch` \(e :: IOException) ->
        -- The description of the system, such as "Address already in use":
        -- the kind of the error alone ("resource busy") says less
        failWith ("Cannot serve on " <> address <> ": " <> e.ioe_description <> ".")
    work.halt running
  readIORef stopped

-- | How Warp starts the thread of each connection: on the cores of the
-- runtime in turn, and held on its core.
--
-- GHC's runtime moves a thread that waits for its core to a core that has
-- nothing to run, and wakes that core. When one client asks one
-- transaction at a time, the thread of its connection so ran each
-- request on a core that had slept, slower, with its caches emptied in
-- the deep sleep. On testnet4 inside 4 cores, one such request took 148
-- to 158 µs of processor time, and 308 to 329 µs from the client's
-- side; held on its core, 72 µs and 89 to 90 µs (2026-12-05). The
-- threads that a question started for each of its reads had kept every
-- core awake, at a cost under load: since the reads from memory start
-- none ("Haskoin.Indexer.CacheFirst"), the one client had lost two
-- thirds of its answers a second. Held, the connections share the cores
-- by their count; the threads that a question starts for its parts
-- still move to the cores that have nothing to run. A huge question
-- runs on a thread of its own, not held ("Haskoin.Indexer.Web.Gate"): run
-- on the thread of its connection, a page of 200,000 items kept the light
-- questions of its core waiting, since the runtime moves no held thread.
connectionsInTurn ::
  -- | the count of connections started, which gives the next core
  IORef Int ->
  -- | what the thread of the connection runs
  ((forall a. IO a -> IO a) -> IO ()) ->
  IO ()
connectionsInTurn started connection = do
  core <- atomicModifyIORef' started (\count -> (count + 1, count))
  void (forkOnWithUnmask core connection)

-- | Collects the whole heap every 10 seconds while the server runs, so
-- that the memory that Warp received the requests in goes back to the
-- system.
--
-- Warp reads each connection into blocks of 16 KiB that the package recv
-- takes with @malloc@, outside GHC's heap, and that a finalizer frees once
-- the collector finds a block dead. A connection fills a block with some
-- 200 small requests, so the block outlives the minor collections, and
-- only a major collection frees it. Major collections come when the old
-- generation has doubled, and small requests add little to it: on
-- testnet4, 90 s of @\/health@ at 250,000 answers a second left 1.7 GiB
-- of blocks to free, and each minor collection copied more as they piled
-- up, so that the answers a second fell by a fifth. With this collection,
-- the same load kept the server at 330 MiB, at 283,000 answers a second
-- to the end, for 1 to 2 ms of processor time a collection (18 to 119 ms
-- on mainnet, by the size of the mempool layer, which the collector
-- copies). GHC's own major collection after 0.3 s without work frees the
-- blocks after a burst; this one is for a load with no pause. No setting
-- of Warp reaches the blocks (@architecture.md@, "The cost of each
-- question").
--
-- The @stack.yaml@ of this repository links a copy of recv that takes the
-- blocks in GHC's heap, where the collector counts them and frees them
-- without this collection (@vendor\/README.md@). It stays for a build
-- without that file, such as one of the package from Hackage, which links
-- the recv of Hackage.
freeReceiveBuffers :: IO ()
freeReceiveBuffers = forever (threadDelay 10_000_000 >> performMajorGC)
