{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The reader of block files against the files of the regtest node, and
-- against what the node says of them in @files.json@, @chain.json@ and
-- @stale.json@.
module Haskoin.Indexer.Node.BlockFilesSpec (spec) where

import Control.Monad (forM, forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Functor.Identity (Identity (..))
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromJust)
import Data.Serialize.Get (runGet)
import Data.Text (Text)
import Foreign.Ptr (plusPtr)
import Haskoin.Indexer.Node.BlockFiles
import Haskoin.Indexer.RegtestData
import Haskoin.Network.Constants (btc, btcRegTest)
import Haskoin.Util (decodeHex, encodeHex)
import Test.Hspec

spec :: Spec
spec = do
  describe "xorKey" $ do
    it "takes the 8 bytes of xor.dat" $ do
      bytes <- loadXorKey
      encodeHex bytes `shouldBe` "856c628b99cedb2e"
      xorKey bytes `shouldSatisfy` (/= Right noXorKey)
    it "takes the 8 bytes that files.json has" $ do
      files <- loadFiles
      bytes <- loadXorKey
      encodeHex bytes `shouldBe` files.xorKey
    it "refuses a key of 7 bytes" $
      xorKey (BS.replicate 7 1) `shouldBe` Left "the key of xor.dat has 7 bytes, not 8"

  describe "unmask" $ do
    it "masks byte N of a file with byte N modulo 8 of the key" $
      -- Bytes 6, 7 and 8 of the file take bytes 6, 7 and 0 of the key
      encodeHex (unmask (key "0102030405060708") 6 (hex "000000")) `shouldBe` "070801"
    it "gives the bytes of the file back when it is done twice" $
      encodeHex (unmask (key "0102030405060708") 3 (unmask (key "0102030405060708") 3 (hex "cafe00babe")))
        `shouldBe` "cafe00babe"
    it "changes nothing with the key of a node that has no xor.dat" $
      encodeHex (unmask noXorKey 5 (hex "0011223344556677889900")) `shouldBe` "0011223344556677889900"
    it "shows the magic bytes of regtest at the start of blk00000.dat" $ do
      masked <- loadBlockFile 0
      regtestKey <- loadKey
      encodeHex (unmask regtestKey 0 (BS.take 4 masked)) `shouldBe` "fabfb5da"
    it "shows the reserved zero bytes of blk00004.dat as the key repeated" $ do
      masked <- loadBlockFile 4
      regtestKey <- loadKey
      -- 3426 modulo 8 is 2: the key 856c628b99cedb2e from its byte 2
      encodeHex (unmask regtestKey 3426 (BS.take 10 (BS.drop 3426 masked))) `shouldBe` "628b99cedb2e856c628b"

  describe "blockRecords" $ do
    it "finds the 132, 1, 21, 83 and 13 blocks of the five block files" $ do
      walks <- forM [0 .. 4] walkBlockFile
      map (fmap (length . (.records))) walks `shouldBe` map Right [132, 1, 21, 83, 13]
    it "gives each block the offset and the size that files.json has, in the order of the file" $ do
      files <- loadFiles
      forM_ (zip [0 ..] files.blockFiles) $ \(number, file) -> do
        Right walk <- walkBlockFile number
        map (.place) walk.records `shouldBe` [Place number b.offset b.size | b <- file.blocks]
    it "gives the first block of regtest at offset 8, with 285 bytes, its header and its one transaction" $ do
      Right walk <- walkBlockFile 0
      take 1 walk.records
        `shouldBe` [ BlockRecord
                       { place = Place 0 8 285,
                         header = hex "0100000000000000000000000000000000000000000000000000000000000000000000003ba3edfd7a7b12b27ac72c3e67768f617fc81bc3888a51323a9fb8aa4b1e5e4adae5494dffff7f2002000000",
                         txCount = 1
                       }
                   ]
    it "gives each block the header and the count of transactions that the node gives" $ do
      files <- loadFiles
      described <- (<>) <$> loadChain <*> loadStale
      let byHash = Map.fromList [(b.hash, (b.header, b.txCount)) | b <- described]
      forM_ (zip [0 ..] files.blockFiles) $ \(number, file) -> do
        Right walk <- walkBlockFile number
        [(encodeHex r.header, r.txCount) | r <- walk.records]
          `shouldBe` [byHash Map.! b.hash | b <- file.blocks]
    it "reads the count of 256 transactions of block 131, which takes 3 bytes" $ do
      Right walk <- walkBlockFile 1
      map (.txCount) walk.records `shouldBe` [256]
    it "ends with the file when the file ends with its last block" $ do
      Right walk <- walkBlockFile 0
      walk.end `shouldBe` FileEnd
    it "ends at the zero bytes that the node reserved in blk00004.dat, at offset 3426" $ do
      Right walk <- walkBlockFile 4
      walk.end `shouldBe` Reserved 3426
    it "ends at bytes that are neither a block nor zeros, and keeps the blocks before them" $ do
      masked <- loadBlockFile 1
      regtestKey <- loadKey
      -- blk00001.dat has one block and 49,358 bytes
      Right walk <- pure (walkBytes regtestKey 1 (masked <> "leftover bytes"))
      (length walk.records, walk.end) `shouldBe` (1, NotARecord 49358)
    it "finds no block in the file of another network" $ do
      masked <- loadBlockFile 1
      regtestKey <- loadKey
      runIdentity (blockRecords id btc regtestKey 1 (bytesFile masked)) `shouldBe` Right (Walk [] (NotARecord 0))
    it "finds no block in an empty file" $
      walkBytes noXorKey 7 "" `shouldBe` Right (Walk [] FileEnd)
    it "refuses a file that ends one byte before the end of its last block" $ do
      masked <- loadBlockFile 0
      regtestKey <- loadKey
      -- The last block of blk00000.dat is at offset 54523: its record
      -- starts 8 bytes before
      walkBytes regtestKey 0 (BS.dropEnd 1 masked) `shouldBe` Left (TruncatedRecord 0 54515)
    it "refuses a file that ends inside the header of its last block" $ do
      masked <- loadBlockFile 0
      regtestKey <- loadKey
      walkBytes regtestKey 0 (BS.take (54515 + 40) masked) `shouldBe` Left (TruncatedRecord 0 54515)
    it "gives each block a header in memory of its own, outside the bytes of the file, so that a kept block keeps no file" $ do
      -- With the key of zeros, nothing copies the bytes on their way
      unmasked <- loadUnmaskedBlockFile 2
      Right walk <- pure (walkBytes noXorKey 2 unmasked)
      inFile <- unsafeUseAsCStringLen unmasked $ \(start, size) ->
        forM walk.records $ \record ->
          unsafeUseAsCStringLen record.header $ \(header, _) -> pure (header >= start && header < start `plusPtr` size)
      inFile `shouldBe` replicate 21 False
    it "gives every record of a file in its order, whether they are fewer, as many or more than the 1,024 that it packs at a time" $ do
      -- The first block of regtest, 2,500 times: 8 bytes of frame and 285
      -- of block, so record k is at offset 8 + 293 × k
      record <- BS.take 293 <$> loadUnmaskedBlockFile 0
      forM_ [1023, 1024, 1025, 2500] $ \count -> do
        Right walk <- pure (walkBytes noXorKey 0 (BS.concat (replicate count record)))
        (map (.place) walk.records, walk.end) `shouldBe` ([Place 0 (8 + 293 * k) 285 | k <- [0 .. count - 1]], FileEnd)
    it "reads at most 97 bytes for each block, and not the file" $ do
      masked <- loadBlockFile 2
      regtestKey <- loadKey
      asked <- newIORef (0 :: Int)
      let counted = (bytesFile masked) {range = \offset count -> modifyIORef' asked (+ count) >> pure (BS.take count (BS.drop offset masked))}
      Right walk <- blockRecords id btcRegTest regtestKey 2 counted
      length walk.records `shouldBe` 21
      -- 21 blocks and the look after the last one: 22 × 97 = 2134, of the
      -- 65,451 bytes of the file
      readIORef asked `shouldReturn` 2134

  describe "compactSize" $ do
    it "reads one byte below 253" $
      runGet compactSize (hex "fc") `shouldBe` Right 252
    it "reads fd0001 as 256" $
      runGet compactSize (hex "fd0001") `shouldBe` Right 256
    it "reads fe00000100 as 65,536" $
      runGet compactSize (hex "fe00000100") `shouldBe` Right 65536
    it "refuses 252 written in 3 bytes, which is not its shortest form" $
      runGet compactSize (hex "fdfc00") `shouldSatisfy` isFailure
    it "refuses a count above the 33,554,432 of Bitcoin Core" $
      -- 33,554,433 is 0x02000001
      runGet compactSize (hex "fe01000002") `shouldSatisfy` isFailure
  where
    isFailure = either (const True) (const False)

-- | Bytes from their hex.
hex :: Text -> ByteString
hex = fromJust . decodeHex

-- | A key from its hex.
key :: Text -> XorKey
key = either error id . xorKey . hex

-- | The key of the regtest node.
loadKey :: IO XorKey
loadKey = either fail pure . xorKey =<< loadXorKey

-- | The blocks of masked bytes, as a regtest block file with this number.
walkBytes :: XorKey -> Int -> ByteString -> Either FileError (Walk [BlockRecord])
walkBytes fileKey number = runIdentity . blockRecords id btcRegTest fileKey number . bytesFile

-- | The blocks of the regtest block file with this number.
walkBlockFile :: Int -> IO (Either FileError (Walk [BlockRecord]))
walkBlockFile number = walkBytes <$> loadKey <*> pure number <*> loadBlockFile number
