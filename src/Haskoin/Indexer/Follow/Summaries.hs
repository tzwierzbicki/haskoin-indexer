{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Follow.Summaries
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The summaries of the blocks of the tip layer
-- ("Haskoin.Indexer.Scan.Summary"), kept in files of the folder of the
-- follower ("Haskoin.Indexer.Follow.Remembered"), so that a start reads
-- them and does not make them again.
--
-- == The problem
--
-- The tip layer lives in memory, so a start made the summary of each of
-- its 100 to 243 blocks again: about 50 ms each on mainnet, 5 to 12 s in
-- all, with the reads of the blocks and of their undo data.
--
-- == The design
--
-- The follower writes the summary of each block that it summarises, when
-- it summarises it, in a file of its own named after the hash of the
-- block: one write of about 0.8 MB a block, and nothing to rewrite when
-- a block comes or goes. A fold deletes the files of the blocks that it
-- settled, a call the files of the blocks that left the chain
-- ('removeSummaries'), and a start the files of the blocks that are not
-- in its tip layer, which a stop may have left ('keepSummaries').
--
-- A summary is a pure function of the bytes of its block, of the bytes of
-- each undo record that fits it ('Haskoin.Indexer.Layers.summarise'
-- tries each, in their order, and keeps the one that holds the spent
-- outputs), of the network, of the count of undo entries of a group of
-- the index, and of the numbers of the chain below it:
-- the number of its first transaction and of its first output, the work
-- of its chain, and the numbers of the outputs that it spends. The hash
-- of the block names the chain below it, and so all these numbers; the
-- place of the block holds the bytes that this hash names, as the
-- follower checks when it walks; and the node writes its undo files again
-- only at a @-reindex@, with the undo data of the blocks of its chain,
-- the same bytes for the same block, and the follower refuses it unless
-- every settled record is where it was. So a file holds its summary
-- with its key, a t'SummaryKey': the hash of the block, its place, the
-- places of the undo records that fit it, in their order, and the count
-- of undo entries of a group. A summary is read only for a block of the
-- chain whose key is that one, and the follower checks that its numbers
-- follow those of the block below it.
--
-- A file that is missing, cut short, changed, or of another key, is the
-- same as no file: the block is summarised again, and its file written
-- again. A write that fails is not told: the next start summarises the
-- block.
module Haskoin.Indexer.Follow.Summaries
  ( SummaryKey (..),
    summaryPath,
    encodeSummary,
    decodeSummary,
    readSummary,
    writeSummary,
    removeSummaries,
    keepSummaries,
  )
where

import Control.Exception (IOException, try)
import Control.Monad (forM_, replicateM, unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Bytewise (Get, decode, encode, getByteString, getLE, putByteString, putLE, remaining, runGet, runPut)
import Data.List (isSuffixOf)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Vector.Storable qualified as VS
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHash, blockHashToHex)
import Haskoin.Indexer.Files.Address.Build (fundingSize)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), decodeEntry, encodeEntry, entrySize)
import Haskoin.Indexer.Files.Txids (txidSize)
import Haskoin.Indexer.Follow.Remembered (followerFolder, getPlace, putPlace, readChecked, writeChecked)
import Haskoin.Indexer.Node.BlockFiles (Place)
import Haskoin.Indexer.Scan.BuildRecord (TxPlace, UndoGroup, WholeId, groupCount, wholeIdSize)
import Haskoin.Indexer.Scan.Summary (Summary (..), spenderSize, spentSize, storedBytes, storedRecords)
import System.Directory (listDirectory, removeFile)
import System.FilePath ((</>))

-- | What a summary is a pure function of, beside the numbers of the chain
-- below its block: see the head of the module.
data SummaryKey = SummaryKey
  { hash :: !BlockHash,
    -- | where the block is in the node's files
    block :: !Place,
    -- | the places of the undo records whose checksum fits the block, in
    -- the order in which the summary tried them
    undo :: ![Place],
    -- | the count of undo entries of a group of the index, which cuts the
    -- undo entries of the block into groups
    groupSize :: !Int
  }
  deriving (Eq, Show)

-- | The file of the summary of a block, in the folder of an index: the
-- hash of the block, as the node prints it, and @.summary@.
summaryPath :: FilePath -> BlockHash -> FilePath
summaryPath index hash = followerFolder index </> summaryName hash

-- | The name of the file of the summary of a block.
summaryName :: BlockHash -> FilePath
summaryName hash = T.unpack (blockHashToHex hash) <> summaryExtension

-- | The end of the name of a file of a summary.
summaryExtension :: String
summaryExtension = ".summary"

-- | The summary of a block, from its file in the folder of an index, when
-- the file holds it with this key and is right: see the head of the
-- module.
readSummary :: FilePath -> SummaryKey -> IO (Maybe Summary)
readSummary index key = (>>= stored) <$> readChecked (summaryPath index key.hash)
  where
    stored bytes = case decodeSummary bytes of
      Right (held, summary) | held == key -> Just summary
      _ -> Nothing

-- | Writes the summary of a block into its file, in the folder of an
-- index: see 'Haskoin.Indexer.Follow.Remembered.writeChecked'. A summary
-- whose entry does not encode is not written.
writeSummary :: FilePath -> SummaryKey -> Summary -> IO ()
writeSummary index key summary = forM_ (encodeSummary key summary) (writeChecked (summaryPath index key.hash))

-- | Deletes the files of the summaries of these blocks, in the folder of
-- an index. A file that cannot be deleted stays: it is not read for
-- another block.
removeSummaries :: FilePath -> [BlockHash] -> IO ()
removeSummaries index = mapM_ (removeQuietly . summaryPath index)

-- | Deletes the files of the summaries of the blocks other than these, in
-- the folder of an index, and the files that a write left unfinished.
keepSummaries :: FilePath -> [BlockHash] -> IO ()
keepSummaries index hashes = do
  names <- either (\(_ :: IOException) -> []) id <$> try (listDirectory folder)
  mapM_ (removeQuietly . (folder </>)) (filter unwanted names)
  where
    folder = followerFolder index
    kept = Set.fromList (map summaryName hashes)
    unwanted name = ".new" `isSuffixOf` name || (summaryExtension `isSuffixOf` name && Set.notMember name kept)

-- | Deletes a file, or leaves it when the system refuses.
removeQuietly :: FilePath -> IO ()
removeQuietly path = either (\(_ :: IOException) -> ()) id <$> try (removeFile path)

-- | The first 8 bytes of the file of a summary: its format and its
-- version. A change of what a summary holds changes the version when the
-- bytes alone do not show it. Version 2, of 2026-12-24, has in the entry
-- of the block what its coinbase pays, where version 1 had zeros of the
-- work: read as version 2, it would give a block, and the fold that
-- settles it, a coinbase that pays nothing.
summaryMagic :: ByteString
summaryMagic = "HIXSUMM2"

-- | The bytes of the summary of a block with its key, without the
-- checksum that the file adds; 'Nothing' when its entry does not encode.
-- Every number has its least significant byte first:
--
-- * the 8 bytes @HIXSUMM2@;
-- * the key: the hash of the block, 32 bytes, its place, then the count
--   of its undo places, 4 bytes, and these places, then the count of
--   undo entries of a group, 4 bytes. A place is its file, 4 bytes, its
--   offset and its size, 8 each;
-- * the entry of the block, as the table of blocks holds it, 180 bytes;
-- * the places of its transactions, their whole ids, its groups of undo
--   entries, the records of the ids of its transactions, the outputs
--   that it spends with their spenders, its outputs that have an
--   address, and the outputs with an address that it spends: each a
--   count of bytes, 8 bytes, then the records, as the tip layer keeps
--   them.
encodeSummary :: SummaryKey -> Summary -> Maybe ByteString
encodeSummary key summary = either (const Nothing) (Just . bytes) (encodeEntry summary.entry)
  where
    bytes entry = runPut $ do
      putByteString summaryMagic
      putByteString (encode key.hash)
      putPlace key.block
      putLE @Word32 (fromIntegral (length key.undo))
      mapM_ putPlace key.undo
      putLE @Word32 (fromIntegral key.groupSize)
      putByteString entry
      mapM_ putPart [storedBytes summary.places, storedBytes summary.wholeIds, storedBytes summary.undoGroups, summary.txids, summary.spenders, summary.fundings, summary.spent]
    putPart part = putLE @Word64 (fromIntegral (BS.length part)) >> putByteString part

-- | The key and the summary of a block from the bytes of its file,
-- without the checksum: what 'encodeSummary' writes, and nothing after
-- it. Records of a wrong size are refused, and so are places, whole ids
-- and records of ids that are not one for each transaction of the block,
-- groups of undo entries that are not those of its transactions, and
-- spenders that are not one for each input but the one of the coinbase.
-- So a summary that a version before 2026-12-05 wrote, with spender
-- records of 12 bytes and no input in them, is refused, and its block
-- summarised again: only a block with no input but the one of its
-- coinbase has as many bytes of spenders in both, none, and the same
-- summary.
decodeSummary :: ByteString -> Either String (SummaryKey, Summary)
decodeSummary = runGet $ do
  magic <- getByteString (BS.length summaryMagic)
  unless (magic == summaryMagic) (fail "not the summary of a block of this version")
  hash <- either fail pure . decode =<< getByteString 32
  block <- getPlace
  undo <- getLE @Word32 >>= \count -> replicateM (fromIntegral count) getPlace
  groupSize <- fromIntegral <$> getLE @Word32
  entry <- either fail pure . decodeEntry =<< getByteString entrySize
  placeBytes <- getPart 8
  idBytes <- getPart wholeIdSize
  groupBytes <- getPart 8
  txids <- getPart txidSize
  spenders <- getPart spenderSize
  fundings <- getPart fundingSize
  spent <- getPart spentSize
  done <- (== 0) <$> remaining
  unless done (fail "bytes after the summary of a block")
  let places = storedRecords placeBytes :: VS.Vector TxPlace
      wholeIds = storedRecords idBytes :: VS.Vector WholeId
      undoGroups = storedRecords groupBytes :: VS.Vector UndoGroup
      txCount = fromIntegral entry.txCount
  unless (VS.length places == txCount && VS.length wholeIds == txCount && BS.length txids == txCount * txidSize) (fail "the summary of a block has not one place and one id for each transaction")
  unless (VS.length undoGroups == groupCount groupSize txCount) (fail "the summary of a block has not the groups of undo entries of its transactions")
  -- The input of the coinbase spends nothing
  unless (BS.length spenders == spenderSize * (fromIntegral entry.inputCount - 1)) (fail "the summary of a block has not one spender for each input that spends")
  pure (SummaryKey {hash, block, undo, groupSize}, Summary {entry, places, wholeIds, undoGroups, txids, spenders, fundings, spent})
  where
    -- Bytes after their count, a whole number of records of a size
    getPart :: Int -> Get ByteString
    getPart size = do
      count <- getLE @Word64
      when (count `mod` fromIntegral size /= 0) (fail "a part of the summary of a block is not a whole number of records")
      getByteString (fromIntegral count)
