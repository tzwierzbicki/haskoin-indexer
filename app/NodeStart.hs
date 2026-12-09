{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The node of the program, in both modes: the locks of the folders, the
-- node that the indexer runs, up to its start, and the version of any
-- node.
--
-- Without @--node@, the indexer runs a node of its own
-- ("Haskoin.Indexer.Managed.Node"), of Bitcoin Core or of Bitcoin Cash
-- Node by the network. It first asks each @bitcoind@ that it finds what
-- it is, and runs none of the other chain
-- ("Haskoin.Indexer.Managed.Program"), and refuses a data folder that
-- holds the node of another network
-- ('Haskoin.Indexer.Managed.Node.otherNetworkBlocks'). Before the first
-- start of that node, it asks the user when the machine shows that the
-- user has a node already ("Haskoin.Indexer.Managed.Choice"), finds or
-- downloads the program @bitcoind@, after a question before a download
-- ("Haskoin.Indexer.Managed.Fetch"), and refuses a drive that is too
-- small ("Haskoin.Indexer.Managed.Room"). 'prepareNode' does all that, in
-- that order, and each mode then starts the node with its own arguments.
module NodeStart
  ( indexerHome,
    holdLock,
    Preparation (..),
    prepareNode,
    tellNode,
    startVersion,
  )
where

import Control.Monad (forM, unless, when, (>=>))
import Data.Maybe (fromMaybe, isJust)
import Haskoin.Indexer.Build.Drive (freeBytes)
import Haskoin.Indexer.FolderLock (Guarded (..), Locked, aloneOf, describeAlone, describeLockRefusal, lockFolder)
import Haskoin.Indexer.Managed.Answer (saysYes, saysYesOrNothing)
import Haskoin.Indexer.Managed.Choice (Facts (..), FirstStart (..), Sign, cannotAsk, filesSign, firstStart, programSign, question, refusal)
import Haskoin.Indexer.Managed.Confine (System (..))
import Haskoin.Indexer.Managed.Fetch (askIdentity, cannotAskDownload, describeFetchFailure, downloadQuestion, downloadRefused, fetchBitcoind, findDownloaded, findGiven, findOnPath, noArchive, ownBitcoind)
import Haskoin.Indexer.Managed.Node (NodeEvent (..), describeNodeEvent, describeOtherNetwork, otherNetworkBlocks)
import Haskoin.Indexer.Managed.Program (Bitcoind (..), Place (..), choose, describeBitcoind)
import Haskoin.Indexer.Managed.Release (Archive (..), Download (..), archiveFor, downloadOf, megabytes)
import Haskoin.Indexer.Managed.Room (Drives (..))
import Haskoin.Indexer.Networks (NetworkFacts (..), factsOf)
import Haskoin.Indexer.Node.BlocksFolder (firstFileNetworks, hasBlockFiles, openBlocksFolder)
import Haskoin.Indexer.Node.Rpc (Rpc, nodeVersion)
import Haskoin.Indexer.Node.Version (NodeVersion, versionWarning, wrongClient)
import Haskoin.Indexer.Options (Options (..), blocksPath)
import Haskoin.Network.Data (Network (..))
import Lines (Log, ask, askLine, failWith, logLine, say, warn)
import Network.HTTP.Client.TLS (newTlsManager)
import System.Directory (canonicalizePath, doesDirectoryExist, makeAbsolute)
import System.FilePath (dropTrailingPathSeparator, takeDirectory, (</>))
import System.IO (hIsTerminalDevice, stdin)
import System.IO.Error (catchIOError)
import System.Info (arch)
import System.Posix.Files (deviceID, getFileStatus)
import System.Timeout (timeout)

-- | The folder of the indexer in the home folder, given the home folder:
-- the default folders of the indexes, the program bitcoind that the
-- indexer downloads, and the locks of "Haskoin.Indexer.FolderLock".
indexerHome :: FilePath -> FilePath
indexerHome home = home </> ".haskoin-indexer"

-- | Locks a folder for this process, given the home folder, or ends the
-- program with the reason ("Haskoin.Indexer.FolderLock"). The log says
-- when the lock is in one place only.
holdLock :: FilePath -> Guarded -> FilePath -> IO Locked
holdLock home guarded folder =
  lockFolder (indexerHome home </> "locks") guarded folder >>= \case
    Left why -> failWith (describeLockRefusal guarded folder why)
    Right locked -> locked <$ mapM_ (warn . describeAlone folder) (aloneOf locked)

-- | What a mode adds to 'prepareNode'.
data Preparation a = Preparation
  { -- | The sentence that refuses a first start of the node for lack of
    -- room, given the data folder of the node and the room of the
    -- drives, if any.
    short :: FilePath -> Drives -> Maybe String,
    -- | What the mode does once the data folder of the node is known,
    -- and locked when it is there: before the question of the node.
    first :: FilePath -> IO a
  }

-- | The data folder of the node of the indexer and the program
-- @bitcoind@ that runs it, once each question is answered, the room
-- checked and the folder locked, given the home folder and the folder of
-- the index, with what the mode did first: see the head of the module.
prepareNode :: Options -> FilePath -> FilePath -> Preparation a -> IO (FilePath, FilePath, a)
prepareNode options home index preparation = do
  -- One spelling of the path, from the root, with no link: bitcoind
  -- needs a path from the root, and the indexer finds its node again by
  -- this path among the arguments of the process
  folder <- dropTrailingPathSeparator <$> canonicalizePath (fromMaybe (index </> "node") options.nodeData)
  let network = options.network
      download = downloadOf (factsOf network).client
      kept = ownBitcoind (indexerHome home) download
  -- What each bitcoind is, before a question: one of the other chain is
  -- no sign of a node of the network, and does not run
  given <- forM options.bitcoind $ findGiven >=> either (\path -> failWith ("The option --bitcoind names no program that this user can run: " <> path <> ".")) pure
  onPath <- if isJust given then pure Nothing else findOnPath
  downloaded <- if isJust given then pure Nothing else findDownloaded kept
  (passed, chosen) <- either failWith pure (choose network given onPath downloaded)
  files <- filesOf network (home </> ".bitcoin")
  facts <- Facts <$> doesDirectoryExist folder <*> pure files <*> pure (programSign network =<< onPath) <*> hIsTerminalDevice stdin
  -- Before the lock, which writes a file in the folder
  mapM_ (failWith . describeOtherNetwork network folder) =<< otherNetworkBlocks network folder
  -- A folder that is there may hold the node of another indexer: locked
  -- before a question or a download. One that is not there is locked
  -- after the questions, which ask whether it is there, so that a start
  -- that stops at one leaves no folder behind
  early <- if facts.started then Just <$> holdLock home NodeFolder folder else pure Nothing
  firstDone <- preparation.first folder
  case firstStart options facts of
    Start -> pure ()
    CannotAsk sign -> failWith (cannotAsk network sign)
    Ask sign -> do
      answer <- ask (question network sign folder)
      unless (saysYes answer) (failWith (refusal sign))
  -- Before anything is downloaded
  fresh <- not <$> hasBlockFiles (blocksPath network folder)
  when fresh $ do
    drives <- drivesOf folder index
    mapM_ failWith (preparation.short folder drives)
  mapM_ say passed
  program <- bitcoindFor network download kept chosen
  -- Before the node is found or started
  _ <- maybe (holdLock home NodeFolder folder) pure early
  pure (folder, program, firstDone)

-- | Writes the line of an event of the node: on the standard output for
-- what a start and a stop do, on the standard error for a node that the
-- system does not let the indexer confine, and in the log for what
-- happens to the node while the indexer serves.
tellNode :: Log -> NodeEvent -> IO ()
tellNode logs event = case event of
  Ended {} -> logLine logs line
  NotStarted {} -> logLine logs line
  Again -> logLine logs line
  Confining (NoLandlock _) -> warn line
  _ -> say line
  where
    line = describeNodeEvent event

-- | The program of the node of the indexer on a network, given the
-- release that it downloads, where it keeps it, and the program chosen,
-- if any: when there is none, it downloads one.
bitcoindFor :: Network -> Download -> FilePath -> Maybe Bitcoind -> IO FilePath
bitcoindFor network download kept = \case
  Just found -> found.path <$ say (describeBitcoind network found)
  Nothing -> case archiveFor download arch of
    Nothing -> failWith (noArchive download arch)
    Just archive -> do
      terminal <- hIsTerminalDevice stdin
      unless terminal (failWith (cannotAskDownload download))
      -- The end of the input is not the Enter key: no download
      answer <- maybe "no" id <$> askLine (downloadQuestion download archive kept)
      unless (saysYesOrNothing answer) (failWith (downloadRefused download))
      say ("Downloading " <> download.program <> " " <> download.release <> ".")
      manager <- newTlsManager
      let told size = say ("Downloaded " <> show (megabytes size) <> " MB.")
      fetchBitcoind manager archive kept told >>= either (failWith . describeFetchFailure download) pure
      say ("Its SHA-256 is the one that the indexer holds for this archive: " <> archive.sha256 <> ".")
      identity <- askIdentity kept
      kept <$ say (describeBitcoind network (Bitcoind Downloaded kept identity))

-- | The sign of the block files of the default folder of the nodes, for
-- a network: see "Haskoin.Indexer.Managed.Choice". A folder whose files
-- cannot be read is a sign, as one of the network.
filesOf :: Network -> FilePath -> IO (Maybe Sign)
filesOf network theirs = do
  let blocks = blocksPath network theirs
  there <- hasBlockFiles blocks
  if not there
    then pure Nothing
    else do
      found <- (firstFileNetworks =<< openBlocksFolder network blocks) `catchIOError` const (pure [])
      pure (filesSign network theirs found)

-- | The room on the drives of the data folder of the node and of the
-- folder of the index, which may not be there yet: the room of the
-- folder above them that is.
drivesOf :: FilePath -> FilePath -> IO Drives
drivesOf node index = do
  nodeAt <- existing node
  indexAt <- existing =<< makeAbsolute index
  Drives <$> freeBytes nodeAt <*> freeBytes indexAt <*> ((==) <$> device nodeAt <*> device indexAt)
  where
    device path = deviceID <$> getFileStatus path
    existing path = do
      there <- doesDirectoryExist path
      if there || takeDirectory path == path then pure path else existing (takeDirectory path)

-- | The version of the node, if its RPC answers within 5 seconds, after
-- the line that warns of a version that the indexer is not checked
-- against. It stops the program on a node of a program of another chain,
-- given how the address of its RPC is written.
startVersion :: Network -> String -> Rpc -> IO (Maybe NodeVersion)
startVersion network address rpc =
  timeout 5000000 (nodeVersion rpc) >>= \case
    Just (Right said) -> do
      mapM_ failWith (wrongClient address network said)
      Just said <$ mapM_ warn (versionWarning (factsOf network).client said)
    _ -> pure Nothing
