{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Embedded
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The indexer in another program: the whole interface that a program
-- that embeds the indexer imports, as hw does to run a wallet index of
-- its own on the user's computer.
--
-- == The problem
--
-- The program @haskoin-indexer@ asks its questions at a terminal, writes
-- its lines on its standard output and error, finds its folders in the
-- home folder, and ends its process with a code. A program that embeds
-- the indexer has its own terminal, its own log and its own folders, asks
-- its user itself, and must not end. It also needs an interface that
-- stays the same while the modules of the indexer change.
--
-- == The design
--
-- One module, which re-exports what the caller needs and nothing else,
-- on top of the run of the program ("Haskoin.Indexer.Run"), so that the
-- caller gets what the program does, and the same answers. The rules of
-- every call:
--
-- * __No question, no standard input.__ A call never reads the standard
--   input and never asks. Each question of the program is a call of its
--   own ('findNode', 'downloadNode', 'checkRoom'), a field that the
--   caller sets, in the options of a run t'RunOptions', or a failure, a
--   t'Failure'.
-- * __Only the folders given.__ The calls read and write in the folders
--   of t'Folders' only, and in the data folder of a program @bitcoind@
--   that they ask its version, which is a new folder of the programs
--   folder, deleted after. They never look at the home folder, at
--   @~\/.bitcoin@ or at @~\/.haskoin-indexer@.
-- * __No end of the process.__ An expected failure is a t'Failure' that
--   the call returns, with its data, and the indexer's sentence for it
--   ('describeFailure').
-- * __Lines through the caller.__ Every line of the indexer goes to the
--   function @log@ of the settings, one whole line at a time.
-- * __One call at a time in a process.__ 'setUpWalletIndex' and
--   'runWalletIndex' change what the whole process shares (the mask of
--   files, the capabilities of the runtime, and for a run the handlers
--   of SIGINT and SIGTERM), and put back at their return what they found
--   at their start. Two of these calls at once in one process would put
--   back each other's values, and leave the process without its own: a
--   process runs one of them at a time, as hw runs one index in each.
--   The other calls change nothing that the process shares.
--
-- A wallet index of the caller: the indexer follows the accounts that the
-- caller gives, on a node that it runs and prunes, of the program
-- @bitcoind@ that the caller gives, in a data folder of the caller, and
-- answers the routes of haskoin-store about them on @127.0.0.1@ only.
--
-- == The order of the calls
--
-- 1. 'supportedNetwork', 'indexState': whether there is an index to set
--    up.
-- 2. 'roomNeeded', 'checkRoom', 'findNode', and after a yes of the user
--    'downloadNode': what the first start needs.
-- 3. 'setUpWalletIndex', after the user's yes to the first sync: the
--    folder becomes a wallet index, and the call returns.
-- 4. 'runWalletIndex', at each start: it follows the chain and serves
--    until SIGTERM or SIGINT.
-- 5. 'requestNewSync', when the user asks for a new first sync, at any
--    time, a run going on or not: the next start of 'runWalletIndex'
--    begins it.
-- 6. 'indexInUse', then 'deleteWalletIndex' after a yes of the user,
--    once the caller's service has stopped: the index and its node
--    folder go, under the locks that a run takes.
module Haskoin.Indexer.Embedded
  ( -- * Networks
    supportedNetwork,

    -- * Settings
    Folders (..),
    Settings (..),
    RunOptions (..),
    defaultRunOptions,

    -- * The state of a folder
    IndexState (..),
    indexState,

    -- * Room
    Room (..),
    roomNeeded,
    checkRoom,

    -- * The program of the node
    NodeProgram (..),
    Place (..),
    findNode,
    Progress (..),
    downloadNode,

    -- * Accounts
    Descriptor,
    parseDescriptor,

    -- * The index
    setUpWalletIndex,
    runWalletIndex,
    requestNewSync,
    deleteWalletIndex,
    indexInUse,

    -- * Failures
    Failure (..),
    describeFailure,
    needsPerson,
    NoProgram (..),
    Short (..),
    ShortFor (..),
    Download (..),
    FetchFailure (..),
    Guarded (..),
    LockRefusal (..),
    Refusal (..),
    ModeFileError (..),
  )
where

import Control.Exception (IOException, displayException, try)
import Data.Bifunctor (first)
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Word (Word64)
import Haskoin.Indexer.Audience (Audience (..))
import Haskoin.Indexer.Exceptions (trySync)
import Haskoin.Indexer.FolderLock (Guarded (..), LockRefusal (..))
import Haskoin.Indexer.Managed.Choice (NodeChoice (..))
import Haskoin.Indexer.Managed.Fetch (FetchFailure (..), askIdentity, fetchBitcoindWith, findDownloaded, findOnPath, ownBitcoind)
import Haskoin.Indexer.Managed.Program (Bitcoind (..), Identity (..), Place (..), choose)
import Haskoin.Indexer.Managed.Release (Archive (..), Download (..), archiveFor, downloadOf)
import Haskoin.Indexer.Managed.Room (Short (..), ShortFor (..), walletShortage)
import Haskoin.Indexer.Networks (Need (..), NetworkFacts (..), WalletNode (..), factsOf, knownNetworks)
import Haskoin.Indexer.Run qualified as Run
import Haskoin.Indexer.Run.Caller (Questions (..), Tell (..))
import Haskoin.Indexer.Run.Delete (removeEntry, unfinishedDeletion)
import Haskoin.Indexer.Run.Delete qualified as Delete
import Haskoin.Indexer.Run.Failure (Failure (..), NoProgram (..), RunFailed (..))
import Haskoin.Indexer.Run.Failure qualified as Failure
import Haskoin.Indexer.Run.Node (roomShort)
import Haskoin.Indexer.Run.Settings (AccountsFrom (..))
import Haskoin.Indexer.Run.Settings qualified as Run
import Haskoin.Indexer.Wallet.Descriptor (Descriptor)
import Haskoin.Indexer.Wallet.Descriptor qualified as Descriptor
import Haskoin.Indexer.Wallet.Descriptor.Refusal (refusalText)
import Haskoin.Indexer.Wallet.Mode.File (ModeFile (..), ModeFileError (..), describeModeFileError)
import Haskoin.Indexer.Wallet.Mode.Folder (readHolds, writeRequest)
import Haskoin.Indexer.Wallet.Mode.Request (requestPath)
import Haskoin.Indexer.Wallet.Mode.Start (Asked (..), Holds (..), Refusal (..), walletFolder, walletHost)
import Haskoin.Indexer.Web.Health (BlockLimit (..))
import Haskoin.Network.Constants (KnownNetwork, SomeNetwork)
import Haskoin.Network.Data (Net, Network)
import Network.HTTP.Client.TLS (newTlsManager)
import System.Directory (makeAbsolute)
import System.Info (arch)

-- | Whether the indexer runs a wallet index on a network: @btc@, @bch@,
-- @btctest4@, @bchtest4@, @btcreg@ and @bchreg@, by the name of the
-- network. Every other call refuses another network, or fails on it.
supportedNetwork :: Network n -> Bool
supportedNetwork network = network.name `elem` map (.name) knownNetworks

-- | The folders of a wallet index. The calls read and write nothing
-- else: see the head of the module.
data Folders = Folders
  { -- | the folder of the index, made when it is not there
    index :: !FilePath,
    -- | the data folder of the node that the indexer runs, made when it
    -- is not there; one of its own, which no other node uses
    node :: !FilePath,
    -- | Where 'downloadNode' keeps the programs that it downloads, one
    -- folder for each release, and where the indexer keeps the locks
    -- that a folder cannot hold (@locks@) and asks a program its version
    -- (a new folder each time, deleted after). One folder may serve
    -- every network.
    programs :: !FilePath
  }

-- | What a wallet index is given at each call.
data Settings (n :: Net) = Settings
  { -- | the network, one that 'supportedNetwork' takes
    network :: !(Network n),
    folders :: !Folders,
    -- | the port of the server, always on the address @127.0.0.1@
    port :: !Int,
    -- | the program @bitcoind@ of the node, as 'findNode' or
    -- 'downloadNode' gave it
    nodeProgram :: !FilePath,
    -- | Takes each line of the indexer, one whole line at a time, from
    -- any thread: the start, the first sync, the node, the requests, the
    -- stop. It should take a line at once: the indexer waits for it. What
    -- it throws is ignored, and the line lost.
    log :: Text -> IO (),
    -- | The words that tell the user how to start a new first sync, in
    -- every sentence of the indexer that names that remedy: the log, the
    -- failures, the check @wallet@ of @\/health@, and the answer of a
    -- route that refuses an address. The program gives @start the
    -- indexer again with --new-sync@; hw gives, for example, @run hw
    -- resyncindexer --network btc@.
    newSyncAdvice :: !Text
  }

-- | What one start of 'runWalletIndex' does beside its settings. A new
-- first sync is no option of a start: 'requestNewSync' asks for it, and
-- the folder keeps the request until a start has made it durable.
data RunOptions = RunOptions
  { -- | The cores that answer questions and follow the node, 1 or more
    -- ('TooFewCores'), at most those of the machine. The run sets the
    -- capabilities of the runtime of the whole process to that many, and
    -- puts the count before back when it returns: the caller sets the
    -- count that it wants after the run, not before it.
    cores :: !Int
  }

-- | 4 cores, as the program has by default.
defaultRunOptions :: RunOptions
defaultRunOptions = RunOptions {cores = 4}

-- | What the folder of an index holds.
data IndexState
  = -- | No index: the folder is not there, or empty, or holds a set-up
    -- that stopped before its end, which 'setUpWalletIndex' finishes.
    NotSetUp
  | -- | a wallet index of this network, set up
    WalletIndex !SomeNetwork
  | -- | a whole index, which a wallet index never uses
    WholeIndex
  | -- | A wallet index of another format, which this version of the
    -- indexer does not read: the version that its file names. A new
    -- index in a new folder is needed, which reads the chain again.
    OtherFormat !Text
  | -- | a wallet index whose file cannot be read, and why
    Damaged !Text
  deriving (Eq, Show)

-- | What the folder of an index holds. It reads three files of the
-- folder at most, writes nothing, and takes no lock: a run may hold the
-- folder. A folder whose deletion stopped before its end
-- ('deleteWalletIndex') is 'Damaged', whatever else it holds.
indexState :: FilePath -> IO IndexState
indexState folder = stateOf <$> unfinishedDeletion folder <*> readHolds folder

-- | What the folder of an index holds, given whether a deletion of it
-- stopped before its end, and its files.
stateOf :: Bool -> Holds -> IndexState
stateOf unfinished holds = case holds.modeFile of
  _ | unfinished -> Damaged (Text.pack "a deletion of the index stopped before its end: delete the index again to finish it")
  _ | holds.manifest -> WholeIndex
  Nothing -> NotSetUp
  Just (Right mode) -> WalletIndex mode.network
  Just (Left (OtherFormatVersion version)) -> OtherFormat (Text.pack version)
  Just (Left failure) -> Damaged (Text.pack (describeModeFileError failure))

-- | The room that the first sync of a wallet index takes at its peak, in
-- bytes of a billion to the GB, as measured on each network.
data Room = Room
  { -- | on the drive of the data folder of the node: its files, mostly
    -- the set of unspent outputs, which a pruned node keeps whole
    node :: !Word64,
    -- | on the drive of the folder of the index: the wallet index
    index :: !Word64
  }
  deriving (Eq, Show)

-- | The room that the first sync of a wallet index takes on a network.
-- When the two folders are on one drive, it needs both there.
roomNeeded :: Network n -> Room
roomNeeded network = Room {node = gb need.node, index = gb need.build}
  where
    need = (factsOf network).walletNode.room
    gb count = count * 1000000000

-- | The check of the room that the first start makes, by the free bytes of
-- the drives of the two folders (or of the folders above them that are
-- there), against 'roomNeeded': 'TooLittleRoom' with the drive that lacks
-- room. A node folder that holds block files of the network needs no
-- room: the node started before. It writes nothing.
checkRoom :: Network n -> Folders -> IO (Either Failure ())
checkRoom network folders = do
  node <- makeAbsolute folders.node
  short <- roomShort network node folders.index (\folder -> walletShortage EmbeddingUser network folder folders.index)
  pure (maybe (Right ()) (Left . TooLittleRoom) short)

-- | A program @bitcoind@ that a run can use.
data NodeProgram = NodeProgram
  { path :: !FilePath,
    -- | where it was found: 'Downloaded' in the programs folder, or
    -- 'OnPath', never 'Given'
    place :: !Place,
    -- | the version that it says, such as @32.1.0@, when it names itself
    -- as the program of the network; 'Nothing' for a program that names
    -- itself otherwise, which the indexer runs all the same
    version :: !(Maybe Text)
  }
  deriving (Eq, Show)

-- | The @bitcoind@ that a start of the program would run for a network,
-- by the program's own rule: the one of the @PATH@, else the one that
-- 'downloadNode' kept in the programs folder, each when it is not the
-- program of the other chain; 'Nothing' when there is none, and the
-- program would ask to download one. It runs each program found once,
-- with @--version@, in a new folder of the programs folder.
findNode :: Folders -> Network n -> IO (Maybe NodeProgram)
findNode folders network = do
  let programs = folders.programs
  onPath <- findOnPath programs
  downloaded <- findDownloaded programs (ownBitcoind programs (downloadOf (factsOf network).client))
  pure $ case choose EmbeddingUser network Nothing onPath downloaded of
    Right (_, Just found) -> Just (nodeProgramOf found)
    _ -> Nothing

-- | How far a download is.
data Progress = Progress
  { -- | the bytes received so far
    received :: !Word64,
    -- | the bytes of the whole archive
    size :: !Word64
  }
  deriving (Eq, Show)

-- | Downloads the release of the node of a network that the indexer
-- knows, from its publisher, given what to do with the progress, which
-- is called after each piece of the download. The program is kept in the
-- programs folder only when the archive has the SHA-256 that the
-- indexer holds for it; else nothing is kept. Failures:
-- 'NoNodeProgram' with 'NoArchiveFor' when the release has no archive
-- for this machine, 'DownloadFailed' for the rest. It writes no line.
downloadNode :: Folders -> Network n -> (Progress -> IO ()) -> IO (Either Failure NodeProgram)
downloadNode folders network progress =
  case archiveFor download arch of
    Nothing -> pure (Left (NoNodeProgram download (NoArchiveFor arch)))
    Just archive -> do
      manager <- newTlsManager
      let told count = progress Progress {received = fromIntegral count, size = fromIntegral archive.size}
      fetchBitcoindWith manager archive kept told (\_ -> pure ()) >>= \case
        Left failure -> pure (Left (DownloadFailed download failure))
        Right () -> Right . nodeProgramOf . Bitcoind Downloaded kept <$> askIdentity folders.programs kept
  where
    download = downloadOf (factsOf network).client
    kept = ownBitcoind folders.programs download

-- | A program found, for the caller.
nodeProgramOf :: Bitcoind -> NodeProgram
nodeProgramOf found =
  NodeProgram
    { path = found.path,
      place = found.place,
      version = case found.identity of
        Known _ version -> Just (Text.pack version)
        Unknown _ -> Nothing
    }

-- | Reads one descriptor, as hw writes it (@pkh([fp\/44h\/0h\/0h]xpub...\/\<0;1\>\/*)#checksum@,
-- @wpkh(...)@, @sh(wpkh(...))@), for a network, or why it is refused,
-- in a sentence that names no key. The line has no spaces around it.
-- A descriptor of one chain only (@\/0\/*@) is an account with its other
-- chain in another descriptor: the calls take both.
parseDescriptor :: Network n -> Text -> Either Text Descriptor
parseDescriptor network = first refusalText . Descriptor.parseDescriptor network

-- | Makes the folder of the index a wallet index of the accounts given,
-- with the node that the indexer runs: what the first start of the
-- program with @--wallet@ writes in its folder, after the yes of its
-- question, which this call is. No node is started, no port is taken,
-- and nothing runs after the return; the locks of the folders are
-- released. 'runWalletIndex' then starts the node, which downloads the
-- chain, and the first sync.
--
-- It is safe to call again after a failure: a folder that a set-up left
-- before its end is set up again. Failures: 'WalletIndexThere' when the
-- folder holds a wallet index already; 'ModeRefused' for a folder of a
-- whole index or of another format; 'FolderLocked' when a run holds the
-- folder; 'AccountsRefused' for accounts of one chain or of no account;
-- 'NodeFolderOfAnother' when the node folder holds the blocks of a node
-- of another; 'TooLittleRoom'; and those of the program of the node
-- given ('Other').
--
-- It runs alone in the process: see "one call at a time" in the head of
-- the module.
setUpWalletIndex :: (KnownNetwork n) => Settings n -> [Descriptor] -> IO (Either Failure ())
setUpWalletIndex settings accounts = caught (Run.setUpWalletIndex (runSettings settings defaultRunOptions (Just accounts)) (tellOf settings.log) noQuestions)

-- | A later start of the wallet index: it adds the accounts given that
-- the index does not follow yet, starts the node, follows the chain and
-- serves on @127.0.0.1@ at the port of the settings, until SIGTERM or
-- SIGINT, which return 'Right'; or until a failure.
--
-- * __Signals.__ It installs its own handlers of SIGTERM and SIGINT for
--   the time of the run, and puts the handlers before back before it
--   returns: the caller installs none. The first signal stops the
--   server, then the follower, then the node, with a wait for each.
-- * __Locks.__ It holds the locks of the folder of the index and of the
--   node folder for the whole run, and releases them before it returns:
--   a second run on the same folder fails at once, with 'FolderLocked'.
-- * __The port.__ It binds the port before the node starts, and listens
--   once it serves: a port that a server uses fails in a second, with
--   'CannotServe', and no node is started.
-- * __Accounts.__ An account given that the index does not follow is
--   added, and the log says so; while a new first sync runs, an account
--   with a past is not added, the log says why, and the next new first
--   sync takes it. An account that the index follows and that is not
--   given stays.
-- * __A new first sync.__ A start begins one, with every account, when
--   the folder holds a request of 'requestNewSync' that the index has not
--   taken, and the log says so. The request is taken in the one write
--   that makes the new first sync durable: a start that fails before
--   leaves it for the next start, and no start after begins it again.
-- * __The process.__ The mask of files of the process is 077 while it
--   runs, and the capabilities of the runtime are its 'cores'; both are
--   put back before it returns. It runs alone in the process: see "one
--   call at a time" in the head of the module.
--
-- It stops its node in order before it returns, whatever the end, and
-- returns the failure that ended it, even when a signal comes while its
-- node stops. Failures: 'TooFewCores' at once, before anything starts,
-- for 'cores' below 1; 'NoWalletIndex' for a folder that
-- 'setUpWalletIndex' did not set up; 'WalletStopped', which
-- 'needsPerson', when the follower ended on a failure that comes again
-- at each start; and those of a start of the program.
runWalletIndex :: (KnownNetwork n) => Settings n -> RunOptions -> [Descriptor] -> IO (Either Failure ())
runWalletIndex settings options accounts
  | options.cores < 1 = pure (Left (TooFewCores options.cores))
  | otherwise =
      -- No account given: none to add
      caught (Run.runWalletIndex (runSettings settings options (if null accounts then Nothing else Just accounts)) (tellOf settings.log) noQuestions)

-- | Asks for a new first sync of the wallet index of a folder, which
-- reads the whole chain again for every account: the next start of
-- 'runWalletIndex' begins it, as a start of the program with
-- @--new-sync@ and a yes in advance. The index keeps the request in its
-- folder, in a file of one line, @new-sync-request@ (the id of the
-- request, new at each call), written so that it is whole after a loss
-- of power.
--
-- * __No lock.__ It takes no lock, so that it works while a run holds
--   the folder: a caller writes the request, then stops the run and
--   starts it again. A run that goes on ignores it; the next start
--   takes it.
-- * __Kept until it is durable.__ A start takes the request in the
--   write of its mode file that makes the new first sync durable, and
--   records its id there. Every failure before that write, such as
--   'FolderLocked', a drive without the room of the new generation, a
--   write that fails, a signal or a loss of power, leaves the request
--   for the next start; no start after
--   it begins the same new first sync again. The caller keeps no mark of
--   its own.
-- * __One sync for two calls.__ Two calls before a start ask for one new
--   first sync. A call while a new first sync runs makes the next start
--   begin another, with every account, as an added account with a past
--   does.
-- * __The file stays.__ No start deletes the file: a start that deleted
--   a request that it took could delete one that a call wrote meanwhile.
--   It stays, a few bytes, until the next call replaces it or the folder
--   is deleted.
--
-- It reads the folder as 'indexState' does, judges it as a start of
-- wallet mode does, and changes nothing that the process shares.
-- Failures: 'NoWalletIndex' for a folder with no
-- wallet index ('NotSetUp'); 'ModeRefused', as a start gives it, for a
-- folder of a whole index or of both, or a mode file that cannot be
-- read; 'DeletionUnfinished', as a start gives it, for a folder whose
-- deletion stopped before its end ('deleteWalletIndex'); 'Other' when
-- the file cannot be written, with the reason.
requestNewSync :: Folders -> IO (Either Failure ())
requestNewSync folders = do
  let index = folders.index
  unfinished <- unfinishedDeletion index
  holds <- readHolds index
  case walletFolder holds of
    _ | unfinished -> pure (Left (DeletionUnfinished index))
    Left refusal -> pure (Left (ModeRefused index refusal))
    Right Nothing -> pure (Left (NoWalletIndex index))
    Right (Just _) -> first (Other . unwritten index) <$> try @IOException (writeRequest index)
  where
    unwritten index e = "The request of a new first sync cannot be written in " <> requestPath index <> ": " <> displayException e <> "."

-- | Deletes a wallet index: the folder of the index and the node folder,
-- under the locks that a run takes, given where the lines go, as the
-- @log@ of the t'Settings': one whole line at a time, and what it throws
-- ignored. The wait for a node that a killed run left running can take
-- minutes, and the log says why it waits. A folder that is not there is
-- skipped; neither there is 'Right', with nothing written.
--
-- In order: the locks of both folders, as a start takes them; a node
-- left running on the node folder, stopped with SIGTERM and waited for
-- with no limit; a marker file in the folder of the index, which every
-- start refuses, and 'indexState' calls 'Damaged', until the deletion
-- ends; the node folder, then the folder of the index, each with its
-- lock file last; then the files of the locks of the folders deleted,
-- in the programs folder. It works on any folder but a whole index: a
-- wallet index, one of another format, a damaged one, a set-up that
-- stopped, a node folder alone. A link is removed, never what it names;
-- a folder given as a link goes, then the link.
--
-- * __Locks.__ It holds the locks of both folders until both are gone,
--   and releases them on every way out, an asynchronous exception
--   included: a start during the deletion is refused.
-- * __Failures.__ 'FolderLocked', the failure of a start, when a run
--   holds a folder, or when a folder cannot be locked: nothing changes.
--   'ModeRefused' with 'WholeIndexThere' for a folder of a whole index,
--   which is never deleted. 'NodeNotStopped' when a node left running
--   cannot be signalled, such as a process of another user: nothing is
--   deleted. 'DeletionFailed' with the path and the reason of the
--   system when a write or a removal fails half way: a start refuses the
--   folder ('DeletionUnfinished'), and a second call, once the cause is
--   gone, finishes the deletion.
-- * __Interrupted.__ An asynchronous exception, such as a timeout of
--   the caller, during the wait for a node left running deletes
--   nothing; later, it leaves the marker, as a failure does.
--
-- It changes nothing that the process shares, and may run beside the
-- other calls; a run of the same folders in this process or another is
-- refused by the locks.
deleteWalletIndex :: Folders -> (Text -> IO ()) -> IO (Either Failure ())
deleteWalletIndex folders logLine = caught (Delete.deleteWalletIndex removeEntry (runFolders folders) (tellOf logLine))

-- | Whether a run holds the folder of the index or the node folder:
-- 'Just' the failure that a start would get then ('FolderLocked'), or
-- that a folder cannot be locked, else 'Nothing'. It takes the locks of
-- 'deleteWalletIndex' and releases them at once, makes no folder, and
-- writes no line. A hint, for a question to the user before a
-- deletion: a run may start right after it, and only the locks that
-- 'deleteWalletIndex' holds make the deletion safe.
indexInUse :: Folders -> IO (Maybe Failure)
indexInUse folders = either Just (const Nothing) <$> caught (Delete.tryLocks (runFolders folders) (tellOf (\_ -> pure ())))

-- | The folders of a run, for the folders of a caller.
runFolders :: Folders -> Run.Folders
runFolders folders = Run.Folders {index = folders.index, node = Just folders.node, programs = folders.programs, usersNode = Nothing}

-- | The settings of a run of the program, for a wallet index of a caller,
-- with the accounts given, if any.
runSettings :: Settings n -> RunOptions -> Maybe [Descriptor] -> Run.Settings n
runSettings settings options accounts =
  Run.Settings
    { network = settings.network,
      folders = runFolders settings.folders,
      choice = OwnNode,
      nodeRpc = Left "The indexer runs its own node.",
      bitcoind = Just settings.nodeProgram,
      temporary = Nothing,
      host = walletHost,
      port = settings.port,
      buildMemory = Nothing,
      buildCores = Nothing,
      cores = options.cores,
      blockTimeout = ChainLimit,
      -- The default of the program's --tx-timeout
      txTimeout = 30 * 60,
      asked =
        Asked
          { wallet = True,
            width = Nothing,
            network = settings.network,
            wholeOnly = [],
            walletOnly = [],
            accounts = True,
            -- A folder with no index is refused for that
            -- ('NoWalletIndex'), not for a new first sync
            newSync = False,
            host = walletHost
          },
      descriptors = FromCaller <$> accounts,
      -- The caller asks for a new first sync with 'requestNewSync'
      newSync = False,
      advice = Text.unpack settings.newSyncAdvice
    }

-- | Every line of a run to the caller's log, a line at a time, and what
-- the log throws ignored: a line must never stop a run
-- ("Haskoin.Indexer.Run.Caller").
tellOf :: (Text -> IO ()) -> Tell
tellOf logLine = Tell {said = told, warned = told, logged = told, audience = EmbeddingUser}
  where
    told = mapM_ (\line -> () <$ trySync (logLine (Text.pack line))) . lines

-- | No person to ask: each question that may be answered in advance is a
-- yes, and each other one fails or leaves the run as the program does
-- without a terminal ("Haskoin.Indexer.Run.Caller").
noQuestions :: Questions
noQuestions = Questions {canAsk = pure False, yes = True, ask = \_ -> pure Nothing}

-- | The failure of a run, or any other synchronous exception of it as
-- 'Other' with its text.
caught :: IO () -> IO (Either Failure ())
caught action =
  trySync (try action) >>= \case
    Right (Right ()) -> pure (Right ())
    Right (Left (RunFailed failure)) -> pure (Left failure)
    Left other -> pure (Left (Other (displayException other)))

-- | The indexer's sentence for a failure, as its program writes it, but
-- with no option of the program, which the caller's user cannot give
-- ("Haskoin.Indexer.Audience"); it may hold several lines, as one for
-- each refused account.
describeFailure :: Failure -> Text
describeFailure = Text.pack . Failure.describeFailure EmbeddingUser

-- | Whether a failure comes again at each start until a person acts: the
-- follower of the index stopped ('WalletStopped'), and its sentence says
-- what to do, or a file of the index is damaged, or the index is of a
-- version before the checksums of its files ('IndexDamaged'), and the
-- index must be built again. A caller gives it its own exit code, so that
-- a service manager stops starting it again: the program gives 78.
needsPerson :: Failure -> Bool
needsPerson = Failure.needsPerson
