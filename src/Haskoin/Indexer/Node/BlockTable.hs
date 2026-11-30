{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Node.BlockTable
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The block records of many block files in three arrays, and the rows of
-- such a table grouped by a number.
--
-- == The problem
--
-- A mainnet node has a million blocks, and the map of the chain must hold
-- what the walks found for each of them: 80 bytes of header, a place and a
-- count. As a list of t'BlockRecord', each block is six values on the heap
-- with a buffer of its own, about 200 bytes that the garbage collector
-- copies at each major collection, and the program needs twice that
-- memory or more. Measured on a mainnet node of 913,000 blocks: 1.0 GB
-- after the walks, of which half was lost between the small buffers.
--
-- == The design
--
-- A t'BlockTable' holds the same records in columns: one array of places,
-- one of counts, and the headers one after the other in one string of
-- bytes. A block is a /row/, a number from 0. The table takes 112 bytes a
-- row, in three objects that the collector never copies, whatever the
-- count of blocks. A t'BlockRecord' is built again from its row when
-- someone asks for it ('recordAt').
--
-- The walk of a block file packs its records with 'blockTable', a
-- thousand at a time, and the tables of all the files are joined with
-- 'mconcat'. So no list of all the blocks of a node ever exists, nor of
-- all the blocks of a file.
--
-- t'Groups' is the companion of a table: the rows that share a number,
-- such as the file of their block, also in two arrays.
--
-- Everything here is pure.
module Haskoin.Indexer.Node.BlockTable
  ( -- * The table
    BlockTable,
    blockTable,
    rowCount,
    recordAt,
    placeAt,
    txCountAt,
    headerAt,
    inFileOrder,

    -- * Rows by a number
    Groups,
    groupRows,
    rowsOf,
    groupedRows,
  )
where

import Control.Monad (when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.List (sortOn)
import Data.Vector.Unboxed qualified as VU
import Data.Vector.Unboxed.Mutable qualified as VUM
import Haskoin.Indexer.Node.BlockFiles (BlockRecord (..), Place (..), headerSize)

-- | Block records in columns. Row N of each column is record N.
data BlockTable = BlockTable
  { places :: !(VU.Vector Place),
    txCounts :: !(VU.Vector Int),
    -- | the headers one after the other, 80 bytes each
    headers :: !ByteString
  }
  deriving (Eq, Show)

-- | One table after the other. Each '<>' copies both tables: join many
-- tables with 'mconcat', which copies each of them once.
instance Semigroup BlockTable where
  a <> b = mconcat [a, b]

instance Monoid BlockTable where
  mempty = BlockTable VU.empty VU.empty BS.empty
  mconcat tables =
    BlockTable
      { places = VU.concat (map (.places) tables),
        txCounts = VU.concat (map (.txCounts) tables),
        headers = BS.concat (map (.headers) tables)
      }

-- | The table of these records, in their order. A record whose header has
-- not 80 bytes is no block, and is left out: a walk gives none.
blockTable :: [BlockRecord] -> BlockTable
blockTable records =
  BlockTable
    { places = VU.fromList (map (.place) blocks),
      txCounts = VU.fromList (map (.txCount) blocks),
      headers = BS.concat (map (.header) blocks)
    }
  where
    blocks = filter ((== headerSize) . BS.length . (.header)) records

-- | The count of records in a table. Its rows are 0 to this count less
-- one.
rowCount :: BlockTable -> Int
rowCount table = VU.length table.places

-- | The record of a row, with a header in memory of its own.
recordAt :: BlockTable -> Int -> BlockRecord
recordAt table row =
  BlockRecord {place = placeAt table row, header = BS.copy (headerAt table row), txCount = txCountAt table row}

-- | Where the block of a row is in the block files.
placeAt :: BlockTable -> Int -> Place
placeAt table row = table.places VU.! row

-- | The count of the transactions of the block of a row, the coinbase
-- included.
txCountAt :: BlockTable -> Int -> Int
txCountAt table row = table.txCounts VU.! row

-- | The 80 bytes of the header of a row. They are a slice of the table,
-- and keep all of it alive: copy them before they are kept without it.
headerAt :: BlockTable -> Int -> ByteString
headerAt table row = BS.take headerSize (BS.drop (headerSize * row) table.headers)

-- | The same records, by place: the order of the files, then the order in
-- each file. The walks of the files give them so, one file after the
-- other, and the table is then returned as it is.
inFileOrder :: BlockTable -> BlockTable
inFileOrder table
  | VU.and (VU.zipWith (<=) table.places (VU.drop 1 table.places)) = table
  | otherwise = blockTable (sortOn (.place) (map (recordAt table) [0 .. rowCount table - 1]))

-- | Rows by a number that each row has, its /key/: the rows of each block
-- file, or the blocks of each height. Two arrays hold all the groups: the
-- rows, by key, and where the rows of each key start.
data Groups = Groups
  { -- | Where the rows of each key start in 'rows', and after the last
    -- key, where they end: one more number than there are keys.
    starts :: !(VU.Vector Int),
    -- | the rows that have a key, by key, and rising for one key
    rows :: !(VU.Vector Int)
  }
  deriving (Eq, Show)

-- | Groups rows 0, 1, 2 and so on by the key of each, which this vector
-- gives. A row with a key below 0 is in no group.
--
-- This is a counting sort: it counts the rows of each key, which gives
-- where each group starts, then puts each row at the next free place of
-- its group. It takes one array as long as the largest key, so the keys
-- must be small numbers.
groupRows :: VU.Vector Int -> Groups
groupRows keys = Groups {starts, rows}
  where
    grouped = VU.filter (>= 0) keys
    keyCount = if VU.null grouped then 0 else VU.maximum grouped + 1
    sizes = VU.accumulate (+) (VU.replicate keyCount 0) (VU.map (,1) grouped)
    starts = VU.scanl' (+) 0 sizes
    rows = VU.create $ do
      -- Where the next row of each key goes
      free <- VU.thaw (VU.take keyCount starts)
      placed <- VUM.new (VU.length grouped)
      VU.iforM_ keys $ \row key -> when (key >= 0) $ do
        at <- VUM.read free key
        VUM.write placed at row
        VUM.write free key (at + 1)
      pure placed

-- | The rows of a key, rising. None for a key that no row has.
rowsOf :: Groups -> Int -> VU.Vector Int
rowsOf groups key
  | key < 0 || key + 1 >= VU.length groups.starts = VU.empty
  | otherwise = VU.slice start (groups.starts VU.! (key + 1) - start) groups.rows
  where
    start = groups.starts VU.! key

-- | Every row that is in a group, by key, and rising for one key.
groupedRows :: Groups -> VU.Vector Int
groupedRows groups = groups.rows
