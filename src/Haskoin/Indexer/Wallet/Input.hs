{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Input
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The accounts of the wallet, as the user gives them: a file that only
-- its owner can read, or standard input.
--
-- == The problem
--
-- The keys of the accounts give every address of the wallet, and so its
-- whole history and balance. They must not reach the indexer where other
-- users of the machine can read them: a command line is kept in the
-- history of the shell and shown by @ps@ to every user, and the
-- environment is passed to the node that the indexer starts. A file that
-- other users can read gives them away too, and one that they can change
-- lets them replace the accounts, so that the indexer answers for theirs.
--
-- == The design
--
-- The input is one text, from a t'Source': a file, refused when its
-- group or other users have any right on it, as @ssh@ refuses a private
-- key; or standard input, as @hw@ reads its secrets. The mode is read
-- from the file that is open, so that the file cannot change between the
-- check and the read. The input is read whole, up to 'inputLimit'. The
-- indexer keeps only the descriptors that it makes of it, never the
-- input.
--
-- 'inputAccounts' reads the text, line by line, for the network of the
-- index; each line is one of:
--
-- * empty, or spaces only: left;
-- * a comment, which starts with @#@: left;
-- * a JSON record, which starts with @{@: a record of the file of
--   @hw exportwallet@ ("Haskoin.Indexer.Wallet.Export"), taken or left;
-- * anything else: a descriptor, or a key of SLIP-132
--   ("Haskoin.Indexer.Wallet.Descriptor").
--
-- The spaces around a line, a carriage return at its end, and the mark of
-- UTF-8 at the start of the text, which some editors write, are left out.
-- Each line that cannot be read is refused with its number, all of them
-- at once, so that the user mends them in one pass. The descriptors are
-- then merged into accounts ("Haskoin.Indexer.Wallet.Account"); an input
-- with none for the network of the index is refused.
module Haskoin.Indexer.Wallet.Input
  ( -- * The input
    Source (..),
    readSource,
    inputLimit,

    -- * Its accounts
    inputAccounts,
  )
where

import Control.Exception (bracket, try)
import Data.Bits ((.&.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Either (partitionEithers)
import Data.Maybe (catMaybes, fromMaybe)
import Data.Text qualified as Text
import Data.Text.Encoding (decodeUtf8')
import Haskoin.Indexer.Wallet.Account (accounts)
import Haskoin.Indexer.Wallet.Descriptor (Descriptor, parseDescriptor)
import Haskoin.Indexer.Wallet.Descriptor.Refusal (InputRefusal (..))
import Haskoin.Indexer.Wallet.Export (recordDescriptor)
import Haskoin.Network.Data (Network (..))
import System.IO (stdin)
import System.IO.Error (catchIOError, ioeGetErrorString, isEOFError)
import System.Posix.Files (fileMode, getFdStatus, isDirectory)
import System.Posix.IO (OpenMode (..), closeFd, defaultFileFlags, openFd)
import System.Posix.IO.ByteString (fdRead)

-- | Where the accounts come from.
data Source
  = -- | a file that only its owner can read or change
    FromFile !FilePath
  | -- | the standard input of the indexer
    FromStandardInput
  deriving (Eq, Show)

-- | The most bytes that the indexer reads of an input: 64 MiB. A file of
-- descriptors has a line of about 150 bytes for each account, and the
-- file of @hw exportwallet@ adds a line of a few hundred bytes for each
-- label of the wallet. A larger input is some other file, given by
-- mistake.
inputLimit :: Int
inputLimit = 64 * 1024 * 1024

-- | The bytes of the input, or why they cannot be read.
readSource :: Source -> IO (Either InputRefusal ByteString)
readSource source = case source of
  FromStandardInput -> readLimited (BS.hGetSome stdin pieceSize)
  FromFile path -> either (Left . CannotRead path . ioeGetErrorString) id <$> try (readPrivate path)

-- | The bytes of a file that only its owner can read or change. Its mode
-- is read from the file that is open, which is the file then read.
readPrivate :: FilePath -> IO (Either InputRefusal ByteString)
readPrivate path = bracket (openFd path ReadOnly defaultFileFlags) closeFd $ \fd -> do
  status <- getFdStatus fd
  case fromIntegral (fileMode status) .&. 0o7777 of
    _ | isDirectory status -> pure (Left (CannotRead path "is a folder"))
    mode | mode .&. 0o077 /= 0 -> pure (Left (OpenToOthers path mode))
    -- fdRead says the end of the file with an error
    _ -> readLimited (fdRead fd (fromIntegral pieceSize) `catchIOError` \e -> if isEOFError e then pure BS.empty else ioError e)

-- | The bytes that one read asks for.
pieceSize :: Int
pieceSize = 65536

-- | The bytes of a read, piece by piece, up to an empty piece, or
-- 'TooLarge' past 'inputLimit'. It reads in pieces, so that a small input
-- takes small memory.
readLimited :: IO ByteString -> IO (Either InputRefusal ByteString)
readLimited readPiece = go 0 []
  where
    go size pieces = do
      piece <- readPiece
      next (size + BS.length piece) piece pieces
    next size piece pieces
      | BS.null piece = pure (Right (BS.concat (reverse pieces)))
      | size > inputLimit = pure (Left (TooLarge (inputLimit `div` (1024 * 1024))))
      | otherwise = go size (piece : pieces)

-- | The accounts of an input, for the network of the index, or every
-- reason to refuse it.
inputAccounts :: Network -> ByteString -> Either [InputRefusal] [Descriptor]
inputAccounts network input = do
  text <- either (const (Left [NotUtf8])) Right (decodeUtf8' input)
  case partitionEithers (zipWith lineDescriptor [1 ..] (Text.lines (withoutMark text))) of
    ([], found) -> case accounts (catMaybes found) of
      Right [] -> Left [NoAccount network.name]
      result -> result
    (refused, _) -> Left refused
  where
    lineDescriptor number raw = case Text.uncons line of
      Nothing -> Right Nothing
      Just ('#', _) -> Right Nothing
      Just ('{', _) -> numbered number (recordDescriptor network line)
      Just _ -> numbered number (Just <$> parseDescriptor network line)
      where
        line = Text.strip raw
    numbered number = either (Left . OnLine number) (Right . fmap (number,))
    withoutMark text = fromMaybe text (Text.stripPrefix "\xfeff" text)
