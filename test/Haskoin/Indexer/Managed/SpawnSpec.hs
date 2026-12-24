{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The start of the node, with real children of this process: what they
-- inherit, a program that does not run, the death signal tied to the
-- thread that made the child, and the confinement, on a kernel that has
-- Landlock. "Haskoin.Indexer.Managed.WalletNodeSpec" kills the parent
-- process itself; @cbits\/check\/spawn_check.c@ checks the confinement
-- on every ABI and the filter of Unix sockets.
module Haskoin.Indexer.Managed.SpawnSpec (spec) where

import Control.Concurrent (forkOS, newEmptyMVar, putMVar, readMVar, takeMVar)
import Control.Exception (SomeException, displayException, try)
import Data.List (sort)
import Data.Maybe (fromMaybe, isJust)
import Haskoin.Indexer.Backoff (asleep, newChildOf)
import Haskoin.Indexer.FolderLock (Guarded (..), lockFolder, releaseFolder)
import Haskoin.Indexer.Managed.Confine (System (..), confinementFor, probeSystem)
import Haskoin.Indexer.Managed.Spawn hiding (Reach (..))
import Haskoin.Indexer.Programs (onPath, runsNode)
import Haskoin.Indexer.RegtestData (withFolderOf)
import System.Directory (canonicalizePath, createDirectory, doesFileExist, listDirectory)
import System.FilePath ((</>))
import System.IO (readFile')
import System.Posix.Files (readSymbolicLink)
import System.Posix.IO (OpenFileFlags (..), OpenMode (..), closeFd, defaultFileFlags, openFd)
import System.Posix.Process (ProcessStatus (..))
import System.Posix.Signals (sigTERM, signalProcess)
import Test.Hspec

spec :: Spec
spec = do
  startSpec
  confinedSpec

confinedSpec :: Spec
confinedSpec = describe "a child that the indexer confines, with the rule of a node on a folder" $ do
  it "writes in that folder" $
    withConfined $ \folder confined -> do
      shell confined folder ("echo in > " <> folder </> "node" </> "inside")
      readFile' (folder </> "node" </> "inside") `shouldReturn` "in\n"
  it "cannot read a file outside that folder and the folders of the system" $
    withConfined $ \folder confined -> do
      writeFile (folder </> "secret") "secret\n"
      -- The shell reads the file itself, with no program of its own
      shell confined folder ("{ read -r line < " <> folder </> "secret" <> " && echo \"$line\"; } > " <> folder </> "node" </> "copy")
      readFile' (folder </> "node" </> "copy") `shouldReturn` ""
  it "cannot write outside that folder" $
    withConfined $ \folder confined -> do
      shell confined folder ("echo out > " <> folder </> "new")
      doesFileExist (folder </> "new") `shouldReturn` False
  it "still ends by SIGTERM when the thread that made it ends, with the death signal" $
    withConfined $ \folder confined -> do
      sleep <- onPath "sleep"
      confinement <- confined sleep
      made <- newEmptyMVar
      _ <- forkOS (spawnHere Program {path = sleep, arguments = ["600"], errors = folder </> "node" </> "errors", deathSignal = Just sigTERM, confinement = Just confinement} >>= putMVar made)
      pid <- takeMVar made
      waitHere pid `shouldReturn` Just (Terminated sigTERM False)
  where
    -- A case on a new folder that holds the folder "node", with the
    -- confinement of a program as a node there; pending on a kernel
    -- without Landlock
    withConfined check = withFolderOf [] $ \scratch -> do
      folder <- canonicalizePath scratch
      createDirectory (folder </> "node")
      probeSystem >>= \case
        system@(Confines _ _) -> check folder (fmap (fromMaybe (error "no confinement")) . confinementFor system (folder </> "node"))
        other -> pendingWith ("this system confines no child: " <> show other)
    -- Runs a command of the shell, confined as a node, to its end
    shell confined folder command = do
      confinement <- confined "/bin/sh"
      child <- startChild Program {path = "/bin/sh", arguments = ["-c", command], errors = folder </> "node" </> "errors", deathSignal = Nothing, confinement = Just confinement}
      readMVar child.ended

startSpec :: Spec
startSpec = describe "a child that the indexer starts" $ do
  it "has every signal at its default action, and none blocked, although the indexer ignores SIGPIPE" $
    withFolderOf [] $ \folder -> do
      cat <- onPath "cat"
      -- The runtime of GHC ignores SIGPIPE, which an exec keeps
      child <- startChild Program {path = cat, arguments = ["/proc/self/status"], errors = folder </> "errors", deathSignal = Nothing, confinement = Nothing}
      readMVar child.ended
      status <- lines <$> readFile' (folder </> "errors")
      filter (`elem` ["SigBlk:\t0000000000000000", "SigIgn:\t0000000000000000"]) status
        `shouldBe` ["SigBlk:\t0000000000000000", "SigIgn:\t0000000000000000"]
  it "inherits no descriptor but its three streams, not the lock of a folder nor a descriptor left open across exec" $
    withFolderOf [] $ \folder -> do
      sleep <- onPath "sleep"
      Right locked <- lockFolder (folder </> "home") IndexFolder (folder </> "index")
      -- Open across exec, unlike every descriptor of the indexer
      open <- openFd (folder </> "errors") ReadWrite defaultFileFlags {creat = Just 0o600}
      child <- startChild Program {path = sleep, arguments = ["600"], errors = folder </> "errors", deathSignal = Just sigTERM, confinement = Nothing}
      closeFd open
      releaseFolder locked
      -- Past the start of the program, which reads its locale
      sleeping <- asleep child.pid
      let fds = "/proc" </> show child.pid </> "fd"
      names <- sort <$> listDirectory fds
      targets <- mapM (readSymbolicLink . (fds </>)) names
      signalProcess sigTERM child.pid >> readMVar child.ended
      errors <- canonicalizePath (folder </> "errors")
      (sleeping, zip names targets) `shouldBe` (True, [("0", "/dev/null"), ("1", errors), ("2", errors)])
  it "is reported with the reason of the system when its program is not there, as the package process said it" $
    withFolderOf [] $ \folder -> do
      started <- try (startChild Program {path = "/nowhere/bitcoind", arguments = [], errors = folder </> "errors", deathSignal = Just sigTERM, confinement = Nothing})
      either (\(e :: SomeException) -> displayException e) (const "started") started
        `shouldBe` "/nowhere/bitcoind: createProcess: execvp: does not exist (No such file or directory)"
  it "is reported when its errors file cannot be made, before any child" $
    withFolderOf [] $ \folder -> do
      started <- try (startChild Program {path = "/bin/true", arguments = [], errors = folder </> "none" </> "errors", deathSignal = Nothing, confinement = Nothing})
      either (\(e :: SomeException) -> displayException e) (const "started") started
        `shouldBe` (folder </> "none" </> "errors") <> ": openBinaryFile: does not exist (No such file or directory)"
  it "runs on while the thread that made it lives, with the death signal" $
    withFolderOf [] $ \scratch -> do
      folder <- canonicalizePath scratch
      node <- canonicalizePath "test/data/managed/fake-node.sh"
      child <- startChild Program {path = node, arguments = ["-datadir=" <> folder], errors = folder </> "errors", deathSignal = Just sigTERM, confinement = Nothing}
      -- The stand-in starts a child, then another: a signal of death sent
      -- at the start would have ended it at the end of the first
      first <- newChildOf child.pid Nothing
      second <- maybe (pure Nothing) (newChildOf child.pid . Just) first
      running <- runsNode folder child.pid
      signalProcess sigTERM child.pid >> readMVar child.ended
      (isJust second, running) `shouldBe` (True, True)
  it "ends by SIGTERM when the thread that made it ends, with the death signal, though the process lives" $
    withFolderOf [] $ \folder -> do
      sleep <- onPath "sleep"
      made <- newEmptyMVar
      -- A thread of its own, which ends at once: the trap that the
      -- indexer avoids with a thread that lives as long as the node
      _ <- forkOS (spawnHere Program {path = sleep, arguments = ["600"], errors = folder </> "errors", deathSignal = Just sigTERM, confinement = Nothing} >>= putMVar made)
      pid <- takeMVar made
      waitHere pid `shouldReturn` Just (Terminated sigTERM False)
