{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Managed.Nodes
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The nodes that the indexer runs at once, each with an RPC of its own,
-- and their stop: one signal stops all of them, in a fixed order, each
-- with its wait.
--
-- == The problem
--
-- The whole index runs one node of its own. Wallet mode is to run a
-- second one for the time of a new first sync in the background, while
-- the first node goes on serving the index. The program knew one node
-- only. It made the RPC of its node at the first question, and gave that
-- one to every later question, whatever the ports: a second node would
-- have been asked through the RPC of the first. And once the
-- server listens, a signal closes the server and does nothing else. The
-- end of the program then stops the node around which the server runs,
-- but a node started beside the server would be left to the end of the
-- process, which waits for no thread: nothing would wait for that node,
-- and a node started without the death signal would run on.
--
-- == The design
--
-- __One RPC for each node.__ 'withLinkedNode' starts a node with an RPC of
-- its own, on the node's port and with the cookie of its folder. It is
-- made when the start first asks whether the node answers, and is the
-- same for the rest of the node's life: the start asks every half
-- second, and the node keeps its ports when the watch starts it again.
--
-- __Scopes, not a list of stops.__ A node stops at the end of the scope
-- of its start, however the scope ends:
-- 'Haskoin.Indexer.Managed.Node.withManagedNode' is a bracket. A
-- node that runs beside an action runs in a thread that the action's
-- scope holds ('withBeside'): the end of the action ends the thread, and
-- waits for its end, so for the stop of its node. A signal ends only the
-- innermost thing that the program does, as before: until the server
-- listens, it interrupts the program's thread, and then it closes the
-- server ('Signals'). The rest stops as the scopes end, from the inside
-- out, which is the order of the code:
--
-- 1. the server, which gives the requests that run five seconds to end;
-- 2. the threads beside the server, the last started first: each ends
--    its work, then stops its node and waits for it;
-- 3. the follower of the chain, which closes the index;
-- 4. the node of the index, with its wait.
--
-- So the users of a node stop before the node, and a node started later,
-- whose work may need the first, stops before it. Until the server
-- listens, the same scopes end from wherever the program is: a node that
-- is starting is stopped once its process runs. The end of a scope runs
-- whatever its inside threw: a stop whose line cannot be written stops
-- its node all the same, then throws, and the stops outside it run. A
-- stop has no time limit, since a node writes its data to
-- the drive first, and a second signal does not end a wait: a node that
-- never ends keeps the nodes outside its scope running, until a
-- @kill -9@ of the indexer. That stops the nodes started with the death
-- signal ("Haskoin.Indexer.Managed.Spawn"); a node of the whole index
-- runs on, and the next start takes it again.
--
-- Rejected: a list of stops that a signal runs. The thread of the signal
-- would stop a node that the bracket of its start stops too, and the
-- program's thread could end, and the process with it, before that stop
-- had waited for its node. And an end that is not a signal, such as a
-- follower that cannot go on, would stop nothing of the list. The scopes
-- stop every node at every end of the program but @kill -9@.
--
-- __The first signal only.__ 'Signals' keeps the action of a signal, which
-- the program sets as it goes. The first signal takes it and runs it; a
-- later one finds nothing, and the program goes on with its stop. An
-- action set after the first signal is never run: the program stops
-- already. Two signals at once run the action once.
module Haskoin.Indexer.Managed.Nodes
  ( -- * A node with its RPC
    LinkedNode (..),
    StartNode,
    withLinkedNode,

    -- * A node beside an action
    withBeside,

    -- * The signals
    Signals,
    newSignals,
    catchSignals,
    onSignal,
    signalled,
  )
where

import Control.Concurrent.Async (withAsync)
import Control.Monad (join, (<=<))
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.Maybe (fromMaybe)
import Haskoin.Indexer.Managed.Command (NodeSettings (..), Ports (..))
import Haskoin.Indexer.Managed.Node (ManagedNode, Readiness, StartFailure, nodePorts)
import Haskoin.Indexer.Node.Rpc (Rpc, RpcAddress (..), newRpc)
import Haskoin.Indexer.Options (cookiePath)
import System.Posix.Signals (Handler (..), installHandler, sigINT, sigTERM)

-- | A node of the indexer whose RPC answers.
data LinkedNode = LinkedNode
  { -- | its data folder
    folder :: !FilePath,
    ports :: !Ports,
    -- | its RPC, on its port of this machine, with the cookie of its
    -- folder
    rpc :: !Rpc
  }

-- | How a node of the indexer starts beside an action:
-- 'Haskoin.Indexer.Managed.Node.withManagedNode', or
-- 'Haskoin.Indexer.Managed.Node.withWalletNode', given the lines of
-- its events and its folder. 'withLinkedNode' gives the rest: the settings
-- of the node by its ports, whether its RPC answers, and the action.
type StartNode a = (Ports -> NodeSettings) -> (Ports -> IO Readiness) -> (ManagedNode -> IO a) -> IO (Either StartFailure a)

-- | Starts a node of the indexer, or takes the one that runs, with an RPC
-- of its own, and runs an action beside it once the RPC answers. The
-- first argument asks whether it answers: the program gives
-- 'Haskoin.Indexer.Managed.Sync.readiness'. The node stops after the
-- action, however the action ends.
withLinkedNode :: (Rpc -> IO Readiness) -> (Ports -> NodeSettings) -> StartNode a -> (LinkedNode -> IO a) -> IO (Either StartFailure a)
withLinkedNode ready settingsOf start action = do
  linked <- newIORef Nothing
  start settingsOf (ready <=< rpcFor linked) $ \node -> do
    let ports = nodePorts node
    rpc <- rpcFor linked ports
    action LinkedNode {folder = (settingsOf ports).folder, ports, rpc}
  where
    -- Made at the first question, once the ports are known
    rpcFor :: IORef (Maybe Rpc) -> Ports -> IO Rpc
    rpcFor linked ports =
      readIORef linked >>= \case
        Just rpc -> pure rpc
        Nothing -> do
          let settings = settingsOf ports
          rpc <- newRpc RpcAddress {host = "127.0.0.1", port = ports.rpc, user = Nothing} (cookiePath settings.network settings.folder)
          rpc <$ writeIORef linked (Just rpc)

-- | Runs a thread beside an action, for the time of the action, and
-- gives what the action gives. The thread is most often a node with what
-- uses it ('withLinkedNode'), which must not outlive the action.
--
-- The end of the action, however it ends, a signal included, ends the
-- thread and waits for its end: so for the stop of its node, with no
-- limit of time. The thread may end before the action; its end, and an
-- exception that ended it, reach nobody: it says them itself. The caller
-- runs this within the scope that a signal ends, never in a thread that
-- the program forgets, or the end of the process would not wait.
withBeside :: IO () -> IO a -> IO a
withBeside thread action = withAsync thread (const action)

-- | What the first SIGINT or SIGTERM does: see the head of the module.
newtype Signals = Slot (IORef (Maybe (IO ())))

-- | What a first signal does, to begin with. No signal reaches it until
-- 'catchSignals'.
newSignals :: IO () -> IO Signals
newSignals first = Slot <$> newIORef (Just first)

-- | Has SIGINT and SIGTERM run 'signalled' from now on, in the place of
-- their default action, which ends the process at once.
catchSignals :: Signals -> IO ()
catchSignals signals = mapM_ (\signal -> installHandler signal (Catch (signalled signals)) Nothing) [sigINT, sigTERM]

-- | Sets what the first signal does, unless a signal came already.
onSignal :: Signals -> IO () -> IO ()
onSignal (Slot slot) action = atomicModifyIORef' slot (\set -> (action <$ set, ()))

-- | What a signal does: the action set last, at the first signal, and
-- nothing at the next ones. The action is taken and the slot emptied in
-- one step.
signalled :: Signals -> IO ()
signalled (Slot slot) = join (atomicModifyIORef' slot (\set -> (Nothing, fromMaybe (pure ()) set)))
