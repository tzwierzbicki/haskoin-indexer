{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Node.BlocksFolder
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The @blocks@ folder of a Bitcoin Core node on disk: its key, its files,
-- a block or an undo record at a known place, and the survey that walks
-- every file for the map of the chain.
--
-- This is the input and output of the readers of the node's files, and
-- nothing else. What the bytes mean is in the pure modules
-- "Haskoin.Indexer.Node.BlockFiles", "Haskoin.Indexer.Node.UndoFiles" and
-- "Haskoin.Indexer.Node.ChainMap", which read through the two actions of a
-- t'File'. Here these actions are a seek and a read of a file that is open
-- for reading.
--
-- == The node is never disturbed
--
-- Every file is opened for reading only, and no lock is taken: the node
-- can run and write while its files are read. Nothing is ever written in
-- the folder.
--
-- == A node that writes while it is read
--
-- A survey takes seconds, and the node adds blocks and undo records in
-- that time. So 'surveyFolder' walks __every undo file first, then every
-- block file__. The node writes a block to disk before it connects it,
-- and connects it after all the blocks before it. So each undo record
-- that the survey saw belongs to a block that it sees after, with all the
-- blocks before it. What the node adds in between are blocks that have no
-- record yet for the survey, which is the state of a node a moment
-- earlier. The block files are listed after the walk of the undo files,
-- so that a block file that the node started in between is walked too.
--
-- == Speed
--
-- A walk reads about 100 bytes for each block and 17 for each undo
-- record, at places that are megabytes apart: it waits for the disk, not
-- for the processor. So the files are walked several at once, and the
-- caller says how many, as the right count depends on the drive and not
-- on the count of cores.
--
-- == What is refused
--
-- A file that ends inside a record stops the survey ('Damaged'), and so
-- do files without the first block of the network ('Unmapped'). A read of
-- a block or of an undo record that does not get all its bytes throws an
-- 'IOError', like any other failure of the system.
module Haskoin.Indexer.Node.BlocksFolder
  ( -- * The folder
    BlocksFolder (..),
    openBlocksFolder,
    readXorKey,
    Kind (..),
    fileName,
    fileNumbers,
    withNodeFile,

    -- * A block and its undo record
    readBlock,
    readUndo,

    -- * The survey of all the files
    Survey (..),
    SurveyError (..),
    surveyFolder,
    pairAgain,
  )
where

import Control.Concurrent.Async (forConcurrently)
import Control.Concurrent.QSem (newQSem, signalQSem, waitQSem)
import Control.DeepSeq (force)
import Control.Exception (bracket_, evaluate)
import Control.Monad (guard, unless)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, withExceptT)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Char (isDigit)
import Data.List (sort, stripPrefix)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Haskoin.Indexer.Kernel.Scan (unmask)
import Haskoin.Indexer.Node.BlockFiles hiding (unmask)
import Haskoin.Indexer.Node.ChainMap
import Haskoin.Indexer.Node.UndoFiles
import Haskoin.Network.Data (Network)
import System.Directory (doesFileExist, listDirectory)
import System.FilePath (stripExtension, (</>))
import System.IO (IOMode (ReadMode), SeekMode (AbsoluteSeek), hFileSize, hSeek, hSetBuffering, withBinaryFile)
import System.IO qualified as IO
import Text.Printf (printf)
import Text.Read (readMaybe)

-- | The @blocks@ folder of a node, with what is needed to read its files.
data BlocksFolder = BlocksFolder
  { -- | the folder: @blocks@ in the data directory of the node for
    -- mainnet, and in a folder of that directory for another network
    path :: !FilePath,
    -- | the network of the node, for the magic bytes of its records and
    -- for its first block
    network :: !Network,
    -- | the key that masks the files
    key :: !XorKey
  }

-- | The folder of a node of this network, with its key read from
-- @xor.dat@.
openBlocksFolder :: Network -> FilePath -> IO BlocksFolder
openBlocksFolder network path = BlocksFolder path network <$> readXorKey path

-- | The key of @xor.dat@ in this folder. A folder without that file has a
-- key of zeros, which masks nothing. A file that is not 8 bytes throws an
-- 'IOError'.
readXorKey :: FilePath -> IO XorKey
readXorKey path = do
  exists <- doesFileExist file
  if exists
    then either (ioError . userError . ((file <> ": ") <>)) pure . xorKey =<< BS.readFile file
    else pure noXorKey
  where
    file = path </> "xor.dat"

-- | The two kinds of file that hold records.
data Kind
  = -- | @blk*.dat@
    BlockFile
  | -- | @rev*.dat@
    UndoFile
  deriving (Eq, Show)

-- | The start of the name of the files of a kind.
prefix :: Kind -> String
prefix BlockFile = "blk"
prefix UndoFile = "rev"

-- | The name of the file of a kind with a number: @blk00012.dat@.
fileName :: Kind -> Int -> FilePath
fileName kind = printf "%s%05d.dat" (prefix kind)

-- | The numbers of the files of a kind in the folder, rising. An undo
-- file has the number of its block file.
fileNumbers :: BlocksFolder -> Kind -> IO [Int]
fileNumbers folder kind = sort . mapMaybe number <$> listDirectory folder.path
  where
    number name = do
      digits <- stripPrefix (prefix kind) =<< stripExtension "dat" name
      guard (length digits >= 5 && all isDigit digits)
      readMaybe digits

-- | Opens a file of the folder for reading and runs an action on it. The
-- bytes that the action reads are those of the disk, still masked.
withNodeFile :: BlocksFolder -> Kind -> Int -> (File IO -> IO a) -> IO a
withNodeFile folder kind number action =
  withBinaryFile (folder.path </> fileName kind number) ReadMode $ \handle -> do
    -- Each read is at another place of the file: a buffer would only be
    -- filled and thrown away
    hSetBuffering handle IO.NoBuffering
    action
      File
        { size = fromIntegral <$> hFileSize handle,
          range = \offset count -> hSeek handle AbsoluteSeek (fromIntegral offset) >> BS.hGet handle count
        }

-- | The bytes of the block at this place, unmasked. Nothing checks them:
-- the node can still be writing the last block of a file, so the reader
-- checks that the header has the hash of the block it expects.
readBlock :: BlocksFolder -> Place -> IO ByteString
readBlock folder = readPlace folder BlockFile 0

-- | The undo record at this place, unmasked: the undo data, then its
-- checksum of 32 bytes. Give it to
-- 'Haskoin.Indexer.Node.UndoFiles.checkUndo'.
readUndo :: BlocksFolder -> Place -> IO ByteString
readUndo folder = readPlace folder UndoFile checksumSize

-- | The bytes at a place of a file, and some more after them, unmasked.
readPlace :: BlocksFolder -> Kind -> Int -> Place -> IO ByteString
readPlace folder kind more place = do
  masked <- withNodeFile folder kind place.file (\file -> file.range place.offset wanted)
  unless (BS.length masked == wanted) . ioError . userError $
    printf "%s ends before byte %d" (folder.path </> fileName kind place.file) (place.offset + wanted)
  pure (unmask folder.key place.offset masked)
  where
    wanted = place.size + more

-- | What the walk of all the files of a folder found.
data Survey = Survey
  { -- | the blocks of the block files, linked
    tree :: !BlockTree,
    -- | The undo records of the blocks. Give both to
    -- 'Haskoin.Indexer.Node.ChainMap.bestChain' or to
    -- 'Haskoin.Indexer.Node.ChainMap.chainTo' for the main chain.
    pairing :: !Pairing,
    -- | the count of undo records in all the undo files
    undoCount :: !Int,
    -- | The numbers of the undo files that were read whole, because the
    -- order of their records did not decide the pairing.
    readWhole :: [Int],
    -- | The files that end with bytes that are neither a record nor the
    -- space that the node reserves, each with the offset of these bytes:
    -- 'NotARecord'. The survey has the records before them only.
    strangeEnds :: [(FilePath, Int)]
  }

-- | Why a folder gives no survey.
data SurveyError
  = -- | a file ends inside a record
    Damaged !FileError
  | -- | the blocks do not make a chain
    Unmapped !MapError
  deriving (Eq, Show)

-- | Walks every undo file, then every block file, links the blocks and
-- pairs them with their undo records. See the head of the module for the
-- order of the walks, and "Haskoin.Indexer.Node.ChainMap" for the pairing.
surveyFolder ::
  -- | How many files are read at once. A walk waits for the disk, so more
  -- than the count of cores is useful on a fast drive.
  Int ->
  BlocksFolder ->
  IO (Either SurveyError Survey)
surveyFolder readers folder = runExceptT $ do
  undoWalks <- walkAll readers folder UndoFile undoRecords
  blockWalks <- walkAll readers folder BlockFile blockRecords
  -- Evaluated now: the survey must not keep the walks of the block files,
  -- which hold the bytes read for each block
  strangeEnds <- lift . evaluate . force $ strange UndoFile undoWalks <> strange BlockFile blockWalks
  tree <- withExceptT Unmapped . ExceptT . pure $ linkBlocks folder.network (concatMap (.records) blockWalks)
  let byFile = blocksOfFile tree
      blocksOf number = Map.findWithDefault [] number byFile
  pairings <-
    lift . pooled readers (Map.toList undoWalks) $ \(number, walk) ->
      maybe ((,[number]) <$> pairWhole folder (blocksOf number) number walk.records) (pure . (,[])) $
        pairByOrder tree (blocksOf number) walk.records
  pure
    Survey
      { tree,
        pairing = foldMap fst pairings,
        undoCount = sum (fmap (length . (.records)) undoWalks),
        readWhole = concatMap snd pairings,
        strangeEnds
      }
  where
    strange kind walks =
      [(fileName kind number, offset) | (number, Walk {end = NotARecord offset}) <- Map.toList walks]

-- | A walk of a file, as the pure modules give it.
type FileWalk a = Network -> XorKey -> Int -> File IO -> IO (Either FileError (Walk a))

-- | The records of every file of one kind, by the number of the file,
-- several files at once.
walkAll :: Int -> BlocksFolder -> Kind -> FileWalk a -> ExceptT SurveyError IO (Map Int (Walk a))
walkAll readers folder kind walk = do
  numbers <- lift (fileNumbers folder kind)
  walks <- withExceptT Damaged . ExceptT $ sequence <$> pooled readers numbers (walkFile folder kind walk)
  pure (Map.fromList (zip numbers walks))

-- | The records of one file of the folder.
walkFile :: BlocksFolder -> Kind -> FileWalk a -> Int -> IO (Either FileError (Walk a))
walkFile folder kind walk number = withNodeFile folder kind number (walk folder.network folder.key number)

-- | Pairs the blocks of a block file with these records of its undo file
-- by the checksums, which reads the undo file whole.
pairWhole :: BlocksFolder -> [LinkedBlock] -> Int -> [UndoRecord] -> IO Pairing
pairWhole folder blocks number records = do
  bytes <- unmask folder.key 0 <$> BS.readFile (folder.path </> fileName UndoFile number)
  let stored record = BS.take (record.place.size + checksumSize) (BS.drop record.place.offset bytes)
      pairing = pairByChecksum blocks [(record, stored record) | record <- records]
  -- Evaluated now: a pairing left for later would keep the bytes of the
  -- whole file in memory
  evaluate (force pairing)

-- | Pairs one file again by the checksums, when
-- 'Haskoin.Indexer.Node.UndoFiles.checkUndo' has refused an undo record
-- of that file: the pairing by order was wrong for it. The undo file is
-- read whole, as it is now.
pairAgain ::
  -- | the number of the file
  Int ->
  BlocksFolder ->
  Survey ->
  IO (Either SurveyError Survey)
pairAgain number folder survey = runExceptT $ do
  walk <- withExceptT Damaged . ExceptT $ walkFile folder UndoFile undoRecords number
  let blocks = Map.findWithDefault [] number (blocksOfFile survey.tree)
  new <- lift (pairWhole folder blocks number walk.records)
  pure
    Survey
      { tree = survey.tree,
        pairing = replacePairing number new survey.pairing,
        undoCount = survey.undoCount,
        readWhole = number : filter (/= number) survey.readWhole,
        strangeEnds = survey.strangeEnds
      }

-- | Runs an action on each item, at most so many at once, and gives the
-- results in the order of the items.
pooled :: Int -> [a] -> (a -> IO b) -> IO [b]
pooled atOnce items action = do
  free <- newQSem (max 1 atOnce)
  forConcurrently items (bracket_ (waitQSem free) (signalQSem free) . action)
