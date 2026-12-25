{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The scan with records of the scanner kernel in C: against what the
-- regtest node says of its blocks, on small blocks and undo records
-- written out here byte by byte, and against the reference in Haskell on
-- generated and on damaged blocks and undo records. Also the address key
-- of the kernel against haskoin-core, on scripts of every kind.
module Haskoin.Indexer.Kernel.ScanRecordsSpec (spec) where

import Control.Monad (forM, forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Either (isLeft, isRight)
import Data.Function ((&))
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector.Storable qualified as VS
import Haskoin.Block.Common (BlockHash)
import Haskoin.Indexer.Hex (blockHash, hex)
import Haskoin.Indexer.Kernel.Scan (BlockPlace (..), Refusal (..), ScanError (..))
import Haskoin.Indexer.Kernel.ScanRecords
import Haskoin.Indexer.Node.ChainMap (ChainMap)
import Haskoin.Indexer.Node.UndoFiles (decodeStored)
import Haskoin.Indexer.RegtestData
import Haskoin.Indexer.RegtestReads (chainOf, filesOf)
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Scan.AddressKey qualified as AddressKey
import Haskoin.Indexer.Scan.BuildRecord
import Haskoin.Indexer.Scan.ByHand (block, input, plainTx, txWith)
import Haskoin.Indexer.Scan.KeyCases
import Haskoin.Indexer.Scan.MadeBlocks
import Haskoin.Indexer.Scan.Plan (FileBlocks (..), fileJobs, firstTxNumbers)
import Haskoin.Indexer.Scan.RecordCases
import Haskoin.Indexer.Scan.ScriptFields (anyField, anyScript, changed)
import Haskoin.Network.Constants (bch, bchRegTest, btc, btcRegTest)
import Haskoin.Script.CashToken (splitTokenData)
import Haskoin.Util (eitherToMaybe)
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess, prop)
import Test.QuickCheck (counterexample, forAll, property, (.&&.), (===))

spec :: Spec
spec = do
  describe "scanBlockRecords" $ do
    recordsAgainstTheNode (eitherToMaybe . kernelRecords btcRegTest)
    tokensAgainstTheNode (eitherToMaybe . kernelRecords bchRegTest)

    describe "on a block of two transactions and its undo record, written out byte by byte" $ do
      it "gives the records of a transaction that spends 50 coins of a key hash and pays 30 coins to a script hash" $
        kernelRecords btc (spending spentOutput)
          `shouldBe` Right
            BlockRecords
              { totals =
                  BlockResult
                    { -- 50 coins of the first transaction and 30 of the
                      -- second, in satoshis
                      amount = 8000000000,
                      -- 50 coins less 30 coins
                      fees = 2000000000,
                      -- 80 + 1 + 60 + 83
                      baseSize = 224,
                      txCount = 2,
                      witnessTxCount = 0,
                      inputCount = 2,
                      outputCount = 2,
                      spendCount = 1,
                      fundingCount = 1,
                      historyCount = 1,
                      -- the 50 coins of the first transaction
                      minted = 5000000000
                    },
                -- The first transaction has 60 bytes and one output
                txPlaces = VS.fromList [TxPlace 81 0, TxPlace 141 1],
                -- The double SHA-256 of the 60 and of the 83 bytes, from
                -- Python's hashlib
                txIds = VS.fromList ["eb12242ee6d807b6", "9e6a0638b86a3635"],
                wholeIds = VS.fromList ["eb12242ee6d807b6e54219b77158edb4628886571373681cef94d4570a67d912", "9e6a0638b86a3635e08bd473ce329764faab9e11731b20754ae2d67cc2eadef5"],
                -- The block is given transaction number 10 for its first
                spends = VS.fromList [SpendRecord "1122334455667788" 3 2 11 0],
                -- The SHA-256 of a914 bb...bb 87. The first transaction
                -- has the output at position 0 of the block, so this one
                -- is at position 1.
                fundings = VS.fromList [FundingRecord "bf6a7cd8fa4429337460836d" 11 1 (3000000000 & atIndex 0)],
                -- The SHA-256 of 76a914 aa...aa 88ac, which the undo data
                -- has as form 0 and 20 bytes
                histories = VS.fromList [HistoryRecord "0ea5aa996d9cffea9ddd4202" 11],
                -- The one entry, after the count of 1 byte: the CRC-32C
                -- of its 25 bytes, from Python
                undoGroups = VS.fromList [UndoGroup 1 0x20317951]
              }
      it "writes the place of each transaction as two numbers of 4 bytes, least significant byte first" $
        -- Offsets 81 and 141 are 51 and 8d in hex, and the first outputs
        -- are 0 and 1
        fmap (bytesOf . (.txPlaces)) (kernelRecords btc (spending spentOutput))
          `shouldBe` Right (hex ("51000000" <> "00000000" <> "8d000000" <> "01000000"))
      it "writes the whole id of each transaction as the 32 bytes of its double SHA-256, in the order of the hash" $
        -- The double SHA-256 of the 60 and of the 83 bytes, from
        -- Python's hashlib
        fmap (bytesOf . (.wholeIds)) (kernelRecords btc (spending spentOutput))
          `shouldBe` Right (hex ("eb12242ee6d807b6e54219b77158edb4628886571373681cef94d4570a67d912" <> "9e6a0638b86a3635e08bd473ce329764faab9e11731b20754ae2d67cc2eadef5"))
      it "writes a spend record as 22 bytes: the height, the start of the id, the index of the output, the spender and the index of its input, each number most significant byte first" $
        -- Height 3, output 2, transaction 11, which is 0b in hex, and its
        -- input 0
        fmap (bytesOf . (.spends)) (kernelRecords btc (spending spentOutput))
          `shouldBe` Right (hex ("00000003" <> "1122334455667788" <> "00000002" <> "0000000b" <> "0000"))
      it "writes a funding record as 28 bytes: the address key, the transaction, the position in the block and the amount with the index of the output, each number most significant byte first" $
        -- Transaction 11, position 1, and 3,000,000,000 satoshis, which
        -- is b2d05e00 in hex. Its index is 0, so bit 51 is set, for 1:
        -- 2^51 is 0008000000000000 in hex
        fmap (bytesOf . (.fundings)) (kernelRecords btc (spending spentOutput))
          `shouldBe` Right (hex ("bf6a7cd8fa4429337460836d" <> "0000000b" <> "00000001" <> "00080000b2d05e00"))
      it "gives the amount of output 2,046 of a transaction its index, the last that 11 bits hold, and that of output 2,047 none" $
        -- 3,000,000,000 + 2,047 × 2^51, and 3,000,000,000
        fmap (map (\funding -> (funding.position, funding.amount)) . drop 2046 . VS.toList . (.fundings)) (kernelRecords btc manyPayments)
          `shouldBe` Right [(2046, 4609434221613702656), (2047, 3000000000)]
      it "writes a history record as 16 bytes: the address key, then the transaction, most significant byte first" $
        fmap (bytesOf . (.histories)) (kernelRecords btc (spending spentOutput))
          `shouldBe` Right (hex ("0ea5aa996d9cffea9ddd4202" <> "0000000b"))
      it "writes a group of undo entries as two numbers of 4 bytes, the offset of its first entry and its CRC, least significant byte first" $
        fmap (bytesOf . (.undoGroups)) (kernelRecords btc (spending spentOutput))
          `shouldBe` Right (hex ("01000000" <> "51793120"))
      forM_ storedForms $ \(what, stored, keys) ->
        it ("gives " <> what) $
          fmap (map (.key) . VS.toList . (.histories)) (kernelRecords btc (spending ("06" <> "00" <> "32" <> stored)))
            `shouldBe` Right keys
      it "gives one history record to a transaction whose inputs 0, 1 and 3 spend from one address and input 2 from another, for each of the two" $
        fmap (map (\history -> (history.key, history.tx)) . VS.toList . (.histories)) (kernelRecords btc (spendingFrom ["aa", "aa", "bb", "aa"]))
          `shouldBe` Right [("0ea5aa996d9cffea9ddd4202", 11), ("eb2f5c94dedce91ecba6c798", 11)]
      it "gives no second history record to an address that comes back after 7 others, and gives one after 8 others" $ do
        let count others = fmap (VS.length . (.histories)) (kernelRecords btc (spendingFrom (["aa"] <> take others ["01", "02", "03", "04", "05", "06", "07", "08"] <> ["aa"])))
        -- The address and the 7 others, then the address twice and the 8
        -- others
        (count 7, count 8) `shouldBe` (Right 8, Right 10)
      it "takes an output of the block itself: height 5 for a block of height 5" $
        -- 5 × 2 = 10
        fmap (VS.toList . (.spends)) (kernelRecords btc (spending ("0a" <> "00" <> "32" <> keyHash)))
          `shouldBe` Right [SpendRecord "1122334455667788" 5 2 11 0]
      it "leaves the mark of an output of a coinbase out of the height: 7 is height 3" $
        fmap (VS.toList . (.spends)) (kernelRecords btc (spending ("07" <> "00" <> "32" <> keyHash)))
          `shouldBe` Right [SpendRecord "1122334455667788" 3 2 11 0]
      it "gives a fee of 0 to a transaction that pays all the 30 coins that it spends" $
        -- 30 coins are 3 and nine zeros, compressed as 1 + 2 × 10 + 9 = 30
        fmap (.totals.fees) (kernelRecords btc (spending ("06" <> "00" <> "1e" <> keyHash))) `shouldBe` Right 0
      it "gives the last two transactions that fit in 32 bits the numbers 4,294,967,293 and 4,294,967,294" $
        fmap (VS.toList . (.spends)) (kernelRecords btc (spending spentOutput) {firstNumber = 4294967293})
          `shouldBe` Right [SpendRecord "1122334455667788" 3 2 4294967294 0]
      it "scans a block of one transaction with no undo record" $
        fmap (.totals.txCount) (kernelRecords btc coinbaseOnly {undoRecord = Nothing}) `shouldBe` Right 1
      it "scans a block of one transaction with an undo record of one byte, 00: no entry" $
        fmap (.totals.txCount) (kernelRecords btc coinbaseOnly) `shouldBe` Right 1
      it "gives no group of undo entries to a block of one transaction" $
        fmap (VS.length . (.undoGroups)) (kernelRecords btc coinbaseOnly) `shouldBe` Right 0
      it "gives no group of undo entries when it is asked for groups of 0 entries" $
        fmap (VS.length . (.undoGroups)) (scanBlockRecords (addressKinds btc) 0 (handJob (Just (UndoPlace 0 26))) handBlock (withChecksum parent (hex ("0101" <> spentOutput))))
          `shouldBe` Right 0

    describe "refuses, with the place of what is wrong" $ do
      -- The block has 224 bytes: the second transaction is at offset 141.
      -- The undo data has 26 bytes: the count of entries at 0, the count
      -- of outputs of the entry at 1, the height at 2, a byte that means
      -- nothing at 3, the amount at 4, the form of the script at 5, and
      -- its 20 bytes at 6.
      forM_ refusals $ \(what, asked, refusal) ->
        it what $ kernelRecords btc asked `shouldBe` Left refusal
      it "an undo record that does not fit in the bytes that are given, before any read" $
        -- 26 bytes of undo data and 32 of checksum are given: 27 bytes of
        -- undo data would leave 31 for the checksum
        scanBlockRecords (addressKinds btc) recordGroupSize (handJob (Just (UndoPlace 0 27))) handBlock (withChecksum parent (hex ("0101" <> spentOutput)))
          `shouldBe` Left (ScanError UndoOutsideBuffer 0)
      it "an undo record at a negative offset, before any read" $
        scanBlockRecords (addressKinds btc) recordGroupSize (handJob (Just (UndoPlace (-1) 26))) handBlock (withChecksum parent (hex ("0101" <> spentOutput)))
          `shouldBe` Left (ScanError UndoOutsideBuffer 0)

    describe "against the reference" $ do
      it "gives each of the 247 blocks of the regtest node the records of the reference" $ do
        asked <- loadAsked
        [node.height | (node, one) <- asked, eitherToMaybe (kernelRecords btcRegTest one) /= eitherToMaybe (referenceRecords btcRegTest one)] `shouldBe` []
      it "refuses each block that the tests above refuse, as the reference does" $
        [what | (what, asked, _) <- refusals, not (isLeft (referenceRecords btc asked))] `shouldBe` []
      it "reads back the undo data that these tests generate: the generator writes what the node writes" $
        property . forAll (madeBlock True) $ \made ->
          decodeStored (undoData made.spent) === Right made.spent
      modifyMaxSuccess (const 300) $ do
        prop "gives generated blocks with generated undo records the records of the reference, and refuses none" $
          forAll (madeBlock True) $ \made ->
            let scanned = kernelRecords btc made.asked
             in (eitherToMaybe scanned === eitherToMaybe (referenceRecords btc made.asked)) .&&. property (isRight scanned)
        prop "gives generated blocks whose undo records have any height and any amount the answer of the reference: a refusal, or the same records" $
          forAll (madeBlock False) $ \made ->
            eitherToMaybe (kernelRecords btc made.asked) === eitherToMaybe (referenceRecords btc made.asked)
        prop "gives generated blocks of Bitcoin Cash, whose outputs and undo records have script fields with token prefixes, the records of the reference, and refuses none" $
          forAll (madeBlockWith (Just anyField) True) $ \made ->
            let scanned = kernelRecords bch made.asked
             in (eitherToMaybe scanned === eitherToMaybe (referenceRecords bch made.asked)) .&&. property (isRight scanned)

    describe "on damaged undo records, each with the checksum of its damaged bytes" $ do
      it "refuses the undo data of blocks 121, 127 and 204 cut at any byte, as the reference does" $ do
        asked <- loadAsked
        [ (height, cut)
          | height <- [121, 127, 204],
            let one = snd (asked !! height),
            Just record <- [one.undoRecord],
            cut <- [0 .. BS.length record - 33],
            let damaged = one {undoRecord = Just (withChecksum one.parentHash (BS.take cut record))},
            not (refusesTheUndo (kernelRecords btcRegTest damaged) && isLeft (referenceRecords btcRegTest damaged))
          ]
          `shouldBe` []
      it "gives blocks 121, 127 and 204 with any one byte of their undo data changed the answer of the reference: a refusal, or the same records" $ do
        asked <- loadAsked
        [ (height, at, change)
          | height <- [121, 127, 204],
            let one = snd (asked !! height),
            Just record <- [one.undoRecord],
            at <- [0 .. BS.length record - 33],
            change <- [0x01, 0x80, 0xff],
            let damaged = one {undoRecord = Just (withChecksum one.parentHash (changed at change (BS.dropEnd 32 record)))},
            eitherToMaybe (kernelRecords btcRegTest damaged) /= eitherToMaybe (referenceRecords btcRegTest damaged)
          ]
          `shouldBe` []
      it "gives blocks 121, 124 and 127 with any one byte of the block changed the answer of the reference" $ do
        asked <- loadAsked
        [ (height, at, change)
          | height <- [121, 124, 127],
            let one = snd (asked !! height),
            at <- [0 .. BS.length one.blockBytes - 1],
            change <- [0x01, 0x80, 0xff],
            let damaged = one {blockBytes = changed at change one.blockBytes},
            eitherToMaybe (kernelRecords btcRegTest damaged) /= eitherToMaybe (referenceRecords btcRegTest damaged)
          ]
          `shouldBe` []
      it "refuses each block of the regtest node that spends an output when it is given the undo record of block 121" $ do
        -- The checksum of a record covers the hash of the block before
        asked <- loadAsked
        let other = (snd (asked !! 121)).undoRecord
        [ node.height
          | (node, one) <- asked,
            node.height /= 121,
            node.txCount > 1,
            kernelRecords btcRegTest one {undoRecord = other} /= Left (ScanError UndoChecksum 0)
          ]
          `shouldBe` []

  describe "withRecordScans" $ do
    it "gives each block of the main chain in each regtest file, scanned with its whole files, the records of the block scanned alone" $
      forEachFile_ noCapacity $ \_ expected batches ->
        concat batches `shouldBe` expected
    it "scans the 128 blocks of blk00000.dat in several calls when the arrays have the room of its largest block only, and in one call when they have the room of a block of 4,000,000 bytes" $ do
      few <- forEachFile noCapacity (\file _ batches -> pure (file, length batches))
      many <- forEachFile (roomFor 4000000) (\file _ batches -> pure (file, length batches))
      (lookup 0 few > Just 1, lookup 0 many) `shouldBe` (True, Just 1)
    it "leaves no record of a block that it refuses, and scans the blocks after it" $ do
      (chain, files) <- loadPlan
      blockBytes <- loadUnmaskedBlockFile 3
      undoBytes <- loadUnmaskedUndoFile 3
      let jobs = fileJobs (firstTxNumbers chain) (files !! 3)
          -- Block 204, the 55th block of the 78 of the file, with the
          -- hash of another block before it
          wrong = [if job.height == 204 then BlockJob job.block job.undo job.height job.firstTx parent job.merkleRoot else job | job <- jobs]
      right <- concat <$> withRecordScans (addressKinds btcRegTest) recordGroupSize noCapacity blockBytes undoBytes jobs (mapM (traverse copyRecords) . batchBlocks)
      scanned <- concat <$> withRecordScans (addressKinds btcRegTest) recordGroupSize noCapacity blockBytes undoBytes wrong (mapM (traverse copyRecords) . batchBlocks)
      scanned `shouldBe` [if job.height == 204 then Left (ScanError UndoChecksum 0) else one | (job, one) <- zip jobs right]
    it "gives the counts of the arrays of a batch as the sums of the counts of its blocks" $ do
      (chain, files) <- loadPlan
      blockBytes <- loadUnmaskedBlockFile 2
      undoBytes <- loadUnmaskedUndoFile 2
      sizes <- withRecordScans (addressKinds btcRegTest) recordGroupSize (roomFor 4000000) blockBytes undoBytes (fileJobs (firstTxNumbers chain) (files !! 2)) $ \batch ->
        pure
          ( (VS.length batch.txPlaces, VS.length batch.txIds, VS.length batch.spends, VS.length batch.fundings, VS.length batch.histories, VS.length batch.undoGroups),
            let totals = [one | Right one <- batch.blocks]
                -- A group for every 3 entries, one for each transaction
                -- but the coinbase, and one for those left
                groups one = (one.txCount - 1 + 2) `div` 3
             in (sum (map (.txCount) totals), sum (map (.txCount) totals), sum (map (.spendCount) totals), sum (map (.fundingCount) totals), sum (map (.historyCount) totals), sum (map groups totals))
          )
      map fst sizes `shouldBe` map snd sizes

  describe "roomFor" $ do
    it "gives a block of 4,000,000 bytes room for 66,666 transactions of 60 bytes, 97,560 inputs of 41 bytes, 307,692 outputs of 13 bytes and a group of undo entries for each transaction" $
      roomFor 4000000 `shouldBe` Capacity {txs = 66666, spends = 97560, fundings = 307692, histories = 97560, groups = 66666}
    it "gives a block of 59 bytes room for no transaction" $
      (roomFor 59).txs `shouldBe` 0

  describe "capacityBytes" $
    it "counts 48 bytes for a transaction, 22 for a spend record, 28 for a funding record, 16 for a history record and 8 for a group of undo entries" $
      -- A transaction has its place, 8 bytes, the start of its id, 8,
      -- and its whole id, 32. 48 × 1 + 22 × 10 + 28 × 100 + 16 × 1,000
      -- + 8 × 10,000 = 48 + 220 + 2,800 + 16,000 + 80,000
      capacityBytes (Capacity 1 10 100 1000 10000) `shouldBe` 99068

  describe "addressKey" $ do
    keysOfExamples (addressKey . addressKinds)
    modifyMaxSuccess (const 3000) $ do
      prop "answers as haskoin-core on Bitcoin, on scripts of every kind and on scripts that are one byte away from one" $
        forAll anyScript $ \script ->
          counterexample (show (BS.unpack script)) $
            addressKey (addressKinds btc) script === AddressKey.addressKey btc script
      prop "answers as haskoin-core on Bitcoin Cash, on scripts of every kind and on script fields that start with a token prefix, valid, one step away from valid, or cut" $
        forAll anyField $ \field ->
          counterexample (show (BS.unpack field)) $
            addressKey (addressKinds bch) field === AddressKey.addressKey bch field
      prop "answers as haskoin-core on Bitcoin, on script fields that start with a token prefix, which are scripts like any other there" $
        forAll anyField $ \field ->
          counterexample (show (BS.unpack field)) $
            addressKey (addressKinds btc) field === AddressKey.addressKey btc field
      prop "says that a script field of Bitcoin Cash with a key holds tokens exactly when haskoin-core splits tokens off its front" $
        forAll anyField $ \field ->
          counterexample (show (BS.unpack field)) $
            fmap snd (outputKey (addressKinds bch) field) === (either (const False) (isJust . fst) (splitTokenData field) <$ AddressKey.addressKey bch field)

-- | The bytes of an array of records, as the kernel wrote them.
bytesOf :: (VS.Storable a) => VS.Vector a -> ByteString
bytesOf records = BS.pack (VS.toList (VS.unsafeCast records))

-- | The hash of the block before the block written by hand: any hash.
parent :: BlockHash
parent = blockHash "00000000000000000000000000000000000000000000000000000000000000aa"

-- | An input of 41 bytes that spends output 2 of the transaction whose id
-- starts with this byte, then 22 33 ... ff 00 and 16 zero bytes.
spendingInput :: Text -> Text
spendingInput first = first <> "2233445566778899aabbccddeeff00" <> T.replicate 32 "0" <> "02000000" <> "00" <> "ffffffff"

-- | An output of 32 bytes: 30 coins, 3,000,000,000 satoshis, to the
-- script hash bb...bb.
payment :: Text
payment = "005ed0b200000000" <> "17" <> "a914" <> T.replicate 40 "b" <> "87"

-- | A transaction of 83 bytes: one 'spendingInput' and one 'payment'.
spender :: Text -> Text
spender first = txWith ("01" <> spendingInput first) ("01" <> payment) "00000000"

-- | The block of 224 bytes of these tests: the smallest transaction, of
-- 60 bytes, then a 'spender' at offset 141. Its version is at 141, its
-- count of inputs at 145, the outpoint at 146, the count of outputs at
-- 187 and the lock time at 220.
handBlock :: ByteString
handBlock = block [plainTx "00000000", spender "11"]

-- | A spent output of the undo data, 25 bytes: height 3, 50 coins, and
-- the key hash aa...aa. The height is doubled: 06. A byte follows that
-- means nothing. 50 coins are 5 and nine zeros, which Bitcoin Core
-- compresses as 1 + 4 × 10 + 9 = 50, 32 in hex.
spentOutput :: Text
spentOutput = "06" <> "00" <> "32" <> keyHash

-- | The key hash aa...aa as the undo data has it: form 0 and 20 bytes.
keyHash :: Text
keyHash = "00" <> T.replicate 40 "a"

-- | The block of these tests with undo data of one entry of one spent
-- output: what a scan of it is asked. The block has height 5, and its
-- first transaction the number 10.
spending :: Text -> Asked
spending stored = withUndo ("01" <> "01" <> stored)

-- | The block of these tests with one input for each of these bytes, 4, 9
-- or 10 of them: each spends 50 coins of the key hash of that byte, 20
-- times. All the inputs spend the same output, which no scan compares.
spendingFrom :: [Text] -> Asked
spendingFrom hashes =
  (withUndo ("01" <> count <> foldMap (\byte -> "06" <> "00" <> "32" <> "00" <> T.replicate 20 byte) hashes))
    { headerRoot = root,
      blockBytes = block [plainTx "00000000", txWith (count <> T.replicate (length hashes) (spendingInput "11")) ("01" <> payment) "00000000"]
    }
  where
    -- The double SHA-256 of the two ids, from Python's hashlib
    (count, root) = case length hashes of
      4 -> ("04", "d9d90d332113cb0ee8c9743bf5c48109fa6b5ed18ad390c28fedbbe01b973d2e")
      9 -> ("09", "9f9f377d338badf2229df06284c9b6168b97cbbca42b77394571f4fcce9be1d0")
      _ -> ("0a", "c51d6cc6a79dbe23d1c984e744199342cbf878a6ed9e81105d3bad2359801bd1")

-- | The block of these tests with this undo data.
withUndo :: Text -> Asked
withUndo undo =
  Asked
    { expectedTxs = 2,
      blockHeight = 5,
      firstNumber = 10,
      parentHash = parent,
      -- The double SHA-256 of the two ids, from Python's hashlib
      headerRoot = "217fec13248a9f8f423ab8a6c8348c7a98d77ccc6e1b97b514ec47b7f3b0b76a",
      blockBytes = handBlock,
      undoRecord = Just (withChecksum parent (hex undo))
    }

-- | A block of the smallest transaction alone, with an undo record of no
-- entry. With one transaction, the root is its id.
coinbaseOnly :: Asked
coinbaseOnly =
  (withUndo "00")
    { expectedTxs = 1,
      headerRoot = "eb12242ee6d807b6e54219b77158edb4628886571373681cef94d4570a67d912",
      blockBytes = block [plainTx "00000000"]
    }

-- | A block of one transaction with 2,048 outputs, a count of fd0008.
-- The root is its id, from Python's hashlib.
manyPayments :: Asked
manyPayments =
  coinbaseOnly
    { headerRoot = "f443f5ca72ecd25a957561a69ff9d03d74183ba41cd00da9fb4a4411d40b4f8d",
      blockBytes = block [txWith ("01" <> input) ("fd0008" <> T.replicate 2048 payment) "00000000"]
    }

-- | The job of the block of these tests, alone in its bytes, with undo
-- data at this place.
handJob :: Maybe UndoPlace -> BlockJob
handJob undo =
  BlockJob
    { block = BlockPlace 0 224 2,
      undo,
      height = 5,
      firstTx = 10,
      previous = parent,
      merkleRoot = "217fec13248a9f8f423ab8a6c8348c7a98d77ccc6e1b97b514ec47b7f3b0b76a"
    }

-- | Scripts as the undo data stores them, each with the address keys of
-- the history records that the input which spends it must get. The keys
-- are from Python's hashlib.
storedForms :: [(String, Text, [AddressKey])]
storedForms =
  [ ("the key of a914 aa...aa 87 to an input that spends form 1, a script hash", "01" <> T.replicate 40 "a", ["e14c56d77eab7b13407e51a4"]),
    ("no history record to an input that spends form 2, a public key of 33 bytes", "02" <> T.replicate 64 "a", []),
    ("no history record to an input that spends form 3, a public key of 33 bytes", "03" <> T.replicate 64 "a", []),
    ("no history record to an input that spends form 4, a public key of 65 bytes, with an x that is on the curve or not", "04" <> T.replicate 64 "0", []),
    ("no history record to an input that spends form 5, a public key of 65 bytes", "05" <> T.replicate 64 "a", []),
    -- 22 bytes: form 22 + 6 = 28, 1c in hex
    ("the key of the script to an input that spends a witness program of version 0 and 20 bytes, stored as it is", "1c" <> "0014" <> T.replicate 40 "a", ["8532ec6785e391b2af968b57"]),
    -- 34 bytes: form 40, 28 in hex
    ("the key of the script to an input that spends a witness program of version 1 and 32 bytes, stored as it is", "28" <> "5120" <> T.replicate 64 "a", ["9b1cb86b55d1af04b8024a46"]),
    -- 1 byte: form 7
    ("no history record to an input that spends the script OP_1, stored as it is", "07" <> "51", []),
    -- No byte: form 6
    ("no history record to an input that spends an empty script", "06", []),
    -- 25 bytes: form 31, 1f in hex. The node never stores this script as
    -- it is, but a reader of the format must take it.
    ("the key of the script to an input that spends a key hash script that is stored as it is", "1f" <> "76a914" <> T.replicate 40 "a" <> "88ac", ["0ea5aa996d9cffea9ddd4202"])
  ]

-- | Blocks and undo records that the kernel must refuse, each with its
-- refusal.
refusals :: [(String, Asked, ScanError)]
refusals =
  [ ( "an undo record whose checksum has one bit wrong",
      let asked = spending spentOutput in asked {undoRecord = changed 57 0x01 <$> asked.undoRecord},
      ScanError UndoChecksum 0
    ),
    ( "an undo record whose checksum is right for another block before",
      (spending spentOutput) {parentHash = blockHash "00000000000000000000000000000000000000000000000000000000000000ab"},
      ScanError UndoChecksum 0
    ),
    ( "an undo record that is cut short and has a wrong checksum, for its checksum",
      -- The data is one byte, so byte 5 is one of the checksum
      let asked = withUndo "01" in asked {undoRecord = changed 5 0x01 <$> asked.undoRecord},
      ScanError UndoChecksum 0
    ),
    ( "a block of two transactions with no undo record",
      (spending spentOutput) {undoRecord = Nothing},
      ScanError UndoTxCount 0
    ),
    ( "undo data of no entry for a block of two transactions",
      withUndo "00",
      ScanError UndoTxCount 0
    ),
    ( "undo data of two entries for a block of two transactions, which needs one",
      withUndo ("02" <> "01" <> spentOutput <> "01" <> spentOutput),
      ScanError UndoTxCount 0
    ),
    ( "undo data of one entry for a block of one transaction, which needs none",
      coinbaseOnly {undoRecord = Just (withChecksum parent (hex ("0101" <> spentOutput)))},
      ScanError UndoTxCount 0
    ),
    ( "an entry of two outputs for a transaction of one input",
      withUndo ("01" <> "02" <> spentOutput <> spentOutput),
      ScanError UndoInputCount 1
    ),
    ( "an entry of no output for a transaction of one input",
      withUndo ("01" <> "00"),
      ScanError UndoInputCount 1
    ),
    ( "undo data that ends one byte before the end of its last script",
      spending (T.dropEnd 2 spentOutput),
      -- The 20 bytes of the hash would start at 6
      ScanError UndoTruncated 6
    ),
    ( "undo data that ends after its count of entries",
      withUndo "01",
      ScanError UndoTruncated 1
    ),
    ( "an undo record of no byte but its checksum",
      withUndo "",
      ScanError UndoTruncated 0
    ),
    ( "an undo record of no byte but its checksum, for a block of one transaction",
      coinbaseOnly {undoRecord = Just (withChecksum parent BS.empty)},
      ScanError UndoTruncated 0
    ),
    ( "a byte after the last script of the undo data",
      spending (spentOutput <> "00"),
      ScanError UndoTrailingBytes 26
    ),
    ( "a count of entries of 1 written in 3 bytes, which is not its shortest form",
      withUndo ("fd0100" <> "01" <> spentOutput),
      ScanError UndoBadNumber 0
    ),
    ( "a height that does not fit in 32 bits with its mark: 4,294,967,296",
      spending ("8efefeff00" <> "00" <> "32" <> keyHash),
      ScanError UndoBadNumber 2
    ),
    ( "an amount that does not fit in 64 bits",
      spending ("06" <> "00" <> T.replicate 20 "f" <> "00" <> keyHash),
      ScanError UndoBadNumber 4
    ),
    ( "a spent output with no height, as Bitcoin Core wrote them before version 0.15",
      -- No byte follows a height of 0
      spending ("00" <> "32" <> keyHash),
      ScanError UndoNoHeight 2
    ),
    ( "a spent output of a coinbase with no height",
      spending ("01" <> "32" <> keyHash),
      ScanError UndoNoHeight 2
    ),
    ( "a spent output of height 6 in a block of height 5",
      -- 6 × 2 = 12
      spending ("0c" <> "00" <> "32" <> keyHash),
      ScanError UndoHeightAbove 2
    ),
    ( "a transaction whose two inputs spend 10,000,000,000,000,000,000 satoshis each, which do not sum in 64 bits, at the second output",
      -- 1 and nineteen zeros, compressed as 1 + (10^10 - 1) × 10 + 9 =
      -- 100,000,000,000, which is 81f3c2dacf00 as a VARINT
      (withUndo ("01" <> "02" <> huge <> huge))
        { blockBytes = block [plainTx "00000000", txWith ("02" <> spendingInput "11" <> spendingInput "12") ("01" <> payment) "00000000"],
          headerRoot = "431946bda5cac802787a9ee85a97ef2ca9b84ed4f87bffea5468b37cc8ce5f03"
        },
      -- The second output follows the 29 bytes of the first, which has
      -- an amount of 6 bytes: 2 + 29
      ScanError UndoAmountOverflow 31
    ),
    ( "a transaction that pays 30 coins and spends 20, at the transaction",
      -- 20 coins are 2 and nine zeros, compressed as 1 + 1 × 10 + 9 = 20
      spending ("06" <> "00" <> "14" <> keyHash),
      ScanError NegativeFee 141
    ),
    ( "fees that do not sum in 64 bits, at the transaction that passes them",
      (withUndo ("02" <> "01" <> huge <> "01" <> huge))
        { expectedTxs = 3,
          blockBytes = block [plainTx "00000000", spender "11", spender "12"],
          headerRoot = "01d238fffe5cd8f8bf4eaa09e16935373e597f387d32c9b47f7c97b7533fcafd"
        },
      -- 141 + 83
      ScanError AmountOverflow 224
    ),
    ( "a first transaction number of 4,294,967,294 for two transactions: the second would have the largest number of 32 bits, which is kept free",
      (spending spentOutput) {firstNumber = 4294967294},
      ScanError TxNumberOverflow 0
    ),
    ( "a first transaction number of 4,294,967,296, which does not fit in 32 bits",
      (spending spentOutput) {firstNumber = 4294967296},
      ScanError TxNumberOverflow 0
    ),
    ( "a negative first transaction number",
      (spending spentOutput) {firstNumber = -1},
      ScanError TxNumberOverflow 0
    ),
    ( "a block whose ids do not have the merkle root that is given, at the end of the block",
      (spending spentOutput) {headerRoot = "217fec13248a9f8f423ab8a6c8348c7a98d77ccc6e1b97b514ec47b7f3b0b76b"},
      ScanError WrongRoot 224
    ),
    ( "a block with a byte after its last transaction, as the scan of the ids does",
      (spending spentOutput) {blockBytes = handBlock <> BS.singleton 0},
      ScanError TrailingBytes 224
    ),
    ( "a block that ends one byte before the end of its lock time, as the scan of the ids does",
      (spending spentOutput) {blockBytes = BS.dropEnd 1 handBlock},
      ScanError Truncated 220
    ),
    ( "a count of transactions that no block of this size can have, before any read",
      -- 224 bytes cannot hold four transactions of 60 bytes
      (spending spentOutput) {expectedTxs = 4},
      ScanError WrongTxCount 0
    )
  ]
  where
    huge = "06" <> "00" <> "81f3c2dacf00" <> keyHash

-- | Whether a scan is refused for its undo record.
refusesTheUndo :: Either ScanError BlockRecords -> Bool
refusesTheUndo = \case
  Left refused -> refused.refusal `elem` [UndoTruncated, UndoTxCount, UndoInputCount, UndoBadNumber]
  Right _ -> False

-- | The map of the regtest chain and the blocks of each of its files.
loadPlan :: IO (ChainMap, [FileBlocks])
loadPlan = (,) <$> chainOf blocksFolder <*> filesOf blocksFolder

-- | 'forEachFile' for a check that gives nothing.
forEachFile_ :: Capacity -> (Int -> [Either ScanError BlockRecords] -> [[Either ScanError BlockRecords]] -> IO ()) -> IO ()
forEachFile_ capacity check = () <$ forEachFile capacity check

-- | Runs a check on each regtest file: its number, the records of each
-- block of the main chain in it as the scan of the block alone gives
-- them, in the order of the file, and the blocks of each batch of the
-- scan of the whole file with arrays of this capacity.
forEachFile :: Capacity -> (Int -> [Either ScanError BlockRecords] -> [[Either ScanError BlockRecords]] -> IO a) -> IO [a]
forEachFile capacity check = do
  (chain, files) <- loadPlan
  asked <- map snd <$> loadAsked
  forM files $ \file -> do
    blockBytes <- loadUnmaskedBlockFile file.file
    undoBytes <- loadUnmaskedUndoFile file.file
    let jobs = fileJobs (firstTxNumbers chain) file
    batches <- withRecordScans (addressKinds btcRegTest) recordGroupSize capacity blockBytes undoBytes jobs (mapM (traverse copyRecords) . batchBlocks)
    check file.file [kernelRecords btcRegTest (asked !! fromIntegral job.height) | job <- jobs] batches
