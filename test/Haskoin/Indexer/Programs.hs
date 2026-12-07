{-# LANGUAGE OverloadedRecordDot #-}

-- | Processes that a spec starts and waits for: the program
-- @haskoin-indexer@ of this build, and the process of a node.
module Haskoin.Indexer.Programs
  ( eventually,
    runsNode,
    builtIndexer,
    Started (..),
    startIndexer,
    stopStarted,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (IOException, try)
import Control.Monad (unless, void)
import Data.ByteString.Char8 qualified as C
import Haskoin.Indexer.Managed.Node (runsOn)
import System.Directory (doesFileExist)
import System.Environment (getEnvironment, getExecutablePath)
import System.FilePath (takeDirectory, (</>))
import System.IO (IOMode (..), withFile)
import System.Posix.Signals (sigTERM, signalProcess)
import System.Posix.Types (ProcessID)
import System.Process (CreateProcess (..), ProcessHandle, StdStream (..), createProcess, getPid, proc, waitForProcess)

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

-- | The program @haskoin-indexer@ that Stack built with the specs: it is
-- in the folder beside the one of the program of the specs. 'Nothing'
-- when it is not there.
builtIndexer :: IO (Maybe FilePath)
builtIndexer = do
  specs <- getExecutablePath
  let program = takeDirectory (takeDirectory specs) </> "haskoin-indexer" </> "haskoin-indexer"
  there <- doesFileExist program
  pure (if there then Just program else Nothing)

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
  environment <- getEnvironment
  let output = folder </> (word <> ".out")
      errors = folder </> (word <> ".err")
  -- No terminal: the program asks nothing
  process <- withFile "/dev/null" ReadMode $ \none -> withFile output WriteMode $ \out -> withFile errors WriteMode $ \err -> do
    (_, _, _, process) <-
      createProcess
        (proc program arguments)
          { env = Just (("HOME", home) : filter ((/= "HOME") . fst) environment),
            std_in = UseHandle none,
            std_out = UseHandle out,
            std_err = UseHandle err
          }
    pure process
  pure Started {process, output, errors}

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
