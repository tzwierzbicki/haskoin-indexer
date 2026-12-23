{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Build.TxidsFiles
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The files that step 5 of the first build writes, and the marker that
-- says that the step is complete.
--
-- == The files
--
-- Step 5 reads @txids.dat@ of step 2 and writes two files of the index,
-- at their final place, and its marker in the folder @id-file@ of the
-- build folder:
--
-- > INDEX/txids                the records, sorted ("Haskoin.Indexer.Files.Txids")
-- > INDEX/txids.keys           its table of first keys ("Sediment.Run")
-- > BUILD/id-file/same-starts  the transactions that share the start of their id
-- > BUILD/id-file/complete     the marker
--
-- The folder is not named @txids@, as the file of the index is: the
-- build folder can be the folder of the index.
--
-- The step writes no temporary file for its own work: its buckets are in
-- memory only ("Haskoin.Indexer.Build.TxidsPlan"). The folder of the
-- build is apart from the files of step 2, which a new run of step 2
-- deletes.
--
-- == The transactions that share the start of their id
--
-- The step sorts the first 8 bytes of every id of the chain, so it is
-- the one place of the build where two transactions with the same 8
-- bytes are side by side, whatever their blocks. It notes them in
-- @same-starts@, group by group, for step 4: two transactions with the
-- same whole id are among them, and the outputs of the earlier one are
-- not unspent ("Haskoin.Indexer.Build.Replaced"). The whole ids are
-- not in the files of the build: step 4 reads them in the node's files,
-- for the transactions of this file only. Mainnet has two groups, of
-- two coinbase transactions each.
--
-- == The marker
--
-- The t'TxidsMarker' is written last, when the three files are complete
-- and on the drive. It names the chain by the tip of the marker of step 2 that
-- the step read, and holds the counts that a reader of the files checks
-- them with, and the checksums of the two files of the index, which the
-- build writes into the manifest once every step is complete.
--
-- This module is pure, but for the reads of the marker and of the
-- groups. "Haskoin.Indexer.Build.Txids" writes the files.
module Haskoin.Indexer.Build.TxidsFiles
  ( -- * Where the files are
    txidsFolder,
    txidsFile,
    txidKeysFile,
    txidsMarkerFile,

    -- * The transactions that share the start of their id
    sameStartsFile,
    encodeSameStarts,
    decodeSameStarts,
    readSameStarts,

    -- * The marker
    TxidsMarker (..),
    encodeTxidsMarker,
    decodeTxidsMarker,
    readTxidsMarker,
  )
where

import Control.Exception (IOException, try)
import Control.Monad (replicateM, unless, when)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Bytewise (Get, get, getByteString, getLE, put, putByteString, putLE, remaining, runGet, runPut)
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Build.Marker (markerBytes, markerFields)
import Haskoin.Indexer.Build.ScanFiles (ScanFolders (..), readDecodedOrRedo)
import Sediment.Checksum (Checksum (..))
import System.FilePath ((</>))

-- | The folder of step 5 in the build folder: @id-file@. Nothing else
-- writes there.
txidsFolder :: ScanFolders -> FilePath
txidsFolder folders = folders.build </> "id-file"

-- | The file of transaction ids of the index.
txidsFile :: ScanFolders -> FilePath
txidsFile folders = folders.index </> "txids"

-- | The table of first keys of the file of transaction ids.
txidKeysFile :: ScanFolders -> FilePath
txidKeysFile folders = folders.index </> "txids.keys"

-- | The marker of a complete step 5.
txidsMarkerFile :: ScanFolders -> FilePath
txidsMarkerFile folders = txidsFolder folders </> "complete"

-- | The transactions that share the first 8 bytes of their id, for step
-- 4.
sameStartsFile :: ScanFolders -> FilePath
sameStartsFile folders = txidsFolder folders </> "same-starts"

-- | The first bytes of the file of the transactions that share the
-- start of their id.
sameStartsMagic :: ByteString
sameStartsMagic = "haskoin-indexer same starts 1\n"

-- | The bytes of the file of the transactions that share the start of
-- their id, from the numbers of each group: the name and the version of
-- the file, as a line of text, then for each group the count of its
-- numbers and each number, 4 bytes each, least significant byte first.
encodeSameStarts :: [[Word32]] -> ByteString
encodeSameStarts groups = runPut $ do
  putByteString sameStartsMagic
  mapM_ (\group -> putLE @Word32 (fromIntegral (length group)) >> mapM_ (putLE @Word32) group) groups

-- | The groups from the bytes of their file, or why the bytes are not
-- such a file: bytes of another layout, a group of fewer than two
-- transactions, and bytes that are cut.
decodeSameStarts :: ByteString -> Either String [[Word32]]
decodeSameStarts = runGet $ do
  start <- getByteString (BS.length sameStartsMagic)
  unless (start == sameStartsMagic) $ fail "not a file of the transactions that share the start of their id, of this version"
  groups
  where
    groups :: Get [[Word32]]
    groups = ((== 0) <$> remaining) >>= \end -> if end then pure [] else (:) <$> group <*> groups
    group = do
      count <- fromIntegral <$> getLE @Word32
      left <- remaining
      when (count < 2 || 4 * count > left) $ fail "a group of transactions that share the start of their id is not whole"
      replicateM count (getLE @Word32)

-- | The groups of the build folder, or why their file cannot be read.
-- A complete step 5 always leaves the file.
readSameStarts :: ScanFolders -> IO (Either String [[Word32]])
readSameStarts folders = do
  bytes <- try (BS.readFile (sameStartsFile folders)) :: IO (Either IOException ByteString)
  pure (first show bytes >>= decodeSameStarts)

-- | What a complete step 5 says of its files.
data TxidsMarker = TxidsMarker
  { -- | the height of the tip in the marker of step 2 that the step read
    tipHeight :: !BlockHeight,
    -- | The hash of that block: the chain that the files describe.
    tipHash :: !BlockHash,
    -- | the transactions of the chain: the records of the file, 12 bytes
    -- each
    transactions :: !Int,
    -- | the buckets that the records were sorted in, which the table of
    -- first keys depends on: each bucket starts a block
    buckets :: !Int,
    -- | the bytes of the table of first keys
    keysBytes :: !Int,
    -- | the transactions that share the first 8 bytes of their id with
    -- another one: the numbers of the file @same-starts@
    sameStarts :: !Int,
    -- | the checksum of the file of transaction ids
    checksum :: !Checksum,
    -- | the checksum of its table of first keys
    keysChecksum :: !Checksum
  }
  deriving (Eq, Show)

-- | The first bytes of a marker: what the file is, and the version of
-- its layout.
magic :: ByteString
magic = "haskoin-indexer txids 2\n"

-- | The bytes of a marker: the name and the version of the file, as a
-- line of text, then each field in its order. The height is 4 bytes and
-- a count or a checksum 8, least significant byte first, and the hash is
-- its 32 bytes.
encodeTxidsMarker :: TxidsMarker -> ByteString
encodeTxidsMarker marker = markerBytes magic $ do
  putLE @Word32 marker.tipHeight
  put marker.tipHash
  mapM_ (putLE @Word64 . fromIntegral) [marker.transactions, marker.buckets, marker.keysBytes, marker.sameStarts]
  mapM_ (\(Checksum word) -> putLE word) [marker.checksum, marker.keysChecksum]

-- | The marker from the bytes of its file, or why they are not one:
-- bytes of another layout, bytes that are cut, or bytes after the end.
decodeTxidsMarker :: ByteString -> Either String TxidsMarker
decodeTxidsMarker = markerFields magic "step 5" $ do
  tipHeight <- getLE @Word32
  tipHash <- get
  transactions <- count
  buckets <- count
  keysBytes <- count
  sameStarts <- count
  checksum <- Checksum <$> getLE
  keysChecksum <- Checksum <$> getLE
  pure TxidsMarker {tipHeight, tipHash, transactions, buckets, keysBytes, sameStarts, checksum, keysChecksum}
  where
    count :: Get Int
    count = fromIntegral <$> getLE @Word64

-- | The marker of step 5 in the build folder: 'Nothing' when there is
-- none, or when its file does not decode, as a marker of another
-- version of the indexer does not: the step then runs again, and a line
-- on the standard error names the file and why.
readTxidsMarker :: ScanFolders -> IO (Maybe TxidsMarker)
readTxidsMarker folders = readDecodedOrRedo decodeTxidsMarker (txidsMarkerFile folders)
