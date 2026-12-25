{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Build.ScanFiles
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The files that step 2 of the first build writes: where each one is,
-- what its records are, and the marker that says that the step is
-- complete.
--
-- == The files
--
-- Step 2 writes three files of the index, at their final place, and
-- temporary files, which the later steps read and then delete. The
-- temporary files are in the folder @scan@ of the build folder, which
-- can be on another drive than the index:
--
-- > INDEX/txs.dat                 the place of each transaction
-- > INDEX/ids.dat                 the whole id of each transaction
-- > INDEX/undo-groups.dat         the groups of undo entries
-- > BUILD/scan/txids.dat          the start of the id of each transaction
-- > BUILD/scan/totals.dat         the totals of each block
-- > BUILD/scan/spends/00000.dat   the spend records of a range of heights
-- > BUILD/scan/fundings/00000.dat the funding records of a bucket of keys
-- > BUILD/scan/histories/00000.dat  the history records of the same bucket
-- > BUILD/scan/settled.dat        the undo records of the blocks of doubts
-- > BUILD/scan/complete           the marker
--
-- * @txs.dat@ and @txids.dat@ are flat: the record of a transaction is
--   at 8 times its number. A record of @txs.dat@ is a
--   t'Haskoin.Indexer.Scan.BuildRecord.TxPlace', and one of @txids.dat@
--   the first 8 bytes of an id.
-- * @ids.dat@, the table of ids, is flat: the record of a transaction is
--   its whole id, at 32 times its number
--   ("Haskoin.Indexer.Files.IdTable"). @txids.dat@ holds the first 8
--   bytes of the same records: steps 3 and 5 read it whole, 4 times fewer
--   bytes than the table, 12 GB in place of 48 on mainnet.
-- * @undo-groups.dat@ is flat: the record of a group of undo entries is
--   at 8 times its number, a t'Haskoin.Indexer.Scan.BuildRecord.UndoGroup'
--   ("Haskoin.Indexer.Files.UndoGroups").
-- * @totals.dat@ is flat too: the record of a block is at 56 times its
--   height, a t'Haskoin.Indexer.Scan.BuildRecord.BlockResult'.
-- * A bucket file holds the records of its kind, in no order, in chunks
--   of fewer bytes than the records have ("Haskoin.Indexer.Kernel.Chunk").
--   Read back ("Haskoin.Indexer.Build.BucketRecords"), a spend record has
--   22 bytes, a funding record 28 and a history record 16 ('recordSize'),
--   as "Haskoin.Indexer.Scan.BuildRecord" lays them out, every number with
--   its most significant byte first. The sort kernel sorts a bucket by the
--   first bytes of its records.
-- * @settled.dat@ is there only when the chain has a block of a doubt
--   ('Haskoin.Indexer.Node.ChainMap.Doubt'): it names the undo record
--   that the scan chose for each such block, a t'SettledUndo'.
--
-- The file of a bucket of keys with rank N of C holds the records whose
-- key starts with 4 bytes that, read as a number, times C, divided by
-- 2^32, give N ('Haskoin.Indexer.Kernel.Route.Even'). So the buckets in
-- their order hold the keys in their order. The file of a range of
-- heights holds the spend records of the outputs that the blocks of the
-- range made, whichever block spends them.
--
-- == The marker
--
-- The t'Marker' is written last, when every other file is complete and
-- on the drive. It says which chain was scanned and how: the later
-- steps take the counts, the buckets and the ranges from it, and never
-- from a plan that they would compute again, since the memory that is
-- given to the build can change between two runs. It has the count of
-- the records of each bucket file, so a later step knows the size of
-- its work, and the bytes of each, so it sees a file that is not the one
-- that was written: neither can be computed from the other. It
-- has the digest of the places of the chain in the node's files, so a
-- later run sees a node that was reindexed
-- ("Haskoin.Indexer.Build.Tip").
--
-- The first build deletes the temporary files of the step when no step
-- needs them any more, a t'ScanPart' at a time. The marker then says
-- which parts are gone: it is written again before the files are
-- deleted ('Haskoin.Indexer.Build.Scan.releaseParts').
--
-- This module is pure, but for the read of the marker.
-- "Haskoin.Indexer.Build.Scan" writes the files.
module Haskoin.Indexer.Build.ScanFiles
  ( -- * Where the files are
    ScanFolders (..),
    scanFolder,
    txsFile,
    idTableFile,
    undoGroupsFile,
    txIdsFile,
    totalsFile,
    markerFile,
    RecordKind (..),
    kinds,
    recordSize,
    kindFolder,
    bucketFile,
    bucketFileSizes,
    bucketBytes,

    -- * The undo records of the doubts
    SettledUndo (..),
    settledFile,
    encodeSettled,
    decodeSettled,
    readSettled,

    -- * The parts that the build deletes
    ScanPart (..),
    partPaths,
    partFiles,
    partName,

    -- * The marker
    Marker (..),
    encodeMarker,
    decodeMarker,
    readMarker,
    readDecodedOrRedo,

    -- * Records read back
    storedRecords,
  )
where

import Control.Exception (IOException, try)
import Control.Monad (replicateM, unless)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Bytewise (Get, Put, get, getByteString, getLE, put, putByteString, putLE, runGet, runPut)
import Data.Vector.Storable qualified as VS
import Data.Vector.Storable.Mutable qualified as VSM
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64, Word8)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (castPtr)
import Foreign.Storable (Storable (..))
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Build.Marker (markerBytes, markerFields)
import Haskoin.Indexer.Scan.BuildRecord (BlockResult, SpendRecord, idPrefixSize)
import Sediment.Drive (ReadFailure (..), readDecoded)
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Unsafe (unsafePerformIO)
import Text.Printf (printf)

-- | The two folders of a first build.
data ScanFolders = ScanFolders
  { -- | the folder of the index, where the settled files are
    index :: !FilePath,
    -- | The folder of the temporary files of the build. It can be the
    -- folder of the index, or a folder of another drive, which takes
    -- most of the writes away from the drive of the index.
    build :: !FilePath
  }
  deriving (Eq, Show)

-- | The folder of the temporary files of step 2: @scan@ in the build
-- folder. Nothing else writes there.
scanFolder :: ScanFolders -> FilePath
scanFolder folders = folders.build </> "scan"

-- | The file of transactions of the index, which step 2 writes at its
-- final place.
txsFile :: ScanFolders -> FilePath
txsFile folders = folders.index </> "txs.dat"

-- | The table of ids of the index, which step 2 writes at its final
-- place.
idTableFile :: ScanFolders -> FilePath
idTableFile folders = folders.index </> "ids.dat"

-- | The file of undo groups of the index, which step 2 writes at its
-- final place.
undoGroupsFile :: ScanFolders -> FilePath
undoGroupsFile folders = folders.index </> "undo-groups.dat"

-- | The starts of the ids, by transaction number.
txIdsFile :: ScanFolders -> FilePath
txIdsFile folders = scanFolder folders </> "txids.dat"

-- | The totals of the blocks, by height.
totalsFile :: ScanFolders -> FilePath
totalsFile folders = scanFolder folders </> "totals.dat"

-- | The marker of a complete step 2.
markerFile :: ScanFolders -> FilePath
markerFile folders = scanFolder folders </> "complete"

-- | The undo record that step 2 chose for a block of a doubt
-- ('Haskoin.Indexer.Node.ChainMap.Doubt'), which is not always the one
-- that the map of the chain gives the block.
--
-- The map cannot tell which of the records of a doubt is the one of a
-- block, and only a scan of the block can
-- ("Haskoin.Indexer.Build.Doubt"). The table of blocks of the index
-- names the undo record of each block, and step 3 writes it from the
-- map, so step 2 leaves it what it found. Rejected: a second scan of
-- these blocks by step 3, which would be the code of step 2 again.
data SettledUndo = SettledUndo
  { -- | the height of the block
    height :: !BlockHeight,
    -- | where its undo data starts in the undo file that has the number
    -- of its block file
    offset :: !Int,
    -- | the bytes of its undo data, without the checksum
    size :: !Int
  }
  deriving (Eq, Show)

-- | The undo records of the blocks of doubts. Step 2 writes the file
-- only when the chain has such a block: no file says that the map is
-- right for every block.
settledFile :: ScanFolders -> FilePath
settledFile folders = scanFolder folders </> "settled.dat"

-- | The first bytes of the file of the settled undo records.
settledMagic :: ByteString
settledMagic = "haskoin-indexer settled 1\n"

-- | The bytes of the file of the settled undo records: the name and the
-- version of the file, as a line of text, then 12 bytes for each
-- record: the height, the offset and the size, 4 bytes each, least
-- significant byte first.
encodeSettled :: [SettledUndo] -> ByteString
encodeSettled records = runPut $ do
  putByteString settledMagic
  mapM_ settled records
  where
    settled :: SettledUndo -> Put ()
    settled record = putLE @Word32 record.height >> mapM_ (putLE @Word32 . fromIntegral) [record.offset, record.size]

-- | The settled undo records from the bytes of their file, or why the
-- bytes are not such a file.
decodeSettled :: ByteString -> Either String [SettledUndo]
decodeSettled bytes
  | not (settledMagic `BS.isPrefixOf` bytes) = Left "not a file of settled undo records of this version"
  | BS.length records `mod` 12 /= 0 = Left "the file of the settled undo records is cut"
  | otherwise = runGet (replicateM (BS.length records `div` 12) record) records
  where
    records = BS.drop (BS.length settledMagic) bytes
    record = do
      height <- getLE @Word32
      [offset, size] <- replicateM 2 (fromIntegral <$> getLE @Word32)
      pure SettledUndo {height, offset, size}

-- | The settled undo records of a build folder: none when step 2 wrote
-- no file, and why a file that is there cannot be read.
readSettled :: ScanFolders -> IO (Either String [SettledUndo])
readSettled folders = do
  there <- doesFileExist path
  if not there
    then pure (Right [])
    else do
      bytes <- try (BS.readFile path) :: IO (Either IOException ByteString)
      pure (first show bytes >>= decodeSettled)
  where
    path = settledFile folders

-- | The three kinds of record that go to bucket files.
data RecordKind
  = -- | by the range of the height of the output that is spent
    Spends
  | -- | by the bucket of the address key
    Fundings
  | -- | by the bucket of the address key
    Histories
  deriving (Eq, Show, Enum, Bounded)

-- | The three kinds.
kinds :: [RecordKind]
kinds = [minBound .. maxBound]

-- | Bytes of a record of a kind in memory: in its file it has fewer.
recordSize :: RecordKind -> Int
recordSize = \case
  Spends -> sizeOf (undefined :: SpendRecord)
  Fundings -> 28
  Histories -> 16

-- | The folder of the bucket files of a kind.
kindFolder :: ScanFolders -> RecordKind -> FilePath
kindFolder folders kind = scanFolder folders </> name
  where
    name = case kind of
      Spends -> "spends"
      Fundings -> "fundings"
      Histories -> "histories"

-- | The file of a bucket of a kind, by the rank of the bucket, from 0.
bucketFile :: ScanFolders -> RecordKind -> Int -> FilePath
bucketFile folders kind bucket = kindFolder folders kind </> printf "%05d.dat" bucket

-- | The bucket files of a kind, each with its count of bytes, which the
-- marker gives.
bucketFileSizes :: ScanFolders -> Marker -> RecordKind -> [(FilePath, Int)]
bucketFileSizes folders marker kind = [(bucketFile folders kind bucket, bytes) | (bucket, bytes) <- zip [0 ..] (VU.toList (bucketBytes marker kind))]

-- | The bytes of each bucket file of a kind.
bucketBytes :: Marker -> RecordKind -> VU.Vector Int
bucketBytes marker = \case
  Spends -> marker.spendBytes
  Fundings -> marker.fundingBytes
  Histories -> marker.historyBytes

-- | A part of the temporary files of step 2 that the first build
-- deletes as soon as the steps that read it are complete, before the
-- index is: 50 GB of spend records and 12 GB of @txids.dat@ on mainnet,
-- which leave room for the files of steps 5 and 4
-- ("Haskoin.Indexer.Build.FirstBuild"). The other temporary files go
-- when the index is complete.
data ScanPart
  = -- | the spend records, which step 3 reads
    SpendRecords
  | -- | @txids.dat@, the starts of the ids, which steps 3 and 5 read
    IdStarts
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | The files and the folders of a part.
partPaths :: ScanFolders -> ScanPart -> [FilePath]
partPaths folders = \case
  SpendRecords -> [kindFolder folders Spends]
  IdStarts -> [txIdsFile folders]

-- | The files of a part, each with the count of bytes that the marker
-- gives it: for a step that looks at its inputs before it starts.
partFiles :: ScanFolders -> Marker -> ScanPart -> [(FilePath, Int)]
partFiles folders marker = \case
  SpendRecords -> bucketFileSizes folders marker Spends
  IdStarts -> [(txIdsFile folders, idPrefixSize * marker.transactions)]

-- | What a part is, for a message.
partName :: ScanPart -> String
partName = \case
  SpendRecords -> "the spend records of the scan"
  IdStarts -> "the starts of the transaction ids of the scan"

-- | What a complete step 2 leaves for the steps after it.
--
-- A marker says only what is there. When the build deletes a part of
-- the temporary files, it first writes the marker again with that part
-- in 'released', and only then deletes the files: a step that needs the
-- part sees in the marker that it is gone, before it deletes anything
-- of its own.
data Marker = Marker
  { -- | the height of the last block that was scanned
    tipHeight :: !BlockHeight,
    -- | The hash of that block: the chain that the files describe. A
    -- later step works on the chain that ends there, and on no other.
    tipHash :: !BlockHash,
    -- | The SHA-256 of the places of the blocks and of the undo records
    -- of the chain in the node's files
    -- ('Haskoin.Indexer.Build.Tip.chainPlaces'), which a reindex of the
    -- node changes.
    places :: !ByteString,
    -- | the transactions of the chain: the records of @txs.dat@ and of
    -- @txids.dat@
    transactions :: !Int,
    -- | the inputs of the chain, those of the coinbases too
    inputs :: !Int,
    -- | the outputs of the chain: the records that @spenders.dat@ will
    -- have
    outputs :: !Int,
    -- | the count of undo entries of a group of @undo-groups.dat@
    groupSize :: !Int,
    -- | the groups of undo entries of the chain: the records of
    -- @undo-groups.dat@
    groups :: !Int,
    -- | The first height of each range of heights, rising, from 0. A
    -- range ends before the next one starts, and the last one at the
    -- tip.
    heightRanges :: !(VU.Vector BlockHeight),
    -- | the records in the file of each range of heights
    spendCounts :: !(VU.Vector Int),
    -- | The funding records in the file of each bucket of keys. The
    -- count of the buckets is the length.
    fundingCounts :: !(VU.Vector Int),
    -- | the history records in the file of each bucket of keys, which
    -- are the same buckets
    historyCounts :: !(VU.Vector Int),
    -- | the bytes of the file of each range of heights
    spendBytes :: !(VU.Vector Int),
    -- | the bytes of the file of funding records of each bucket of keys
    fundingBytes :: !(VU.Vector Int),
    -- | the bytes of the file of history records of each bucket of keys
    historyBytes :: !(VU.Vector Int),
    -- | the buckets that the plan gives step 5 for the ids
    idBuckets :: !Int,
    -- | the parts of the temporary files that the build deleted, in
    -- their order, each once
    released :: ![ScanPart]
  }
  deriving (Eq, Show)

-- | The first bytes of a marker: what the file is, and the version of
-- its layout. Until the first release, a change of layout keeps this
-- number; after it, each change of layout changes it.
magic :: ByteString
magic = "haskoin-indexer scan 2\n"

-- | The bytes of a marker: the name and the version of the file, as a
-- line of text, then each field in its order, and the sizes of a spend
-- record and of the totals of a block before the parts that are gone. A
-- number is 8 bytes and a height 4, least significant byte first, a hash
-- is its 32 bytes, and a list starts with its count in 4 bytes. A part is
-- one byte: 0 for the spend records, 1 for @txids.dat@.
--
-- These two sizes are not fields of t'Marker': they are those of this
-- indexer, and 'decodeMarker' refuses others. So the marker of a build
-- that an indexer with other records left does not decode, and step 2
-- runs again ("Haskoin.Indexer.Build.Marker"): the spend records gained
-- the index of the input on 2026-12-05, and the totals what the coinbase
-- mints on 2026-12-24, which the version of the marker does not show
-- before the first release. Nor does it show the chunks of the bucket
-- files, of 2026-12-25: a marker from before has no bytes of these files,
-- so its fields are not where this decoder looks, and it does not decode.
encodeMarker :: Marker -> ByteString
encodeMarker marker = markerBytes magic $ do
  putLE @Word32 marker.tipHeight
  put marker.tipHash
  putByteString marker.places
  mapM_ number [marker.transactions, marker.inputs, marker.outputs, marker.groupSize, marker.groups]
  list (putLE @Word32) marker.heightRanges
  mapM_ (list number) [marker.spendCounts, marker.fundingCounts, marker.historyCounts]
  mapM_ (list number) [marker.spendBytes, marker.fundingBytes, marker.historyBytes]
  number marker.idBuckets
  number (sizeOf (undefined :: SpendRecord))
  number (sizeOf (undefined :: BlockResult))
  list (put @Word8) (VU.fromList (map (fromIntegral . fromEnum) marker.released))
  where
    number :: Int -> Put ()
    number = putLE @Word64 . fromIntegral
    list :: (VU.Unbox a) => (a -> Put ()) -> VU.Vector a -> Put ()
    list one items = putLE @Word32 (fromIntegral (VU.length items)) >> VU.mapM_ one items

-- | The marker from the bytes of its file, or why they are not one:
-- bytes of another layout, bytes that are cut, bytes after the end,
-- spend records or totals of another size, or a part that is not one.
decodeMarker :: ByteString -> Either String Marker
decodeMarker = markerFields magic "step 2" $ do
  tipHeight <- getLE @Word32
  tipHash <- get
  places <- getByteString 32
  [transactions, inputs, outputs, groupSize, groups] <- replicateM 5 number
  heightRanges <- list (getLE @Word32)
  [spendCounts, fundingCounts, historyCounts] <- replicateM 3 (list number)
  [spendBytes, fundingBytes, historyBytes] <- replicateM 3 (list number)
  idBuckets <- number
  spendSize <- number
  unless (spendSize == sizeOf (undefined :: SpendRecord)) (fail "the marker is of spend records of another size")
  totalsSize <- number
  unless (totalsSize == sizeOf (undefined :: BlockResult)) (fail "the marker is of totals of blocks of another size")
  released <- mapM part . VU.toList =<< list (get @Word8)
  pure Marker {tipHeight, tipHash, places, transactions, inputs, outputs, groupSize, groups, heightRanges, spendCounts, fundingCounts, historyCounts, spendBytes, fundingBytes, historyBytes, idBuckets, released}
  where
    number :: Get Int
    number = fromIntegral <$> getLE @Word64
    list :: (VU.Unbox a) => Get a -> Get (VU.Vector a)
    list one = getLE @Word32 >>= \count -> VU.replicateM (fromIntegral count) one
    part :: Word8 -> Get ScanPart
    part byte
      | fromIntegral byte <= fromEnum (maxBound :: ScanPart) = pure (toEnum (fromIntegral byte))
      | otherwise = fail "the marker names a part of the files that is not one"

-- | The marker of the build folder, if step 2 is complete there:
-- 'Nothing' when there is no marker, or when its file does not decode,
-- as a marker of another version of the indexer does not: the step then
-- runs again, and a line on the standard error names the file and why.
readMarker :: ScanFolders -> IO (Maybe Marker)
readMarker folders = readDecodedOrRedo decodeMarker (markerFile folders)

-- | What a decoder gives for the bytes of a file that the build wrote,
-- for a caller that does the work again when it is not there or is not
-- usable: 'Nothing' when the file is not there, and also, with a line
-- on the standard error that names the file and the reason, when the
-- decoder refuses it, as it does a file of another version of the
-- indexer, or one cut short. Any other failure to read it is thrown.
readDecodedOrRedo :: (ByteString -> Either String a) -> FilePath -> IO (Maybe a)
readDecodedOrRedo decoder path =
  readDecoded decoder path >>= \case
    Right found -> pure (Just found)
    Left Missing -> pure Nothing
    Left (Undecodable why) -> Nothing <$ hPutStrLn stderr (path <> " does not decode, so its work runs again: " <> why)

-- | The records of the bytes of a file that holds whole records of one
-- kind, such as the totals of the blocks: a copy. 'Nothing' when the bytes are not
-- a whole count of records. For a file that fits in memory twice.
storedRecords :: forall a. (Storable a) => ByteString -> Maybe (VS.Vector a)
storedRecords bytes
  | BS.length bytes `mod` size /= 0 = Nothing
  | otherwise = Just . unsafePerformIO $ do
      records <- VSM.new (BS.length bytes `div` size)
      unsafeUseAsCStringLen bytes $ \(source, count) ->
        VSM.unsafeWith records (\target -> copyBytes (castPtr target) source count)
      VS.unsafeFreeze records
  where
    size = sizeOf (undefined :: a)
