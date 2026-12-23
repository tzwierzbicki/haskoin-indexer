{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Run.Failure
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Why a run of the indexer ended before a stop was asked: a t'Failure'.
--
-- == The problem
--
-- The program ended on a failure with its sentence on the standard error
-- and the code 1, from wherever the failure was found. A program that
-- embeds the indexer must not end, and must tell its user in its own
-- words what to do: it needs to know which failure it is, with its data
-- (a port, a folder, the room of a drive), not only a sentence.
--
-- == The design
--
-- A run that fails tells the sentence of the failure through
-- 'Haskoin.Indexer.Run.Caller.warned', where it is found, as the program
-- wrote it, then throws t'RunFailed', with 'failWith'. The exception is
-- synchronous, as the 'System.Exit.ExitFailure' that the program threw
-- before: every @catch@, @try@ and 'Haskoin.Indexer.Exceptions.trySync'
-- in between treats it as it treated that one, and the node stops on the
-- way out as it did. The program catches it at the top and ends with the
-- code of 'exitCodeOf': 78 (@EX_CONFIG@) for an index that must be built
-- again, which no restart mends, so that a service manager can be told
-- not to start it again, and 1 for the others. A program that embeds the
-- indexer catches it and has the failure.
--
-- The failures that a program that embeds the indexer may word itself
-- have a constructor with their data; 'describeFailure' gives the
-- sentence of the indexer for the reader of the run
-- ("Haskoin.Indexer.Audience"): word for word what the program writes,
-- or the same without an option of the program. The
-- others are 'Other', with that sentence alone. 'needsPerson' marks those
-- that come again at each start until a person acts.
module Haskoin.Indexer.Run.Failure
  ( Failure (..),
    NoProgram (..),
    describeFailure,
    needsPerson,
    exitCodeOf,
    RunFailed (..),
    failWith,
  )
where

import Control.Exception (Exception, throwIO)
import Data.List (intercalate)
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Word (Word64)
import Haskoin.Indexer.Audience (Audience (..), byAudience)
import Haskoin.Indexer.FolderLock (Guarded, LockRefusal, describeLockRefusal)
import Haskoin.Indexer.Managed.Fetch (FetchFailure, cannotAskDownload, describeFetchFailure, downloadRefused, noArchive)
import Haskoin.Indexer.Managed.Node (describeNotStopped)
import Haskoin.Indexer.Managed.Release (Download)
import Haskoin.Indexer.Managed.Room (Short (..))
import Haskoin.Indexer.Run.Caller (Tell (..))
import Haskoin.Indexer.Wallet.Follow (Ended (..), describeEnded)
import Haskoin.Indexer.Wallet.Mode.Question (cannotAskNodeFolder)
import Haskoin.Indexer.Wallet.Mode.Start (Refusal, describeRefusal)
import System.Exit (ExitCode (..))
import System.Posix.Types (ProcessID)

-- | Why a run ended before a stop was asked.
data Failure
  = -- | The server cannot listen: the host, the port, whether another
    -- socket holds the port (@EADDRINUSE@), and the description of the
    -- system.
    CannotServe !String !Int !Bool !String
  | -- | A drive has too little room for the first start of a node or of an
    -- index.
    TooLittleRoom !Short
  | -- | No program @bitcoind@ for the node of the indexer, and none
    -- downloaded: the release that the indexer downloads, and why.
    NoNodeProgram !Download !NoProgram
  | -- | The program @bitcoind@ that the caller names (@--bitcoind@) is no
    -- program that this user can run: the path.
    CannotRunProgram !FilePath
  | -- | The download of the program of the node kept no program.
    DownloadFailed !Download !FetchFailure
  | -- | A folder is locked by another process, or cannot be locked: its
    -- kind (the index, the node, the temporary files), the folder, and
    -- why.
    FolderLocked !Guarded !FilePath !LockRefusal
  | -- | The folder of the index refuses the start: it holds an index of
    -- another mode, or of another format, or the start asks for
    -- what its mode does not take. The folder, and why.
    ModeRefused !FilePath !Refusal
  | -- | The data folder of the node of wallet mode holds the blocks of
    -- another, whose use only a person at a terminal may agree to: the
    -- folder, who the other is, and the bytes of its block files.
    NodeFolderOfAnother !FilePath !String !Word64
  | -- | A later start of a wallet index for a caller that goes on, on a
    -- folder that holds none, or one that a first start did not finish:
    -- the folder ("Haskoin.Indexer.Run"). The program never fails so: its
    -- start without an index is a first start.
    NoWalletIndex !FilePath
  | -- | The set-up of a wallet index on a folder that holds one already:
    -- the folder ("Haskoin.Indexer.Run").
    WalletIndexThere !FilePath
  | -- | Accounts that the run cannot read: the refusal of each, a line
    -- each.
    AccountsRefused ![Text]
  | -- | A run of a caller that goes on was given less than one core: the
    -- count given ("Haskoin.Indexer.Embedded"). The program never fails
    -- so: its option @--cores@ refuses such a count.
    TooFewCores !Int
  | -- | The deletion of a wallet index found a node that an earlier run
    -- left running on the node folder, and cannot stop it: the folder,
    -- the process, and the reason of the system, such as a process of
    -- another user. Nothing was deleted ("Haskoin.Indexer.Run.Delete").
    NodeNotStopped !FilePath !ProcessID !String
  | -- | The deletion of a wallet index stopped at a path that it could
    -- not write or delete: the path, and the reason of the system. A
    -- second deletion finishes it ("Haskoin.Indexer.Run.Delete").
    DeletionFailed !FilePath !String
  | -- | The folder of the index holds the marker of a deletion that
    -- stopped before its end, and holds a part of an index only: every
    -- start refuses it. The folder ("Haskoin.Indexer.Run.Delete").
    DeletionUnfinished !FilePath
  | -- | The follower of the wallet index ended on a failure that lasts,
    -- with its sentence, which the log has told already.
    WalletStopped !String
  | -- | The follower of the whole index ended on a failure, with its line,
    -- which the log has told already.
    ChainNotFollowed !String
  | -- | The index must be built again: a file of it, whole or wallet, does
    -- not have the checksum of its manifest, or the wallet index is from
    -- before the checksums. With the line that says which and how to build
    -- it again, which the log or the standard error has told already.
    IndexDamaged !String
  | -- | Any other failure, with its sentence.
    Other !String
  deriving (Eq, Show)

-- | Why there is no program for the node of the indexer.
data NoProgram
  = -- | the release has no archive for this machine, named as the
    -- system names its architecture
    NoArchiveFor !String
  | -- | no person can answer the question before the download
    DownloadNotAsked
  | -- | the person said no to the download
    DownloadRefused
  deriving (Eq, Show)

-- | The sentence of a failure for a reader: as the program writes it, or
-- without the options of the program.
describeFailure :: Audience -> Failure -> String
describeFailure audience = \case
  CannotServe host port _ why -> "Cannot serve on " <> host <> ":" <> show port <> ": " <> why <> "."
  TooLittleRoom short -> short.sentence
  NoNodeProgram download why -> case why of
    NoArchiveFor machine -> noArchive audience download machine
    DownloadNotAsked -> cannotAskDownload download
    DownloadRefused -> downloadRefused download
  CannotRunProgram path -> byAudience audience "The option --bitcoind names no program that this user can run: " "The program given for the node is no program that this user can run: " <> path <> "."
  DownloadFailed download why -> describeFetchFailure audience download why
  FolderLocked guarded folder why -> describeLockRefusal audience guarded folder why
  ModeRefused folder why -> describeRefusal audience folder why
  NodeFolderOfAnother folder owner size -> cannotAskNodeFolder audience folder owner size
  NoWalletIndex folder -> "The folder " <> folder <> " holds no wallet index: set one up there first."
  WalletIndexThere folder -> "The folder " <> folder <> " holds a wallet index already: it is set up."
  AccountsRefused refusals -> intercalate "\n" (map Text.unpack refusals)
  TooFewCores count -> "A run of the indexer needs 1 core or more: " <> show count <> " was given."
  NodeNotStopped folder pid why -> describeNotStopped folder pid why <> " The index is not deleted: stop that process first."
  DeletionFailed path why -> "The deletion of the index stopped at " <> path <> ": " <> why <> ". Delete the index again once the cause is gone."
  DeletionUnfinished folder ->
    "A deletion of the index in "
      <> folder
      <> " stopped before its end: the folder holds a part of the index only, which no start uses. "
      <> byAudience audience ("Delete the folder " <> folder <> ".") "Delete the index again to finish it."
  WalletStopped why -> describeEnded (EndedFor why)
  ChainNotFollowed line -> line
  IndexDamaged line -> line
  Other sentence -> sentence

-- | Whether a failure comes again at each start until a person acts: the
-- end of the follower of the wallet index, whose sentence starts with
-- @The wallet index stopped.@ and says what to do, and an index that must
-- be built again.
needsPerson :: Failure -> Bool
needsPerson = \case
  WalletStopped _ -> True
  IndexDamaged _ -> True
  _ -> False

-- | The exit code of the program for a failure: 78 (@EX_CONFIG@ of
-- @sysexits.h@) for an index that must be built again, as haskoin-store gives
-- for a database that it refuses, so that a service manager can be told
-- not to start it again (@RestartPreventExitStatus=78@ of systemd); 1 for
-- every other.
exitCodeOf :: Failure -> ExitCode
exitCodeOf = \case
  IndexDamaged _ -> ExitFailure 78
  _ -> ExitFailure 1

-- | The exception that ends a run on a failure: see the head of the
-- module.
newtype RunFailed = RunFailed Failure

-- | In the words of the program, which a caller that catches the
-- exception does not see.
instance Show RunFailed where
  show (RunFailed failure) = describeFailure ProgramUser failure

instance Exception RunFailed

-- | Ends a run on a failure: tells its lines where the program wrote them,
-- then throws t'RunFailed'.
failWith :: Tell -> Failure -> IO a
failWith tell failure = mapM_ tell.warned (toldLines tell.audience failure) >> throwIO (RunFailed failure)

-- | The lines that a run tells of its failure: none for an end of a
-- follower or an index that must be built again, which the log or the
-- standard error has told, and a line for each refused account.
toldLines :: Audience -> Failure -> [String]
toldLines audience = \case
  WalletStopped _ -> []
  ChainNotFollowed _ -> []
  IndexDamaged _ -> []
  AccountsRefused refusals -> map Text.unpack refusals
  failure -> [describeFailure audience failure]
