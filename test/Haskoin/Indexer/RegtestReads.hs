{-# LANGUAGE OverloadedRecordDot #-}

-- | The regtest data of "Haskoin.Indexer.RegtestData" as the readers of
-- the indexer read it: the key of @xor.dat@, the walks of the block and
-- undo files, the survey of a folder and the blocks of each file of the
-- main chain. Also the places of @files.json@, in the types of the
-- readers.
--
-- The functions that take a t'Fixture' or a network read the data of
-- Bitcoin Cash Node as well; the others read the data of Bitcoin Core.
--
-- Unlike "Haskoin.Indexer.RegtestData", this module runs the code under
-- test. It is here so that the specs read the files in one way, and do
-- not each have their own copy of a walk. A spec of a later step, such as
-- the map of the chain, takes its input from here. A spec of a reader runs
-- the reader through here too, and compares what it gives with
-- "Haskoin.Indexer.RegtestData", which does not stand on the reader.
module Haskoin.Indexer.RegtestReads
  ( -- * The block and undo files
    loadKey,
    loadKeyFrom,
    walkBlockBytes,
    walkBlockBytesAs,
    walkBlockFile,
    walkBlockFileFrom,
    loadBlockRecords,
    loadBlockRecordsFrom,
    walkUndoBytes,
    walkUndoBytesAs,
    walkUndoFile,
    walkUndoFileFrom,

    -- * The folder
    surveyOf,
    surveyAs,
    chainOf,
    chainAs,
    filesOf,

    -- * The places of @files.json@
    loadPlacedBlocks,
    loadPlacedBlocksFrom,
    loadPlacedUndo,
    loadPlacedUndoFrom,
  )
where

import Data.ByteString (ByteString)
import Data.Functor.Identity (Identity (..))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Haskoin.Block.Common (BlockHash)
import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Indexer.Node.BlockFiles (BlockRecord, FileError, Place (..), Walk (..), XorKey, blockRecords, bytesFile, xorKey)
import Haskoin.Indexer.Node.BlocksFolder (Survey (..), openBlocksFolder, surveyFolder)
import Haskoin.Indexer.Node.ChainMap (ChainMap, bestChain)
import Haskoin.Indexer.Node.UndoFiles (UndoRecord, undoRecords)
import Haskoin.Indexer.RegtestData
import Haskoin.Indexer.Scan.Plan (FileBlocks, filesOfChain)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Network.Data (Network)

-- | The key of the regtest node, as the readers take it from the 8 bytes
-- of @xor.dat@.
loadKey :: IO XorKey
loadKey = loadKeyFrom bitcoinRegtest

-- | The key of the node of a fixture: of 8 zero bytes for Bitcoin Cash
-- Node, which has no @xor.dat@.
loadKeyFrom :: Fixture -> IO XorKey
loadKeyFrom fixture = either fail pure . xorKey =<< loadXorKeyFrom fixture

-- | The walk of these masked bytes as the regtest block file with this
-- number: a test changes the bytes of a file and walks them here.
walkBlockBytes :: XorKey -> Int -> ByteString -> Either FileError (Walk [BlockRecord])
walkBlockBytes = walkBlockBytesAs btcRegTest

-- | The walk of these bytes as the block file with this number of a node
-- of a network.
walkBlockBytesAs :: Network -> XorKey -> Int -> ByteString -> Either FileError (Walk [BlockRecord])
walkBlockBytesAs network fileKey number = runIdentity . blockRecords id network fileKey number . bytesFile

-- | The walk of the regtest block file with this number, 0 to 4.
walkBlockFile :: Int -> IO (Either FileError (Walk [BlockRecord]))
walkBlockFile = walkBlockFileFrom bitcoinRegtest

-- | The walk of a block file of a fixture, as a file of its network.
walkBlockFileFrom :: Fixture -> Int -> IO (Either FileError (Walk [BlockRecord]))
walkBlockFileFrom fixture number = walkBlockBytesAs fixture.network <$> loadKeyFrom fixture <*> pure number <*> loadBlockFileFrom fixture number

-- | The blocks of the regtest block file with this number, 0 to 4, as its
-- walk gives them. A walk that fails stops the test.
loadBlockRecords :: Int -> IO [BlockRecord]
loadBlockRecords = loadBlockRecordsFrom bitcoinRegtest

-- | The blocks of a block file of a fixture, as its walk gives them. A
-- walk that fails stops the test.
loadBlockRecordsFrom :: Fixture -> Int -> IO [BlockRecord]
loadBlockRecordsFrom fixture number = either (fail . show) (pure . (.records)) =<< walkBlockFileFrom fixture number

-- | The walk of these masked bytes as the regtest undo file with this
-- number: a test changes the bytes of a file and walks them here.
walkUndoBytes :: XorKey -> Int -> ByteString -> Either FileError (Walk [UndoRecord])
walkUndoBytes = walkUndoBytesAs btcRegTest

-- | The walk of these bytes as the undo file with this number of a node
-- of a network.
walkUndoBytesAs :: Network -> XorKey -> Int -> ByteString -> Either FileError (Walk [UndoRecord])
walkUndoBytesAs network fileKey number = runIdentity . undoRecords id network fileKey number . bytesFile

-- | The walk of the regtest undo file with this number, 0 to 4.
walkUndoFile :: Int -> IO (Either FileError (Walk [UndoRecord]))
walkUndoFile = walkUndoFileFrom bitcoinRegtest

-- | The walk of an undo file of a fixture, as a file of its network.
walkUndoFileFrom :: Fixture -> Int -> IO (Either FileError (Walk [UndoRecord]))
walkUndoFileFrom fixture number = walkUndoBytesAs fixture.network <$> loadKeyFrom fixture <*> pure number <*> loadUndoFileFrom fixture number

-- | The survey of a folder of the regtest network, such as 'blocksFolder'
-- or a copy that a test changed, four files at a time. A folder that the
-- survey refuses stops the test.
surveyOf :: FilePath -> IO Survey
surveyOf = surveyAs btcRegTest

-- | The survey of a folder as the folder of a node of a network, four
-- files at a time. A folder that the survey refuses stops the test.
surveyAs :: Network -> FilePath -> IO Survey
surveyAs network path = either (fail . show) pure =<< surveyFolder 4 =<< openBlocksFolder network path

-- | The map of the main chain of a folder of the regtest network.
chainOf :: FilePath -> IO ChainMap
chainOf = chainAs btcRegTest

-- | The map of the main chain of a folder of a node of a network.
chainAs :: Network -> FilePath -> IO ChainMap
chainAs network path = do
  survey <- surveyAs network path
  pure (bestChain survey.tree survey.pairing)

-- | The blocks of the main chain of a folder of the regtest network, by
-- file, as a scan takes them.
filesOf :: FilePath -> IO [FileBlocks]
filesOf path = filesOfChain <$> chainOf path

-- | The place of each of the 250 blocks, by its hash, from @files.json@.
loadPlacedBlocks :: IO (Map BlockHash Place)
loadPlacedBlocks = loadPlacedBlocksFrom bitcoinRegtest

-- | The place of each block of the files of a fixture, by its hash, from
-- its @files.json@.
loadPlacedBlocksFrom :: Fixture -> IO (Map BlockHash Place)
loadPlacedBlocksFrom fixture = do
  files <- loadFilesFrom fixture
  pure (Map.fromList [(blockHash b.hash, Place number b.offset b.size) | (number, file) <- zip [0 ..] files.blockFiles, b <- file.blocks])

-- | The place of the undo data of each of the 246 blocks that have some,
-- by the hash of the block, from @files.json@.
loadPlacedUndo :: IO (Map BlockHash Place)
loadPlacedUndo = loadPlacedUndoFrom bitcoinRegtest

-- | The place of the undo data of each block of the files of a fixture
-- that has some, by the hash of the block, from its @files.json@.
loadPlacedUndoFrom :: Fixture -> IO (Map BlockHash Place)
loadPlacedUndoFrom fixture = do
  files <- loadFilesFrom fixture
  pure (Map.fromList [(blockHash r.block, Place number r.offset r.size) | (number, file) <- zip [0 ..] files.undoFiles, r <- file.records])
