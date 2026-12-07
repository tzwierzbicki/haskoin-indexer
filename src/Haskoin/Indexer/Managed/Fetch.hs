{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Managed.Fetch
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The program @bitcoind@ of the node that the indexer runs: where it is
-- found, and its download when the machine has none.
--
-- == Where it is found
--
-- The indexer looks, in this order, at the path that the user gave
-- ('findGiven'), at the @bitcoind@ of the @PATH@ ('findOnPath'), and at
-- the one that it downloaded before ('findDownloaded'). The user's choice
-- comes first, and a program that the system installed, and keeps up to
-- date, before a download. It asks each what it is ('askIdentity'), and
-- runs none of the other chain ("Haskoin.Indexer.Managed.Program").
--
-- == The question
--
-- A program that downloads another program, and then runs it, should
-- say so first. Before a download the indexer asks, with what it would
-- download, from where, how much, where it keeps the program, and the
-- hash that it holds ('downloadQuestion'). The Enter key alone is a yes:
-- a user with no @bitcoind@ who starts the indexer wants its node, and
-- has no other way to get one than to install the program. A program
-- with no terminal cannot ask, and downloads nothing: it ends with what
-- to do ('cannotAskDownload'). No option answers the question in
-- advance: @--bitcoind@ names a program that the user installed.
--
-- == The download
--
-- 'fetchBitcoind' downloads the archive of the release
-- ("Haskoin.Indexer.Managed.Release") into a file beside its place, and
-- computes its SHA-256. Only when it is the one that the indexer holds
-- for the archive does it take @bitcoind@ out
-- ("Haskoin.Indexer.Managed.Archive"), into a file that it then renames:
-- a program of the right name is always whole and checked. The archive
-- is deleted in every case, and nothing else of it touches the drive.
-- A download that failed leaves nothing, and the next start tries again.
-- Each program has its own folder ('ownBitcoind').
--
-- The hash is the whole check. The indexer does not check the
-- signatures of the release at run time: it would need the keys of the
-- signers and a program for OpenPGP. The hashes in its source are
-- compared with the signed lists once, by whoever wants to, as the
-- README says.
module Haskoin.Indexer.Managed.Fetch
  ( -- * Where the program is
    findGiven,
    findOnPath,
    findDownloaded,
    askIdentity,
    ownBitcoind,

    -- * The question before a download
    downloadQuestion,
    downloadRefused,
    cannotAskDownload,
    noArchive,

    -- * The download
    FetchFailure (..),
    describeFetchFailure,
    fetchBitcoind,
  )
where

import Codec.Compression.GZip qualified as GZip
import Codec.Compression.Zlib.Internal (DecompressError)
import Control.Exception (IOException, bracket, displayException, try)
import Control.Monad (void)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as L
import Data.Text qualified as T
import Haskoin.Indexer.Build.Drive (removeIfThere)
import Haskoin.Indexer.Kernel.Sha256 (sha256Pieces)
import Haskoin.Indexer.Managed.Archive (tarFile)
import Haskoin.Indexer.Managed.Program (Bitcoind (..), Identity (..), Place (..), identityOf)
import Haskoin.Indexer.Managed.Release (Archive (..), Download (..), megabytes)
import Haskoin.Util (encodeHex)
import Network.HTTP.Client (HttpException (..), HttpExceptionContent (..), Manager, brRead, parseRequest, responseBody, responseStatus, withResponse)
import Network.HTTP.Types.Status (statusCode)
import System.Directory (createDirectoryIfMissing, doesFileExist, executable, findExecutable, getPermissions, getTemporaryDirectory, removeDirectoryRecursive, renameFile)
import System.FilePath (takeDirectory, (</>))
import System.IO (IOMode (..), withBinaryFile)
import System.Posix.Files (setFileMode)
import System.Posix.Temp (mkdtemp)
import System.Process (readProcessWithExitCode)
import System.Timeout (timeout)

-- | The program of @--bitcoind@, and what it says that it is, or 'Left'
-- with the path when it names no program that this user can run.
findGiven :: FilePath -> IO (Either FilePath Bitcoind)
findGiven path = do
  runs <- canRun path
  if runs then Right . Bitcoind Given path <$> askIdentity path else pure (Left path)

-- | The @bitcoind@ of the @PATH@, if any, and what it says that it is.
findOnPath :: IO (Maybe Bitcoind)
findOnPath = findExecutable "bitcoind" >>= traverse (\path -> Bitcoind OnPath path <$> askIdentity path)

-- | The @bitcoind@ that the indexer downloaded before, at its place
-- ('ownBitcoind'), if it is there, and what it says that it is.
findDownloaded :: FilePath -> IO (Maybe Bitcoind)
findDownloaded kept = do
  runs <- canRun kept
  if runs then Just . Bitcoind Downloaded kept <$> askIdentity kept else pure Nothing

-- | Whether a path is a program that this user can run.
canRun :: FilePath -> IO Bool
canRun path = do
  exists <- doesFileExist path
  if exists then executable <$> getPermissions path else pure False

-- | What a program says that it is, by what it writes for @--version@
-- within 10 seconds: nothing when it fails to run or takes longer.
--
-- Bitcoin Core 32.1 makes its data folder, with a file @settings.json@,
-- before it answers @--version@: @~\/.bitcoin@ by default, which a user
-- with a node elsewhere does not have, and whose file a node of that
-- folder owns. So the program is asked with a data folder of its own,
-- new and empty, in the folder of temporary files of the system, which
-- the indexer then deletes. It reads no @bitcoin.conf@ there either. A
-- program stopped at the end of the 10 seconds may still write in the
-- folder while it is deleted: what is left there then stays, and the
-- start goes on.
--
-- A path without a slash names a file of the working folder, as for
-- the check that the file can run and for the start of the node, which
-- does not search the @PATH@ ("Haskoin.Indexer.Managed.Spawn"). The
-- program is asked as @.\/NAME@: given as it is, it would be looked for
-- on the @PATH@, and the indexer would ask one program and run another.
askIdentity :: FilePath -> IO Identity
askIdentity path = do
  temporary <- getTemporaryDirectory
  let remove folder = void (try @IOException (removeDirectoryRecursive folder))
      here = if '/' `elem` path then path else "." </> path
  said <-
    bracket (mkdtemp (temporary </> "haskoin-indexer-")) remove $ \folder ->
      timeout 10000000 (try (readProcessWithExitCode here ["-datadir=" <> folder, "--version"] ""))
  pure $ case said of
    Just (Right (_, output, _)) -> identityOf output
    Just (Left (_ :: IOException)) -> Unknown ""
    Nothing -> Unknown ""

-- | Where the indexer keeps the @bitcoind@ of a release that it
-- downloads, given its own folder: one place for every network of the
-- program, in a folder of its own for each program and release.
ownBitcoind :: FilePath -> Download -> FilePath
ownBitcoind home download = home </> download.folder </> "bitcoind"

-- | The question before a download, given the release, its archive for
-- the machine and where the indexer would keep its @bitcoind@. The
-- answer is read on the same line, and the empty answer is a yes.
downloadQuestion :: Download -> Archive -> FilePath -> String
downloadQuestion download archive kept =
  unlines
    [ "The machine has no bitcoind of " <> download.program <> ". The indexer can download " <> release download <> " for its node: " <> show (megabytes archive.size) <> " MB, from " <> archive.url <> ".",
      "It keeps bitcoind in " <> kept <> ", and only when the archive has the SHA-256 " <> archive.sha256 <> "."
    ]
    <> "Download it? [Y/n] "

-- | What the indexer says after a no to the download of a release.
downloadRefused :: Download -> String
downloadRefused download = "Nothing was downloaded. Install " <> release download <> " yourself, and give its program with --bitcoind PATH."

-- | What the indexer says when it should ask before the download of a
-- release, and has no terminal.
cannotAskDownload :: Download -> String
cannotAskDownload download = "The machine has no bitcoind of " <> download.program <> ", and the indexer cannot ask whether to download " <> release download <> ": its standard input is not a terminal. Start the indexer once in a terminal to answer, or install " <> release download <> " yourself and give its program with --bitcoind PATH."

-- | What the indexer says when the program publishes no archive of the
-- release for the architecture of the machine.
noArchive :: Download -> String -> String
noArchive download machine = "The indexer knows no archive of " <> release download <> " for this machine (" <> machine <> "). Install " <> release download <> " yourself, and give its program with --bitcoind PATH."

-- | The program and its release, such as @Bitcoin Core 32.1@.
release :: Download -> String
release download = download.program <> " " <> download.release

-- | Why a download kept no program.
data FetchFailure
  = -- | the archive cannot be had, with its address and the reason
    NoArchive !String !String
  | -- | The archive has another SHA-256 than the one of the indexer:
    -- its address, the hash expected and the hash found.
    WrongHash !String !String !String
  | -- | the archive has the right hash and cannot be read, with the reason
    NoProgram !String !String
  | -- | the program cannot be written, with its path and the reason
    NotKept !FilePath !String
  deriving (Eq, Show)

-- | A sentence that says why a download of a release kept no program.
describeFetchFailure :: Download -> FetchFailure -> String
describeFetchFailure download = \case
  NoArchive url why -> "The archive of " <> download.program <> " cannot be downloaded from " <> url <> ": " <> why <> ". Install " <> download.program <> " yourself and give its program with --bitcoind PATH, or try again."
  WrongHash url expected found -> "The archive from " <> url <> " has the SHA-256 " <> found <> ", and the indexer holds " <> expected <> " for it: it is not the release that the indexer knows. Nothing of it was kept."
  NoProgram url why -> "The archive from " <> url <> " has the right SHA-256, but the indexer cannot take bitcoind out of it: " <> why <> "."
  NotKept path why -> "The indexer cannot write " <> path <> ": " <> why <> "."

-- | Downloads an archive and keeps its @bitcoind@ at a path, when the
-- SHA-256 of the archive is the one that it carries: see the head of the
-- module. The action is called with the count of bytes of the archive
-- once it is downloaded.
fetchBitcoind :: Manager -> Archive -> FilePath -> (Int -> IO ()) -> IO (Either FetchFailure ())
fetchBitcoind manager archive kept downloaded = do
  let folder = takeDirectory kept
      file = folder </> archive.name <> ".part"
      program = kept <> ".part"
  written <- try (createDirectoryIfMissing True folder >> removeIfThere file >> removeIfThere program)
  case written of
    Left (e :: IOException) -> pure (Left (NotKept folder (displayException e)))
    Right () -> do
      result <-
        download file >>= \case
          Left failure -> pure (Left failure)
          Right size -> do
            downloaded size
            found <- T.unpack . encodeHex . sha256Pieces . L.toChunks <$> L.readFile file
            if found /= archive.sha256
              then pure (Left (WrongHash archive.url archive.sha256 found))
              else keep file program
      _ <- try (removeIfThere file >> removeIfThere program) :: IO (Either IOException ())
      pure result
  where
    -- The archive into a file: the count of its bytes
    download file =
      try (parseRequest archive.url >>= \request -> withResponse request manager (receive file)) >>= \case
        Left (e :: HttpException) -> pure (Left (NoArchive archive.url (reasonOf e)))
        Right (Left status) -> pure (Left (NoArchive archive.url ("the server answered with the status " <> show status)))
        Right (Right size) -> pure (Right size)
    receive file response
      | statusCode (responseStatus response) /= 200 = pure (Left (statusCode (responseStatus response)))
      | otherwise = withBinaryFile file WriteMode $ \handle ->
          let go !size = do
                chunk <- brRead (responseBody response)
                if BS.null chunk then pure (Right size) else BS.hPut handle chunk >> go (size + BS.length chunk)
           in go 0
    -- The program out of the archive, under its own name once whole
    keep file program = do
      taken <- try (either (pure . Left) (\bytes -> Right <$> L.writeFile program bytes) . tarFile archive.bitcoind . GZip.decompress =<< L.readFile file)
      case taken of
        Left (e :: DecompressError) -> pure (Left (NoProgram archive.url (displayException e)))
        Right (Left why) -> pure (Left (NoProgram archive.url why))
        Right (Right ()) ->
          either (\(e :: IOException) -> Left (NotKept kept (displayException e))) Right
            <$> try (setFileMode program 0o755 >> renameFile program kept)
    reasonOf = \case
      HttpExceptionRequest _ (ConnectionFailure e) -> displayException e
      HttpExceptionRequest _ ResponseTimeout -> "the server gave no answer in time"
      HttpExceptionRequest _ ConnectionTimeout -> "the server cannot be reached in time"
      HttpExceptionRequest _ content -> takeWhile (/= '\n') (show content)
      InvalidUrlException url why -> "the address " <> url <> " is wrong: " <> why
