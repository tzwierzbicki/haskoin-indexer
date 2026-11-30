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
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.IntSet qualified as IntSet
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Containers.ListUtils (nubOrd)
import Data.Either (isRight)
import Data.List (sortOn)
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Vector.Unboxed qualified as VU
import Data.Set qualified as Set
import Data.Serialize (decode)
import Haskoin.Block.Common (BlockHash, BlockHeader (..), BlockHeight)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), Blocks, blockAt, blockCount, heightOfHash)
import Haskoin.Indexer.Kernel.Sha256 (doubleSha256)
import Haskoin.Indexer.Node.BlockFiles (BlockRecord (..), End (..), File (..), FileError (..), Place (..), Walk (..), blockRecordsFrom)
import Haskoin.Indexer.Node.BlocksFolder (BlocksFolder (..), Kind (..), fileName, fileNumbers, pooled, readUndo, withNodeFile)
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

-- | The first walk of every file: see the head of the module. The table
-- of blocks gives the settled blocks, which are checked and not kept.
startWatch :: Int -> BlocksFolder -> Blocks -> IO (Either WatchFailure Watch)
startWatch readers folder blocks = runExceptT $ do
  -- The place of each settled block and of its undo record, by height,
  -- each record of the table decoded once; an undo place of no byte for
  -- the first block, which has none
  let (blockPlaces, undoPlaces) = VU.unzip (VU.generate (blockCount blocks) placesAt)
      placesAt height = maybe (nowhere, nowhere) (\entry -> (entry.block, fromMaybe nowhere entry.undo)) (blockAt blocks (fromIntegral height))
      nowhere = Place {file = 0, offset = 0, size = 0}
      -- The settled block of each undo place
      owners = IntMap.fromList [(placeKey place, height) | (height, place) <- zip [0 ..] (VU.toList undoPlaces), place.size > 0]
      ownedBy record = IntMap.lookup (placeKey record.place) owners
      -- Of the undo records of a file: the settled blocks whose place
      -- they are at, and the others
      sortUndo walked = (IntSet.fromList [height | record <- walked, Just height <- [ownedBy record], undoPlaces VU.! height == record.place], [record | record <- walked, isNothing (ownedBy record)])
      -- Of the blocks of a file: the settled blocks at their place, and
      -- the others
      sortBlocks walked =
        let settled = [(record, heightOfHash blocks (hashOf record)) | record <- walked]
         in ( IntSet.fromList [fromIntegral height | (record, Just height) <- settled, blockPlaces VU.! fromIntegral height == record.place],
              [record | (record, Nothing) <- settled]
            )
  undoWalks <- walkFiles readers folder UndoFile (undoWalk folder) undoEnd sortUndo . map (,0) =<< lift (fileNumbers folder UndoFile)
  blockWalks <- walkFiles readers folder BlockFile (blockWalk folder) blockEnd sortBlocks . map (,0) =<< lift (fileNumbers folder BlockFile)
  let placed = IntSet.unions [found | (_, (found, _), _) <- blockWalks]
      undoPlaced = IntSet.unions [found | (_, (found, _), _) <- undoWalks]
      moved =
        [(height, blockPlaces VU.! height) | height <- heights, not (IntSet.member height placed)]
          <> [(height, place) | height <- heights, let place = undoPlaces VU.! height, place.size > 0, not (IntSet.member height undoPlaced)]
  case moved of
    (height, place) : _ -> throwE (SettledMoved (fromIntegral height) place)
    [] -> pure ()
  let started =
        Watch
          { blockEnds = IntMap.fromList [(number, end) | (number, _, end) <- blockWalks],
            undoEnds = IntMap.fromList [(number, end) | (number, _, end) <- undoWalks],
            seen = Map.empty,
            undo = Map.empty,
            records = IntMap.empty
          }
  addRecords folder (concat [fresh | (_, (_, fresh), _) <- blockWalks]) (concat [fresh | (_, (_, fresh), _) <- undoWalks]) started
  where
    heights = [0 .. blockCount blocks - 1]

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
      byFile blocks = Map.fromListWith (<>) [((block.place.file, block.txCount), [block]) | block <- Map.elems blocks]
      candidates blocks record = Map.findWithDefault [] (record.place.file, record.txCount + 1) (byFile blocks)
      trials = [(record, candidates allBlocks record) | record <- new] <> [(record, candidates newBlocks record) | record <- concat (IntMap.elems watch.records)]
  paired <- forM [trial | trial@(_, blocks) <- trials, not (null blocks)] $ \(record, blocks) -> do
    bytes <- ExceptT (first (NodeUnreadable . show) <$> tryIO (readUndo folder record.place))
    pure [(block.hash, [record.place]) | block <- blocks, isRight (checkUndo block.header.prev bytes)]
  pure
    Watch
      { blockEnds = watch.blockEnds,
        undoEnds = watch.undoEnds,
        seen = allBlocks,
        undo = Map.map (sortOn (\place -> place.offset) . nubOrd) (Map.unionWith (<>) watch.undo (Map.fromListWith (<>) (concat paired))),
        records = IntMap.unionWith (<>) watch.records (IntMap.fromListWith (<>) [(record.place.file, [record]) | record <- new])
      }
  where
    seenOf record = case headerOf record of
      Right header -> Seen {hash = hashOf record, header, place = record.place, txCount = record.txCount}
      -- Never: only records whose header decodes are kept
      Left _ -> error "a block header that does not decode"
    headerOf record = decode record.header :: Either String BlockHeader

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
