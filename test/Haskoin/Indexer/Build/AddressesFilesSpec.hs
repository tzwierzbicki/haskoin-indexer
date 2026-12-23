{-# LANGUAGE OverloadedStrings #-}

-- | The files of step 4 of the first build: their names, and the bytes
-- of the marker.
module Haskoin.Indexer.Build.AddressesFilesSpec (spec) where

import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Haskoin.Indexer.Build.AddressesFiles
import Haskoin.Indexer.Build.ScanFiles (ScanFolders (..))
import Haskoin.Indexer.Hex (blockHash, hex)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Sediment.Checksum (Checksum (..))
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  describe "the names of the files" $
    it "puts addresses and its table addresses.keys in the index folder, and the marker in the folder address-file of the build folder" $
      map ($ folders) [addressesFile, addressKeysFile, addressesMarkerFile]
        `shouldBe` ["/index/addresses", "/index/addresses.keys", "/build/address-file/complete"]

  describe "encodeAddressesMarker" $
    it "writes the name and the version of the file, then the tip and each number with its least significant byte first" $
      encodeAddressesMarker marker
        `shouldBe` BS.concat
          [ "haskoin-indexer addresses 1\n",
            -- The height of the tip, and its hash in the byte order of
            -- a header, which is the reverse of the hex
            hex "f0000000",
            hex "201f1e1d1c1b1a191817161514131211100f0e0d0c0b0a090807060504030201",
            -- 13 addresses, a file of 4,647 bytes and a table of 36
            hex "0d00000000000000" <> hex "2712000000000000" <> hex "2400000000000000",
            -- 795 transactions and 217 unspent outputs
            hex "1b03000000000000" <> hex "d900000000000000",
            -- 989,755,030,360 = 0xe671ff3b58 satoshis received, and
            -- 818,748,409,273 = 0xbea13545b9 held
            hex "583bff71e6000000" <> hex "b94535a1be000000",
            -- 2 outputs replaced
            hex "0200000000000000",
            -- The checksums of the file and of its table
            hex "25c9a41e0fd6b873" <> hex "6db1087fc4e3952a"
          ]

  describe "decodeAddressesMarker" $ do
    it "gives back the marker that was encoded" $
      decodeAddressesMarker (encodeAddressesMarker marker) `shouldBe` Right marker
    it "refuses a marker that is cut" $
      -- 28 + 4 + 32 + 10 × 8 = 144 bytes
      decodeAddressesMarker (BS.take 143 (encodeAddressesMarker marker)) `shouldSatisfy` isLeft
    it "refuses a marker without the checksums, of a build of before them" $
      decodeAddressesMarker (BS.take 128 (encodeAddressesMarker marker)) `shouldSatisfy` isLeft
    it "refuses bytes after the marker" $
      decodeAddressesMarker (encodeAddressesMarker marker <> "\0") `shouldSatisfy` isLeft
    it "refuses a marker of another version" $
      decodeAddressesMarker ("haskoin-indexer addresses 2\n" <> BS.drop 28 (encodeAddressesMarker marker))
        `shouldBe` Left "Failed reading: not a marker of step 4 of this version (at byte 28)"

  describe "readAddressesMarker" $ do
    it "gives nothing in a folder that has no marker" $
      withFolderOf [] $ \out ->
        readAddressesMarker (ScanFolders out out) `shouldReturn` Nothing
    it "gives nothing for a marker that does not decode" $
      withFolderOf [] $ \out -> do
        createDirectoryIfMissing True (out </> "address-file")
        BS.writeFile (out </> "address-file" </> "complete") "half a mark"
        readAddressesMarker (ScanFolders out out) `shouldReturn` Nothing
    it "gives the marker of the folder" $
      withFolderOf [] $ \out -> do
        createDirectoryIfMissing True (out </> "address-file")
        BS.writeFile (out </> "address-file" </> "complete") (encodeAddressesMarker marker)
        readAddressesMarker (ScanFolders out out) `shouldReturn` Just marker
  where
    folders = ScanFolders "/index" "/build"
    marker =
      AddressesMarker
        { tipHeight = 240,
          tipHash = blockHash "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20",
          addresses = 13,
          bytes = 4647,
          keysBytes = 36,
          transactions = 795,
          unspent = 217,
          received = 989755030360,
          balance = 818748409273,
          replaced = 2,
          checksum = Checksum 0x73b8d60f1ea4c925,
          keysChecksum = Checksum 0x2a95e3c47f08b16d
        }
