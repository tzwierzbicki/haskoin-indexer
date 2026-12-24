{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Node.BlocksFolder
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The @blocks@ folder of a node on disk, of Bitcoin Core or of Bitcoin
-- Cash Node: its key, its files, a block or an undo record at a known
-- place, and the survey that walks every file for the map of the chain.
--
-- This is the input and output of the readers of the node's files, and
-- nothing else. What the bytes mean is in the pure modules
-- "Haskoin.Indexer.Node.BlockFiles", "Haskoin.Indexer.Node.UndoFiles" and
-- "Haskoin.Indexer.Node.ChainMap", which read through the two actions of a
-- t'File'. Here these actions are a read at a place of a file that is
-- open for reading only, from the page cache first
-- ("Sediment.CacheFirst"). A block or an undo record at a known
-- place is read through a file kept open between reads, so many files at
-- most ("Haskoin.Indexer.Node.OpenFiles"), and unmasked where it was
-- read.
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
-- == Speed and memory
--
-- A walk reads about 100 bytes for each block and 17 for each undo
-- record, at places that are megabytes apart: it waits for the disk, not
-- for the processor. So the files are walked several at once, and the
-- caller says how many, as the right count depends on the drive and not
-- on the count of cores: 'walksAtOnce' is the count that the first build
-- and the follower use.
--
-- A mainnet node has a million blocks, so the survey keeps no value for
-- each: a walk packs its records in arrays as it goes, and the tree and
-- the pairing hold arrays too ("Haskoin.Indexer.Node.ChainMap"). The
-- survey of a mainnet node of 913,000 blocks took 3.3 GB when it kept
-- lists and maps.
--
-- == Whether a file changed
--
-- 'fileStamps' gives what the system says of each file of a kind: its
-- device, its inode, its size and the times of its last changes. The
-- follower of the chain remembers them with what its walk found
-- ("Haskoin.Indexer.Follow.Remembered"), and walks again at its next
-- start only the files whose stamp changed.
--
-- == What is refused
--
-- A file that ends inside a record stops the survey ('Damaged'), and so
-- do files without the first block of the network ('Unmapped'), and the
-- files of another network, whose first file starts with the magic bytes
-- of that network ('OtherNetworks'). A start on an index that exists
-- runs no survey, and 'otherNetworks' makes this last check alone. A
-- read of a block or of an undo record that does not get all its bytes
-- throws an 'IOError', like any other failure of the system.
module Haskoin.Indexer.Node.BlocksFolder
  ( -- * The folder
    BlocksFolder (..),
    openBlocksFolder,
    hasBlockFiles,
    readXorKey,
    Kind (..),
    fileName,
    fileNumbers,
    withNodeFile,

    -- * Whether a file changed
    FileStamp (..),
    fileStamps,
    folderStamp,

    -- * A block and its undo record
    readBlock,
    readUndo,
    readUndoPart,
    withKeptFileUnasked,

    -- * The survey of all the files
    Survey (..),
    SurveyError (..),
    describeSurveyError,
    surveyFolder,
    otherNetworks,
    firstFileNetworks,
    pairAgain,

    -- * Actions several at once
    pooled,
    walksAtOnce,
    Counter,
    newCounter,
    takeNext,
  )
where

import Control.DeepSeq (force)
import Control.Exception (IOException, bracket, evaluate, try)
import Control.Monad (guard, unless)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, withExceptT)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal (createAndTrim)
import Data.Char (isDigit)
import Data.Int (Int64)
import Data.List (intercalate, isPrefixOf, sort, stripPrefix)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Time.Clock.POSIX (POSIXTime, getPOSIXTime)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word64, Word8)
import Foreign.Ptr (Ptr, plusPtr)
import Haskoin.Indexer.Kernel.Scan (unmask, unmaskInPlace)
import Haskoin.Indexer.Networks (NetworkFacts (..), factsOf, networksOfMagic)
import Haskoin.Indexer.Node.BlockFiles hiding (unmask)
import Haskoin.Indexer.Node.BlockTable (blockTable)
import Haskoin.Indexer.Node.ChainMap
import Haskoin.Indexer.Node.OpenFiles (OpenFiles, keptBound, newOpenFiles, withOpenFile, withOpenFileUnasked)
import Haskoin.Indexer.Node.UndoFiles
import Haskoin.Network.Constants (SomeNetwork)
import Haskoin.Network.Data (Net, Network)
import Sediment.CacheFirst (readAt)
import Sediment.Parallel (Counter, newCounter, pooled, takeNext)
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory)
import System.FilePath (stripExtension, (</>))
import System.Posix.Files (FileStatus, deviceID, fileID, fileSize, getFdStatus, getFileStatus, modificationTimeHiRes, statusChangeTimeHiRes)
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)
import System.Posix.Types (Fd)
import Text.Printf (printf)
import Text.Read (readMaybe)

-- | The @blocks@ folder of a node, with what is needed to read its files.
data BlocksFolder (n :: Net) = BlocksFolder
  { -- | the folder: @blocks@ in the data directory of the node for
    -- mainnet, and in a folder of that directory for another network
    path :: !FilePath,
    -- | the network of the node, for the magic bytes of its records
    -- ('Haskoin.Indexer.Networks.fileMagic') and for its first block
    network :: !(Network n),
    -- | the key that masks the files
    key :: !XorKey,
    -- | the files kept open for the reads at a place
    openFiles :: !OpenFiles
  }

-- | Whether a folder holds the block files of a node.
hasBlockFiles :: FilePath -> IO Bool
hasBlockFiles folder = do
  exists <- doesDirectoryExist folder
  if exists then any ("blk" `isPrefixOf`) <$> listDirectory folder else pure False

-- | The folder of a node of this network, with its key read from
-- @xor.dat@. Raises the limit of the open files of the process, for the
-- files that it keeps open ('Haskoin.Indexer.Node.OpenFiles.keptBound').
openBlocksFolder :: Network n -> FilePath -> IO (BlocksFolder n)
openBlocksFolder network path = BlocksFolder path network <$> readXorKey path <*> (newOpenFiles =<< keptBound)

-- | The key of @xor.dat@ in this folder. A folder without that file, such
-- as the one of a node of Bitcoin Cash Node, has a key of zeros, which
-- masks nothing. A file that is not 8 bytes throws an 'IOError'.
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
fileNumbers :: BlocksFolder n -> Kind -> IO [Int]
fileNumbers folder kind = sort . mapMaybe number <$> listDirectory folder.path
  where
    number name = do
      digits <- stripPrefix (prefix kind) =<< stripExtension "dat" name
      guard (length digits >= 5 && all isDigit digits)
      readMaybe digits

-- | Opens a file of the folder for reading and runs an action on it. The
-- bytes that the action reads are those of the disk, still masked.
--
-- The file is read through its descriptor, and not through a
-- 'System.IO.Handle': a walk reads about 100 bytes at each of a million
-- places, and a handle makes a new buffer of 2 kB or more at each place.
withNodeFile :: BlocksFolder n -> Kind -> Int -> (File IO -> IO a) -> IO a
withNodeFile folder kind number action =
  bracket (openFd path ReadOnly defaultFileFlags) closeFd $ \descriptor ->
    action
      File
        { size = fromIntegral . fileSize <$> getFdStatus descriptor,
          range = readRange path descriptor
        }
  where
    path = folder.path </> fileName kind number

-- | What the system says of a file, which changes with its bytes: if a
-- file has the same stamp at two moments, and it was not changed shortly
-- before the first, it has the same bytes ("Haskoin.Indexer.Follow.Remembered"
-- says why "shortly before" matters). A file replaced by another has
-- another inode, or another device; a write changes the time of the
-- last change of its bytes, and always the time of its last change of
-- any kind, which no program can set back.
data FileStamp = FileStamp
  { device :: !Word64,
    inode :: !Word64,
    size :: !Int,
    -- | the time of the last change of its bytes, in nanoseconds since
    -- 1970
    modified :: !Int64,
    -- | the time of its last change of any kind, of its bytes or of what
    -- the system says of it, in nanoseconds since 1970
    changed :: !Int64
  }
  deriving (Eq, Show)

-- | The stamp of each file of a kind in the folder, by number, so many at
-- once, and the time just before the first stamp, in nanoseconds since
-- 1970. A file that the system cannot stamp has none: its walk says why.
fileStamps :: Int -> BlocksFolder n -> Kind -> IO (Int64, [(Int, Maybe FileStamp)])
fileStamps readers folder kind = do
  now <- nanoseconds <$> getPOSIXTime
  numbers <- fileNumbers folder kind
  stamps <- pooled readers numbers $ \number ->
    either (\(_ :: IOException) -> Nothing) (Just . stampOf) <$> try (getFileStatus (folder.path </> fileName kind number))
  pure (now, zip numbers stamps)

-- | The device and the inode of the folder: another folder, or a copy of
-- it, has others.
folderStamp :: BlocksFolder n -> IO (Word64, Word64)
folderStamp folder = (\status -> (fromIntegral (deviceID status), fromIntegral (fileID status))) <$> getFileStatus folder.path

-- | The stamp of a file from what the system says of it.
stampOf :: FileStatus -> FileStamp
stampOf status =
  FileStamp
    { device = fromIntegral (deviceID status),
      inode = fromIntegral (fileID status),
      size = fromIntegral (fileSize status),
      modified = nanoseconds (modificationTimeHiRes status),
      changed = nanoseconds (statusChangeTimeHiRes status)
    }

-- | A time of the system in whole nanoseconds since 1970, exactly: the
-- system gives the times of a file to the nanosecond.
nanoseconds :: POSIXTime -> Int64
nanoseconds time = floor (toRational time * 1000000000)

-- | At most this count of bytes of an open file from this offset: fewer
-- at the end of the file, and none past it. The path names the file in
-- the errors.
readRange :: FilePath -> Fd -> Int -> Int -> IO ByteString
readRange path descriptor offset count = createAndTrim count (\buffer -> fillAt path descriptor buffer count offset)

-- | Reads at most a count of bytes of an open file from an offset into a
-- buffer, and gives the count read: fewer at the end of the file only. A
-- read may give fewer bytes than it was asked for before the end of the
-- file: only a read that gives none says that the file ends.
fillAt :: FilePath -> Fd -> Ptr Word8 -> Int -> Int -> IO Int
fillAt path descriptor buffer count offset = fill 0
  where
    fill got
      | got == count = pure got
      | otherwise =
          readAt path descriptor (buffer `plusPtr` got) (count - got) (offset + got) >>= \case
            0 -> pure got
            more -> fill (got + more)

-- | The bytes of the block at this place, unmasked. Nothing checks them:
-- the node can still be writing the last block of a file, so the reader
-- checks that the header has the hash of the block it expects.
readBlock :: BlocksFolder n -> Place -> IO ByteString
readBlock folder = readPlace folder BlockFile 0

-- | The undo record at this place, unmasked: the undo data, then its
-- checksum of 32 bytes. Give it to
-- 'Haskoin.Indexer.Node.UndoFiles.checkUndo'.
readUndo :: BlocksFolder n -> Place -> IO ByteString
readUndo folder = readPlace folder UndoFile checksumSize

-- | The bytes at this place of an undo file, unmasked, with no checksum:
-- a part of the undo data of a block, such as a group of its entries
-- ("Haskoin.Indexer.Files.UndoGroups").
readUndoPart :: BlocksFolder n -> Place -> IO ByteString
readUndoPart folder = readPlace folder UndoFile 0

-- | The bytes at a place of a file, and some more after them, unmasked.
--
-- The size of the file is looked at before the read, which takes memory
-- for all the bytes that it asks: a place that a damaged record of the
-- index names can be gigabytes long, more than any file of the node, and
-- the memory taken for it would stop the program. The file is one kept
-- open ("Haskoin.Indexer.Node.OpenFiles"), and its size is asked at each
-- read: the node appends to its last files.
--
-- The bytes are unmasked in the buffer that they were read into: a copy
-- of a transaction cost 0.11 to 0.13 µs, a quarter of its read.
readPlace :: BlocksFolder n -> Kind -> Int -> Place -> IO ByteString
readPlace folder kind more place = do
  bytes <- withKeptFile folder kind place.file $ \descriptor size ->
    if place.offset < 0 || wanted < 0 || place.offset + wanted > size
      then pure BS.empty
      else createAndTrim wanted $ \buffer -> do
        got <- fillAt path descriptor buffer wanted place.offset
        unmaskInPlace folder.key place.offset buffer got
        pure got
  unless (BS.length bytes == wanted) . ioError . userError $
    printf "%s ends before byte %d" path (place.offset + wanted)
  pure bytes
  where
    wanted = place.size + more
    path = folder.path </> fileName kind place.file

-- | Runs an action on a file of the folder that is kept open, with its
-- size now ('withOpenFile'): for a read at a place.
withKeptFile :: BlocksFolder n -> Kind -> Int -> (Fd -> Int -> IO a) -> IO a
withKeptFile folder kind number = withOpenFile folder.openFiles (keyOf kind number) (folder.path </> fileName kind number)

-- | Runs an action on a file of the folder that is kept open, without
-- asking the system for its state ('withOpenFileUnasked'): for a kernel
-- that proves the bytes that it reads, and leaves to the readers above what
-- it cannot prove.
withKeptFileUnasked :: BlocksFolder n -> Kind -> Int -> (Fd -> IO a) -> IO a
withKeptFileUnasked folder kind number = withOpenFileUnasked folder.openFiles (keyOf kind number) (folder.path </> fileName kind number)

-- | The key of a file of a kind in 'OpenFiles': two keys for each
-- number, so that a block file and its undo file are kept apart.
keyOf :: Kind -> Int -> Int
keyOf BlockFile number = 2 * number
keyOf UndoFile number = 2 * number + 1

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
  | -- | The first block file has no record of the network of the folder,
    -- and starts with the magic bytes of these other networks: the files
    -- are those of another network, such as the testnet4 of the other
    -- chain. The networks are without their types: a failure names them
    -- and no more.
    OtherNetworks !SomeNetwork ![SomeNetwork]
  deriving (Eq, Show)

-- | A sentence that says why a folder gives no survey.
describeSurveyError :: SurveyError -> String
describeSurveyError = \case
  Damaged (TruncatedRecord file offset) -> printf "A record at byte %d of the node's block or undo file number %d passes the end of the file." offset file
  Unmapped failure -> describeMapError failure
  OtherNetworks asked found ->
    "The node's block files start with the magic bytes of " <> intercalate " and " (map (.name) found) <> ", and --net is " <> asked.name <> ": the files are those of another network. Give the data folder of a node of " <> asked.name <> " with --node, or the network of the files with --net."

-- | Walks every undo file, then every block file, links the blocks and
-- pairs them with their undo records. See the head of the module for the
-- order of the walks, and "Haskoin.Indexer.Node.ChainMap" for the pairing.
surveyFolder ::
  -- | How many files are read at once. A walk waits for the disk, so more
  -- than the count of cores is useful on a fast drive.
  Int ->
  BlocksFolder n ->
  IO (Either SurveyError Survey)
surveyFolder readers folder = runExceptT $ do
  undoWalks <- walkAll readers folder UndoFile (undoRecords VU.fromList)
  blockWalks <- walkAll readers folder BlockFile (blockRecords blockTable)
  -- Evaluated now, and the tables of the files joined now: the survey
  -- must not keep the walks of the block files beside the tree
  strangeEnds <- lift . evaluate . force $ strange UndoFile undoWalks <> strange BlockFile blockWalks
  blocks <- lift . evaluate $ mconcat (map (.records) (Map.elems blockWalks))
  -- Evaluated now, for the same reason: the walks would stay beside the
  -- tables while the blocks are linked, 70 MB more on mainnet
  recordless <- lift . evaluate $ firstWithoutRecord blockWalks
  tree <- ExceptT (either (fmap Left . whyUnmapped folder recordless) (pure . Right) (linkBlocks folder.network blocks))
  pairings <-
    lift . pooled readers (Map.toList undoWalks) $ \(number, walk) ->
      let inFile = blocksOfFile tree number
          records = VU.toList walk.records
       in case pairByOrder tree inFile records of
            -- Evaluated now: a pairing left for later would keep the
            -- blocks of its file as values
            Just byOrder -> (,[]) <$> evaluate (force byOrder)
            Nothing -> (,[number]) <$> pairWhole folder inFile number records
  -- Evaluated now: the survey must not keep the pairing of each file
  (pairing, readWhole) <- lift . evaluate . force $ (foldMap fst pairings, concatMap snd pairings)
  pure
    Survey
      { tree,
        pairing,
        undoCount = sum (fmap (VU.length . (.records)) undoWalks),
        readWhole,
        strangeEnds
      }
  where
    strange kind walks =
      [(fileName kind number, offset) | (number, Walk {end = NotARecord offset}) <- Map.toList walks]

-- | The number of the first block file of the walks, when it has no
-- record at all: all that 'whyUnmapped' needs of the walks.
firstWithoutRecord :: Map Int (Walk records) -> Maybe Int
firstWithoutRecord walks = case Map.lookupMin walks of
  Just (number, Walk {end = NotARecord 0}) -> Just number
  _ -> Nothing

-- | Why the blocks of a folder make no chain, given its first block file
-- when that file has no record at all ('firstWithoutRecord'):
-- 'OtherNetworks' when that file starts with the magic bytes of other
-- networks, else the failure of the map. A pruned node has deleted its
-- first files, and the others have records: its failure stays the one of
-- the map. The first bytes are read again, unmasked, only in this case:
-- the walks keep no bytes.
whyUnmapped :: BlocksFolder n -> Maybe Int -> MapError -> IO SurveyError
whyUnmapped folder recordless failure = case (failure, recordless) of
  (NoFirstBlock, Just number) -> do
    found <- networksOfFile folder number
    pure (if null found then Unmapped failure else OtherNetworks (factsOf folder.network).network found)
  _ -> pure (Unmapped failure)

-- | 'OtherNetworks' when the first block file of the folder starts with
-- the magic bytes of other networks than the folder's. The program checks
-- this at each start, before it builds or opens the index: the follower
-- of an index that exists reads the files with the magic bytes of the
-- network, finds no block in the files of another, and would say that
-- the node was reindexed. Networks that share magic bytes, such as the
-- two regtests, pass: the files cannot tell them apart. A folder without
-- block files, or whose first file cannot be read or does not start with
-- the magic bytes of a known network, passes too: the build and the
-- follower say what is wrong with it.
otherNetworks :: BlocksFolder n -> IO (Maybe SurveyError)
otherNetworks folder =
  firstFileNetworks folder >>= \case
    found | not (null found), asked `notElem` found -> pure (Just (OtherNetworks asked found))
    _ -> pure Nothing
  where
    asked = (factsOf folder.network).network

-- | The networks whose magic bytes start the first block file of a
-- folder: none when it has no block file, or when the first cannot be
-- read or starts with the magic bytes of no network that the indexer
-- knows. The program also asks it of the default folder of the nodes
-- before it starts a node of its own ("Haskoin.Indexer.Managed.Choice").
firstFileNetworks :: BlocksFolder n -> IO [SomeNetwork]
firstFileNetworks folder =
  fileNumbers folder BlockFile >>= \case
    [] -> pure []
    number : _ -> either (\(_ :: IOException) -> []) id <$> try (networksOfFile folder number)

-- | The networks whose magic bytes start a block file, read unmasked:
-- none when the file has fewer than 4 bytes.
networksOfFile :: BlocksFolder n -> Int -> IO [SomeNetwork]
networksOfFile folder number = do
  start <- withNodeFile folder BlockFile number (\file -> unmask folder.key 0 <$> file.range 0 4)
  pure (if BS.length start == 4 then networksOfMagic (BS.foldl' (\magic byte -> magic * 256 + fromIntegral byte) 0 start) else [])

-- | A walk of a file, as the pure modules give it, with its records
-- packed.
type FileWalk n records = Network n -> XorKey -> Int -> File IO -> IO (Either FileError (Walk records))

-- | The records of every file of one kind, by the number of the file,
-- several files at once.
walkAll :: Int -> BlocksFolder n -> Kind -> FileWalk n records -> ExceptT SurveyError IO (Map Int (Walk records))
walkAll readers folder kind walk = do
  numbers <- lift (fileNumbers folder kind)
  walks <- withExceptT Damaged . ExceptT $ sequence <$> pooled readers numbers (walkFile folder kind walk)
  pure (Map.fromList (zip numbers walks))

-- | The records of one file of the folder.
walkFile :: BlocksFolder n -> Kind -> FileWalk n records -> Int -> IO (Either FileError (Walk records))
walkFile folder kind walk number = withNodeFile folder kind number (walk folder.network folder.key number)

-- | Pairs the blocks of a block file with these records of its undo file
-- by the checksums, which reads the undo file whole.
pairWhole :: BlocksFolder n -> [LinkedBlock] -> Int -> [UndoRecord] -> IO Pairing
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
  BlocksFolder n ->
  Survey ->
  IO (Either SurveyError Survey)
pairAgain number folder survey = runExceptT $ do
  walk <- withExceptT Damaged . ExceptT $ walkFile folder UndoFile (undoRecords id) number
  new <- lift (pairWhole folder (blocksOfFile survey.tree number) number walk.records)
  pure
    Survey
      { tree = survey.tree,
        pairing = replacePairing number new survey.pairing,
        undoCount = survey.undoCount,
        readWhole = number : filter (/= number) survey.readWhole,
        strangeEnds = survey.strangeEnds
      }

-- | How many files a walk of every file of the folder reads at once: 64,
-- whatever the count of cores. A walk waits for the drive at each record
-- (see the head of the module), so its time is about the time of one
-- read, times the records, divided by the reads that wait at once. On
-- mainnet, 5,894 block files and as many undo files, with none of their
-- pages in the cache of the system, 'surveyFolder' took 28 s with 4
-- files at once, 14 to 15 s with 8, 6 s with 24, 3.8 to 3.9 s with 64
-- and 3.2 to 4.2 s with 128, on 24 cores and inside 4 cores alike. The
-- first build had walked as many files as it has cores, which made its
-- map 7 times longer inside 4 cores. The threads of a walk compute
-- little: they do not count against the cores of a build.
walksAtOnce :: Int
walksAtOnce = 64
