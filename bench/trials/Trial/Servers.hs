{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- | The two servers of a trial: haskoin-store 3, with Valkey, in a group of
-- containers of testbed, and the indexer, a plain process of this build;
-- and the waits until both have a block.
--
-- __haskoin-store__ follows the trial's node as the indexer does: it reads
-- the chain over the node's RPC and from its block files, hears each
-- change over ZeroMQ, and publishes over the RPC; it has no peers. It runs
-- on the network of the machine, so that it reaches the node on the
-- loopback and serves on a fixed port; as root of its container, which
-- rootless Podman maps to the user of the trial, since the node's files are
-- that user's alone; with the node's blocks folder read-only at the same
-- path, and its database in @WORK\/store@, which a later run takes again.
-- It has no prices, which would ask a server on the Internet. Its program
-- is that of the flake of haskoin-store at 'storeFlake', or that of an
-- image of a registry (@--store-image@). Valkey listens on a socket of the
-- group, and keeps nothing on disk; it comes from the same flake, which a
-- binary cache holds.
--
-- Neither has an endpoint that testbed checks: the group is ready once
-- Valkey takes connections and the store answers @GET \/health@.
module Trial.Servers
  ( storeFlake,
    withStore,
    Indexer (..),
    newIndexer,
    startIndexer,
    stopIndexer,
    bestHash,
    waitForBest,
    folds,
  )
where

import Control.Concurrent (threadDelay)
import Control.Monad (unless)
import Data.Bytewise.Json (Value (..), decodeStrict)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.List (isInfixOf)
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Indexer.Exceptions (trySync)
import Haskoin.Indexer.Started (Started (..), startLogged, stopStarted)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO (IOMode (..))
import System.Process (getPid)
import Testbed.Container
import Trial.Ask (Asker, Reply (..), Source (..), ask, get)
import Trial.Options (Ports (..), Settings (..), StoreProgram (..))
import Trial.Rpc (maybeField, quit, storePassword, storeUser)

-- | The flake of haskoin-store that gives the store and Valkey, at one
-- commit: its release 3.0.0 (the tag @v3.0.0@), on haskoin-core 4.0.0 and
-- warpy-server 0.1.0, the releases that this package links. Nix builds
-- the store on the first run of a machine, unless a binary cache that it
-- reads holds it; Valkey comes from the cache of nixpkgs.
storeFlake :: String
storeFlake = "github:jprupp/haskoin-store/07e974cb50fa7d0029b14b6a0414e1d461244d2d"

-- | Runs Valkey and haskoin-store for the length of an action, on the
-- network of a run (@btcreg@, @bchreg@), following the node whose blocks
-- folder is given.
withStore :: Settings -> Ports -> Text -> FilePath -> Asker -> IO a -> IO a
withStore settings ports net blocks asker action = do
  let folder = settings.work </> "store"
  createDirectoryIfMissing True folder
  withGroup (storeGroup settings ports net blocks folder asker) (const action)

-- | The group of Valkey and haskoin-store.
storeGroup :: Settings -> Ports -> Text -> FilePath -> FilePath -> Asker -> GroupSpec
storeGroup settings ports net blocks folder asker =
  (containerGroup (settings.names <> "-" <> show settings.first) [valkey, store])
    { ready = [Accepts "redis", Probe "haskoin-store answers GET /health" (const health)],
      -- the first run of the flake's store may wait for Nix to build it
      readyWithin = 600
    }
  where
    valkey =
      (container "valkey" (Flake (flakeProgram storeFlake "valkey" "bin/valkey-server") {builds = BuildsRefused}))
        { command = ["--port", "0", "--unixsocket", socketInside "redis", "--unixsocketperm", "777", "--save", "", "--appendonly", "no"] <> eviction,
          memory = Just settings.valkeyMemory,
          options = ["--memory-swap", settings.valkeyMemory],
          endpoints = [Native "redis"]
        }
    -- haskoin-store 3.0.0 refuses a Valkey that never evicts an entry of
    -- its xpub cache: it wants a bound and a policy that evicts only the
    -- keys with an expiry. Valkey reads the size of the container in
    -- decimal units (1g is 10^9 bytes), Podman in binary ones, so the
    -- bound is under the memory of the container.
    eviction = ["--maxmemory", settings.valkeyMemory, "--maxmemory-policy", "volatile-lru"]
    store =
      (container "store" image)
        { entrypoint,
          memory = Just settings.storeMemory,
          options =
            [ "--network=host",
              "--user",
              "0:0",
              "--memory-swap",
              settings.storeMemory,
              "--volume",
              blocks <> ":" <> blocks <> ":ro",
              "--volume",
              folder <> ":" <> folder
            ],
          command =
            [ "--net",
              T.unpack net,
              "--dir",
              folder,
              "--host",
              "127.0.0.1",
              "--port",
              show ports.store,
              "--node-rpc",
              "http://" <> storeUser <> ":" <> storePassword <> "@127.0.0.1:" <> show ports.rpc <> "/",
              "--node-blocks",
              blocks,
              "--redis-url",
              "unix:" <> socketInside "redis",
              "--block-timeout",
              "3153600000",
              "--tx-timeout",
              "3153600000",
              "--no-blockchain-info",
              "--block-cache-mb",
              "16",
              "+RTS",
              "-N2",
              "-A8m",
              "-RTS"
            ]
        }
    (image, entrypoint) = case settings.store of
      StoreFromFlake -> (Flake (flakeProgram storeFlake "haskoin-store" "bin/haskoin-store") {builds = BuildsAllowed}, Nothing)
      StoreFromImage reference -> (Registry reference, Just "/bin/haskoin-store")
    -- testbed's probe does not catch the refusal of a server that is not up
    health = either (const False) (const True) <$> trySync (ask asker FromLoopback ports.store (get "health" "/health"))

-- | The indexer of a run, which starts in the middle of the making of the
-- chain, and stops at the end of the run.
data Indexer = Indexer
  { program :: !FilePath,
    arguments :: ![String],
    work :: !FilePath,
    port :: !Int,
    running :: !(IORef (Maybe Started))
  }

-- | The indexer of a run on a network, not started.
newIndexer :: FilePath -> Settings -> Ports -> Text -> IO Indexer
newIndexer program settings ports net = do
  running <- newIORef Nothing
  let arguments =
        [ "--net",
          T.unpack net,
          "--node",
          settings.work </> "node",
          "--dir",
          settings.work </> "index",
          "--port",
          show ports.index,
          "--node-rpc",
          "http://127.0.0.1:" <> show ports.rpc,
          "--block-timeout",
          "3153600000",
          "--tx-timeout",
          "3153600000"
        ]
  pure Indexer {program, arguments, work = settings.work, port = ports.index, running}

-- | Starts the indexer, which builds its index on its first start, and
-- waits until it serves. Its outputs go after those of earlier starts, to
-- @WORK\/indexer.out@ and @WORK\/indexer.err@, and its pid to
-- @WORK\/indexer.pid@.
startIndexer :: Asker -> Indexer -> IO ()
startIndexer asker indexer = do
  started <- startLogged AppendMode indexer.program indexer.work indexer.work "indexer" indexer.arguments
  writeIORef indexer.running (Just started)
  getPid started.process >>= mapM_ (writeFile (indexer.work </> "indexer.pid") . show)
  let wait :: Int -> IO ()
      wait left = do
        served <- bestHash asker indexer.port
        unless (served /= Nothing) $ if left == 0 then quit "the indexer did not start" else threadDelay 100000 >> wait (left - 1)
  wait 600

-- | Stops the indexer if this run started it.
stopIndexer :: Indexer -> IO ()
stopIndexer indexer = readIORef indexer.running >>= mapM_ stopStarted

-- | The hash of the best block of a server, if it answers.
bestHash :: Asker -> Int -> IO (Maybe Text)
bestHash asker port = do
  reply <- trySync (ask asker FromLoopback port (get "best" "/block/best?notx=true"))
  pure $ case reply of
    Right r | r.status == 200, Just block <- decodeStrict r.body, Just (String hash) <- maybeField "hash" block -> Just hash
    _ -> Nothing

-- | Waits until the server on a port has a block as its best block: the
-- indexer looks at the node's files every 5 seconds.
waitForBest :: Asker -> Int -> Text -> IO ()
waitForBest asker port block = go (1200 :: Int)
  where
    go left = do
      best <- bestHash asker port
      unless (best == Just block) $
        if left == 0 then quit ("the server on port " <> show port <> " did not reach block " <> T.unpack block) else threadDelay 250000 >> go (left - 1)

-- | The lines of the log of the indexer that say what it followed.
folds :: FilePath -> IO [String]
folds work = filter (\line -> "settled" `isInfixOf` line || "left the chain" `isInfixOf` line) . lines <$> readFile (work </> "indexer.err")
