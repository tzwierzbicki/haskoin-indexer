{-# LANGUAGE CApiFFI #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.FolderLock
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- One indexer at a time on a folder of this machine: the folder of an
-- index, the data folder of the node that the indexer runs, and the
-- folder of the temporary files of a first build.
--
-- == The problem
--
-- Nothing stopped two processes of the indexer on one folder. With
-- @--node@, a second start on the folder of a running index built or
-- followed beside the first, and only a port in use could stop it. With
-- its own node, a second start took the running node as its own
-- ("Haskoin.Indexer.Managed.Node" finds a node that outlived its
-- indexer), so two indexers shared one node. Two index folders whose
-- nodes are in one folder (@--node-data@) shared that node too. And two
-- first builds with one @--temp@ deleted each other's files: a build puts
-- the folders of its steps right in that folder, and deletes a step's
-- folder before it writes it again.
--
-- == The design
--
-- The program locks each folder before it uses it, and holds the lock
-- while it uses it: the folder of the index at once, for the life of the
-- process; with a node of its own, the folder of that node, for the life
-- of the process, before any question or download when the folder is
-- there, else just before the node is started; and a
-- @--temp@ folder that is not the folder of the index for the time of
-- the first build, which is all that uses it. A start that finds a lock
-- held is refused, and changes nothing. A node of the user's (@--node@)
-- gets no lock, as the indexer writes nothing in its folder; but a
-- wallet index writes a claim in the folder of one that prunes on
-- request ("Haskoin.Indexer.Wallet.Node.Claim"), and holds the lock of
-- that folder itself from just before its claim to its end: a copy of
-- the index folder has the same id, which the claim cannot tell apart,
-- and is refused while the index runs on the node, also once the file
-- of the claim was deleted.
--
-- __The lock of the system.__ A lock is @flock(LOCK_EX | LOCK_NB)@ on a
-- file, made with mode 0600, and its folder too when missing. The system
-- releases it when the last descriptor of the file closes, so when the
-- process ends, however it ends, @kill -9@ included: nothing that a dead
-- process left can keep a folder locked, and the file stays, empty, for
-- the next start. That is why the indexer never writes a file of its
-- process number instead. It never deletes the lock file of a folder,
-- and deletes a file of the home folder only as 'sweepLocks' does: a
-- start that deleted a file that another process holds would lock a new
-- file beside it. The descriptor is an t'Fd', which no collection of the heap closes,
-- and is closed when the process runs another program (@O_CLOEXEC@);
-- "Haskoin.Indexer.Managed.Node" also starts the node with every other
-- descriptor closed. So a node that outlives a killed indexer holds no
-- lock, and the next start takes the folders, then the node, as before.
--
-- Not the other locks at hand. A record lock of @fcntl@ (@setLock@ of the
-- package @unix@) belongs to the process, which a second lock of the same
-- process does not meet, and the system releases it when any descriptor
-- of the file closes in the process. The lock of a 'System.IO.Handle'
-- ('GHC.IO.Handle.Lock.hTryLock') is a lock of @fcntl@ on Linux too, of
-- the open file this time, which @flock@ does not meet, so the command
-- @flock(1)@ could not see it; and the collector closes a 'System.IO.Handle'
-- that nothing holds. @flock@ is one call of the C library, made here as
-- "Haskoin.Indexer.Node.OpenFiles" calls @fcntl@.
--
-- __Two places, both at every start.__ Some filesystems cannot lock,
-- such as a network filesystem whose lock service does not answer. So
-- each folder has two lock files, and a start tries both, in this order:
-- a file of the home folder, @~\/.haskoin-indexer\/locks\/DEV-INODE-NAME@,
-- named after the folder ('homeLockName'), then the file @NAME@ in the
-- folder: @lock@, or @indexer-lock@ for the folder of a node
-- ('lockFileName'). The folder of a claimed node is locked itself
-- ('lockedIn'), and its file of the home is named after @indexer-wallet@,
-- the file of the claim. The start
-- is refused when either is held by another process. It goes on when it
-- took one of them at least: the log says when it took only one. It is
-- refused when it took neither, with both reasons. Both every time, and
-- not one chosen at each start, since a lock service can come and go
-- between two starts: two starts that chose two places would both run.
-- One case stays open: a start that took only the file of the folder,
-- because its home could not lock, and a later start that takes only the
-- file of the home, because the folder can no longer lock, both run.
--
-- Only an error of @flock@ that says that the filesystem cannot lock
-- (@ENOLCK@, @EOPNOTSUPP@, @ENOSYS@) counts as "cannot lock", and
-- @EBADF@, which NFS gives for an exclusive lock on a descriptor that is
-- not open for writing (@flock(2)@), as that of a folder. Any other
-- failure of the file of the folder refuses the start, such as @EACCES@
-- on the file of another user: that user's indexer runs there, and this
-- user's home cannot tell. A file of the home that cannot be made or
-- opened counts as a home that cannot lock.
--
-- __The name in the home folder.__ The device and the number of file of
-- the folder, in hex, once the folder is made, then the name of the file
-- of the folder: every path to the folder, through a link, @..@ or a bind
-- mount, gives the same name. The file holds the path of the folder, for
-- a person who looks, and for 'sweepLocks'. A folder mounted twice as two
-- filesystems, such as a network filesystem mounted with @nosharecache@,
-- has two names. The temporary folder and the folder of an index share
-- the name @lock@: a @--temp@ that is the folder of a running index is
-- refused, and so is an index in the @--temp@ of a running build.
--
-- __The files of folders that are gone.__ Each new folder gets a new
-- number of file, so each index, node or temporary folder that is
-- deleted, or deleted and made again, left one file in the home folder:
-- 115 of 182 there, after a few days of trials. So each lock of a folder
-- first deletes the stale files of the home folder ('sweepLocks'): a file
-- whose path names no folder now, or a folder of another identity than
-- its name ('staleLock'). It deletes a file only while it holds its lock,
-- and only after it checked that the path still names the file that it
-- locked, so never a file that another process holds. A start that
-- opened a file just before a sweep deleted it would lock a file that no
-- path names, and another start would lock a new file beside it: so
-- 'lockFile' checks, once it holds a lock, that its path still names the
-- file, and locks the new one if not. One case stays: a start that meets
-- the file while a sweep holds it is refused as if another indexer held
-- the folder. Its file must then be stale, so its folder must have the
-- number of file of a folder that was deleted, under another path, and
-- both starts must come within the same few microseconds. A file that
-- holds no path yet, or whose name is not that of a lock, stays.
--
-- __One machine.__ The locks keep a second indexer of this machine off a
-- folder. A network folder used from two machines is not protected:
-- several network filesystems lock on the local machine only and say
-- that the lock was taken, and the home folders of two machines are two.
--
-- __Who takes it.__ The program only. The library, its benchmarks and the
-- tests use folders of their own, and a lock there would add a file to
-- the folders whose bytes the tests compare. The file @lock@ is not a
-- file of the index: no manifest names it, and no step of the index lists
-- or deletes it.
module Haskoin.Indexer.FolderLock
  ( -- * The lock of a folder
    Guarded (..),
    Locked,
    Alone (..),
    LockRefusal (..),
    lockFolder,
    lockFolderWith,
    releaseFolder,
    aloneOf,
    sameFolder,
    FolderIdentity (..),
    folderIdentity,
    lockFileName,
    lockedIn,
    describeLockRefusal,
    describeAlone,

    -- * The lock of one file
    FileLock,
    LockFailure (..),
    lockFile,
    lockExisting,
    releaseLock,

    -- * The files of folders that are gone
    sweepLocks,

    -- * Pure parts
    homeLockName,
    staleLock,
    identityName,
    readIdentityName,
  )
where

import Control.Exception (IOException, finally, try)
import Control.Monad (forM_, unless, void, when)
import Data.Bits ((.|.))
import Data.ByteString qualified as BS
import Data.Either (rights)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8', encodeUtf8)
import Foreign.C.Error (Errno, eAGAIN, eBADF, eINTR, eNOLCK, eNOSYS, eOPNOTSUPP, eWOULDBLOCK, errnoToIOError, getErrno)
import Foreign.C.Types (CInt (..))
import GHC.IO.Exception (IOException (..))
import Numeric (readHex, showHex)
import System.Directory (canonicalizePath, createDirectoryIfMissing, listDirectory, removeFile)
import System.FilePath (takeDirectory, (</>))
import System.Posix.Files (FileStatus, deviceID, fileID, getFdStatus, getFileStatus, ownerReadMode, ownerWriteMode, setFdSize, unionFileModes)
import System.Posix.IO (OpenFileFlags (..), OpenMode (..), closeFd, defaultFileFlags, openFd)
import System.Posix.IO.ByteString (fdWrite)
import System.Posix.Types (DeviceID, Fd (..), FileID)

-- | The folders that the program locks.
data Guarded
  = -- | the folder of the index
    IndexFolder
  | -- | the data folder of the node that the indexer runs
    NodeFolder
  | -- | a folder of the temporary files of the first build
    TemporaryFolder
  | -- | the data folder of a node of the user's that a wallet index
    -- claimed
    ClaimedNode
  deriving (Eq, Show)

-- | The name of the lock file in a folder of this kind: @lock@, or
-- @indexer-lock@ beside the file @indexer-node@ of the folder of a node.
-- A claimed node has no lock file in its folder ('lockedIn'): its name,
-- @indexer-wallet@ after the file of the claim, is that of its file of
-- the home.
lockFileName :: Guarded -> FilePath
lockFileName = \case
  NodeFolder -> "indexer-lock"
  ClaimedNode -> "indexer-wallet"
  _ -> "lock"

-- | What the lock in a folder of this kind is taken on: its lock file
-- ('lockFileName'), or the data folder of a claimed node itself. The
-- user may delete the file of the claim under the running index, as the
-- way to free the node; a lock on that file would then hold a file that
-- no copy of the index meets, while nobody deletes the folder of a node
-- that runs.
lockedIn :: Guarded -> FilePath -> FilePath
lockedIn guarded folder = case guarded of
  ClaimedNode -> folder
  _ -> folder </> lockFileName guarded

-- | The locks that the process holds on a folder.
data Locked = Locked
  { held :: ![FileLock],
    alone :: !(Maybe Alone)
  }

-- | The one place of the two that a lock was taken in, when only one
-- could lock.
data Alone
  = -- | the file of the home folder, and why the folder could not lock
    HomeAlone !FilePath !String
  | -- | the folder, the file of the home that could not lock, and why
    FolderAlone !FilePath !String
  deriving (Eq, Show)

-- | When the lock of a folder was taken in one place only, which.
aloneOf :: Locked -> Maybe Alone
aloneOf locked = locked.alone

-- | Why the lock of a folder was not taken, which refuses the start.
data LockRefusal
  = -- | another process holds it, in either place
    HeldElsewhere
  | -- | the folder, or its lock file, cannot be made or used: the path
    -- and the reason
    Unusable !FilePath !String
  | -- | Neither place can lock: why for the folder, the file of the home
    -- folder, and why for it.
    Unlockable !String !FilePath !String
  deriving (Eq, Show)

-- | Takes the locks of a folder, given the folder of the locks in the
-- home folder and the kind of the folder: see the head of the module.
-- The folder is made when it is not there.
lockFolder :: FilePath -> Guarded -> FilePath -> IO (Either LockRefusal Locked)
lockFolder = lockFolderWith lockFile

-- | 'lockFolder' with the function that locks the file of the folder: a
-- test of a filesystem that cannot lock needs no such filesystem. The
-- file of the home folder is locked by 'lockFile'.
lockFolderWith :: (FilePath -> IO (Either LockFailure FileLock)) -> FilePath -> Guarded -> FilePath -> IO (Either LockRefusal Locked)
lockFolderWith lockInFolder locks guarded folder = do
  sweepLocks locks
  -- Made first, so that two first starts read one identity
  try @IOException (folderIdentity folder) >>= \case
    Left e -> pure (Left (Unusable folder e.ioe_description))
    Right identity -> do
      let home = locks </> homeLockName identity.device identity.number guarded
      fromHome <- lockFile home
      fromFolder <- case fromHome of
        -- Held at home: the file of the folder is not tried
        Left Held -> pure (Left Held)
        _ -> lockInFolder own
      case (fromHome, fromFolder) of
        (Right homeLock, Right folderLock) -> Right (Locked [homeLock, folderLock] Nothing) <$ note homeLock
        (Right homeLock, Left (CannotLock why)) -> Right (Locked [homeLock] (Just (HomeAlone home why))) <$ note homeLock
        (Left homeFailure, Right folderLock) | not (isHeld homeFailure) -> pure (Right (Locked [folderLock] (Just (FolderAlone home (reasonOf homeFailure)))))
        (Left homeFailure, Left (CannotLock why)) | not (isHeld homeFailure) -> pure (Left (Unlockable why home (reasonOf homeFailure)))
        _ -> do
          -- A refusal releases what it took
          mapM_ releaseLock (rights [fromHome, fromFolder])
          pure . Left $ case fromFolder of
            Left (Failed why) -> Unusable own why
            _ -> HeldElsewhere
  where
    own = lockedIn guarded folder
    isHeld = (== Held)
    reasonOf = \case
      CannotLock why -> why
      Failed why -> why
      Held -> "held"
    -- The path of the folder, for a person who looks at the folder of the
    -- locks; the lock holds without it
    note (FileLock fd) = void . try @IOException $ do
      path <- canonicalizePath folder
      setFdSize fd 0
      fdWrite fd (encodeUtf8 (T.pack (path <> "\n")))

-- | Releases the locks of a folder: the program holds those of the index
-- and of the node until it ends, and those of a temporary folder until
-- the first build ends.
releaseFolder :: Locked -> IO ()
releaseFolder locked = mapM_ releaseLock locked.held

-- | Whether two paths name one folder, by its device and its number of
-- file, once both are made: a @--temp@ that is the folder of the index
-- is locked with it already.
sameFolder :: FilePath -> FilePath -> IO Bool
sameFolder one other = (==) <$> folderIdentity one <*> folderIdentity other

-- | Which folder a path names, whatever the path that leads to it: its
-- device and its number of file. Two paths of one folder, through a link
-- or a mount, give one identity; a folder deleted and made again gets
-- another.
data FolderIdentity = FolderIdentity
  { device :: !DeviceID,
    number :: !FileID
  }
  deriving (Eq, Show)

-- | The identity of a folder, which is made first when it is not there.
folderIdentity :: FilePath -> IO FolderIdentity
folderIdentity folder = createDirectoryIfMissing True folder >> identityOf <$> getFileStatus folder

-- | The identity of what a status describes.
identityOf :: FileStatus -> FolderIdentity
identityOf status = FolderIdentity {device = deviceID status, number = fileID status}

-- | Deletes the stale files of the folder of the locks in the home
-- folder: see "The files of folders that are gone" in the head of the
-- module. A file that cannot be read, locked or deleted stays, and so
-- does every file when the folder cannot be listed: a sweep never stops
-- a start.
sweepLocks :: FilePath -> IO ()
sweepLocks locks = void . try @IOException $ do
  names <- listDirectory locks
  forM_ names $ \name -> void . try @IOException $ do
    let file = locks </> name
    recorded <- either (const "") (takeWhile (/= '\n') . T.unpack) . decodeUtf8' <$> BS.readFile file
    unless (null recorded) $ do
      now <- either (const Nothing) (Just . identityOf) <$> try @IOException (getFileStatus recorded)
      when (staleLock name now) (deleteUnheld file)

-- | Whether a file of the folder of the locks is stale, given its name
-- and the identity of the folder of the path that it holds, if there is
-- such a folder: its name is the name of a lock, and the identity in it
-- is not that of the folder.
staleLock :: FilePath -> Maybe FolderIdentity -> Bool
staleLock name now = case lockNameIdentity name of
  Just named -> now /= Just named
  Nothing -> False

-- | The identity in the name of a file of the folder of the locks
-- ('homeLockName'), or 'Nothing' for a name of another form.
lockNameIdentity :: FilePath -> Maybe FolderIdentity
lockNameIdentity name = case break (== '-') name of
  (device, '-' : rest) -> case break (== '-') rest of
    (number, '-' : kind) | kind `elem` map lockFileName [IndexFolder, NodeFolder, ClaimedNode] -> readIdentityName (device <> "-" <> number)
    _ -> Nothing
  _ -> Nothing

-- | Deletes a file whose lock no process holds: under its lock, and only
-- while its path still names the file that was locked.
deleteUnheld :: FilePath -> IO ()
deleteUnheld file =
  lockOpened file (openFd file ReadWrite defaultFileFlags {cloexec = True}) >>= \case
    Left _ -> pure ()
    Right lock -> (namesLocked file lock >>= (`when` removeFile file)) `finally` releaseLock lock

-- | Whether a path still names the file of a lock.
namesLocked :: FilePath -> FileLock -> IO Bool
namesLocked path (FileLock fd) = do
  locked <- identityOf <$> getFdStatus fd
  either (const False) ((== locked) . identityOf) <$> try @IOException (getFileStatus path)

-- | The identity of a folder in a word: both numbers in hex, joined by
-- @-@. The name of a lock file of the home folder starts with it, and the
-- node file of wallet mode names its index folder with it.
identityName :: FolderIdentity -> String
identityName identity = showHex identity.device ("-" <> showHex identity.number "")

-- | The identity that 'identityName' wrote, or 'Nothing'.
readIdentityName :: String -> Maybe FolderIdentity
readIdentityName name = case break (== '-') name of
  (device, '-' : number) -> FolderIdentity <$> hex device <*> hex number
  _ -> Nothing
  where
    hex digits = case readHex digits of
      [(value, "")] | not (null digits) -> Just value
      _ -> Nothing

-- | The name of the lock file of the home folder for a folder, from its
-- device, its number of file and its kind: its 'identityName', then the
-- name of the lock file of the folder, so that the lock of a node never
-- meets the lock of an index in the same folder.
homeLockName :: DeviceID -> FileID -> Guarded -> FilePath
homeLockName device number guarded = identityName FolderIdentity {device, number} <> "-" <> lockFileName guarded

-- | The sentence that refuses a start, given the kind of the folder and
-- the folder.
describeLockRefusal :: Guarded -> FilePath -> LockRefusal -> String
describeLockRefusal guarded folder = \case
  HeldElsewhere -> case guarded of
    IndexFolder -> "Another indexer runs on this folder."
    NodeFolder -> "Another indexer runs the node in " <> folder <> ": two indexers cannot share one node. Give this one another folder for its node with --node-data, or stop the other."
    TemporaryFolder -> "Another indexer uses the folder " <> folder <> ", as its index or for the temporary files of its first build, and two first builds in one folder delete each other's files. Give this one another folder with --temp, or start it when the other build is done."
    ClaimedNode -> "Another wallet index runs on the node in " <> folder <> ", or a copy of this one. The node deletes its blocks on request (prune=1), and two indexes would each delete the blocks that they have read, which the other may not have read yet. Stop the other first, or give this one a node that keeps its blocks (no prune setting)."
  Unusable path why -> "The indexer cannot use " <> path <> ", which keeps a second indexer off the folder " <> folder <> ": " <> why <> "."
  Unlockable why home why' ->
    "The indexer cannot lock the folder " <> folder <> ": " <> why <> ". Nor can it lock " <> home <> " in its place: " <> why' <> ". It does not start without a lock, which keeps a second indexer of this machine off the folder."

-- | The line of the log when the lock of a folder was taken in one place
-- only.
describeAlone :: FilePath -> Alone -> String
describeAlone folder = \case
  HomeAlone home why ->
    "The filesystem of " <> folder <> " cannot lock: " <> why <> ". The indexer locks " <> home <> " in its place, which keeps a second indexer of this machine off the folder, and not one of another machine."
  FolderAlone home why ->
    "The indexer cannot lock " <> home <> ": " <> why <> ". It locks the folder " <> folder <> " by its own lock file only, which keeps a second indexer of this machine off the folder while that filesystem can lock."

-- | The system lock on one file, which the process holds: a descriptor of
-- the file, open.
newtype FileLock = FileLock Fd

-- | Why a file was not locked.
data LockFailure
  = -- | another process holds the lock
    Held
  | -- | the filesystem of the file cannot lock, with the reason
    CannotLock !String
  | -- | The file, or its folder, cannot be made or opened, or the lock
    -- failed otherwise, with the reason of the system.
    Failed !String
  deriving (Eq, Show)

-- | Takes the system lock on a file, without waiting: see the head of
-- the module. The file is made with mode 0600, and its folder when
-- missing.
lockFile :: FilePath -> IO (Either LockFailure FileLock)
lockFile path = attempt (3 :: Int)
  where
    open = createDirectoryIfMissing True (takeDirectory path) >> openFd path ReadWrite defaultFileFlags {creat = Just (unionFileModes ownerReadMode ownerWriteMode), cloexec = True}
    -- A sweep may delete the file between its open and its lock: the lock
    -- then holds a file that no path names, and is taken again on the new
    -- file. Each time needs another sweep that finds the file stale, so a
    -- third deletion in a row is a failure.
    attempt tries =
      lockOpened path open >>= \case
        Right lock ->
          namesLocked path lock >>= \case
            True -> pure (Right lock)
            False
              | tries > 1 -> releaseLock lock >> attempt (tries - 1)
              | otherwise -> Left (Failed "the file was deleted while it was locked") <$ releaseLock lock
        failure -> pure failure

-- | 'lockFile' of a file or a folder that must be there, opened to read
-- only, and never made: the data folder of a claimed node ('lockedIn').
lockExisting :: FilePath -> IO (Either LockFailure FileLock)
lockExisting path = lockOpened path (openFd path ReadOnly defaultFileFlags {cloexec = True})

-- | The system lock on a file, given how to open it.
lockOpened :: FilePath -> IO Fd -> IO (Either LockFailure FileLock)
lockOpened path open =
  try @IOException open >>= \case
    Left e -> pure (Left (Failed e.ioe_description))
    Right fd ->
      flockNow fd >>= \case
        Nothing -> pure (Right (FileLock fd))
        Just errno -> Left (failureOf errno) <$ closeFd fd
  where
    failureOf errno
      | errno `elem` [eWOULDBLOCK, eAGAIN] = Held
      | errno `elem` [eNOLCK, eOPNOTSUPP, eNOSYS, eBADF] = CannotLock (reason errno)
      | otherwise = Failed (reason errno)
    reason errno = (errnoToIOError "flock" errno Nothing (Just path)).ioe_description

-- | @flock(LOCK_EX | LOCK_NB)@ on a descriptor: 'Nothing' once it holds,
-- or the error of the system. A signal that comes during the call makes
-- it again.
flockNow :: Fd -> IO (Maybe Errno)
flockNow fd@(Fd raw) = do
  result <- c_flock raw (lockExclusive .|. lockNonBlocking)
  if result == 0
    then pure Nothing
    else getErrno >>= \errno -> if errno == eINTR then flockNow fd else pure (Just errno)

-- | Releases the lock on a file.
releaseLock :: FileLock -> IO ()
releaseLock (FileLock fd) = closeFd fd

foreign import capi unsafe "sys/file.h flock" c_flock :: CInt -> CInt -> IO CInt

foreign import capi "sys/file.h value LOCK_EX" lockExclusive :: CInt

foreign import capi "sys/file.h value LOCK_NB" lockNonBlocking :: CInt
