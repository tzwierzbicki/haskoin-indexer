{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Build.AddressesFiles
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The files that step 4 of the first build writes, and the marker that
-- says that they are complete.
--
-- == The files
--
-- > INDEX/addresses            the address records, sorted ("Haskoin.Indexer.Files.Address.Record")
-- > INDEX/addresses.keys       its table of first keys ("Haskoin.Indexer.Files.Sorted")
-- > BUILD/addresses/complete   the marker
--
-- The step writes no temporary file: a bucket is sorted and encoded in
-- memory ("Haskoin.Indexer.Build.Addresses"). The folder of the build
-- is for the marker, apart from the files of step 2, which a new run of
-- step 2 deletes.
--
-- == The marker
--
-- The t'AddressesMarker' is written last, when both files are complete
-- and on the drive. It names the tip of the chain that the step read,
-- and holds the sums that a reader of the file checks it with: the
-- count of the addresses, of their transactions and of their unspent
-- outputs, what they received and what they hold.
--
-- This module is pure, but for the read of the marker.
-- "Haskoin.Indexer.Build.Addresses" writes the files.
module Haskoin.Indexer.Build.AddressesFiles
  ( -- * Where the files are
    addressesFolder,
    addressesFile,
    addressKeysFile,
    addressesMarkerFile,

    -- * The marker
    AddressesMarker (..),
    encodeAddressesMarker,
    decodeAddressesMarker,
    readAddressesMarker,
  )
where

import Control.Monad (unless)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Serialize (Get, get, getByteString, getWord32le, getWord64le, isEmpty, put, putByteString, putWord32le, putWord64le, runGet, runPut)
import Data.Word (Word64)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Build.Drive (readDecoded)
import Haskoin.Indexer.Build.ScanFiles (ScanFolders (..))
import System.FilePath ((</>))

-- | The folder of step 4 in the build folder: @addresses@. Nothing else
-- writes there.
addressesFolder :: ScanFolders -> FilePath
addressesFolder folders = folders.build </> "addresses"

-- | The base address file of the index.
addressesFile :: ScanFolders -> FilePath
addressesFile folders = folders.index </> "addresses"

-- | The table of first keys of the base address file.
addressKeysFile :: ScanFolders -> FilePath
addressKeysFile folders = folders.index </> "addresses.keys"

-- | The marker of a complete step 4.
addressesMarkerFile :: ScanFolders -> FilePath
addressesMarkerFile folders = addressesFolder folders </> "complete"

-- | What a complete step 4 says of its files.
data AddressesMarker = AddressesMarker
  { -- | the height of the tip of the chain that the step read
    tipHeight :: !BlockHeight,
    -- | the hash of that block: the marker of step 2 names the same
    tipHash :: !BlockHash,
    -- | the address keys of the chain: the records of the file
    addresses :: !Int,
    -- | the bytes of the file
    bytes :: !Int,
    -- | the bytes of the table of first keys
    keysBytes :: !Int,
    -- | The transactions of all the histories. A transaction counts
    -- once for each address that it pays or spends from.
    transactions :: !Int,
    -- | the unspent outputs of all the records
    unspent :: !Int,
    -- | the sum of what the addresses received, in satoshis
    received :: !Word64,
    -- | the sum of the balances of the addresses, in satoshis
    balance :: !Word64,
    -- | The outputs that no input spends and that are not unspent: those
    -- of a transaction whose id a later transaction has too
    -- ("Haskoin.Indexer.Build.Replaced"). The outputs with an address
    -- key and those without one are counted.
    replaced :: !Int
  }
  deriving (Eq, Show)

-- | The first bytes of a marker: what the file is, and the version of
-- its layout.
magic :: ByteString
magic = "haskoin-indexer addresses 1\n"

-- | The bytes of a marker: the name and the version of the file, as a
-- line of text, then each field in its order. The height is 4 bytes and
-- every other number 8, least significant byte first, and the hash is
-- its 32 bytes.
encodeAddressesMarker :: AddressesMarker -> ByteString
encodeAddressesMarker marker = runPut $ do
  putByteString magic
  putWord32le marker.tipHeight
  put marker.tipHash
  mapM_ (putWord64le . fromIntegral) [marker.addresses, marker.bytes, marker.keysBytes, marker.transactions, marker.unspent]
  mapM_ putWord64le [marker.received, marker.balance]
  putWord64le (fromIntegral marker.replaced)

-- | The marker from the bytes of its file, or why they are not one:
-- bytes of another layout, bytes that are cut, or bytes after the end.
decodeAddressesMarker :: ByteString -> Either String AddressesMarker
decodeAddressesMarker = runGet $ do
  start <- getByteString (BS.length magic)
  unless (start == magic) $ fail "not a marker of step 4 of this version"
  tipHeight <- getWord32le
  tipHash <- get
  addresses <- count
  bytes <- count
  keysBytes <- count
  transactions <- count
  unspent <- count
  received <- getWord64le
  balance <- getWord64le
  replaced <- count
  end <- isEmpty
  unless end $ fail "bytes follow the marker"
  pure AddressesMarker {tipHeight, tipHash, addresses, bytes, keysBytes, transactions, unspent, received, balance, replaced}
  where
    count :: Get Int
    count = fromIntegral <$> getWord64le

-- | The marker of step 4 in the build folder: 'Nothing' when there is
-- none, or when its file does not decode, which a marker of another
-- version of the indexer does not.
readAddressesMarker :: ScanFolders -> IO (Maybe AddressesMarker)
readAddressesMarker folders = readDecoded decodeAddressesMarker (addressesMarkerFile folders)
