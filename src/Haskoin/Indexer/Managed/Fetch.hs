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
-- 'findBitcoind' looks, in this order, at the path that the user gave,
-- at the @bitcoind@ of the @PATH@, and at the one that the indexer
-- downloaded before. The user's choice comes first, and a program that
-- the system installed, and keeps up to date, before a download.
--
-- == The question
--
-- A program that downloads another program, and then runs it, should
-- say so first. Before a download the indexer asks, with what it would
-- download, from where, how much, where it keeps the program, and the
-- hash that it holds ('downloadQuestion'). The Enter key alone is a yes:
-- a user with no @bitcoind@ who starts the indexer wants its node, and
-- has no other way to get one than to install Bitcoin Core. A program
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
--
-- The hash is the whole check. The indexer does not check the
-- signatures of the builders of Bitcoin Core at run time: it would need
-- their keys and a program for OpenPGP. The hashes in its source are
-- compared with the signed list once, by whoever wants to, as the README
-- says.
module Haskoin.Indexer.Managed.Fetch
  ( -- * Where the program is
    Bitcoind (..),
    bitcoindPath,
    describeBitcoind,
    findBitcoind,
    ownBitcoind,

    -- * The question before a download
    downloadQuestion,
    downloadRefused,
    cannotAskDownload,

    -- * The download
    FetchFailure (..),
    describeFetchFailure,
    fetchBitcoind,
  )
where

import Codec.Compression.GZip qualified as GZip
import Codec.Compression.Zlib.Internal (DecompressError)
import Control.Exception (IOException, displayException, try)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as L
import Data.Text qualified as T
import Haskoin.Indexer.Build.Drive (removeIfThere)
import Haskoin.Indexer.Kernel.Sha256 (sha256Pieces)
import Haskoin.Indexer.Managed.Archive (tarFile)
import Haskoin.Indexer.Managed.Release (Archive (..), megabytes, releaseFolder)
import Haskoin.Util (encodeHex)
import Network.HTTP.Client (HttpException (..), HttpExceptionContent (..), Manager, brRead, parseRequest, responseBody, responseStatus, withResponse)
import Network.HTTP.Types.Status (statusCode)
import System.Directory (createDirectoryIfMissing, doesFileExist, findExecutable, getPermissions, executable, renameFile)
import System.FilePath (takeDirectory, (</>))
import System.IO (IOMode (..), withBinaryFile)
import System.Posix.Files (setFileMode)

-- | A program @bitcoind@, and where the indexer found it.
data Bitcoind
  = -- | the one that the user gave
    Given !FilePath
  | -- | the one of the @PATH@
    OnPath !FilePath
  | -- | the one that the indexer downloaded
    Downloaded !FilePath
  deriving (Eq, Show)

-- | The path of a program found.
bitcoindPath :: Bitcoind -> FilePath
bitcoindPath = \case
  Given path -> path
  OnPath path -> path
  Downloaded path -> path

-- | The line that says which program the node of the indexer is.
describeBitcoind :: Bitcoind -> String
describeBitcoind = \case
  Given path -> "The node of the indexer is the bitcoind of --bitcoind: " <> path <> "."
  OnPath path -> "The node of the indexer is the bitcoind of the PATH: " <> path <> "."
  Downloaded path -> "The node of the indexer is the bitcoind that the indexer downloaded: " <> path <> "."

-- | Where the indexer keeps the @bitcoind@ that it downloads, given its
-- own folder: one place for every network.
ownBitcoind :: FilePath -> FilePath
ownBitcoind home = home </> releaseFolder </> "bitcoind"

-- | The program to run, given the path of the user, if any, and the
-- place of the one that the indexer downloads: 'Nothing' when the
-- machine has none yet. 'Left' with the path of the user when it names
-- no program that this user can run.
findBitcoind :: Maybe FilePath -> FilePath -> IO (Either FilePath (Maybe Bitcoind))
findBitcoind given own = case given of
  Just path -> (\runs -> if runs then Right (Just (Given path)) else Left path) <$> canRun path
  Nothing ->
    findExecutable "bitcoind" >>= \case
      Just path -> pure (Right (Just (OnPath path)))
      Nothing -> (\runs -> Right (if runs then Just (Downloaded own) else Nothing)) <$> canRun own
  where
    canRun path = do
      exists <- doesFileExist path
      if exists then executable <$> getPermissions path else pure False

-- | The question before a download, given the archive and where the
-- indexer would keep its @bitcoind@. The answer is read on the same
-- line, and the empty answer is a yes.
downloadQuestion :: Archive -> FilePath -> String
downloadQuestion archive kept =
  unlines
    [ "The machine has no bitcoind. The indexer can download Bitcoin Core " <> archive.release <> " for its node: " <> show (megabytes archive.size) <> " MB, from " <> archive.url <> ".",
      "It keeps bitcoind in " <> kept <> ", and only when the archive has the SHA-256 " <> archive.sha256 <> "."
    ]
    <> "Download it? [Y/n] "

-- | What the indexer says after a no to the download of an archive.
downloadRefused :: Archive -> String
downloadRefused archive = "Nothing was downloaded. Install Bitcoin Core " <> archive.release <> " yourself, and give its program with --bitcoind PATH."

-- | What the indexer says when it should ask before the download of an
-- archive, and has no terminal.
cannotAskDownload :: Archive -> String
cannotAskDownload archive = "The machine has no bitcoind, and the indexer cannot ask whether to download Bitcoin Core " <> archive.release <> ": its standard input is not a terminal. Start the indexer once in a terminal to answer, or install Bitcoin Core " <> archive.release <> " yourself and give its program with --bitcoind PATH."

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

-- | A sentence that says why a download kept no program.
describeFetchFailure :: FetchFailure -> String
describeFetchFailure = \case
  NoArchive url why -> "The archive of Bitcoin Core cannot be downloaded from " <> url <> ": " <> why <> ". Install Bitcoin Core yourself and give its program with --bitcoind PATH, or try again."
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
