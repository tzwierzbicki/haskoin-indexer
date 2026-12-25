{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Store.Small
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The files of a generation of wallet mode that are not part of a fold:
-- the window of each chain, the unknown addresses, the recent ids and
-- the left ids. Each is written before any answer shows what it holds,
-- whole, under another name and renamed
-- ('Sediment.Drive.writeDurably'), but the keys of the
-- window, which only grow.
--
-- == The files
--
-- * @window@: for each chain, in the order that the caller gives them:
--   its label (the text that names it, which a start compares), its @u@
--   and its end. Text: a first line, then a line @chain U END LABEL@ for
--   each.
-- * @window-N.dat@: the keys of chain N, 12 bytes each, by rising index
--   from 0, as the window derived them. A growth appends its keys; bytes
--   past the end that @window@ gives are what a growth that did not
--   finish left, and a start cuts them. A start reads the keys here
--   rather than deriving them again: 20 µs a key on one core, 2 s a
--   chain of 100,000.
-- * @unknown@: the watched keys that the seen set held when they entered
--   the window, each with the reason (one byte: 0, a folded block paid
--   it), sorted: 13 bytes each.
-- * @recent-ids@ and @left-ids@: ids of 32 bytes, as a block holds them,
--   sorted. During a sync of the index, which refuses the questions about
--   transactions, no step writes @recent-ids@: its end does
--   ("Haskoin.Indexer.Wallet.Index", "A sync that has not ended").
-- * @carried-ids@, during a new first sync only: the height that the
--   sync must reach before the ids may become left ids, 8 bytes signed
--   most significant first, then the ids that the generation before held,
--   as above; in memory, a t'Carried'.
-- * @first-sync@, during the first sync of an index only: empty. The
--   first start writes it, before the mode file that makes the index;
--   the follower deletes it once the sync has ended. A generation of a
--   new first sync has @carried-ids@ instead, which marks its sync the
--   same way. An index of a version that wrote no such file is past its
--   first sync.
module Haskoin.Indexer.Wallet.Store.Small
  ( -- * The window
    ChainLine (..),
    writeWindow,
    readWindow,
    appendKeys,
    readKeys,
    keysName,

    -- * The unknown addresses
    Unknown (..),
    writeUnknown,
    readUnknown,

    -- * Ids
    writeIds,
    readIds,
    Carried (..),
    carriedName,
    writeCarried,
    readCarried,

    -- * The first sync
    firstSyncName,
    writeFirstSync,
  )
where

import Control.Exception (bracket)
import Control.Monad (forM, when)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Short qualified as SBS
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Bytewise (decode, encode, getBE, putBE, runGet, runPut)
import Data.Int (Int64)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Foreign.Ptr (castPtr)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), addressKeySize)
import Haskoin.Transaction.Common (TxHash)
import Sediment.Drive (syncFile, writeAt, writeDurably)
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import System.Posix.Files (fileSize, getFileStatus, setFileSize)
import System.Posix.IO (OpenMode (..), closeFd, defaultFileFlags, openFd)
import System.Posix.Unistd (fileSynchronise)
import Text.Read (readMaybe)

-- | A chain as the file @window@ gives it.
data ChainLine = ChainLine
  { label :: !BS.ByteString,
    used :: !Int,
    end :: !Int
  }
  deriving (Eq, Show)

-- | The first line of @window@.
windowLine :: BS.ByteString
windowLine = BC.pack "haskoin-indexer-wallet-window 1"

-- | Writes @window@. A label holds no space and no line break.
writeWindow :: FilePath -> [ChainLine] -> IO ()
writeWindow folder chains =
  writeDurably (folder </> "window") . BC.unlines $
    windowLine : [BC.unwords [BC.pack "chain", BC.pack (show chain.used), BC.pack (show chain.end), chain.label] | chain <- chains]

-- | The chains of @window@: 'Nothing' when there is no such file.
-- Refused: a file that does not parse.
readWindow :: FilePath -> IO (Either String (Maybe [ChainLine]))
readWindow folder = do
  let path = folder </> "window"
  there <- doesFileExist path
  if not there
    then pure (Right Nothing)
    else do
      bytes <- BS.readFile path
      pure $ case BC.lines bytes of
        first : rest | first == windowLine -> Just <$> mapM chainOf rest
        _ -> Left "the file window of the wallet is not one of this version"
  where
    chainOf line = case BC.words line of
      word : u : e : _
        | word == BC.pack "chain",
          Just used <- readMaybe (BC.unpack u),
          Just end <- readMaybe (BC.unpack e) ->
            Right ChainLine {label = BC.unwords (drop 3 (BC.words line)), used, end}
      _ -> Left "a line of the file window of the wallet does not parse"

-- | The name of the file of the keys of a chain.
keysName :: Int -> FilePath
keysName chain = "window-" <> show chain <> ".dat"

-- | The path of the keys of a chain.
keysPath :: FilePath -> Int -> FilePath
keysPath folder chain = folder </> keysName chain

-- | Writes keys of a chain from an index on, 12 bytes a key
-- ('Haskoin.Indexer.Wallet.KeyTable.packKeys'), and has them written to
-- the drive: the keys of indexes 0 to that index must be there.
appendKeys :: FilePath -> Int -> Int -> BS.ByteString -> IO ()
appendKeys folder chain from bytes = do
  let path = keysPath folder chain
  there <- doesFileExist path
  when (not there) (BS.writeFile path BS.empty)
  bracket (openFd path WriteOnly defaultFileFlags) closeFd $ \fd -> do
    unsafeUseAsCStringLen bytes (\(p, n) -> writeAt path fd (from * addressKeySize) (castPtr p) n)
    fileSynchronise fd

-- | The keys of indexes 0 to an end of a chain, 12 bytes a key, after its
-- file is cut to them: the bytes of the file, as
-- 'Haskoin.Indexer.Wallet.Window.newWindow' takes them. Refused: a file
-- with fewer.
readKeys :: FilePath -> Int -> Int -> IO (Either String BS.ByteString)
readKeys folder chain end = do
  let path = keysPath folder chain
      size = (end + 1) * addressKeySize
  there <- doesFileExist path
  if not there
    then pure (Left (path <> " is missing"))
    else do
      now <- fromIntegral . fileSize <$> getFileStatus path
      if now < size
        then pure (Left (path <> " holds fewer keys than the file window says"))
        else do
          when (now > size) (setFileSize path (fromIntegral size) >> syncFile path)
          Right . BS.take size <$> BS.readFile path

-- | Why an address is refused.
data Unknown
  = -- | the seen set held its key when it entered the window: a folded
    -- block paid it, and its past is not in the wallet store
    SeenWhenEntered
  | -- | addresses of the wallet with different scripts have its key
    -- ("Haskoin.Indexer.Wallet.Window", "The whole script"): one record
    -- cannot hold the history of each
    SharedKey
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | Writes @unknown@.
writeUnknown :: FilePath -> Map AddressKey Unknown -> IO ()
writeUnknown folder unknown = writeDurably (folder </> "unknown") (BS.concat [SBS.fromShort key <> BS.singleton (fromIntegral (fromEnum reason)) | (AddressKey key, reason) <- Map.toAscList unknown])

-- | The unknown addresses: none when there is no file. Refused: a file
-- that is not whole lines.
readUnknown :: FilePath -> IO (Either String (Map AddressKey Unknown))
readUnknown folder = do
  let path = folder </> "unknown"
      size = addressKeySize + 1
  there <- doesFileExist path
  if not there
    then pure (Right Map.empty)
    else do
      bytes <- BS.readFile path
      pure $
        if BS.length bytes `mod` size /= 0
          then Left "the file unknown of the wallet is not whole"
          else
            Map.fromList <$> forM [0 .. BS.length bytes `div` size - 1] (\n -> let line = BS.take size (BS.drop (n * size) bytes) in reasonOf (BS.last line) >>= \reason -> Right (AddressKey (SBS.toShort (BS.take addressKeySize line)), reason))
  where
    reasonOf byte
      | fromIntegral byte <= fromEnum (maxBound :: Unknown) = Right (toEnum (fromIntegral byte))
      | otherwise = Left "a reason of the file unknown of the wallet is not one of this version"

-- | Writes a file of ids: @recent-ids@ or @left-ids@.
writeIds :: FilePath -> FilePath -> Set TxHash -> IO ()
writeIds folder name ids = writeDurably (folder </> name) (BS.concat (map encode (Set.toAscList ids)))

-- | The ids that a new first sync carries from the generation before:
-- the id of each record of that generation, and its recent ids. The
-- client may hold any of them. Each becomes a recent id once the sync
-- has read the chain again past the height that the generation before
-- had folded, from a node that holds every block that it knows: an id
-- that no record and no transaction of the mempool holds then left the
-- chain or the mempool, and becomes a left id. Before that, an id of a
-- block that the sync has not read again would be taken for one that
-- left: a confirmed payment, hidden.
data Carried = Carried
  { -- | the height that the sync must reach first: the folded height of
    -- the generation before
    reach :: !Int,
    ids :: !(Set TxHash)
  }
  deriving (Eq, Show)

-- | The file of the carried ids of a generation.
carriedName :: FilePath
carriedName = "carried-ids"

-- | Writes the carried ids of a generation.
writeCarried :: FilePath -> Carried -> IO ()
writeCarried folder carried =
  writeDurably
    (folder </> carriedName)
    (BS.concat (runPut (putBE @Int64 (fromIntegral carried.reach)) : map encode (Set.toAscList carried.ids)))

-- | The carried ids of a generation, or 'Nothing' when it has none.
-- Refused: a file that is not a height and whole ids. Never read as a
-- height of its own: a file cut short is refused, not read as height 0.
readCarried :: FilePath -> IO (Either String (Maybe Carried))
readCarried folder = do
  let path = folder </> carriedName
  there <- doesFileExist path
  if not there
    then pure (Right Nothing)
    else do
      bytes <- BS.readFile path
      pure $
        if BS.length bytes < 8 || (BS.length bytes - 8) `mod` 32 /= 0
          then Left (carriedName <> " of the wallet is not whole")
          else do
            reach <- runGet (getBE @Int64) (BS.take 8 bytes)
            ids <- mapM (\n -> decode (BS.take 32 (BS.drop (8 + n * 32) bytes))) [0 .. (BS.length bytes - 8) `div` 32 - 1]
            Right (Just Carried {reach = fromIntegral reach, ids = Set.fromList ids})

-- | The file that marks the first sync of an index, from the first start
-- to the end of the sync: see the head of the module.
firstSyncName :: FilePath
firstSyncName = "first-sync"

-- | Marks the first sync of the generation of a folder.
writeFirstSync :: FilePath -> IO ()
writeFirstSync folder = writeDurably (folder </> firstSyncName) BS.empty

-- | The ids of a file: none when there is no file. Refused: a file that
-- is not whole ids.
readIds :: FilePath -> FilePath -> IO (Either String (Set TxHash))
readIds folder name = do
  let path = folder </> name
  there <- doesFileExist path
  if not there
    then pure (Right Set.empty)
    else do
      bytes <- BS.readFile path
      pure $
        if BS.length bytes `mod` 32 /= 0
          then Left (name <> " of the wallet is not whole")
          else Set.fromList <$> mapM (\n -> decode (BS.take 32 (BS.drop (n * 32) bytes))) [0 .. BS.length bytes `div` 32 - 1]
