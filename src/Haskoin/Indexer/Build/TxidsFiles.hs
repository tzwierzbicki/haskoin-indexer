{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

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
-- at their final place, and its marker in the folder @txids@ of the
-- build folder:
--
-- > INDEX/txids            the records, sorted ("Haskoin.Indexer.Files.Txids")
-- > INDEX/txids.keys       its table of first keys ("Haskoin.Indexer.Files.Sorted")
-- > BUILD/txids/complete   the marker
--
-- The step writes no temporary file: its buckets are in memory only
-- ("Haskoin.Indexer.Build.TxidsPlan"). The folder of the build is for
-- the marker, apart from the files of step 2, which a new run of step 2
-- deletes.
--
-- == The marker
--
-- The t'TxidsMarker' is written last, when both files are complete and on
-- the drive. It names the chain by the tip of the marker of step 2 that
-- the step read, and holds the counts that a reader of the files checks
-- them with.
--
-- This module is pure, but for the read of the marker.
-- "Haskoin.Indexer.Build.Txids" writes the files.
module Haskoin.Indexer.Build.TxidsFiles
  ( -- * Where the files are
    txidsFolder,
    txidsFile,
    txidKeysFile,
    txidsMarkerFile,

    -- * The marker
    TxidsMarker (..),
    encodeTxidsMarker,
    decodeTxidsMarker,
    readTxidsMarker,
  )
where

import Control.Exception (IOException, try)
import Control.Monad (unless)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Serialize (Get, get, getByteString, getWord32le, getWord64le, isEmpty, put, putByteString, putWord32le, putWord64le, runGet, runPut)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Build.ScanFiles (ScanFolders (..))
import System.FilePath ((</>))

-- | The folder of step 5 in the build folder: @txids@. Nothing else
-- writes there.
txidsFolder :: ScanFolders -> FilePath
txidsFolder folders = folders.build </> "txids"

-- | The file of transaction ids of the index.
txidsFile :: ScanFolders -> FilePath
txidsFile folders = folders.index </> "txids"

-- | The table of first keys of the file of transaction ids.
txidKeysFile :: ScanFolders -> FilePath
txidKeysFile folders = folders.index </> "txids.keys"

-- | The marker of a complete step 5.
txidsMarkerFile :: ScanFolders -> FilePath
txidsMarkerFile folders = txidsFolder folders </> "complete"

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
    keysBytes :: !Int
  }
  deriving (Eq, Show)

-- | The first bytes of a marker: what the file is, and the version of
-- its layout.
magic :: ByteString
magic = "haskoin-indexer txids 1\n"

-- | The bytes of a marker: the name and the version of the file, as a
-- line of text, then each field in its order. The height is 4 bytes and
-- a count 8, least significant byte first, and the hash is its 32 bytes.
encodeTxidsMarker :: TxidsMarker -> ByteString
encodeTxidsMarker marker = runPut $ do
  putByteString magic
  putWord32le marker.tipHeight
  put marker.tipHash
  mapM_ (putWord64le . fromIntegral) [marker.transactions, marker.buckets, marker.keysBytes]

-- | The marker from the bytes of its file, or why they are not one:
-- bytes of another layout, bytes that are cut, or bytes after the end.
decodeTxidsMarker :: ByteString -> Either String TxidsMarker
decodeTxidsMarker = runGet $ do
  start <- getByteString (BS.length magic)
  unless (start == magic) $ fail "not a marker of step 5 of this version"
  tipHeight <- getWord32le
  tipHash <- get
  transactions <- count
  buckets <- count
  keysBytes <- count
  end <- isEmpty
  unless end $ fail "bytes follow the marker"
  pure TxidsMarker {tipHeight, tipHash, transactions, buckets, keysBytes}
  where
    count :: Get Int
    count = fromIntegral <$> getWord64le

-- | The marker of step 5 in the build folder: 'Nothing' when there is
-- none, or when its file does not decode, which a marker of another
-- version of the indexer does not.
readTxidsMarker :: ScanFolders -> IO (Maybe TxidsMarker)
readTxidsMarker folders = do
  bytes <- try (BS.readFile (txidsMarkerFile folders)) :: IO (Either IOException ByteString)
  pure (either (const Nothing) (either (const Nothing) Just . decodeTxidsMarker) bytes)
