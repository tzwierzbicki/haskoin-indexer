{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The reader of undo files against the files of the regtest node, and
-- against the spent outputs that the node gives in @chain.json@ and
-- @stale.json@ (@prevout@). @files.json@ says which block each record
-- belongs to. The same for the regtest node of Bitcoin Cash Node, whose
-- undo data stores the outputs with tokens and those of a script hash of
-- 32 bytes (P2SH32) in forms of their own.
module Haskoin.Indexer.Node.UndoFilesSpec (spec) where

import Control.Monad (forM, forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Either (isLeft)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromJust, fromMaybe)
import Data.Serialize.Get (runGet)
import Data.Text (Text)
import Data.Word (Word32, Word64)
import Foreign.Ptr (plusPtr)
import Haskoin.Block.Common (BlockHash)
import Haskoin.Indexer.Hex (blockHash, hex)
import Haskoin.Indexer.Node.BlockFiles
import Haskoin.Indexer.Node.UndoFiles
import Haskoin.Indexer.RegtestData
import Haskoin.Indexer.RegtestReads
import Haskoin.Util (encodeHex)
import Test.Hspec

spec :: Spec
spec = do
  describe "undoRecords" $ do
    it "finds the 129, 1, 21, 82 and 13 records of the five undo files, 246 in all" $ do
      walks <- forM [0 .. 4] walkUndoFile
      map (fmap (length . (.records))) walks `shouldBe` map Right [129, 1, 21, 82, 13]
    it "gives each record the offset and the size that files.json has, in the order of the file" $ do
      files <- loadFiles
      forM_ (zip [0 ..] files.undoFiles) $ \(number, file) -> do
        Right walk <- walkUndoFile number
        map (.place) walk.records `shouldBe` [Place number r.offset r.size | r <- file.records]
    it "gives each record one entry for each transaction of its block but the coinbase" $ do
      files <- loadFiles
      blocks <- loadBlocksByHash
      forM_ (zip [0 ..] files.undoFiles) $ \(number, file) -> do
        Right walk <- walkUndoFile number
        map (.txCount) walk.records `shouldBe` [(blocks Map.! r.block).txCount - 1 | r <- file.records]
    it "reads the count of 255 entries of block 131, which takes 3 bytes" $ do
      Right walk <- walkUndoFile 1
      walk.records `shouldBe` [UndoRecord (Place 1 8 7649) 255]
    it "ends with the file in rev00004.dat as it is here, cut after its records" $ do
      Right walk <- walkUndoFile 4
      walk.end `shouldBe` FileEnd
    it "finds the same 13 records in rev00004.dat with the 1,048,043 zero bytes of the node put back" $ do
      masked <- loadUndoFile 4
      regtestKey <- loadKey
      Right cut <- pure (walkUndoBytes regtestKey 4 masked)
      Right whole <- pure (walkUndoBytes regtestKey 4 (masked <> BS.replicate 1048043 0))
      length whole.records `shouldBe` 13
      whole.records `shouldBe` cut.records
      -- The records of the file end at byte 533
      whole.end `shouldBe` Reserved 533
    it "refuses a file that ends one byte before the end of the checksum of its last record" $ do
      masked <- loadUndoFile 0
      regtestKey <- loadKey
      -- The last undo data of rev00000.dat is at offset 6102: its record
      -- starts 8 bytes before
      walkUndoBytes regtestKey 0 (BS.dropEnd 1 masked) `shouldBe` Left (TruncatedRecord 0 6094)
    it "refuses a file that ends after the length of its last record" $ do
      masked <- loadUndoFile 0
      regtestKey <- loadKey
      walkUndoBytes regtestKey 0 (BS.take 6102 masked) `shouldBe` Left (TruncatedRecord 0 6094)

  describe "undoRecords, on the undo file of Bitcoin Cash Node" $ do
    it "finds the 133 records of rev00000.dat at the offsets and with the sizes that files.json has" $ do
      files <- loadFilesFrom cashRegtest
      Right walk <- walkUndoFileFrom cashRegtest 0
      length walk.records `shouldBe` 133
      map (.place) walk.records `shouldBe` [Place 0 r.offset r.size | file <- files.undoFiles, r <- file.records]
    it "gives each record one entry for each transaction of its block but the coinbase" $ do
      files <- loadFilesFrom cashRegtest
      blocks <- loadBlocksByHashFrom cashRegtest
      Right walk <- walkUndoFileFrom cashRegtest 0
      map (.txCount) walk.records `shouldBe` [(blocks Map.! r.block).txCount - 1 | file <- files.undoFiles, r <- file.records]
    it "reads the count of 257 entries of block 119, which takes 3 bytes" $ do
      Right walk <- walkUndoFileFrom cashRegtest 0
      [r | r <- walk.records, r.place.offset == 6313] `shouldBe` [UndoRecord (Place 0 6313 6278) 257]
    it "ends with the file, which is cut here after its records" $ do
      Right walk <- walkUndoFileFrom cashRegtest 0
      walk.end `shouldBe` FileEnd
    it "finds the same 133 records with the 1,035,349 zero bytes of the node put back, and ends at byte 13,227" $ do
      bytes <- loadUndoFileFrom cashRegtest 0
      Right cut <- pure (walkUndoBytesAs cashRegtest.network noXorKey 0 bytes)
      Right whole <- pure (walkUndoBytesAs cashRegtest.network noXorKey 0 (bytes <> BS.replicate 1035349 0))
      whole.records `shouldBe` cut.records
      whole.end `shouldBe` Reserved 13227
    it "gives each of the 133 records the checksum that files.json has, with the hash of the block before its block" $ do
      records <- loadRecordsFrom cashRegtest
      blocks <- loadBlocksByHashFrom cashRegtest
      length records `shouldBe` 133
      forM_ records $ \(placed, stored) ->
        encodeHex (undoChecksum (parentOf blocks placed) (BS.dropEnd 32 stored)) `shouldBe` placed.checksum

  describe "decodeUndo, on the undo file of Bitcoin Cash Node" $ do
    it "gives every output that every block of the main chain and every connected stale block spends, as the node gives it, with the token prefix before the locking script" $ do
      records <- loadRecordsFrom cashRegtest
      blocks <- loadBlocksByHashFrom cashRegtest
      spentOutputs <- forM records $ \(placed, stored) -> do
        Right spent <- pure (checkUndo (parentOf blocks placed) stored >>= decodeUndo)
        spent `shouldBe` nodeSpent (blocks Map.! placed.block)
        pure (sum (map length spent))
      -- The 544 inputs of the main chain that are not of a coinbase, and
      -- the one of stale block 120, which the node connected
      sum spentOutputs `shouldBe` 544 + 1
    it "gives the minting NFT on a P2SH32 script that input 0 of tx 1 of block 118 spends as its whole script field of 69 bytes: the token prefix, then the locking script" $ do
      Right ((spent : _) : _) <- undoOfHeightFrom cashRegtest 118
      -- ef, the category of 32 bytes, the bit field 22; then OP_HASH256,
      -- a push of 32 bytes, OP_EQUAL
      spent
        `shouldBe` SpentOutput 116 False 10000 (hex "efcffce2e27909504017a6f7a8ca4e8e038d2b31c2a028358c39307b2330334ca722aa202e279821d03ae1f122ebb0372ed7fa0045efeeb446cbc12c4972f1e6fd357a9b87")
    it "gives the P2SH32 output of the coinbase of block 12 that tx 1 of block 116 spends" $ do
      Right (spent : _) <- undoOfHeightFrom cashRegtest 116
      spent `shouldBe` [SpentOutput 12 True 5000000000 (hex "aa202e279821d03ae1f122ebb0372ed7fa0045efeeb446cbc12c4972f1e6fd357a9b87")]

  describe "decodeStored, on the undo file of Bitcoin Cash Node" $ do
    it "gives a script field with tokens and a P2SH32 script as the undo data stores them: as they are, in no short form" $ do
      Right undo118 <- storedUndoOfHeightFrom cashRegtest 118
      Right undo116 <- storedUndoOfHeightFrom cashRegtest 116
      Right ((stored118 : _) : _) <- pure (decodeStored undo118)
      Right (stored116 : _) <- pure (decodeStored undo116)
      (stored118, stored116)
        `shouldBe` ( StoredOutput 116 False 10000 (WholeScript (hex "efcffce2e27909504017a6f7a8ca4e8e038d2b31c2a028358c39307b2330334ca722aa202e279821d03ae1f122ebb0372ed7fa0045efeeb446cbc12c4972f1e6fd357a9b87")),
                     [StoredOutput 12 True 5000000000 (WholeScript (hex "aa202e279821d03ae1f122ebb0372ed7fa0045efeeb446cbc12c4972f1e6fd357a9b87"))]
                   )

  describe "undoChecksum" $ do
    it "gives the undo data of block 1, the byte 00, the checksum that files.json has" $
      encodeHex (undoChecksum (blockHash "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206") (hex "00"))
        `shouldBe` "2228d16e17f5c12fb0d6e40fedd17f7ca18001331156329d084b8ee4e86c5806"
    it "gives each of the 246 records the checksum that files.json has, with the hash of the block before its block" $ do
      records <- loadRecords
      blocks <- loadBlocksByHash
      length records `shouldBe` 246
      forM_ records $ \(placed, stored) ->
        encodeHex (undoChecksum (parentOf blocks placed) (BS.dropEnd 32 stored)) `shouldBe` placed.checksum
    it "gives the checksum that follows the undo data in the file" $ do
      records <- loadRecords
      blocks <- loadBlocksByHash
      forM_ records $ \(placed, stored) ->
        undoChecksum (parentOf blocks placed) (BS.dropEnd 32 stored) `shouldBe` BS.takeEnd 32 stored

  describe "checkUndo" $ do
    it "gives the undo data of a record whose checksum is right for the block before" $
      checkUndo block0 recordOfBlock1 `shouldBe` Right (hex "00")
    it "refuses a record with one bit changed in its undo data" $
      checkUndo block0 (hex "01" <> BS.drop 1 recordOfBlock1) `shouldBe` Left "the checksum of the undo record is wrong"
    it "refuses a record with one bit changed in its checksum" $
      checkUndo block0 (BS.dropEnd 1 recordOfBlock1 <> hex "07") `shouldBe` Left "the checksum of the undo record is wrong"
    it "refuses a record for the hash of another block" $
      checkUndo (blockHash "2dba52008200fd5f30ad31a6ec597d0bb73ee541efab11d58ccfe543b4cc2a9d") recordOfBlock1
        `shouldBe` Left "the checksum of the undo record is wrong"
    it "refuses a record that lost its last byte" $
      checkUndo block0 (BS.dropEnd 1 recordOfBlock1) `shouldBe` Left "the undo record is shorter than its checksum"
    it "refuses the record of block 130 with one bit changed in the middle of its 13,003 bytes" $ do
      records <- loadRecords
      blocks <- loadBlocksByHash
      [(placed, stored)] <- pure [r | r <- records, (fst r).size == 13003]
      let (start, end) = BS.splitAt 6500 stored
          changed = start <> BS.singleton (BS.head end + 1) <> BS.drop 1 end
      checkUndo (parentOf blocks placed) stored `shouldSatisfy` either (const False) ((== 13003) . BS.length)
      checkUndo (parentOf blocks placed) changed `shouldBe` Left "the checksum of the undo record is wrong"
    it "takes the record of stale block 40 for block 40, and the one of stale block 210 for block 210: same parent, same bytes" $ do
      records <- loadRecords
      blocks <- loadBlocksByHash
      forM_ [(stale40, block40), (stale210, block210)] $ \(stale, main) -> do
        [(staleRecord, staleBytes)] <- pure [r | r <- records, (fst r).block == stale]
        [(_, mainBytes)] <- pure [r | r <- records, (fst r).block == main]
        staleBytes `shouldBe` mainBytes
        checkUndo (parentOf blocks staleRecord) mainBytes `shouldSatisfy` either (const False) (const True)

  describe "decodeUndo" $ do
    it "gives no entry for a block with a coinbase only" $
      decodeUndo (hex "00") `shouldBe` Right []
    forM_ scriptForms $ \(what, height, tx, input, made, script) ->
      it ("builds the script of " <> what <> ", spent by block " <> show height) $ do
        Right spent <- undoOfHeight height
        spent !! (tx - 1) !! input `shouldBe` SpentOutput made True 5000000000 (hex script)
    it "gives the 25 special amounts that tx 1 of block 130 spends, 0 and 1 satoshi first" $ do
      Right [inputs] <- undoOfHeight 130
      map (.amount) (take 25 inputs) `shouldBe` specialAmounts
    it "gives the 280 outputs that tx 1 of block 130 spends" $ do
      Right spent <- undoOfHeight 130
      map length spent `shouldBe` [280]
    it "gives one entry for each of the 255 transactions of block 131 that are not the coinbase" $ do
      Right spent <- undoOfHeight 131
      length spent `shouldBe` 255
    it "tells an output of a coinbase from another: the four that tx 1 of block 204 spends" $ do
      Right spent <- undoOfHeight 204
      spent
        `shouldBe` [ [ SpentOutput 70 True 5000000000 (hex "002005ff8a2108da650bc0a6bd1c0bc1e658a4b19be119fe6884de6b46ba4b5e325c"),
                       SpentOutput 71 True 5000000000 (hex "2102b965f915a4ff8b476f86c0290299574ce67483380bf9254bbfa88364773ed313ac"),
                       SpentOutput 123 False 4999990000 (hex "4104f0c56edcb0ec067ddb75e05e9ccc65be28362b611c7bbd4ae701f358c28668b84cbce242ef7d0d632923feeadb9f02f30d75eb745e513cf93b6cad3b13b4d40aac"),
                       SpentOutput 123 False 4999990000 (hex "41041cbfd7838f325d7a0fdb4fcd734b1d3ddd37ffff552c2a18d08a1f7128ec578aebf172e6e15b12a2f774130d161e299d4b5a435feda6a0a55fe4d443aa249519ac")
                     ]
                   ]
    it "gives an output that its own block made the height of that block: the three that block 127 spends" $ do
      Right spent <- undoOfHeight 127
      drop 1 spent
        `shouldBe` [ [SpentOutput 127 False 3000000000 (hex "001449f6432bcd4b9ea228756810bd715be312731056")],
                     [ SpentOutput 127 False 1000000000 (hex "21032f2cf20b0c7883d6bad6b3227f21cd60c4b2170cb6530bacaa91fee2edc01cf9ac"),
                       SpentOutput 127 False 1999990000 (hex "76a91449f6432bcd4b9ea228756810bd715be31273105688ac")
                     ]
                   ]
    it "gives the 255 outputs that tx 1 of block 209 spends" $ do
      Right spent <- undoOfHeight 209
      map length spent `shouldBe` [255]
    it "gives every output that every block of the main chain and every connected stale block spends, as the node gives it" $ do
      records <- loadRecords
      blocks <- loadBlocksByHash
      spentOutputs <- forM records $ \(placed, stored) -> do
        Right spent <- pure (checkUndo (parentOf blocks placed) stored >>= decodeUndo)
        spent `shouldBe` nodeSpent (blocks Map.! placed.block)
        pure (sum (map length spent))
      -- The 836 inputs of the main chain that are not of a coinbase, and
      -- those of the stale blocks that were connected: 2 in each of
      -- blocks 205, 206 and 207, and 1 in block 210
      sum spentOutputs `shouldBe` 836 + 7
    it "reads a record of before Bitcoin Core 0.15: the version of the transaction after the height" $
      -- One transaction with one input. Height 100 and coinbase: 201, the
      -- VARINT 8049. Version 2. One coin, compressed: 09. Form 0 and 20
      -- bytes.
      decodeUndo (hex "0101804902090000112233445566778899aabbccddeeff00112233")
        `shouldBe` Right [[SpentOutput 100 True 100000000 (hex "76a91400112233445566778899aabbccddeeff0011223388ac")]]
    it "reads a record of before Bitcoin Core 0.15 that has no height: 0, and no version after it" $
      decodeUndo (hex "010100090000112233445566778899aabbccddeeff00112233")
        `shouldBe` Right [[SpentOutput 0 False 100000000 (hex "76a91400112233445566778899aabbccddeeff0011223388ac")]]
    it "refuses undo data that ends before its last script does" $ do
      Right undo <- storedUndoOfHeight 121
      decodeUndo (BS.dropEnd 1 undo) `shouldSatisfy` isLeft
    it "refuses undo data that ends after its count of transactions" $
      decodeUndo (hex "01") `shouldSatisfy` isLeft
    it "refuses undo data with a byte after its last script" $ do
      Right undo <- storedUndoOfHeight 121
      decodeUndo (undo <> hex "00") `shouldSatisfy` isLeft
    it "refuses a public key in form 4 whose x is not on the curve" $
      -- One transaction, one input, height 1, one coin, form 4, x = 0:
      -- no point of the curve has it, as 7 is not a square
      decodeUndo (hex "010102000904" <> BS.replicate 32 0) `shouldSatisfy` isLeft
    it "gives each script memory of its own, outside the undo data, so that a kept output keeps no undo record" $ do
      -- Block 131 spends 255 outputs: 127 scripts that the undo data has
      -- in a short form, and 128 that it has as they are
      Right undo <- storedUndoOfHeight 131
      Right spent <- pure (decodeUndo undo)
      inUndo <- unsafeUseAsCStringLen undo $ \(start, size) ->
        forM (concat spent) $ \output ->
          unsafeUseAsCStringLen output.script $ \(script, _) -> pure (script >= start && script < start `plusPtr` size)
      inUndo `shouldBe` replicate 255 False

  describe "decodeStored" $ do
    it "gives the four outputs that tx 1 of block 204 spends as the undo data stores them: a script as it is, and public keys in forms 2, 4 and 5" $ do
      Right undo <- storedUndoOfHeight 204
      decodeStored undo
        `shouldBe` Right
          [ [ StoredOutput 70 True 5000000000 (WholeScript (hex "002005ff8a2108da650bc0a6bd1c0bc1e658a4b19be119fe6884de6b46ba4b5e325c")),
              StoredOutput 71 True 5000000000 (PublicKeyForm 2 (hex "b965f915a4ff8b476f86c0290299574ce67483380bf9254bbfa88364773ed313")),
              StoredOutput 123 False 4999990000 (PublicKeyForm 4 (hex "f0c56edcb0ec067ddb75e05e9ccc65be28362b611c7bbd4ae701f358c28668b8")),
              StoredOutput 123 False 4999990000 (PublicKeyForm 5 (hex "1cbfd7838f325d7a0fdb4fcd734b1d3ddd37ffff552c2a18d08a1f7128ec578a"))
            ]
          ]
    it "gives the key hash that block 121 spends as form 0 and its 20 bytes" $ do
      Right undo <- storedUndoOfHeight 121
      decodeStored undo `shouldBe` Right [[StoredOutput 1 True 5000000000 (KeyHashForm (hex "49f6432bcd4b9ea228756810bd715be312731056"))]]
    it "reads a public key in form 4 whose x is not on the curve: only the script that is built from it needs the curve" $
      -- One transaction, one input, height 1, one coin, form 4, x = 0
      decodeStored (hex "010102000904" <> BS.replicate 32 0)
        `shouldBe` Right [[StoredOutput 1 False 100000000 (PublicKeyForm 4 (BS.replicate 32 0))]]
    it "refuses undo data with a byte after its last script" $ do
      Right undo <- storedUndoOfHeight 121
      decodeStored (undo <> hex "00") `shouldSatisfy` isLeft

  describe "storedOutputsOf" $ do
    it "gives the outputs that each transaction of each block spends, one transaction at a time, as the node gives them" $ do
      records <- loadRecords
      blocks <- loadBlocksByHash
      forM_ records $ \(placed, stored) -> do
        Right undo <- pure (checkUndo (parentOf blocks placed) stored)
        forM_ (zip [0 ..] (nodeSpent (blocks Map.! placed.block))) $ \(entry, spent) ->
          (storedOutputsOf entry undo >>= traverse (traverse restoreOutput)) `shouldBe` Right (Just spent)
    it "gives no entry past the last one: block 204 has one transaction that spends" $ do
      Right undo <- storedUndoOfHeight 204
      storedOutputsOf 1 undo `shouldBe` Right Nothing
    it "gives no entry for a block with a coinbase only" $
      storedOutputsOf 0 (hex "00") `shouldBe` Right Nothing
    it "refuses undo data that ends inside the entry asked" $ do
      Right undo <- storedUndoOfHeight 121
      storedOutputsOf 0 (BS.dropEnd 1 undo) `shouldSatisfy` isLeft
    it "steps over an entry of 253 outputs, whose count takes 3 bytes" $
      storedOutputsOf 1 longEntryFirst `shouldBe` Right (Just [StoredOutput 1 False 100000000 (WholeScript (hex "51"))])
    it "refuses undo data that ends inside an entry before the one asked" $
      storedOutputsOf 1 (BS.take 100 longEntryFirst) `shouldSatisfy` isLeft
    it "refuses a code that does not fit in 32 bits in an entry before the one asked, as decodeStored does" $
      -- Two entries; the first has one output, whose code is 4,294,967,296
      storedOutputsOf 1 (hex "02018efefeff00") `shouldSatisfy` isLeft

  describe "entryOffsets" $ do
    it "gives the offset of each entry: after the count of 1 byte, then after the 3 bytes of a count of 253 and 253 outputs of 3 bytes" $
      -- 1 + 3 + 253 × 3 = 763
      entryOffsets longEntryFirst `shouldBe` Right [1, 763]
    it "gives no offset for a block with a coinbase only" $
      entryOffsets (hex "00") `shouldBe` Right []
    it "gives the offset of each entry of each block of the regtest node: the entry that starts there is the one that decodeStored gives" $ do
      records <- loadRecords
      blocks <- loadBlocksByHash
      forM_ records $ \(placed, stored) -> do
        Right undo <- pure (checkUndo (parentOf blocks placed) stored)
        Right offsets <- pure (entryOffsets undo)
        Right entries <- pure (decodeStored undo)
        [groupOutputsOf 0 (BS.drop at undo) | at <- offsets] `shouldBe` map Right entries
    it "refuses undo data that ends inside an entry" $
      entryOffsets (BS.take 100 longEntryFirst) `shouldSatisfy` isLeft

  describe "groupOutputsOf" $ do
    it "gives the outputs of the entry at a rank of a group, whose bytes start with its first entry and have no count" $
      groupOutputsOf 1 (BS.drop 1 longEntryFirst) `shouldBe` Right [StoredOutput 1 False 100000000 (WholeScript (hex "51"))]
    it "gives the 253 outputs of the first entry at rank 0" $
      fmap length (groupOutputsOf 0 (BS.drop 1 longEntryFirst)) `shouldBe` Right 253
    it "refuses a rank past the entries of the group" $
      groupOutputsOf 2 (BS.drop 1 longEntryFirst) `shouldSatisfy` isLeft
    it "refuses a rank below 0" $
      groupOutputsOf (-1) (BS.drop 1 longEntryFirst) `shouldSatisfy` isLeft
    it "refuses a group that ends inside the entry asked" $
      groupOutputsOf 1 (BS.dropEnd 1 (BS.drop 1 longEntryFirst)) `shouldSatisfy` isLeft

  describe "restoreScript" $ do
    it "builds the script that pays to a key hash from form 0" $
      restoreScript (KeyHashForm (hex "49f6432bcd4b9ea228756810bd715be312731056"))
        `shouldBe` Right (hex "76a91449f6432bcd4b9ea228756810bd715be31273105688ac")
    it "builds the script that pays to a script hash from form 1" $
      restoreScript (ScriptHashForm (hex "daa141d86e8d979784657ab0f19a4509b43d02d2"))
        `shouldBe` Right (hex "a914daa141d86e8d979784657ab0f19a4509b43d02d287")
    it "builds the script that pays to a public key of 33 bytes from form 2, with no check of the key" $
      restoreScript (PublicKeyForm 2 (BS.replicate 32 0))
        `shouldBe` Right (hex "2102" <> BS.replicate 32 0 <> hex "ac")
    it "builds the script that pays to a public key of 65 bytes from form 4: the script that the node gives for the third output that block 204 spends" $
      restoreScript (PublicKeyForm 4 (hex "f0c56edcb0ec067ddb75e05e9ccc65be28362b611c7bbd4ae701f358c28668b8"))
        `shouldBe` Right (hex "4104f0c56edcb0ec067ddb75e05e9ccc65be28362b611c7bbd4ae701f358c28668b84cbce242ef7d0d632923feeadb9f02f30d75eb745e513cf93b6cad3b13b4d40aac")
    it "refuses form 4 with an x that is not on the curve" $
      restoreScript (PublicKeyForm 4 (BS.replicate 32 0)) `shouldSatisfy` isLeft
    it "gives a script that is stored as it is" $
      restoreScript (WholeScript (hex "51024e73")) `shouldBe` Right (hex "51024e73")

  describe "varInt" $ do
    -- The examples of serialize.h of Bitcoin Core
    forM_ varIntExamples $ \(bytes, number) ->
      it ("reads " <> show bytes <> " as " <> show number) $
        runGet varInt (hex bytes) `shouldBe` Right number
    it "refuses a number that does not fit in 64 bits" $
      runGet varInt (BS.replicate 10 0xff <> hex "00") `shouldSatisfy` isLeft
    it "refuses a number whose last byte is missing" $
      runGet varInt (hex "8080") `shouldSatisfy` isLeft

  describe "varIntAt" $ do
    forM_ varIntExamples $ \(bytes, number) ->
      it ("reads " <> show bytes <> " as " <> show number <> ", and gives the offset after its bytes") $
        varIntAt (hex bytes) 0 Left (\n next -> Right (n, next)) `shouldBe` Right (number, BS.length (hex bytes))
    it "reads a number at an offset: 8100 after one byte is 256, and ends at offset 3" $
      varIntAt (hex "ff8100") 1 Left (\n next -> Right (n, next)) `shouldBe` Right (256 :: Word64, 3 :: Int)
    it "refuses a number that does not fit in 64 bits" $
      varIntAt (BS.replicate 10 0xff <> hex "00") 0 Left (\n next -> Right (n, next)) `shouldSatisfy` isLeft
    it "refuses a number whose last byte is missing" $
      varIntAt (hex "8080") 0 Left (\n next -> Right (n, next)) `shouldSatisfy` isLeft

  describe "decompressAmount" $
    -- The examples of compress_tests.cpp of Bitcoin Core
    forM_ amountExamples $ \(compressed, amount, what) ->
      it ("gives " <> what <> " for " <> show compressed) $
        decompressAmount compressed `shouldBe` amount

-- | Each kind of script of the README that a coinbase of heights 1 to 17
-- pays: what it is, the height of the block that spends it, the
-- transaction and the input that do, the height of the coinbase, and the
-- script that the node gives.
scriptForms :: [(String, Int, Int, Int, Word32, Text)]
scriptForms =
  [ ("pay to public key hash, form 0", 121, 1, 0, 1, "76a91449f6432bcd4b9ea228756810bd715be31273105688ac"),
    ("pay to public key hash of an uncompressed key, form 0", 122, 1, 0, 2, "76a91446903d2c15130139e932206efe0166a62d573b3788ac"),
    ("pay to script hash of a multisig, form 1", 122, 2, 0, 3, "a914fb55c4bfcbb961950a137289074e28d2e847d70e87"),
    ("pay to script hash of P2WPKH, form 1", 122, 3, 0, 4, "a914daa141d86e8d979784657ab0f19a4509b43d02d287"),
    ("pay to a compressed public key 02, form 2", 123, 1, 0, 5, "2102b965f915a4ff8b476f86c0290299574ce67483380bf9254bbfa88364773ed313ac"),
    ("pay to a compressed public key 03, form 3", 123, 1, 1, 6, "21032f2cf20b0c7883d6bad6b3227f21cd60c4b2170cb6530bacaa91fee2edc01cf9ac"),
    ("pay to an uncompressed public key with y even, form 4", 123, 2, 0, 7, "4104f0c56edcb0ec067ddb75e05e9ccc65be28362b611c7bbd4ae701f358c28668b84cbce242ef7d0d632923feeadb9f02f30d75eb745e513cf93b6cad3b13b4d40aac"),
    ("pay to an uncompressed public key with y odd, form 5", 123, 3, 0, 8, "41041cbfd7838f325d7a0fdb4fcd734b1d3ddd37ffff552c2a18d08a1f7128ec578aebf172e6e15b12a2f774130d161e299d4b5a435feda6a0a55fe4d443aa249519ac"),
    ("P2WPKH, 22 bytes as they are", 124, 1, 0, 9, "001449f6432bcd4b9ea228756810bd715be312731056"),
    ("P2WSH, 34 bytes as they are", 124, 2, 0, 10, "002005ff8a2108da650bc0a6bd1c0bc1e658a4b19be119fe6884de6b46ba4b5e325c"),
    ("P2TR, 34 bytes as they are", 124, 3, 0, 11, "512098a4637449d7e3cd71324d78b6823241b94eb167d8fb06f34ca0ea7e09432c44"),
    ("a bare 1-of-2 multisig, 71 bytes as they are", 125, 1, 0, 12, "5121029b7dd13d14be15770ae498efbeac59bd89e7ca34d221e44f017cd00364aee14d2102f5884dfa39f46e804f5efc9387857285560e7c8909797c4fc7e3ee06f4024a7e52ae"),
    ("OP_TRUE, 1 byte as it is", 125, 3, 0, 13, "51"),
    ("a bare 1-of-4 multisig of uncompressed keys, 267 bytes as they are", 125, 2, 0, 14, "514104f0c56edcb0ec067ddb75e05e9ccc65be28362b611c7bbd4ae701f358c28668b84cbce242ef7d0d632923feeadb9f02f30d75eb745e513cf93b6cad3b13b4d40a41041cbfd7838f325d7a0fdb4fcd734b1d3ddd37ffff552c2a18d08a1f7128ec578aebf172e6e15b12a2f774130d161e299d4b5a435feda6a0a55fe4d443aa24951941046df5549a7fd7a1f731b849cd12ca4ecaf741929240fd67fd9cd4ad0d2a0ea8c90833279697fcb4e794f07805e345bba42e893a1290415b3d4f19a14f0f1065fd4104960e6fffd65eb448224ebff16a3b910e348117d83df1e7a45e487b3db980d73909afa0540c07251fc2e28342584f2ac4936117d0cb30ac4c45511d2973d1e9aa54ae"),
    ("pay to anchor, 4 bytes as they are", 125, 3, 1, 15, "51024e73"),
    ("witness version 2, 34 bytes as they are", 125, 3, 2, 16, "522055b989d7501347a6f67c6d02cb4fb7aedf5eb95e3c3d0b52c8decff37864ab8b"),
    ("the empty script", 125, 3, 3, 17, "")
  ]

-- | The amounts of outputs 0 to 24 of tx 1 of block 126, in satoshis,
-- which inputs 0 to 24 of tx 1 of block 130 spend.
specialAmounts :: [Word64]
specialAmounts =
  [ 0,
    1,
    10,
    100,
    1000,
    10000,
    100000,
    1000000,
    10000000,
    100000000,
    1000000000,
    2,
    9,
    99,
    546,
    200000000,
    250000000,
    2500000000,
    123456789,
    100000001,
    99999999,
    12345678,
    87654321,
    4294967295,
    4294967296
  ]

-- | A VARINT of Bitcoin Core and its number.
-- | Undo data of two entries. The first has 253 outputs of height 0, no
-- amount and an empty script (@000006@ each), so its count is @fdfd00@.
-- The second has one output: height 1 (code @02@, then the field @00@),
-- one coin (@09@), and the script @51@ of one byte (form @07@).
longEntryFirst :: ByteString
longEntryFirst = hex "02fdfd00" <> mconcat (replicate 253 (hex "000006")) <> hex "010200090751"

varIntExamples :: [(Text, Word64)]
varIntExamples =
  [ ("00", 0),
    ("01", 1),
    ("7f", 127),
    ("8000", 128),
    ("807f", 255),
    ("8100", 256),
    ("fe7f", 16383),
    ("ff00", 16384),
    ("ff7f", 16511),
    ("82fe7f", 65535),
    ("8efefeff00", 4294967296)
  ]

-- | A compressed amount, its amount in satoshis, and what it is.
amountExamples :: [(Word64, Word64, String)]
amountExamples =
  [ (0x0, 0, "0"),
    (0x1, 1, "1 satoshi"),
    (0x7, 1000000, "a hundredth of a coin"),
    (0x9, 100000000, "1 coin"),
    (0x32, 5000000000, "50 coins"),
    (0x1406f40, 2100000000000000, "21 million coins")
  ]

-- | The hash of block 0 of regtest, the block before block 1.
block0 :: BlockHash
block0 = blockHash "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206"

-- | The first record of rev00000.dat, of block 1: the undo data, one
-- byte, and its checksum.
recordOfBlock1 :: ByteString
recordOfBlock1 = hex "002228d16e17f5c12fb0d6e40fedd17f7ca18001331156329d084b8ee4e86c5806"

-- | The blocks of the main chain and the stale blocks, by hash.
loadBlocksByHash :: IO (Map Text NodeBlock)
loadBlocksByHash = loadBlocksByHashFrom bitcoinRegtest

-- | The blocks of the main chain and the stale blocks of a fixture, by
-- hash.
loadBlocksByHashFrom :: Fixture -> IO (Map Text NodeBlock)
loadBlocksByHashFrom fixture = do
  blocks <- loadChainAndStaleFrom fixture
  pure (Map.fromList [(b.hash, b) | b <- blocks])

-- | Each record of files.json with its bytes in its undo file, unmasked:
-- the undo data and the checksum. The places are those of files.json.
loadRecords :: IO [(PlacedUndo, ByteString)]
loadRecords = loadRecordsFrom bitcoinRegtest

-- | Each record of the files.json of a fixture with its bytes in its undo
-- file, unmasked.
loadRecordsFrom :: Fixture -> IO [(PlacedUndo, ByteString)]
loadRecordsFrom fixture = do
  files <- loadFilesFrom fixture
  fileKey <- loadKeyFrom fixture
  fmap concat . forM (zip [0 ..] files.undoFiles) $ \(number, file) -> do
    masked <- loadUndoFileFrom fixture number
    pure [(r, unmask fileKey r.offset (BS.take (r.size + 32) (BS.drop r.offset masked))) | r <- file.records]

-- | The hash of the block before the block of a record.
parentOf :: Map Text NodeBlock -> PlacedUndo -> BlockHash
parentOf blocks placed = blockHash (fromJust (blocks Map.! placed.block).previous)

-- | The undo data of the block of the main chain at a height, without its
-- checksum, when the checksum is right.
storedUndoOfHeight :: Int -> IO (Either String ByteString)
storedUndoOfHeight = storedUndoOfHeightFrom bitcoinRegtest

-- | The undo data of the block of the main chain of a fixture at a
-- height, without its checksum, when the checksum is right.
storedUndoOfHeightFrom :: Fixture -> Int -> IO (Either String ByteString)
storedUndoOfHeightFrom fixture height = do
  chain <- loadChainFrom fixture
  records <- loadRecordsFrom fixture
  blocks <- loadBlocksByHashFrom fixture
  [(placed, stored)] <- pure [r | r <- records, (fst r).block == (chain !! height).hash]
  pure (checkUndo (parentOf blocks placed) stored)

-- | The outputs that the block of the main chain at a height spends.
undoOfHeight :: Int -> IO (Either String [[SpentOutput]])
undoOfHeight = undoOfHeightFrom bitcoinRegtest

-- | The outputs that the block of the main chain of a fixture at a height
-- spends.
undoOfHeightFrom :: Fixture -> Int -> IO (Either String [[SpentOutput]])
undoOfHeightFrom fixture height = (>>= decodeUndo) <$> storedUndoOfHeightFrom fixture height

-- | The outputs that a block spends, as the node gives them: the prevout
-- of each input of each transaction but the coinbase. The script of an
-- output with tokens is its whole script field, as the undo data of
-- Bitcoin Cash Node stores it: the token prefix, then the locking script.
nodeSpent :: NodeBlock -> [[SpentOutput]]
nodeSpent block =
  [ [ SpentOutput (fromIntegral p.height) p.fromCoinbase p.amount (hex (fromMaybe "" p.tokenPrefix <> p.script))
    | input <- tx.inputs,
      Just p <- [input.prevout]
    ]
  | tx <- drop 1 block.transactions
  ]
