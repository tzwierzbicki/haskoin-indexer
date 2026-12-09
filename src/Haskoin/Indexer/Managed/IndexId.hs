-- |
-- Module      : Haskoin.Indexer.Managed.IndexId
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The id of a wallet index: what ties the data folder of the node that
-- the indexer runs to the index that deletes its blocks.
--
-- == The problem
--
-- Wallet mode deletes each block of its node once it has read it. A
-- start of wallet mode on the node folder of another index, a whole
-- index or another wallet index, would delete for good blocks that the
-- other has not read. So the node file names the index whose node it is
-- ("Haskoin.Indexer.Managed.Node"), and a start that finds another name
-- there asks first. That name must stay the same for the same index,
-- and differ for another:
--
-- * A copy of the folder of the index is the same index: @cp -a@,
--   @rsync@, a backup that is restored, a move to another drive. When
--   the node folder is inside the folder of the index, the copy has the
--   node too, and a copy that starts with no terminal must not stop at a
--   question.
-- * A restart of the machine changes nothing.
--
-- The device and the inode of the folder, by which the locks know it
-- ("Haskoin.Indexer.FolderLock"), fail both: a copy has another inode,
-- and the system numbers some devices at each start, in the order in
-- which it finds them: the partitions of NVMe drives, the volumes of LVM
-- and of encrypted drives, and the filesystems with no device of their
-- own, such as btrfs, tmpfs and those of FUSE.
--
-- == The design
--
-- The first start of wallet mode takes 16 random bytes of the system,
-- and the index keeps them as 32 hex digits in its file @index-id@,
-- written with its mode file. A copy of the folder copies the file, so
-- it names the node as the first folder did; another index has other
-- bytes. The place of the folder does not count: a node folder given
-- with @--node-data@ outside the folder of the index is the index's when
-- its node file names the id of the index.
--
-- Two copies of one index are one index here. While one runs, the lock
-- of the node folder refuses the other. A copy that starts after the
-- other has deleted blocks that it has not read stops with the reason,
-- as a backup restored after its node has deleted them does: the
-- follower of wallet mode finds the block gone.
--
-- An index made before the file has none, and its node file names the
-- folder of the index by its device and inode. Its next start writes
-- that name in @index-id@ ('keptIndexId'): the node file still names
-- the index, and the name holds from then on, in copies too.
module Haskoin.Indexer.Managed.IndexId
  ( IndexId,
    indexIdText,
    parseIndexId,
    newIndexId,
    indexIdPath,
    writeIndexId,
    keptIndexId,
  )
where

import Control.Exception (IOException, displayException, try)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (byteStringHex, toLazyByteString)
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy.Char8 qualified as LC
import Data.Char (isDigit)
import Data.Maybe (isJust)
import Haskoin.Indexer.Build.Drive (writeDurably)
import Haskoin.Indexer.FolderLock (folderIdentity, identityName, readIdentityName)
import System.FilePath ((</>))
import System.IO (IOMode (..), readFile', withBinaryFile)
import System.IO.Error (isDoesNotExistError)

-- | The id of a wallet index: 32 hex digits, or, for an index made
-- before its file, the name of its folder by device and inode.
newtype IndexId = IndexId String
  deriving (Eq, Show)

-- | The id as the node file and the file @index-id@ write it.
indexIdText :: IndexId -> String
indexIdText (IndexId text) = text

-- | An id from its text: 32 hex digits in lower case, or the name of a
-- folder that 'identityName' writes. 'Nothing' for any other text.
parseIndexId :: String -> Maybe IndexId
parseIndexId text
  | length text == 32 && all lowerHex text = Just (IndexId text)
  | isJust (readIdentityName text) = Just (IndexId text)
  | otherwise = Nothing
  where
    lowerHex c = isDigit c || c `elem` ['a' .. 'f']

-- | A new id: 16 bytes of the random source of the system.
newIndexId :: IO IndexId
newIndexId = IndexId . LC.unpack . toLazyByteString . byteStringHex <$> withBinaryFile "/dev/urandom" ReadMode (`BS.hGet` 16)

-- | The file of the id, in the folder of the index.
indexIdPath :: FilePath -> FilePath
indexIdPath index = index </> "index-id"

-- | Writes the id of the index in its folder, on a line, durably.
writeIndexId :: FilePath -> IndexId -> IO ()
writeIndexId index (IndexId text) = writeDurably (indexIdPath index) (C.pack (text <> "\n"))

-- | The id that the folder of an index keeps, or why it cannot be read,
-- as a clause that follows "the folder DIR holds a wallet index, and ".
-- A folder made before the file gets one: the name of the folder by its
-- device and inode, which its node file names, written in the file.
keptIndexId :: FilePath -> IO (Either String IndexId)
keptIndexId index =
  try (readFile' path) >>= \case
    Right text
      | [line] <- lines text, Just named <- parseIndexId line -> pure (Right named)
      | otherwise -> pure (Left ("its file " <> path <> " holds no id"))
    Left e
      | isDoesNotExistError e -> do
          named <- IndexId . identityName <$> folderIdentity index
          either (failed "written") (const (Right named)) <$> try (writeIndexId index named)
      | otherwise -> pure (failed "read" e)
  where
    path = indexIdPath index
    failed :: String -> IOException -> Either String IndexId
    failed what e = Left ("its file " <> path <> " cannot be " <> what <> ": " <> displayException e)
