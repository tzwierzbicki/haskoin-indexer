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
-- > INDEX/addresses              the address records, sorted ("Haskoin.Indexer.Files.Address.Record")
-- > INDEX/addresses.keys         its table of first keys ("Sediment.Run")
-- > BUILD/address-file/complete  the marker
--
-- The folder is not named @addresses@, as the file of the index is: the
-- build folder can be the folder of the index.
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
-- outputs, what they received and what they hold. It also holds the
-- checksums of both files, which the build writes into the manifest once
-- every step is complete.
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

import Data.ByteString (ByteString)
import Data.Bytewise (Get, get, getLE, put, putLE)
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Build.Marker (markerBytes, markerFields)
import Haskoin.Indexer.Build.ScanFiles (ScanFolders (..), readDecodedOrRedo)
import Sediment.Checksum (Checksum (..))
import System.FilePath ((</>))

-- | The folder of step 4 in the build folder: @address-file@. Nothing
-- else writes there.
addressesFolder :: ScanFolders -> FilePath
addressesFolder folders = folders.build </> "address-file"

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
    replaced :: !Int,
    -- | the checksum of the file
    checksum :: !Checksum,
    -- | the checksum of the table of first keys
    keysChecksum :: !Checksum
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
encodeAddressesMarker marker = markerBytes magic $ do
  putLE @Word32 marker.tipHeight
  put marker.tipHash
  mapM_
    (putLE @Word64 . fromIntegral)
    [marker.addresses, marker.bytes, marker.keysBytes, marker.transactions, marker.unspent]
  mapM_ (putLE @Word64) [marker.received, marker.balance]
  putLE @Word64 (fromIntegral marker.replaced)
  mapM_ (\(Checksum word) -> putLE word) [marker.checksum, marker.keysChecksum]

-- | The marker from the bytes of its file, or why they are not one:
-- bytes of another layout, bytes that are cut, or bytes after the end.
decodeAddressesMarker :: ByteString -> Either String AddressesMarker
decodeAddressesMarker = markerFields magic "step 4" $ do
  tipHeight <- getLE @Word32
  tipHash <- get
  addresses <- count
  bytes <- count
  keysBytes <- count
  transactions <- count
  unspent <- count
  received <- getLE @Word64
  balance <- getLE @Word64
  replaced <- count
  checksum <- Checksum <$> getLE
  keysChecksum <- Checksum <$> getLE
  pure AddressesMarker {tipHeight, tipHash, addresses, bytes, keysBytes, transactions, unspent, received, balance, replaced, checksum, keysChecksum}
  where
    count :: Get Int
    count = fromIntegral <$> getLE @Word64

-- | The marker of step 4 in the build folder: 'Nothing' when there is
-- none, or when its file does not decode, as a marker of another
-- version of the indexer does not: the step then runs again, and a line
-- on the standard error names the file and why.
readAddressesMarker :: ScanFolders -> IO (Maybe AddressesMarker)
readAddressesMarker folders = readDecodedOrRedo decodeAddressesMarker (addressesMarkerFile folders)
