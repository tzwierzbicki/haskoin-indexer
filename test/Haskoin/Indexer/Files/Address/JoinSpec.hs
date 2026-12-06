{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The join of the record of an address in the base file and its record
-- in the recent file: on the two records written out by hand, and on
-- small lists.
module Haskoin.Indexer.Files.Address.JoinSpec (spec) where

import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32)
import Haskoin.Indexer.Files.Address.Cases
import Haskoin.Indexer.Files.Address.Join
import Haskoin.Indexer.Files.Address.Lookup (Page (..), newest)
import Haskoin.Indexer.Files.Address.Record
import Haskoin.Indexer.Hex (hex)
import Test.Hspec
import Test.QuickCheck (forAll, (===))

spec :: Spec
spec = do
  describe "joinTotals" $ do
    it "adds the transactions and what was received, and takes the spent output from the count and from the balance" $
      -- 3 + 1 transactions, 2 - 1 unspent outputs, 75,000 - 5,000
      (joinTotals . Just <$> baseStart <*> recentStart)
        `shouldBe` Right (Right (Just (Totals {txCount = 4, unspentCount = 1, balance = 70000, received = 100000})))
    it "gives the totals of the base record to an address without a recent record" $
      (\base -> joinTotals (Just base) Nothing) <$> baseStart
        `shouldBe` Right (Right (Just (Totals {txCount = 3, unspentCount = 2, balance = 75000, received = 100000})))
    it "gives the totals of the recent record to an address that the base does not have" $
      -- The record of 23 bytes, as a recent file has it for an address
      -- that is new since the base was written
      joinTotals Nothing . Just <$> (decodeStart Recent =<< encodeRecord Recent spentOnce)
        `shouldBe` Right (Right (Just (Totals {txCount = 2, unspentCount = 0, balance = 0, received = 150000})))
    it "gives no totals to an address that neither file has" $
      joinTotals Nothing Nothing `shouldBe` Right Nothing
    it "refuses a recent record that spends an output when the base has no record" $
      (joinTotals Nothing <$> recentStart) `shouldSatisfy` either (const False) isLeft
    it "refuses a recent record that spends a larger amount than the balance of the base record" $
      -- The record of 23 bytes has no balance
      (joinTotals . Just <$> decodeStart Base spentOnceBytes <*> recentStart) `shouldSatisfy` either (const False) isLeft

  describe "withoutSpent" $ do
    it "takes the spent output out of the bytes of the unspent outputs of the base" $
      kept [Output 900 0 5000] [output1000, output900] `shouldBe` Right output1000
    it "takes out several outputs, of one transaction and of another" $
      kept [Output 20 2 400, Output 10 1 100] [output20at0, output20at2, output10at1, output10at4]
        `shouldBe` Right (output20at0 <> output10at4)
    it "leaves the bytes as they are when nothing is spent" $
      kept [] [output1000] `shouldBe` Right output1000
    it "refuses a spent output that the base does not have" $
      kept [Output 950 0 5000] [output1000, output900] `shouldSatisfy` isLeft
    it "refuses a spent output with another amount than the base has" $
      kept [Output 900 0 5001] [output1000, output900] `shouldSatisfy` isLeft

  describe "newestOfBoth" $ do
    it "takes a page from the recent part alone, and does not read the base, when the recent part fills it" $
      paged (newest 2) `shouldReturn` ([9, 8], 0)
    it "does not read the base when the recent part has exactly as many entries as the page" $
      paged (newest 3) `shouldReturn` ([9, 8, 7], 0)
    it "goes on with the base when the recent part does not fill the page" $
      paged (newest 5) `shouldReturn` ([9, 8, 7, 5, 4], 1)
    it "leaves out entries of the recent part, then takes from both" $
      paged (Page Nothing 2 3) `shouldReturn` ([7, 5, 4], 1)
    it "leaves out all the recent part and some of the base" $
      -- 4 to leave out: the three recent entries and one of the base
      paged (Page Nothing 4 2) `shouldReturn` ([4, 3], 1)
    it "starts in the base for a start below the recent part" $
      paged (Page (Just 4) 1 2) `shouldReturn` ([3, 2], 1)
    it "gives everything for the largest limit" $
      paged (Page Nothing 0 maxBound) `shouldReturn` ([9, 8, 7, 5, 4, 3, 2, 1], 1)

  describe "joinRecords" $ do
    it "joins the record of the base and the record of the recent file into the 46 bytes of one base record" $
      joinRecords twoUnspentBytes recentSpendBytes `shouldBe` Right joinedBytes
    it "takes out of the base an output of tokens that the recent record spends, and its amount without the mark out of the balance" $
      -- What remains is the record of the base and recent records
      -- without tokens: 75,000 - 5,000 = 70,000
      joinRecords withTokensBytes recentTokenSpendBytes `shouldBe` Right joinedBytes
    it "puts the unspent outputs of the recent record first" $
      fmap (\address -> address.unspent) (joinedWith (recentWith [2000] [Output 2000 1 300] []))
        `shouldBe` Right (VU.fromList [Output 2000 1 300, Output 1000 3 70000, Output 900 0 5000])
    it "adds what the recent blocks paid to the total received" $
      fmap (\address -> address.received) (joinedWith (recentWith [2000] [Output 2000 1 300] []))
        `shouldBe` Right 100300
    it "keeps the older block of a long history, and puts the new transactions in its newest block" $
      -- The base has the transactions 1,025 down to 1. The recent blocks
      -- add 5,000 and 4,990, which join 1,025 in the newest block.
      joinRecords twoBlocksBytes (foldMap hex ["111111111111111111111111", "09", "02" <> "00" <> "00" <> "00", "00001388" <> "0a"])
        `shouldBe` Right
          ( foldMap
              hex
              [ "111111111111111111111111",
                -- 1,050 = 8 × 128 + 26 bytes follow: 4 of numbers, 12 of
                -- table, 7 of the first block and 1,027 of the second
                "881a",
                -- 1,027 = 8 × 128 + 3 transactions
                "8803" <> "00" <> "01",
                -- the table: the newest block starts with 5,000 = 0x1388
                -- and has 7 bytes, the older one is as before
                "00001388" <> "0007" <> "00000400" <> "0403",
                -- 5,000, then 10 less, then 3,965 = 30 × 128 + 125 less
                "00001388" <> "0a" <> "9e7d",
                "00000400"
              ]
              <> BS.replicate 1023 1
          )
    it "starts a table of blocks when the new transactions come above a full block" $
      -- The base has one block of 1,024 transactions, and no table. The
      -- recent blocks add 5,000, 4,990 and 4,000: 10 and 990 = 7 × 128 +
      -- 94 apart.
      joinRecords oneBlockBytes (foldMap hex ["111111111111111111111111", "0b", "03" <> "00" <> "00" <> "00", "00001388" <> "0a" <> "875e"])
        `shouldBe` Right threeNewerBytes
    it "writes the bytes that a first build writes for what both records say, whatever their lists" $
      forAll joinCases $ \(base, recent) ->
        (joinRecords <$> encodeRecord Base base <*> encodeRecord Recent recent >>= id)
          === encodeRecord
            Base
            AddressData
              { key = base.key,
                received = base.received + recent.received,
                history = recent.history <> base.history,
                unspent = recent.unspent <> VU.filter (`VU.notElem` recent.spent) base.unspent,
                spent = VU.empty
              }
    it "refuses two records of two addresses" $
      joinRecords spentOnceBytes recentSpendBytes `shouldSatisfy` isLeft
    it "refuses a recent history that is not above the base history" $
      joinedWith (recentWith [1000] [] []) `shouldSatisfy` isLeft
    it "refuses a recent record that spends an output that the base record does not have" $
      joinedWith (recentWith [2000] [] [Output 5 9 25000]) `shouldSatisfy` isLeft

  describe "joinPart" $ do
    it "gives one record to an address of both files, and passes on the record of an address that only the base has" $
      joinPart (const 0) (twoUnspentBytes <> spentOnceBytes) recentSpendBytes `shouldBe` Right (joinedBytes <> spentOnceBytes)
    it "writes as a base record the recent record of a new address, at its place in the order of the keys" $
      joinPart (const 0) spentOnceBytes newAddressRecent `shouldBe` Right (newAddressBase <> spentOnceBytes)
    it "writes the recent records that are after the last record of the base" $
      -- The record of 23 bytes as a recent file has it: one more byte 00
      -- for the count of spent outputs, so 11 bytes follow the size
      joinPart (const 0) twoUnspentBytes (foldMap hex ["aabbccddeeff001122334455", "0b", "02" <> "00", "899370", "00", "0000012c" <> "64"])
        `shouldBe` Right (twoUnspentBytes <> spentOnceBytes)
    it "gives the records of the base as they are when the recent file has none" $
      joinPart (const 0) (twoUnspentBytes <> spentOnceBytes) "" `shouldBe` Right (twoUnspentBytes <> spentOnceBytes)
    it "starts the search of a key where the function says, and copies the base records before it" $
      -- The record of 60 bytes of twoUnspent is first: a search that
      -- starts at its end finds the place of key 0b0b..., before aabb...
      joinPart (const 60) (twoUnspentBytes <> spentOnceBytes) (otherKey <> BS.drop 12 newAddressRecent)
        `shouldBe` Right (twoUnspentBytes <> otherKey <> BS.drop 12 newAddressBase <> spentOnceBytes)
    it "refuses a recent record that spends an output of an address that the base does not have" $
      joinPart (const 0) spentOnceBytes recentSpendBytes `shouldSatisfy` isLeft
    it "refuses a recent record that spends an output that its base record does not have" $
      -- The base record of the same address, after the join: the output
      -- of transaction 900 is no longer in it
      joinPart (const 0) (joinedBytes <> spentOnceBytes) recentSpendBytes `shouldSatisfy` isLeft
    it "refuses recent records whose keys do not rise" $
      joinPart (const 0) spentOnceBytes (newAddressRecent <> newAddressRecent) `shouldSatisfy` isLeft
    it "refuses a recent record that the part cuts short" $
      joinPart (const 0) spentOnceBytes (BS.take 20 newAddressRecent) `shouldSatisfy` isLeft
  where
    -- An address that the blocks after the base paid 5,000 satoshis in
    -- transaction 2,000 = 0x7d0, and that transaction 2,001 spent: its
    -- record in the recent file, with a count of 0 spent outputs of the
    -- base, and its record in a base file, which is one byte shorter
    newAddressRecent = foldMap hex ["0102030405060708090a0b0c", "0a", "02" <> "00", "a708", "00", "000007d1" <> "01"]
    newAddressBase = foldMap hex ["0102030405060708090a0b0c", "09", "02" <> "00", "a708", "000007d1" <> "01"]
    -- A key between those of twoUnspent and spentOnce
    otherKey = hex "0b0b0b0b0b0b0b0b0b0b0b0b"
    baseStart = decodeStart Base twoUnspentBytes
    recentStart = Just <$> decodeStart Recent recentSpendBytes
    -- A record of the recent file for the address of 'twoUnspent': its
    -- history, its unspent outputs, which pay 300 satoshis, and the
    -- outputs of the base that it spends
    recentWith history unspent spent =
      AddressData {key = "0102030405060708090a0b0c", received = 300 * fromIntegral (length unspent), history = VU.fromList history, unspent = VU.fromList unspent, spent = VU.fromList spent}
    -- What the join of twoUnspent and a recent record holds
    joinedWith recent = fmap fst . decodeRecord Base =<< joinRecords twoUnspentBytes =<< encodeRecord Recent recent
    -- The bytes that withoutSpent keeps of the bytes of a list of
    -- outputs, in one string
    kept spent unspent = BS.concat <$> withoutSpent (VU.fromList spent) (BS.concat unspent)
    -- Outputs as a list of a record has them: the transaction, the
    -- position in its block and the amount
    output1000 = hex ("000003e8" <> "00000003" <> "0000000000011170") -- 70,000 = 0x11170
    output900 = hex ("00000384" <> "00000000" <> "0000000000001388") -- 5,000 = 0x1388
    output20at0 = hex ("00000014" <> "00000000" <> "000000000000012c") -- 300
    output20at2 = hex ("00000014" <> "00000002" <> "0000000000000190") -- 400
    output10at1 = hex ("0000000a" <> "00000001" <> "0000000000000064") -- 100
    output10at4 = hex ("0000000a" <> "00000004" <> "00000000000000c8") -- 200
    -- A page of a list whose recent part is 9, 8, 7 and whose base part
    -- is 5 to 1, and how many times the base part was read
    paged :: Page -> IO ([Word32], Int)
    paged page = do
      baseReads <- newIORef (0 :: Int)
      let part numbers p = take p.limit (drop p.skip (filter (\n -> maybe True (n <=) p.from) numbers))
      entries <- newestOfBoth (pure . part [9, 8, 7]) (\p -> modifyIORef' baseReads (+ 1) >> pure (part [5, 4, 3, 2, 1] p)) page
      (,) entries <$> readIORef baseReads
