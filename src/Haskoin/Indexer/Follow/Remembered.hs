{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Follow.Remembered
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What the follower of the chain remembers from one start to the next,
-- in the folder @follower@ of the index: the walk of the node's files,
-- here, and the summaries of the blocks of the tip layer
-- ("Haskoin.Indexer.Follow.Summaries"). These files are made from the
-- index and the node's files alone: a start makes again what is missing
-- or wrong in them, and never fails for them. Deleting the folder costs
-- one slow start.
--
-- == The problem
--
-- The first walk of a start reads the start of every record of the
-- 11,800 files of a mainnet node ("Haskoin.Indexer.Follow.Watch"): 4 s
-- when they are in the cache of the system, 10 to 19 s when they are
-- not, and most of the largest resident memory of the program. The node
-- writes only its last files, so a start a day later walks again 11,800
-- files of which a handful changed.
--
-- == The design
--
-- A start writes what its walk found: for each file of the node, its
-- stamp ('Haskoin.Indexer.Node.BlocksFolder.FileStamp'), where its walk
-- ended, and the records that the table of blocks did not hold; for each
-- block of these, the undo records whose checksum fits it. The next start
-- stamps every file, 11,800 calls to the system that take 0.02 s, and
-- walks again only the files whose stamp is not the one remembered: it
-- takes the records of the others from the file, and treats them as
-- records it walked. The settled blocks of a file whose stamp did not
-- change are where the walk found them.
--
-- A stamp vouches for the bytes of a file only when the file was not
-- changed shortly before it was taken. The system sets the times of a
-- file from a clock that ticks every few milliseconds, or every one or
-- two seconds on some file systems, and the node reserves the room of
-- its files ahead, so that a write may not change their size: a write
-- in the same tick as the stamp leaves the stamp as it was, as git's
-- "racily clean" files. So a file whose last change is less than
-- 'trustWindow' older than the moment of its stamp is not remembered,
-- and the next start walks it again. These are the last files of the
-- node, which a start walks anyway. A @-reindex@ of the node writes its
-- undo files again from their start, in place: their size may stay, but
-- their times change, so the start walks them, and refuses an index
-- whose undo records moved as a walk of every file does.
--
-- A remembered walk holds for one folder of the node, its t'NodeKey': its
-- device and inode, the magic bytes of its files and the key that masks
-- them. A copy of the folder, or another one, has another inode. The
-- magic bytes are those that the walk looked for at the start of each
-- record ('Haskoin.Indexer.Networks.fileMagic'), and not those of the
-- network of haskoin-core: the walk depends on the first, and the second
-- differ on Bitcoin Cash only, where nothing of the walk depends on them.
-- On Bitcoin the two are the same bytes. It also holds for the table of blocks that it checked, by the
-- 'Haskoin.Indexer.Files.Blocks.placesDigest' of its blocks: a table that
-- starts with the same blocks at the same places, as after a fold, takes
-- it, and the blocks that the fold settled are found among its records.
-- A table with fewer blocks, or others, or at other places, as a first
-- build at a lower height or an index made on another node, does not:
-- the start walks every file. The digest, and not a name of the index,
-- says this: what the walk checked is the places of these blocks, and the
-- digest names exactly those.
--
-- A file that is missing, cut short or changed, whose checksum does not
-- hold, or that is not the remembered walk of this folder and table, is
-- the same as no file: the start walks every file of the node, as with
-- no remembered walk. A write that fails leaves the file before, or
-- none.
module Haskoin.Indexer.Follow.Remembered
  ( -- * The folder of the follower
    followerFolder,
    readChecked,
    writeChecked,
    putPlace,
    getPlace,

    -- * A remembered walk
    NodeKey (..),
    nodeKeyOf,
    Remembered (..),
    RememberedFile (..),
    forgotten,
    usableFor,
    trustWindow,
    trusted,

    -- * Its file
    walkPath,
    encodeRemembered,
    decodeRemembered,
    readRemembered,
    writeRemembered,
  )
where

import Control.Exception (IOException, try)
import Control.Monad (replicateM, unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Int (Int64)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Serialize.Get (Get, getByteString, getInt64le, getWord32le, getWord64le, isEmpty, runGet)
import Data.Serialize.Put (Put, putByteString, putInt64le, putWord32le, putWord64le, runPut)
import Data.Word (Word32, Word64)
import Haskoin.Indexer.Files.Blocks (Blocks, placesDigest)
import Haskoin.Indexer.Kernel.Sha256 (sha256)
import Haskoin.Indexer.Networks (NetworkFacts (..), factsOf)
import Haskoin.Indexer.Node.BlockFiles (BlockRecord (..), Place (..), headerSize, xorKeyBytes)
import Haskoin.Indexer.Node.BlocksFolder (BlocksFolder (..), FileStamp (..), folderStamp)
import Haskoin.Indexer.Node.UndoFiles (UndoRecord (..))
import System.Directory (createDirectoryIfMissing, removeFile, renameFile)
import System.FilePath (takeDirectory, (</>))

-- | The folder of what the follower remembers, in the folder of an index.
followerFolder :: FilePath -> FilePath
followerFolder index = index </> "follower"

-- | The bytes of a file of the folder of the follower, without the
-- checksum that ends it: 'Nothing' for a file that is missing, that
-- cannot be read, or whose checksum does not hold.
readChecked :: FilePath -> IO (Maybe ByteString)
readChecked path = either (\(_ :: IOException) -> Nothing) checked <$> try (BS.readFile path)
  where
    checked bytes =
      let (body, sum') = BS.splitAt (BS.length bytes - checksumSize) bytes
       in if BS.length bytes >= checksumSize && sha256 body == sum' then Just body else Nothing

-- | Writes bytes and their checksum into a file of the folder of the
-- follower, in its place at once: into a new file, then renamed. A
-- failure of the system leaves the file before, or none, and is not
-- told: the file is made again later. It is not synchronised to the
-- drive: a loss of power can leave it cut short, which its checksum
-- tells.
writeChecked :: FilePath -> ByteString -> IO ()
writeChecked path bytes = do
  written <- try $ do
    createDirectoryIfMissing True (takeDirectory path)
    BS.writeFile new (bytes <> sha256 bytes)
    renameFile new path
  case written of
    Right () -> pure ()
    Left (_ :: IOException) -> () <$ (try (removeFile new) :: IO (Either IOException ()))
  where
    new = path <> ".new"

-- | Bytes of the checksum that ends a file of the folder of the follower:
-- its SHA-256.
checksumSize :: Int
checksumSize = 32

-- | The folder of the node whose files a walk read: its device and its
-- inode, the magic bytes of its files, and the key that masks them. See
-- the head of the module.
data NodeKey = NodeKey
  { device :: !Word64,
    inode :: !Word64,
    magic :: !Word32,
    key :: !ByteString
  }
  deriving (Eq, Show)

-- | The key of a folder of the node.
nodeKeyOf :: BlocksFolder -> IO NodeKey
nodeKeyOf folder = do
  (device, inode) <- folderStamp folder
  pure NodeKey {device, inode, magic = (factsOf folder.network).fileMagic, key = xorKeyBytes folder.key}

-- | A file of the node as a walk found it.
data RememberedFile record = RememberedFile
  { -- | its stamp just before the walk
    stamp :: !FileStamp,
    -- | where its next record starts
    end :: !Int,
    -- | its records that the table of blocks did not hold: the blocks that
    -- are not settled, or the undo records of no settled block, in the
    -- order of the file
    records :: ![record]
  }
  deriving (Eq, Show)

-- | What a start remembers of its walk of the node's files: see the head
-- of the module. It holds only the files whose stamp vouches for their
-- bytes.
data Remembered = Remembered
  { node :: !NodeKey,
    -- | the count of blocks of the table of blocks that the walk checked
    settled :: !Int,
    -- | the 'placesDigest' of these blocks
    digest :: !ByteString,
    blockFiles :: !(IntMap (RememberedFile BlockRecord)),
    undoFiles :: !(IntMap (RememberedFile UndoRecord)),
    -- | For each block of these files whose undo file the walk holds too,
    -- by its place, the places of the undo records whose checksum fits
    -- it: none for a block that has none.
    pairings :: !(Map Place [Place])
  }
  deriving (Eq, Show)

-- | No remembered walk: what a start has without a usable file. It checks
-- no block and holds no file.
forgotten :: NodeKey -> Remembered
forgotten node = Remembered {node, settled = 0, digest = BS.empty, blockFiles = IntMap.empty, undoFiles = IntMap.empty, pairings = Map.empty}

-- | Whether a remembered walk holds for this folder of the node and this
-- table of blocks: see the head of the module.
usableFor :: NodeKey -> Blocks -> Remembered -> Bool
usableFor node blocks memory = memory.node == node && placesDigest blocks memory.settled == Just memory.digest

-- | The nanoseconds that the last change of a file must be older than
-- its stamp, for the stamp to vouch for its bytes later: 60 seconds.
-- That is far above the tick of the clock of the times of a file, a few
-- milliseconds on Linux and 2 seconds on FAT, and above the drift of the
-- clock of a file system on the network from the clock of the machine.
-- A file that the node wrote in the last minute is walked again at the
-- next start: the last block file and undo file, which change with each
-- block, are walked anyway.
trustWindow :: Int64
trustWindow = 60 * 1000000000

-- | Whether the stamp of a file vouches for its bytes, given a window
-- in nanoseconds and the time just before the stamp was taken: its last
-- change of any kind is older than that time by more than the window.
trusted :: Int64 -> Int64 -> FileStamp -> Bool
trusted window before stamp = max stamp.modified stamp.changed < before - window

-- | The remembered walk of the folder of an index.
walkPath :: FilePath -> FilePath
walkPath index = followerFolder index </> "walk"

-- | The remembered walk of the folder of an index: 'Nothing' when there
-- is none, or when its file is wrong.
readRemembered :: FilePath -> IO (Maybe Remembered)
readRemembered index = (>>= either (const Nothing) Just . decodeRemembered) <$> readChecked (walkPath index)

-- | Writes the remembered walk of the folder of an index: see
-- 'writeChecked'.
writeRemembered :: FilePath -> Remembered -> IO ()
writeRemembered index = writeChecked (walkPath index) . encodeRemembered

-- | The first 8 bytes of the file of a remembered walk: its format and
-- its version. Until the first release, the version stays when what a
-- walk keeps changes; after it, each such change changes the version.
walkMagic :: ByteString
walkMagic = "HIXWALK1"

-- | The bytes of a remembered walk, without the checksum that the file
-- adds. Every number has its least significant byte first:
--
-- * the 8 bytes @HIXWALK1@;
-- * the folder of the node: its device and its inode, 8 bytes each, the
--   magic bytes of its files, 4, and its key, a count of 4 bytes and the
--   bytes;
-- * the count of blocks of the table, 8 bytes, and the digest of their
--   places, 32;
-- * the block files, then the undo files: their count, 4 bytes, and for
--   each its number, 4, its stamp (device, inode, size, the two times),
--   8 bytes each, where its walk ended, 8, and its records: their count,
--   4, then each record. A place is its file, 4 bytes, its offset and
--   its size, 8 each; a block record is its place, its header, 80, and
--   the count of its transactions, 8; an undo record is its place and the
--   count of its entries, 8;
-- * the pairings: their count, 4, and for each the place of the block,
--   the count of its undo places, 4, and these places.
encodeRemembered :: Remembered -> ByteString
encodeRemembered memory = runPut $ do
  putByteString walkMagic
  putWord64le memory.node.device
  putWord64le memory.node.inode
  putWord32le memory.node.magic
  putBytes memory.node.key
  putNumber memory.settled
  putByteString memory.digest
  putFiles putBlockRecord memory.blockFiles
  putFiles putUndoRecord memory.undoFiles
  putList' (\(block, undo) -> putPlace block >> putList' putPlace undo) (Map.toList memory.pairings)

-- | A remembered walk from its bytes, without the checksum: what
-- 'encodeRemembered' writes, and nothing after it.
decodeRemembered :: ByteString -> Either String Remembered
decodeRemembered = runGet $ do
  magicBytes <- getByteString (BS.length walkMagic)
  unless (magicBytes == walkMagic) (fail "not a remembered walk of this version")
  node <- NodeKey <$> getWord64le <*> getWord64le <*> getWord32le <*> getBytes
  settled <- getNumber
  digest <- getByteString checksumSize
  blockFiles <- getFiles getBlockRecord
  undoFiles <- getFiles getUndoRecord
  pairings <- Map.fromList <$> getList ((,) <$> getPlace <*> getList getPlace)
  done <- isEmpty
  unless done (fail "bytes after a remembered walk")
  pure Remembered {node, settled, digest, blockFiles, undoFiles, pairings}

-- | The files of a kind, each by its number.
putFiles :: (record -> Put) -> IntMap (RememberedFile record) -> Put
putFiles putRecord files = putList' putFile (IntMap.toList files)
  where
    putFile (number, file) = do
      putWord32le (fromIntegral number)
      mapM_ putWord64le [file.stamp.device, file.stamp.inode, fromIntegral file.stamp.size]
      mapM_ putInt64le [file.stamp.modified, file.stamp.changed]
      putNumber file.end
      putList' putRecord file.records

-- | Reads the files of a kind.
getFiles :: Get record -> Get (IntMap (RememberedFile record))
getFiles getRecord = IntMap.fromList <$> getList getFile
  where
    getFile = do
      number <- fromIntegral <$> getWord32le
      stamp <- FileStamp <$> getWord64le <*> getWord64le <*> getNumber <*> getInt64le <*> getInt64le
      end <- getNumber
      records <- getList getRecord
      pure (number, RememberedFile {stamp, end, records})

putBlockRecord :: BlockRecord -> Put
putBlockRecord record = putPlace record.place >> putByteString record.header >> putNumber record.txCount

getBlockRecord :: Get BlockRecord
getBlockRecord = BlockRecord <$> getPlace <*> getByteString headerSize <*> getNumber

putUndoRecord :: UndoRecord -> Put
putUndoRecord record = putPlace record.place >> putNumber record.txCount

getUndoRecord :: Get UndoRecord
getUndoRecord = UndoRecord <$> getPlace <*> getNumber

-- | A place in the files of the follower: its file, 4 bytes, its offset
-- and its size, 8 each, least significant byte first.
putPlace :: Place -> Put
putPlace place = putWord32le (fromIntegral place.file) >> putNumber place.offset >> putNumber place.size

-- | Reads a place that 'putPlace' wrote.
getPlace :: Get Place
getPlace = Place <$> (fromIntegral <$> getWord32le) <*> getNumber <*> getNumber

-- | A count of 4 bytes, then each item.
putList' :: (a -> Put) -> [a] -> Put
putList' putItem items = putWord32le (fromIntegral (length items)) >> mapM_ putItem items

-- | Reads a count of 4 bytes, then so many items.
getList :: Get a -> Get [a]
getList getItem = getWord32le >>= \count -> replicateM (fromIntegral count) getItem

-- | Bytes after their count of 4 bytes.
putBytes :: ByteString -> Put
putBytes bytes = putWord32le (fromIntegral (BS.length bytes)) >> putByteString bytes

getBytes :: Get ByteString
getBytes = getWord32le >>= getByteString . fromIntegral

-- | A number that is not negative, in 8 bytes.
putNumber :: Int -> Put
putNumber = putWord64le . fromIntegral

-- | Reads a number of 8 bytes, refused when it does not fit an 'Int'.
getNumber :: Get Int
getNumber = do
  number <- getWord64le
  when (number > fromIntegral (maxBound :: Int)) (fail "a number of a remembered walk is too large")
  pure (fromIntegral number)
