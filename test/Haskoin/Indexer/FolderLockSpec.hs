{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | One indexer at a time on a folder: the lock of a folder, in the home
-- folder and in the folder, a filesystem that cannot lock, and the
-- program, started twice.
module Haskoin.Indexer.FolderLockSpec (spec) where

import Control.Exception (finally)
import Control.Monad (void, when)
import Data.Bits ((.&.))
import Data.Either (isRight)
import Haskoin.Indexer.FolderLock
import Haskoin.Indexer.Managed.Command (NodeSettings (..))
import Haskoin.Indexer.Managed.Node (NodeFile (..), Readiness (..), parseNodeFile, withManagedNode)
import Haskoin.Indexer.OpenedFiles (closeOpenIn)
import Haskoin.Indexer.Programs (Started (..), eventually, fakeNode, readUntil, runsNode, startIndexer, stopNodeIn, stopStarted, withProgram)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Network.Constants (btcRegTest)
import System.Directory (canonicalizePath, createDirectory, createDirectoryIfMissing, doesFileExist, findExecutable, listDirectory, removeDirectoryRecursive)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.Posix.Files (createSymbolicLink, fileMode, getFileStatus, nullFileMode, ownerExecuteMode, ownerReadMode, setFileMode, unionFileModes)
import System.Posix.Signals (sigKILL, sigTERM, signalProcess)
import System.Posix.User (getEffectiveUserID)
import System.IO (readFile')
import System.Process (CreateProcess (..), StdStream (..), getPid, proc, waitForProcess, withCreateProcess)
import Test.Hspec

spec :: Spec
spec = do
  namesSpec
  sentencesSpec
  lockSpec
  sweepSpec
  placesSpec
  programSpec

namesSpec :: Spec
namesSpec = describe "the names of the lock files" $ do
  it "name the file of the home folder by the device and the number of file of the folder, in hex, then the name of the lock file" $
    -- 49 = 0x31, 4,591,460 = 0x460f64
    homeLockName 49 4591460 IndexFolder `shouldBe` "31-460f64-lock"
  it "give the lock of a node another file of the home folder than the lock of an index of the same folder" $
    -- 2,049 = 0x801, 131,073 = 0x20001
    homeLockName 2049 131073 NodeFolder `shouldBe` "801-20001-indexer-lock"
  it "are indexer-lock in the folder of a node, beside indexer-node, and lock in the others" $
    map lockFileName [IndexFolder, NodeFolder, TemporaryFolder] `shouldBe` ["lock", "indexer-lock", "lock"]
  it "name a folder in a word by its device and its number of file, in hex" $
    -- 49 = 0x31, 4,591,460 = 0x460f64
    identityName FolderIdentity {device = 49, number = 4591460} `shouldBe` "31-460f64"
  it "read the word of a folder back" $
    -- 0x801 = 2,049, 0x20001 = 131,073
    readIdentityName "801-20001" `shouldBe` Just FolderIdentity {device = 2049, number = 131073}
  it "call a file stale when its folder is gone" $
    -- 0x31 = 49, 0x460f64 = 4,591,460
    staleLock "31-460f64-lock" Nothing `shouldBe` True
  it "call a file stale when its path now names another folder" $
    staleLock "31-460f64-lock" (Just FolderIdentity {device = 49, number = 4591461}) `shouldBe` True
  it "do not call a file stale while its path names its folder" $
    map (\name -> staleLock name (Just FolderIdentity {device = 49, number = 4591460})) ["31-460f64-lock", "31-460f64-indexer-lock", "31-460f64-indexer-wallet"]
      `shouldBe` [False, False, False]
  it "never call stale a file whose name is not that of a lock" $
    map (`staleLock` Nothing) ["notes.txt", "31-460f64", "31-460f64-other", "31-46zz64-lock"] `shouldBe` [False, False, False, False]
  it "read no word that is not two numbers in hex" $
    map readIdentityName ["801", "801-", "-20001", "801-2000g", "801-20001-lock"] `shouldBe` [Nothing, Nothing, Nothing, Nothing, Nothing]

sentencesSpec :: Spec
sentencesSpec = describe "what the indexer says of a lock" $ do
  it "says that another indexer runs on the folder of the index" $
    describeLockRefusal IndexFolder "/data/index" HeldElsewhere `shouldBe` "Another indexer runs on this folder."
  it "says that another indexer runs the node, and how to give this one its own" $
    describeLockRefusal NodeFolder "/data/node" HeldElsewhere
      `shouldBe` "Another indexer runs the node in /data/node: two indexers cannot share one node. Give this one another folder for its node with --node-data, or stop the other."
  it "says that another indexer uses the folder of the temporary files, and why two builds cannot share it" $
    describeLockRefusal TemporaryFolder "/scratch" HeldElsewhere
      `shouldBe` "Another indexer uses the folder /scratch, as its index or for the temporary files of its first build, and two first builds in one folder delete each other's files. Give this one another folder with --temp, or start it when the other build is done."
  it "names the lock file that it cannot use, and the reason of the system" $
    describeLockRefusal IndexFolder "/data/index" (Unusable "/data/index/lock" "Permission denied")
      `shouldBe` "The indexer cannot use /data/index/lock, which keeps a second indexer off the folder /data/index: Permission denied."
  it "names both places, with their reasons, when neither can lock" $
    describeLockRefusal IndexFolder "/mnt/share/index" (Unlockable "No locks available" "/home/u/.haskoin-indexer/locks/2b-1c-lock" "Not a directory")
      `shouldBe` "The indexer cannot lock the folder /mnt/share/index: No locks available. Nor can it lock /home/u/.haskoin-indexer/locks/2b-1c-lock in its place: Not a directory. It does not start without a lock, which keeps a second indexer of this machine off the folder."
  it "says in the log that the lock is in the home folder only, and that it keeps off the indexers of this machine only" $
    describeAlone "/mnt/share/index" (HomeAlone "/home/u/.haskoin-indexer/locks/2b-1c-lock" "No locks available")
      `shouldBe` "The filesystem of /mnt/share/index cannot lock: No locks available. The indexer locks /home/u/.haskoin-indexer/locks/2b-1c-lock in its place, which keeps a second indexer of this machine off the folder, and not one of another machine."
  it "says in the log that the lock is in the folder only, when the home folder cannot lock" $
    describeAlone "/data/index" (FolderAlone "/home/u/.haskoin-indexer/locks/2b-1c-lock" "Not a directory")
      `shouldBe` "The indexer cannot lock /home/u/.haskoin-indexer/locks/2b-1c-lock: Not a directory. It locks the folder /data/index by its own lock file only, which keeps a second indexer of this machine off the folder while that filesystem can lock."

lockSpec :: Spec
lockSpec = describe "the lock of a folder" $ do
  it "is refused to a second start while the first holds it" $
    withPlaces $ \locks index -> do
      Right _ <- lockFolder locks IndexFolder index
      void <$> lockFolder locks IndexFolder index `shouldReturn` Left HeldElsewhere
  it "is free again once the first start releases it" $
    withPlaces $ \locks index -> do
      Right first <- lockFolder locks IndexFolder index
      releaseFolder first
      isRight <$> lockFolder locks IndexFolder index `shouldReturn` True
  it "is free again once the process that held it is killed with SIGKILL" $
    withPlaces $ \locks index -> do
      flock <- findExecutable "flock"
      when (flock == Nothing) (pendingWith "the machine has no command flock")
      createDirectory index
      -- The shell locks the file, says so, then becomes sleep, which holds
      -- it. The case waits for the line, and takes no lock before it: a
      -- take of the case could meet the shell's, which would fail
      let holding = (proc "sh" ["-c", "exec 9>>\"$0\" && flock 9 && echo held && exec sleep 600", index </> "lock"]) {std_out = CreatePipe}
      withCreateProcess holding $ \_ out _ holder -> do
        mapM_ (readUntil "held") out
        held <- void <$> lockFolder locks IndexFolder index
        Just pid <- getPid holder
        signalProcess sigKILL pid
        _ <- waitForProcess holder
        freed <- isRight <$> lockFolder locks IndexFolder index
        (held, freed) `shouldBe` (Left HeldElsewhere, True)
  it "is not held by a node that the indexer starts while it holds the lock, so that the node can outlive it" $
    withPlaces $ \locks folder -> do
      binary <- canonicalizePath "test/data/managed/fake-node.sh"
      Right held <- lockFolder locks NodeFolder folder
      let settings ports = NodeSettings {binary, folder, network = btcRegTest, ports}
      again <- withManagedNode (const (pure ())) folder settings (const (pure Ready)) $ \_ -> do
        releaseFolder held
        isRight <$> lockFolder locks NodeFolder folder
      again `shouldBe` Right True
  it "of one folder leaves another folder free" $
    withPlaces $ \locks index -> do
      Right _ <- lockFolder locks IndexFolder index
      isRight <$> lockFolder locks IndexFolder (index <> "-2") `shouldReturn` True
  it "is one lock for two paths to one folder: the folder and a link to it" $
    withPlaces $ \locks index -> do
      Right _ <- lockFolder locks IndexFolder index
      createSymbolicLink index (index <> "-link")
      void <$> lockFolder locks IndexFolder (index <> "-link") `shouldReturn` Left HeldElsewhere
  it "is shared by the index and the temporary files in one folder, and not by the node" $
    withPlaces $ \locks folder -> do
      Right _ <- lockFolder locks IndexFolder folder
      temporary <- void <$> lockFolder locks TemporaryFolder folder
      node <- isRight <$> lockFolder locks NodeFolder folder
      (temporary, node) `shouldBe` (Left HeldElsewhere, True)
  it "makes the folder when it is missing, and both its lock files with mode 0600" $
    withPlaces $ \locks index -> do
      Right _ <- lockFolder locks IndexFolder (index </> "new")
      [home] <- listDirectory locks
      modes <- mapM (fmap ((.&. 0o777) . fileMode) . getFileStatus) [index </> "new" </> "lock", locks </> home]
      -- 0o600 = 384
      modes `shouldBe` [384, 384]
  it "writes the path of the folder in its file of the home folder, for a person who looks" $
    withPlaces $ \locks index -> do
      Right _ <- lockFolder locks IndexFolder index
      [home] <- listDirectory locks
      path <- canonicalizePath index
      readFile' (locks </> home) `shouldReturn` (path <> "\n")
  it "leaves nothing held after a refusal: the next start takes it once the holder ends" $
    withPlaces $ \locks index -> do
      createDirectory index
      -- A holder of the lock file of the folder only: the refused start
      -- took the file of the home folder first
      Right holder <- lockFile (index </> "lock")
      Left HeldElsewhere <- lockFolder locks IndexFolder index
      releaseLock holder
      isRight <$> lockFolder locks IndexFolder index `shouldReturn` True
  it "is refused with the reason of the system when its lock file in the folder cannot be opened" $
    withPlaces $ \locks index -> do
      root <- (== 0) <$> getEffectiveUserID
      when root (pendingWith "the user root opens any file")
      createDirectory index
      writeFile (index </> "lock") ""
      setFileMode (index </> "lock") nullFileMode
      void <$> lockFolder locks IndexFolder index `shouldReturn` Left (Unusable (index </> "lock") "Permission denied")

sweepSpec :: Spec
sweepSpec = describe "a start, in the folder of the locks of the home folder" $ do
  it "deletes the file of a folder that was deleted" $
    withPlaces $ \locks index -> do
      Right first <- lockFolder locks IndexFolder index
      releaseFolder first
      removeDirectoryRecursive index
      Right _ <- lockFolder locks IndexFolder (index <> "-2")
      kept <- mapM (readFile' . (locks </>)) =<< listDirectory locks
      path <- canonicalizePath (index <> "-2")
      kept `shouldBe` [path <> "\n"]
  it "keeps the file of a folder that is still there" $
    withPlaces $ \locks index -> do
      Right first <- lockFolder locks IndexFolder index
      releaseFolder first
      Right _ <- lockFolder locks IndexFolder (index <> "-2")
      length <$> listDirectory locks `shouldReturn` 2
  it "keeps the file of a folder that was deleted while another start holds its lock" $
    withPlaces $ \locks index -> do
      Right _ <- lockFolder locks IndexFolder index
      [held] <- listDirectory locks
      removeDirectoryRecursive index
      Right _ <- lockFolder locks IndexFolder (index <> "-2")
      doesFileExist (locks </> held) `shouldReturn` True
  it "keeps a file that holds no path" $
    withPlaces $ \locks index -> do
      createDirectory locks
      -- The name of a lock, with no path in it
      writeFile (locks </> "31-460f64-lock") ""
      Right _ <- lockFolder locks IndexFolder index
      doesFileExist (locks </> "31-460f64-lock") `shouldReturn` True

placesSpec :: Spec
placesSpec = describe "the lock of a folder whose filesystem cannot lock" $ do
  it "is taken in the home folder alone, and the start is told why" $
    withPlaces $ \locks index -> do
      Right locked <- lockFolderWith cannotLock locks IndexFolder index
      [home] <- listDirectory locks
      aloneOf locked `shouldBe` Just (HomeAlone (locks </> home) "No locks available")
  it "is refused to a second start while the first holds its file in the home folder" $
    withPlaces $ \locks index -> do
      Right _ <- lockFolderWith cannotLock locks IndexFolder index
      second <- void <$> lockFolderWith cannotLock locks IndexFolder index
      -- Even when the folder can lock again by then
      third <- void <$> lockFolder locks IndexFolder index
      (second, third) `shouldBe` (Left HeldElsewhere, Left HeldElsewhere)
  it "is taken in the folder alone when the home folder cannot lock, and the start is told why" $
    withPlaces $ \locks index -> do
      readOnly locks
      Right locked <- lockFolder locks IndexFolder index
      fmap (\case HomeAlone {} -> Nothing; FolderAlone home why -> Just (takeDirectory home, why)) (aloneOf locked)
        `shouldBe` Just (Just (locks, "Permission denied"))
  it "is refused, with the reasons of both places, when the home folder cannot lock either" $
    withPlaces $ \locks index -> do
      readOnly locks
      result <- lockFolderWith cannotLock locks IndexFolder index
      (\case Left (Unlockable why home why') -> Just (why, takeDirectory home, why'); _ -> Nothing) result
        `shouldBe` Just ("No locks available", locks, "Permission denied")
  where
    cannotLock _ = pure (Left (CannotLock "No locks available"))
    -- A folder of the locks in which no file can be made
    readOnly locks = do
      root <- (== 0) <$> getEffectiveUserID
      when root (pendingWith "the user root makes a file in any folder")
      createDirectory locks
      setFileMode locks (ownerReadMode `unionFileModes` ownerExecuteMode)

-- | The program, started on folders of a scratch folder, with a home
-- folder of its own there. A program in the place of bitcoind runs
-- until SIGTERM (@test\/data\/managed\/fake-node.sh@), and its RPC never
-- answers: a start with a node of its own waits, with its locks, until a
-- signal.
programSpec :: Spec
programSpec = describe "a start of the program" $ do
  it "is refused while another indexer holds the folder of its index, says so, and changes nothing, with --node" $
    withProgram $ \program scratch -> do
      let index = scratch </> "index"
          locks = scratch </> "home" </> ".haskoin-indexer" </> "locks"
      createDirectory (scratch </> "node")
      Right held <- lockFolder locks IndexFolder index
      flip finally (releaseFolder held) $ do
        second <- startIndexer program (scratch </> "home") scratch "second" ["--net", "btcreg", "--dir", index, "--node", scratch </> "node"]
        code <- waitForProcess second.process
        (,,) code <$> readFile' second.output <*> readFile' second.errors
          `shouldReturn` (ExitFailure 1, "", "Another indexer runs on this folder.\n")
        (,,) <$> listDirectory index <*> (length <$> listDirectory locks) <*> listDirectory (scratch </> "node")
          `shouldReturn` (["lock"], 1, [])
  it "writes nothing in the data folder of a node of the user's, which it does not lock" $
    withProgram $ \program scratch -> do
      createDirectory (scratch </> "node")
      start <- startIndexer program (scratch </> "home") scratch "start" ["--net", "btcreg", "--dir", scratch </> "index", "--node", scratch </> "node"]
      -- It stops at once: the folder has no block files
      _ <- waitForProcess start.process
      listDirectory (scratch </> "node") `shouldReturn` []
  it "is refused, before it locks the folder of --node-data, when that folder holds the blocks of another network and none of its own" $
    withProgram $ \program scratch -> do
      let node = scratch </> "mainnet"
      createDirectoryIfMissing True (node </> "blocks")
      writeFile (node </> "blocks" </> "blk00000.dat") ""
      fake <- canonicalizePath fakeNode
      start <- startIndexer program (scratch </> "home") scratch "start" ["--net", "btcreg", "--dir", scratch </> "index", "--bitcoind", fake, "--node-data", node]
      code <- waitForProcess start.process
      (,,) code <$> readFile' start.errors <*> listDirectory node
        `shouldReturn` (ExitFailure 1, "The folder " <> node <> " holds the blocks of a node of another network, in " <> node <> "/blocks, and none of btcreg. The indexer runs its node of btcreg in a folder of that network only: give it another folder with --node-data.\n", ["blocks"])
  it "is refused while another indexer runs on the folder of its index with a node of its own, and starts no node" $
    withRunning $ \running -> do
      second <- running.start "second" "index" []
      code <- waitForProcess second.process
      (,,) code <$> readFile' second.output <*> readFile' second.errors
        `shouldReturn` (ExitFailure 1, "", "Another indexer runs on this folder.\n")
  it "is refused when another indexer runs the node of the folder that it gives with --node-data" $
    withRunning $ \running -> do
      second <- running.start "second" "index-2" ["--node-data", running.node]
      code <- waitForProcess second.process
      (,) code <$> readFile' second.errors
        `shouldReturn` (ExitFailure 1, "Another indexer runs the node in " <> running.node <> ": two indexers cannot share one node. Give this one another folder for its node with --node-data, or stop the other.\n")
  it "takes the folders, and the node that still runs, after a SIGKILL of the indexer that ran them, and stops that node on SIGTERM" $
    withRunning $ \running -> do
      Just first <- getPid running.first.process
      signalProcess sigKILL first
      _ <- waitForProcess running.first.process
      next <- running.start "next" "index" []
      flip finally (stopStarted next) $ do
        let found = "The node of the indexer runs already, with its files in " <> running.node <> ": the indexer uses it."
        eventually 20 (elem found . lines <$> readFile' next.output)
        Just pid <- getPid next.process
        signalProcess sigTERM pid
        code <- waitForProcess next.process
        said <- lines <$> readFile' next.output
        Just noted <- parseNodeFile <$> readFile' (running.node </> "indexer-node")
        ended <- not <$> runsNode running.node noted.pid
        (code, found `elem` said, ended) `shouldBe` (ExitSuccess, True, True)

-- | What a case of 'withRunning' gets.
data Running = Running
  { -- | starts the program with a node of its own, given a word that
    -- names its outputs, the folder of its index in the scratch folder,
    -- and more arguments
    start :: String -> FilePath -> [String] -> IO Started,
    -- | the indexer that runs, on the folder @index@
    first :: Started,
    -- | the data folder of its node, from the root
    node :: FilePath
  }

-- | Runs a case beside an indexer that runs, with a node of its own,
-- once both its locks are taken: the node is noted in its folder after
-- them. Both are stopped after the case.
withRunning :: (Running -> IO ()) -> IO ()
withRunning check =
  withProgram $ \program scratch -> do
    fake <- canonicalizePath "test/data/managed/fake-node.sh"
    let start word index more = startIndexer program (scratch </> "home") scratch word (["--net", "btcreg", "--dir", scratch </> index, "--bitcoind", fake] <> more)
        node = scratch </> "index" </> "node"
    first <- start "first" "index" []
    flip finally (stopStarted first >> stopNodeIn node) $ do
      eventually 20 (doesFileExist (node </> "indexer-node"))
      check Running {start, first, node}

-- | Runs a case on a new scratch folder with the folder of the locks of
-- the home folder, and the folder to lock, neither made. The locks that
-- the case does not release are released after it ('closeOpenIn'): the
-- specs share one process, with a limit of descriptors.
withPlaces :: (FilePath -> FilePath -> IO a) -> IO a
withPlaces action = withFolderOf [] $ \scratch -> action (scratch </> "locks") (scratch </> "folder") `finally` closeOpenIn scratch

