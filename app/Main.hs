{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- | The program of the indexer: one command, which runs the whole index
-- or wallet mode ("Haskoin.Indexer.Run").
--
-- The program is the terminal of the run, which is in the library: it
-- reads its options ("Haskoin.Indexer.Options") and makes the settings of
-- the run from them, with the folders of the user's home folder
-- (@~\/.haskoin-indexer@, @~\/.bitcoin@); it writes the lines of the run
-- on its standard output and standard error ("Lines"); it asks the
-- questions of the run at its terminal; and it ends with the code of a
-- failure, whose sentence the run has told ('exitCodeOf': 78 for an
-- index that must be built again, 1 for the others), and with the code 0
-- when a signal stopped it, in both modes.
--
-- __The time slice.__ The program is linked with a time slice of 1 ms
-- (@-C0.001@ in @package.yaml@), in place of GHC's 20 ms. A thread runs
-- for a slice before the next thread of its core, so a light request that
-- comes to the core of a page of 200,000 items waits until the slice of
-- the page ends. The shorter slice cut the 99th percentile of such
-- requests to about a third, for an idle server that wakes more often
-- ("Why the runtime keeps its default options, all but three" of
-- @docs\/design\/choices.md@). @+RTS -C0.02 -RTS@ gives GHC's slice back.
--
-- __The allocation area.__ It is cut into pieces of 256 kB (@-n256k@), so
-- that a core with a large answer allocates in what the others leave, and
-- all of them collect less often (the same part of @choices.md@).
--
-- __The memory given back.__ What the heap no longer uses goes back to the
-- system at once (@--disable-delayed-os-memory-return@), not when the system
-- asks for it: until then it would count as memory of the program (the same
-- part of @choices.md@).
module Main (main) where

import Control.Exception (handle)
import Control.Monad (when)
import Data.Maybe (fromMaybe)
import Haskoin.Indexer.Audience (Audience (ProgramUser))
import Haskoin.Indexer.CheckDatabase (checkDatabase)
import Haskoin.Indexer.Managed.Choice (NodeChoice, nodeChoice)
import Haskoin.Indexer.Options (Options (..), descriptorsSource, readOptions, rpcAddressOf)
import Haskoin.Indexer.Run (runIndexer)
import Haskoin.Indexer.Run.Caller (Questions (..), Tell (..))
import Haskoin.Indexer.Run.Failure (RunFailed (..), exitCodeOf)
import Haskoin.Indexer.Run.Settings (AccountsFrom (..), Folders (..), Settings (..))
import Haskoin.Indexer.Wallet.Mode.Start (askedOf)
import Haskoin.Indexer.Wallet.Node.Kind (programAdvice)
import Haskoin.Network.Constants (withNetwork)
import Haskoin.Network.Data (Network)
import Lines (askLine, failWith, logLine, newLog, say, warn)
import System.Directory (getHomeDirectory)
import System.Exit (exitWith)
import System.FilePath ((</>))
import System.IO (BufferMode (..), hIsTerminalDevice, hSetBuffering, stderr, stdin, stdout)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  -- A line of the log in one write, which a full pipe takes whole or not
  -- at all ('Lines.logLine'): unbuffered, it is written a character at a
  -- time
  hSetBuffering stderr LineBuffering
  options <- readOptions
  home <- getHomeDirectory
  -- A check of the files starts nothing: no node, no server, no lock
  when options.checkDatabase $
    withNetwork options.network (\network -> checkDatabase (indexFolder network options home)) >>= exitWith
  choice <- either failWith pure (nodeChoice options)
  logs <- newLog
  let tell = Tell {said = say, warned = warn, logged = logLine logs, audience = ProgramUser}
      questions = Questions {canAsk = hIsTerminalDevice stdin, yes = options.yes, ask = askLine}
  -- The run has told the sentence of its failure
  -- The network of the options is opened here, once: the run is typed by it
  handle (\(RunFailed failure) -> exitWith (exitCodeOf failure)) $
    withNetwork options.network $ \network ->
      runIndexer (settingsOf network options home choice) tell questions

-- | The settings of a run, from the network of the options, the options,
-- the home folder and the node that the options choose.
settingsOf :: Network n -> Options -> FilePath -> NodeChoice -> Settings n
settingsOf network options home choice =
  Settings
    { network,
      folders =
        Folders
          { index = indexFolder network options home,
            node = options.nodeData,
            programs,
            usersNode = Just (home </> ".bitcoin")
          },
      choice,
      nodeRpc = rpcAddressOf options,
      bitcoind = options.bitcoind,
      temporary = options.temporary,
      host = options.host,
      port = options.port,
      buildMemory = options.buildMemory,
      buildCores = options.buildCores,
      cores = options.cores,
      blockTimeout = options.blockTimeout,
      txTimeout = options.txTimeout,
      asked = askedOf network options,
      descriptors = FromInput . descriptorsSource <$> options.descriptors,
      newSync = options.newSync,
      advice = programAdvice
    }
  where
    -- The folder of the indexer in the home folder: the default folders of
    -- the indexes, the program bitcoind that the indexer downloads, and the
    -- locks of "Haskoin.Indexer.FolderLock"
    programs = home </> ".haskoin-indexer"

-- | The folder of the index: @--dir@, or the folder of the network in the
-- folder of the indexer in the home folder.
indexFolder :: Network n -> Options -> FilePath -> FilePath
indexFolder network options home = fromMaybe (home </> ".haskoin-indexer" </> network.name) options.index
