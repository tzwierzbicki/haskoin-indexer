{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Follow.Watch
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What the node's files hold beside the settled blocks: the blocks that
-- the follower of the chain may add to the tip layer, and their undo
-- records, read once and then again only where the node wrote since.
--
-- == The problem
--
-- The node writes a new block at the end of its last block file, and its
-- undo data, when it connects the block, at the end of the undo file
-- with the number of the block file. A new block of mainnet comes every
-- ten minutes, and a node has thousands of files of each kind: the
-- follower must find a new block without the walk of every file that the
-- first build makes (@architecture.md@, "Following the chain").
--
-- == The design
--
-- 'startWatch' walks every file once, the undo files first, as the first
-- build does: an undo record that a walk sees then belongs to a block
-- that the walk of the block files sees after it. It keeps the blocks
-- that the settled files do not hold, with their undo records, and the
-- place where the walk of each file ended. It checks on the way that the
-- files still hold every settled block and its undo record at the
-- places of the table of blocks: a node that was reindexed, or whose
-- files were replaced, is refused there (edge case 12 of
-- @architecture.md@), and the index must be built again.
--
-- With the walk that the start before remembered
-- ("Haskoin.Indexer.Follow.Remembered"), 'startWatch' walks only the
-- files whose stamp changed, and takes the records of the others from
-- the remembered walk, as if it had walked them: the same rules choose
-- the records that it keeps and the settled blocks that it finds. A
-- settled block that the remembered walk checked, in a file whose stamp
-- did not change, is where it was. The blocks that a fold settled since
-- are among the records of the remembered walk, and are checked as those
-- of a walk. The undo records that fit a block of a file whose block
-- file and undo file both kept their stamps are those that the
-- remembered walk found: their checksums are not computed again.
--
-- 'updateWatch' walks again, from where the last walk ended, the last
-- block file and the files after it, the last undo file and the files
-- after it, and the undo files of the blocks that have no undo record yet:
-- for a node that follows the chain, two files. The rule rests on what
-- Bitcoin Core does: it writes a new block only in its last block file,
-- and its undo data only in the undo file with the number of the file of
-- its block. A block that the node would write elsewhere is not seen.
--
-- An undo record belongs to the block whose parent its checksum names
-- ('Haskoin.Indexer.Node.UndoFiles.checkUndo'), in the file of its
-- number, with one transaction more than its entries. The checksum is
-- computed for each record that has such a block: the few records of the
-- blocks above the settled ones, and not the million of the settled
-- blocks, whose places the table of blocks gives. Two blocks with one
-- parent and one count of transactions in one file can share a record:
-- each gets every record whose checksum fits, and the summary of the
-- block chooses ("Haskoin.Indexer.Follow").
--
-- A walk that meets a record that passes the end of its file, which the
-- node may be writing, stops before it, and the next walk starts there.
module Haskoin.Indexer.Follow.Watch
  ( Seen (..),
    Watch (..),
    WatchFailure (..),
    describeWatchFailure,
    FirstWalk (..),
    startWatch,
    updateWatch,
    settleWatch,
  )
where

import Control.DeepSeq (NFData, force)
import Control.Exception (IOException, evaluate, try)
import Control.Monad (forM)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, throwE)
import Data.Bifunctor (first)
import Data.Bits (shiftL, (.|.))
import Data.Containers.ListUtils (nubOrd)
import Data.Either (isRight)
import Data.Int (Int64)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.IntSet (IntSet)
import Data.IntSet qualified as IntSet
import Data.List (sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, isNothing)
import Data.Serialize (decode)
import Data.Set qualified as Set
import Data.Vector.Unboxed qualified as VU
import Haskoin.Block.Common (BlockHash, BlockHeader (..), BlockHeight)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), Blocks, blockAt, blockCount, heightOfHash, placeFilesAt, placesAt, placesDigest)
import Haskoin.Indexer.Follow.Remembered (NodeKey, Remembered (..), RememberedFile (..), forgotten, nodeKeyOf, trusted, usableFor)
import Haskoin.Indexer.Kernel.Sha256 (doubleSha256)
import Haskoin.Indexer.Node.BlockFiles (BlockRecord (..), End (..), File (..), FileError (..), Place (..), Walk (..), blockRecordsFrom)
import Haskoin.Indexer.Node.BlocksFolder (BlocksFolder (..), FileStamp, Kind (..), fileName, fileNumbers, fileStamps, pooled, readUndo, withNodeFile)
import Haskoin.Indexer.Node.UndoFiles (UndoRecord (..), checkUndo, checksumSize, undoRecordsFrom)
import Text.Printf (printf)

-- | A block of the node's files that the settled files do not hold.
data Seen = Seen
  { hash :: !BlockHash,
    header :: !BlockHeader,
    place :: !Place,
    -- | the count of its transactions, the coinbase included
    txCount :: !Int
  }
  deriving (Eq, Show)

-- | What the walks of the node's files found so far: see the head of
-- the module.
data Watch = Watch
  { -- | where the next record of each block file starts
    blockEnds :: !(IntMap Int),
    -- | where the next record of each undo file starts
    undoEnds :: !(IntMap Int),
    -- | the blocks that the settled files do not hold, by hash
    seen :: !(Map BlockHash Seen),
    -- | the places of the undo records whose checksum fits each block
    undo :: !(Map BlockHash [Place]),
    -- | the undo records that no settled block has, by the number of their
    -- file: a block that comes later can fit one
    records :: !(IntMap [UndoRecord])
  }
  deriving (Eq, Show)

-- | Why the node's files cannot be followed.
data WatchFailure
  = -- | The node's files no longer hold the settled block at this height
    -- at its place, or no longer its undo record: the node was reindexed,
    -- or its files were replaced. The index must be built again.
    SettledMoved !BlockHeight !Place
  | -- | a file of the node is shorter than what a walk read of it, with
    -- its name: its records were replaced
    FileShrank !FilePath
  | -- | the system refused a read of the node's files, with its error
    NodeUnreadable !String
  deriving (Eq, Show)

-- | A sentence that says why the node's files cannot be followed.
describeWatchFailure :: WatchFailure -> String
describeWatchFailure = \case
  SettledMoved height place ->
    printf "The node's files no longer hold the settled block at height %d, or its undo data, at its place in file %d at byte %d: the node was reindexed, or its files were replaced. Build the index again." height place.file place.offset
  FileShrank path -> path <> " is shorter than when it was read: the node's files were replaced."
  NodeUnreadable why -> "The node's files cannot be read: " <> why

-- | What the first walk of a start found.
data FirstWalk = FirstWalk
  { watch :: !Watch,
    -- | what the next start may take from this walk
    remembered :: !Remembered,
    -- | the names of the files that the start walked: every file of the
    -- node when it had no remembered walk
    walked :: ![FilePath]
  }

-- | The first walk of every file, with the walk that the start before
-- remembered, if any: see the head of the module. The table of blocks
-- gives the settled blocks, which are checked and not kept. The window
-- is the one of 'Haskoin.Indexer.Follow.Remembered.trusted', in
-- nanoseconds.
startWatch :: Int -> Int64 -> BlocksFolder -> Blocks -> Maybe Remembered -> IO (Either WatchFailure FirstWalk)
startWatch readers window folder blocks memory = runExceptT $ do
  node <- lift (nodeKeyOf folder)
  let past = case memory of
        Just usable | usableFor node blocks usable -> usable
        _ -> forgotten node
  (undoTime, undoStamps) <- lift (fileStamps readers folder UndoFile)
  let undoKept = keptFiles past.undoFiles undoStamps
      owners = ownersOf blocks past undoKept
  undoWalks <- walkFiles readers folder UndoFile (undoWalk folder) undoEnd (sortUndo blocks owners) (toWalk undoStamps undoKept)
  -- Evaluated before the walks of the block files, so that these do not
  -- hold the owners of the settled undo records: 60 MB on mainnet
  undoFiles <- lift (evaluate (joinWalks (sortUndo blocks owners) undoKept undoWalks))
  -- Listed after the walks of the undo files: see the head of the module
  (blockTime, blockStamps) <- lift (fileStamps readers folder BlockFile)
  let blockKept = keptFiles past.blockFiles blockStamps
  blockWalks <- walkFiles readers folder BlockFile (blockWalk folder) blockEnd (sortBlocks blocks) (toWalk blockStamps blockKept)
  let blockFiles = joinWalks (sortBlocks blocks) blockKept blockWalks
      vouched = Vouched {below = past.settled, blockFiles = fileSet blockKept, undoFiles = fileSet undoKept}
  mapM_ (throwE . uncurry SettledMoved) (firstMoved blocks vouched (foundIn blockFiles) (foundIn undoFiles))
  watch <- firstWatch folder past (IntMap.keysSet (IntMap.intersection blockKept undoKept)) blockFiles undoFiles
  let stored stamps time = IntMap.fromList [(number, stamp) | (number, Just stamp) <- stamps, trusted window time stamp]
      remembered = rememberWalk node blocks past watch (stored blockStamps blockTime) (stored undoStamps undoTime) blockFiles undoFiles
  pure
    FirstWalk
      { watch,
        remembered,
        walked = [fileName UndoFile number | (number, _, _) <- undoWalks] <> [fileName BlockFile number | (number, _, _) <- blockWalks]
      }
  where
    toWalk stamps kept = [(number, 0) | (number, _) <- stamps, IntMap.notMember number kept]
    fileSet kept = VU.generate (maybe 0 ((+ 1) . fst) (IntMap.lookupMax kept)) (`IntMap.member` kept)
    foundIn files = IntSet.unions [walked.found | walked <- IntMap.elems files]

-- | The files of a kind that a remembered walk holds and whose stamp is
-- the one that it remembers: their records are those of the remembered
-- walk.
keptFiles :: IntMap (RememberedFile record) -> [(Int, Maybe FileStamp)] -> IntMap (RememberedFile record)
keptFiles remembered stamps = IntMap.fromList [(number, file) | (number, Just stamp) <- stamps, Just file <- [IntMap.lookup number remembered], file.stamp == stamp]

-- | The settled blocks whose undo record a file that the start reads may
-- hold, by the key of the place of the record: those of the undo files
-- that it walks, and those that the remembered walk did not check. On a
-- start without a remembered walk, every settled block with undo data.
ownersOf :: Blocks -> Remembered -> IntMap (RememberedFile UndoRecord) -> IntMap Int
ownersOf blocks past kept =
  IntMap.fromList
    [ (placeKey place, height)
    | height <- [0 .. blockCount blocks - 1],
      let (_, undoFile, hasUndo) = placeFilesAt blocks height,
      hasUndo && (height >= past.settled || IntMap.notMember undoFile kept),
      Just place <- [snd (placesAt blocks height)]
    ]

-- | What the walk of a file gave, or the remembered walk gives of it.
data Walked record = Walked
  { -- | the settled blocks whose block or undo record is at its place in
    -- the file, by height
    found :: !IntSet,
    -- | the other records, in the order of the file
    kept :: ![record],
    -- | where its next record starts
    end :: !Int
  }

-- | Of the undo records of a file: the settled blocks whose place they
-- are at, and the others, which no settled block has. The owners are
-- those of 'ownersOf'.
sortUndo :: Blocks -> IntMap Int -> [UndoRecord] -> (IntSet, [UndoRecord])
sortUndo blocks owners walked =
  ( IntSet.fromList [height | record <- walked, Just height <- [ownedBy record], snd (placesAt blocks height) == Just record.place],
    [record | record <- walked, isNothing (ownedBy record)]
  )
  where
    ownedBy record = IntMap.lookup (placeKey record.place) owners

-- | Of the blocks of a file: the settled blocks at their place, and the
-- others, which the table of blocks does not hold.
sortBlocks :: Blocks -> [BlockRecord] -> (IntSet, [BlockRecord])
sortBlocks blocks walked =
  ( IntSet.fromList [fromIntegral height | (record, Just height) <- settled, fst (placesAt blocks (fromIntegral height)) == record.place],
    [record | (record, Nothing) <- settled]
  )
  where
    settled = [(record, heightOfHash blocks (hashOf record)) | record <- walked]

-- | The files of a kind, by number: those that the start walked, and the
-- others from the remembered walk, sorted as the start sorts a walk.
-- Evaluated whole with the map: the records kept hold nothing of the
-- sorting.
joinWalks :: (NFData record) => ([record] -> (IntSet, [record])) -> IntMap (RememberedFile record) -> [(Int, (IntSet, [record]), Int)] -> IntMap (Walked record)
joinWalks sortRecords kept walks =
  IntMap.union
    (IntMap.fromList [(number, Walked {found, kept = force records, end}) | (number, (found, records), end) <- walks])
    (IntMap.map (\file -> let (found, records) = sortRecords file.records in Walked {found, kept = force records, end = file.end}) kept)

-- | What a remembered walk vouches for: the settled blocks below a height
-- whose block file, or undo file, kept its stamp, by the number of the
-- file.
data Vouched = Vouched
  { below :: !Int,
    blockFiles :: !(VU.Vector Bool),
    undoFiles :: !(VU.Vector Bool)
  }

-- | The first settled block, from the lowest, that is not where the table
-- of blocks says, with its place or the place of its undo record: neither
-- vouched for, nor found by the start at that place. Each block of the
-- table is looked at, from the numbers of its files only when a
-- remembered walk vouches for it: 0.01 s on mainnet.
firstMoved :: Blocks -> Vouched -> IntSet -> IntSet -> Maybe (BlockHeight, Place)
firstMoved blocks vouched blocksFound undoFound = go 0
  where
    go height
      | height >= blockCount blocks = Nothing
      | not blockThere = Just (fromIntegral height, block)
      | not undoThere = Just (fromIntegral height, maybe block id undo)
      | otherwise = go (height + 1)
      where
        (blockFile, undoFile, hasUndo) = placeFilesAt blocks height
        old = height < vouched.below
        blockThere = (old && vouchedFor vouched.blockFiles blockFile) || IntSet.member height blocksFound
        undoThere = not hasUndo || (old && vouchedFor vouched.undoFiles undoFile) || IntSet.member height undoFound
        (block, undo) = placesAt blocks height
    vouchedFor files number = maybe False id (files VU.!? number)

-- | The watch of the first walk: the blocks of every file that the table
-- does not hold, in the order of the files, the undo records that no
-- settled block has, and the undo records that fit each block. These
-- are the ones of the remembered walk for a block whose block file and
-- undo file kept their stamps, as the walk paired every record of these
-- files; the checksums of the others are computed.
firstWatch :: BlocksFolder -> Remembered -> IntSet -> IntMap (Walked BlockRecord) -> IntMap (Walked UndoRecord) -> ExceptT WatchFailure IO Watch
firstWatch folder past unchanged blockFiles undoFiles = do
  let seen = Map.fromList [(hashOf record, seenOf record) | record <- reverse (concatMap (\file -> file.kept) (IntMap.elems blockFiles)), Right _ <- [headerOf record]]
      records = [record | file <- IntMap.elems undoFiles, record <- file.kept]
      held = Set.fromList [record.place | record <- records]
      -- The blocks whose pairings the remembered walk has, with these
      reused = Map.fromList [(block.hash, places) | block <- Map.elems seen, IntSet.member block.place.file unchanged, Just places <- [Map.lookup block.place past.pairings]]
      fresh = Map.withoutKeys seen (Map.keysSet reused)
      index = blocksByFile fresh
  paired <- pairRecords folder [(record, candidatesIn index record) | record <- records]
  pure
    Watch
      { blockEnds = IntMap.map (\file -> file.end) blockFiles,
        undoEnds = IntMap.map (\file -> file.end) undoFiles,
        seen,
        undo = undoPlaces (Map.toList (Map.map (filter (`Set.member` held)) reused) <> paired),
        records = IntMap.fromListWith (<>) [(record.place.file, [record]) | record <- records]
      }

-- | What the next start may take from this one: the files whose stamp
-- vouches for their bytes, with their records, and the undo records that
-- fit the blocks of those of them whose block file and undo file are
-- both there. The table that it checked is the table of the start.
rememberWalk :: NodeKey -> Blocks -> Remembered -> Watch -> IntMap FileStamp -> IntMap FileStamp -> IntMap (Walked BlockRecord) -> IntMap (Walked UndoRecord) -> Remembered
rememberWalk node blocks past watch blockStamps undoStamps blockFiles undoFiles =
  Remembered
    { node,
      settled = blockCount blocks,
      -- The digest that made the remembered walk usable, when the table
      -- did not grow since
      digest = if past.settled == blockCount blocks && past.settled > 0 then past.digest else maybe mempty id (placesDigest blocks (blockCount blocks)),
      blockFiles = IntMap.intersectionWith remembered blockStamps blockFiles,
      undoFiles = IntMap.intersectionWith remembered undoStamps undoFiles,
      pairings =
        Map.fromList
          [ (block.place, Map.findWithDefault [] block.hash watch.undo)
          | block <- Map.elems watch.seen,
            IntMap.member block.place.file blockStamps,
            IntMap.member block.place.file undoStamps
          ]
    }
  where
    remembered stamp file = RememberedFile {stamp, end = file.end, records = file.kept}

-- | A walk again of the files where the node writes: see the head of the
-- module. The table of blocks gives the settled blocks, which are not
-- kept when a file holds one again.
updateWatch :: BlocksFolder -> Blocks -> Watch -> IO (Either WatchFailure Watch)
updateWatch folder blocks watch = runExceptT $ do
  blockFiles <- lift (fileNumbers folder BlockFile)
  undoFiles <- lift (fileNumbers folder UndoFile)
  let lastOf ends = maybe 0 fst (IntMap.lookupMax ends)
      waiting = IntSet.fromList [block.place.file | block <- Map.elems watch.seen, Map.notMember block.hash watch.undo]
      fromEnd ends number = (number, IntMap.findWithDefault 0 number ends)
      undoWanted = [number | number <- undoFiles, number >= lastOf watch.undoEnds || IntSet.member number waiting]
  undoWalks <- walkFiles 2 folder UndoFile (undoWalk folder) undoEnd id (map (fromEnd watch.undoEnds) undoWanted)
  blockWalks <- walkFiles 2 folder BlockFile (blockWalk folder) blockEnd id (map (fromEnd watch.blockEnds) [number | number <- blockFiles, number >= lastOf watch.blockEnds])
  let fresh = [record | (_, walked, _) <- blockWalks, record <- walked, isNothing (heightOfHash blocks (hashOf record)), Map.notMember (hashOf record) watch.seen]
      moved = Watch
        { blockEnds = IntMap.union (IntMap.fromList [(number, end) | (number, _, end) <- blockWalks]) watch.blockEnds,
          undoEnds = IntMap.union (IntMap.fromList [(number, end) | (number, _, end) <- undoWalks]) watch.undoEnds,
          seen = watch.seen,
          undo = watch.undo,
          records = watch.records
        }
  addRecords folder fresh (concat [walked | (_, walked, _) <- undoWalks]) moved

-- | The watch without the blocks that the settled files now hold, after a
-- fold, and without their undo records. It is evaluated whole: a part
-- left for later would hold the table of blocks of the index before.
settleWatch :: Blocks -> Watch -> Watch
settleWatch blocks watch =
  Watch
    { blockEnds = watch.blockEnds,
      undoEnds = watch.undoEnds,
      seen = Map.withoutKeys watch.seen settled,
      undo = Map.withoutKeys watch.undo settled,
      records = IntMap.map (force . filter (\record -> Set.notMember record.place settledUndo)) watch.records
    }
  where
    settled = Set.fromList [hash | hash <- Map.keys watch.seen, isJust (heightOfHash blocks hash)]
    settledUndo = Set.fromList [place | hash <- Set.toList settled, Just height <- [heightOfHash blocks hash], Just entry <- [blockAt blocks height], Just place <- [entry.undo]]

-- | The watch with new blocks and new undo records: each new record is
-- tried on every block of its file with one transaction more than its
-- entries, and each new block on every record before of its file. The
-- places that fit a block are kept in the order of their file.
addRecords :: BlocksFolder -> [BlockRecord] -> [UndoRecord] -> Watch -> ExceptT WatchFailure IO Watch
addRecords folder fresh new watch = do
  let newBlocks = Map.fromList [(hashOf record, seenOf record) | record <- reverse fresh, Right _ <- [headerOf record]]
      allBlocks = Map.union watch.seen newBlocks
      everyBlock = blocksByFile allBlocks
      newOnes = blocksByFile newBlocks
      trials = [(record, candidatesIn everyBlock record) | record <- new] <> [(record, candidatesIn newOnes record) | record <- concat (IntMap.elems watch.records)]
  paired <- pairRecords folder trials
  pure
    Watch
      { blockEnds = watch.blockEnds,
        undoEnds = watch.undoEnds,
        seen = allBlocks,
        undo = Map.unionWith (\before more -> sortOn (\place -> place.offset) (nubOrd (before <> more))) watch.undo (undoPlaces paired),
        records = IntMap.unionWith (<>) watch.records (IntMap.fromListWith (<>) [(record.place.file, [record]) | record <- new])
      }

-- | The blocks by the number of their file and the count of their
-- transactions: an undo record can fit only those of the file of its
-- number with one transaction more than its entries ('candidatesIn').
blocksByFile :: Map BlockHash Seen -> Map (Int, Int) [Seen]
blocksByFile blocks = Map.fromListWith (<>) [((block.place.file, block.txCount), [block]) | block <- Map.elems blocks]

-- | The blocks that an undo record can fit.
candidatesIn :: Map (Int, Int) [Seen] -> UndoRecord -> [Seen]
candidatesIn byFile record = Map.findWithDefault [] (record.place.file, record.txCount + 1) byFile

-- | Each block that an undo record fits, by its checksum, with the place
-- of the record: each record that has a candidate is read once.
pairRecords :: BlocksFolder -> [(UndoRecord, [Seen])] -> ExceptT WatchFailure IO [(BlockHash, [Place])]
pairRecords folder trials =
  fmap concat . forM [trial | trial@(_, blocks) <- trials, not (null blocks)] $ \(record, blocks) -> do
    bytes <- ExceptT (first (NodeUnreadable . show) <$> tryIO (readUndo folder record.place))
    pure [(block.hash, [record.place]) | block <- blocks, isRight (checkUndo block.header.prev bytes)]

-- | The undo places of each block that has some, in the order of their
-- file, once each.
undoPlaces :: [(BlockHash, [Place])] -> Map BlockHash [Place]
undoPlaces paired = Map.map (sortOn (\place -> place.offset) . nubOrd) (Map.filter (not . null) (Map.fromListWith (<>) paired))

-- | A block of a walk, as the watch keeps it. Only records whose header
-- decodes are kept.
seenOf :: BlockRecord -> Seen
seenOf record = case headerOf record of
  Right header -> Seen {hash = hashOf record, header, place = record.place, txCount = record.txCount}
  -- Never: only records whose header decodes are kept
  Left _ -> error "a block header that does not decode"

-- | The header of a block of a walk.
headerOf :: BlockRecord -> Either String BlockHeader
headerOf record = decode record.header

-- | The hash of a block of a walk, from its header, with the kernel.
hashOf :: BlockRecord -> BlockHash
hashOf record = either (error . ("the hash of a block does not decode: " <>)) id (decode (doubleSha256 record.header))

-- | A key of 64 bits for a place in the node's files: its file and its
-- offset. A file of the node has less than 2^40 bytes.
placeKey :: Place -> Int
placeKey place = place.file `shiftL` 40 .|. place.offset

-- | Where the next record of a block file starts, after a walk from an
-- offset.
blockEnd :: Int -> Walk [BlockRecord] -> Int
blockEnd from walk = endOf from walk (\record -> record.place.offset + record.place.size)

-- | Where the next record of an undo file starts, after a walk from an
-- offset: its checksum follows each record.
undoEnd :: Int -> Walk [UndoRecord] -> Int
undoEnd from walk = endOf from walk (\record -> record.place.offset + record.place.size + checksumSize)

-- | Where a walk from an offset ended: at the bytes that are not a
-- record, or after its last record.
endOf :: Int -> Walk [a] -> (a -> Int) -> Int
endOf from walk after = case walk.end of
  Reserved at -> at
  NotARecord at -> at
  FileEnd -> foldl' (\_ record -> after record) from walk.records

-- | The walks of files from offsets, several at once: the records of each
-- file, and where its next record starts. A file whose walk meets a
-- record that passes its end, which the node may be writing, is walked
-- again up to that record.
walkFiles ::
  (NFData kept) =>
  Int ->
  BlocksFolder ->
  Kind ->
  -- | the walk of a file by its number, from an offset
  (Int -> Int -> File IO -> IO (Either FileError (Walk [record]))) ->
  -- | where the next record starts after a walk from an offset
  (Int -> Walk [record] -> Int) ->
  -- | what to keep of the records of a file, which is evaluated before
  -- the walk of the next file, so that a walk of every file of a node
  -- does not hold them all
  ([record] -> kept) ->
  -- | the files, by number, each with the offset to walk from
  [(Int, Int)] ->
  ExceptT WatchFailure IO [(Int, kept, Int)]
walkFiles readers folder kind walk endAfter keep files = ExceptT (sequence <$> pooled readers files walkOne)
  where
    walkOne (number, from) = do
      walked <- tryIO (withNodeFile folder kind number (walkFrom number from))
      pure (either (Left . NodeUnreadable . show) id walked)
    walkFrom number from file = do
      size <- file.size
      if size < from
        then pure (Left (FileShrank (fileName kind number)))
        else
          walk number from file >>= \case
            Right done -> kept number done.records (endAfter from done)
            Left (TruncatedRecord _ at) ->
              walk number from (upTo at file) >>= \case
                Right done -> kept number done.records (endAfter from done)
                Left _ -> kept number [] from
    kept number records end = do
      what <- evaluate (force (keep records))
      pure (Right (number, what, end))
    -- The file as if it ended at an offset
    upTo end file = File {size = min end <$> file.size, range = \offset count -> file.range offset (max 0 (min count (end - offset)))}

-- | An action, or the error of the system that it threw.
tryIO :: IO a -> IO (Either IOException a)
tryIO = try

-- | The walk of a block file from an offset, which keeps the records in a
-- list.
blockWalk :: BlocksFolder -> Int -> Int -> File IO -> IO (Either FileError (Walk [BlockRecord]))
blockWalk folder = blockRecordsFrom id folder.network folder.key

-- | The walk of an undo file from an offset, which keeps the records in a
-- list.
undoWalk :: BlocksFolder -> Int -> Int -> File IO -> IO (Either FileError (Walk [UndoRecord]))
undoWalk folder = undoRecordsFrom id folder.network folder.key
