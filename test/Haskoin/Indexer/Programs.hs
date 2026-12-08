{-# LANGUAGE OverloadedRecordDot #-}

-- | Processes that a spec starts and waits for: the program
-- @haskoin-indexer@ of this build, and the process of a node.
module Haskoin.Indexer.Programs
  ( eventually,
    runsNode,
    stopNodeIn,
    fakeNode,
    tellInto,
    builtIndexer,
    withProgram,
    Started (..),
    startIndexer,
    startPiped,
    stopStarted,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (IOException, try)
import Control.Monad (unless, void, when)
import Data.ByteString.Char8 qualified as C
import Data.IORef (IORef, atomicModifyIORef')
import Haskoin.Indexer.Managed.Node (NodeFile (..), parseNodeFile, runsOn)
import Haskoin.Indexer.RegtestData (withFolderOf)
import System.Directory (canonicalizePath, doesFileExist)
import System.Environment (getEnvironment, getExecutablePath)
import System.FilePath (takeDirectory, (</>))
import System.IO (Handle, IOMode (..), hClose, readFile', withFile)
import System.Posix.Signals (sigTERM, signalProcess)
import System.Posix.Types (ProcessID)
import System.Posix.IO (FdOption (..), createPipe, fdToHandle, setFdOption)
import System.Process (CreateProcess (..), ProcessHandle, StdStream (..), createProcess, getPid, proc, waitForProcess)
import Test.Hspec (pendingWith)

-- | Waits for a condition, for so many seconds at most.
eventually :: Int -> IO Bool -> IO ()
eventually seconds condition = go (seconds * 10 :: Int)
  where
    go left = do
      holds <- condition
      unless (holds || left == 0) (threadDelay 100000 >> go (left - 1))

-- | Whether a process runs as a node on a folder.
runsNode :: FilePath -> ProcessID -> IO Bool
runsNode folder pid = do
  there <- doesFileExist ("/proc" </> show pid </> "cmdline")
  if there then runsOn folder <$> C.readFile ("/proc" </> show pid </> "cmdline") else pure False

-- | The program in the place of @bitcoind@, which runs until SIGTERM
-- (@test\/data\/managed\/README.md@).
fakeNode :: FilePath
fakeNode = "test/data/managed/fake-node.sh"

-- | Keeps what the indexer tells, such as the events of a node, in their
-- order: the watch of a node tells them from a thread of its own.
tellInto :: IORef [a] -> a -> IO ()
tellInto told event = atomicModifyIORef' told (\before -> (before <> [event], ()))

-- | Stops a node that outlived its indexer, in a data folder, with
-- SIGTERM, as its indexer would: the end of a case that failed.
stopNodeIn :: FilePath -> IO ()
stopNodeIn folder = do
  there <- doesFileExist (folder </> "indexer-node")
  when there $
    (parseNodeFile <$> readFile' (folder </> "indexer-node")) >>= mapM_ (\noted -> do
      alive <- runsNode folder noted.pid
      when alive (signalProcess sigTERM noted.pid >> eventually 10 (not <$> runsNode folder noted.pid)))

-- | The program @haskoin-indexer@ that Stack built with the specs: it is
-- in the folder beside the one of the program of the specs. 'Nothing'
-- when it is not there.
builtIndexer :: IO (Maybe FilePath)
builtIndexer = do
  specs <- getExecutablePath
  let program = takeDirectory (takeDirectory specs) </> "haskoin-indexer" </> "haskoin-indexer"
  there <- doesFileExist program
  pure (if there then Just program else Nothing)

-- | Runs a case with the built program and a new scratch folder, in which
-- the case makes its folders: pending when Stack built no program.
withProgram :: (FilePath -> FilePath -> IO ()) -> IO ()
withProgram action =
  builtIndexer >>= \case
    Nothing -> pendingWith "the program haskoin-indexer is not built beside the specs"
    Just program -> withFolderOf [] $ \scratch -> canonicalizePath scratch >>= action program

-- | A program that a spec started, and the files of its two outputs.
data Started = Started
  { process :: ProcessHandle,
    output :: FilePath,
    errors :: FilePath
  }

-- | Starts a program with these arguments and this home folder, its
-- outputs to files of a folder, named after a word: @WORD.out@ and
-- @WORD.err@.
startIndexer :: FilePath -> FilePath -> FilePath -> String -> [String] -> IO Started
startIndexer program home folder word arguments = do
  let output = folder </> (word <> ".out")
  process <- withFile output WriteMode $ \out -> startWith program home folder word arguments out
  pure Started {process, output, errors = folder </> (word <> ".err")}

-- | Starts a program as 'startIndexer' does, but for its standard
-- output: a pipe, whose read end the case gets, to read, and to close as
-- a reader that ends.
startPiped :: FilePath -> FilePath -> FilePath -> String -> [String] -> IO (ProcessHandle, Handle)
startPiped program home folder word arguments = do
  (readEnd, writeEnd) <- createPipe
  -- The program gets no copy of the read end: it would keep the pipe
  -- open after the case closes its own
  setFdOption readEnd CloseOnExec True
  reader <- fdToHandle readEnd
  writer <- fdToHandle writeEnd
  process <- startWith program home folder word arguments writer
  -- The program alone holds the end that it writes
  hClose writer
  pure (process, reader)

-- | Starts a program with these arguments and this home folder, its
-- standard output to a handle, and its standard error to @WORD.err@ of a
-- folder.
startWith :: FilePath -> FilePath -> FilePath -> String -> [String] -> Handle -> IO ProcessHandle
startWith program home folder word arguments out = do
  environment <- getEnvironment
  -- No terminal: the program asks nothing
  withFile "/dev/null" ReadMode $ \none -> withFile (folder </> (word <> ".err")) WriteMode $ \err -> do
    (_, _, _, process) <-
      createProcess
        (proc program arguments)
          { env = Just (("HOME", home) : filter ((/= "HOME") . fst) environment),
            std_in = UseHandle none,
            std_out = UseHandle out,
            std_err = UseHandle err
          }
    pure process

-- | Ends a program that a spec started, if it still runs, as a user
-- does, with SIGTERM: the indexer then stops the node that it runs. The
-- end of a case that failed.
stopStarted :: Started -> IO ()
stopStarted started =
  getPid started.process >>= \case
    Nothing -> pure ()
    Just pid -> do
      void (try @IOException (signalProcess sigTERM pid))
      void (waitForProcess started.process)
