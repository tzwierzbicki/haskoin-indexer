{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Address records written out by hand, each as its bytes in hex and as
-- what it holds, and generated ones: for the tests of the record, of
-- its builder, of its lookup and of the join of two records.
--
-- Nothing here comes from the code under test. The numbers of variable
-- length are worked out in the comments: a number is cut in groups of 7
-- bits, most significant group first, and every byte but the last has
-- its high bit set.
module Haskoin.Indexer.Files.Address.Cases
  ( -- * An address that was paid once and spent once
    spentOnce,
    spentOnceBytes,

    -- * An address with two unspent outputs
    twoUnspent,
    twoUnspentBytes,

    -- * Its record in a recent file, and the two joined
    recentSpend,
    recentSpendBytes,
    joined,
    joinedBytes,

    -- * The same address, when the output of transaction 900 holds tokens
    withTokens,
    withTokensBytes,
    recentTokenSpend,
    recentTokenSpendBytes,
    tokenFundings,
    tokenFundingsMarked,

    -- * Histories of more than one block
    countdown,
    oneBlockBytes,
    twoBlocksBytes,
    threeNewer,
    threeNewerBytes,

    -- * An address with 100,000 unspent outputs
    manyUnspent,

    -- * Generated records
    addressDatas,
    histories,
    outputLists,
    longUnspentDatas,
    joinCases,

    -- * The records of a bucket of the first build
    fundingRecord,
    markedFunding,
    historyRecord,
    spentOnceFunding,
    spentOnceHistory,
    threeFundings,
    threeFundingsMarked,
    oneHistory,
    BucketAddress (..),
    bucketAddresses,
    isUnspentPlace,
    bucketFundings,
    bucketHistories,
  )
where

import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (toLazyByteString, word32BE, word64BE)
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Short qualified as SBS
import Data.List (sort, sortOn)
import Data.Ord (Down (..))
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32, Word64)
import Haskoin.Indexer.Files.Address.Record (AddressData (..), Kind (..), Output (..))
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..))
import Test.QuickCheck (Gen, arbitrary, choose, chooseInt, elements, frequency, listOf, sublistOf, vectorOf)

-- | An address that transaction 200 paid 150,000 satoshis, and that
-- transaction 300 spent: the most common kind.
spentOnce :: AddressData
spentOnce =
  AddressData
    { key = "aabbccddeeff001122334455",
      received = 150000,
      history = VU.fromList [300, 200],
      unspent = VU.empty,
      spent = VU.empty
    }

-- | The 23 bytes of 'spentOnce' in a base file.
spentOnceBytes :: ByteString
spentOnceBytes =
  foldMap
    hex
    [ "aabbccddeeff001122334455",
      -- 10 bytes follow
      "0a",
      -- 2 transactions, no unspent output
      "02" <> "00",
      -- 150,000 = 9 × 16,384 + 19 × 128 + 112: the groups 09, 13 and 70
      "899370",
      -- no balance, as there is no unspent output. The history: 300 =
      -- 0x12c, then 100 less
      "0000012c" <> "64"
    ]

-- | An address that received 25,000 satoshis in transaction 5, 5,000 in
-- transaction 900, which also spent the first output, and 70,000 in
-- transaction 1,000.
twoUnspent :: AddressData
twoUnspent =
  AddressData
    { key = "0102030405060708090a0b0c",
      received = 100000,
      history = VU.fromList [1000, 900, 5],
      unspent = VU.fromList [Output 1000 3 70000, Output 900 0 5000],
      spent = VU.empty
    }

-- | The 60 bytes of 'twoUnspent' in a base file.
twoUnspentBytes :: ByteString
twoUnspentBytes =
  foldMap
    hex
    [ "0102030405060708090a0b0c",
      -- 47 bytes follow: 8 of numbers, 32 of outputs, 7 of history
      "2f",
      -- 3 transactions, 2 unspent outputs
      "03" <> "02",
      -- 100,000 = 6 × 16,384 + 13 × 128 + 32: the groups 06, 0d and 20
      "868d20",
      -- the balance, 75,000 = 4 × 16,384 + 73 × 128 + 120: 04, 49 and 78
      "84c978",
      -- output 3 of the block of transaction 1,000 = 0x3e8: 70,000 =
      -- 0x11170
      "000003e8" <> "00000003" <> "0000000000011170",
      -- output 0 of the block of transaction 900 = 0x384: 5,000 = 0x1388
      "00000384" <> "00000000" <> "0000000000001388",
      -- the history: 1,000, then 100 less, then 895 = 6 × 128 + 127 less
      "000003e8" <> "64" <> "867f"
    ]

-- | The record of the address of 'twoUnspent' in a recent file: after the
-- base was written, transaction 2,000 spent its output of transaction
-- 900.
recentSpend :: AddressData
recentSpend =
  AddressData
    { key = "0102030405060708090a0b0c",
      received = 0,
      history = VU.fromList [2000],
      unspent = VU.empty,
      spent = VU.fromList [Output 900 0 5000]
    }

-- | The 39 bytes of 'recentSpend' in a recent file.
recentSpendBytes :: ByteString
recentSpendBytes =
  foldMap
    hex
    [ "0102030405060708090a0b0c",
      -- 26 bytes follow: 6 of numbers, 16 of one output, 4 of history
      "1a",
      -- 1 transaction, no unspent output, nothing received
      "01" <> "00" <> "00",
      -- 1 output of the base is spent: 5,000 = 39 × 128 + 8
      "01" <> "a708",
      "00000384" <> "00000000" <> "0000000000001388",
      -- the history: 2,000 = 0x7d0
      "000007d0"
    ]

-- | What 'twoUnspent' and 'recentSpend' say together.
joined :: AddressData
joined =
  AddressData
    { key = "0102030405060708090a0b0c",
      received = 100000,
      history = VU.fromList [2000, 1000, 900, 5],
      unspent = VU.fromList [Output 1000 3 70000],
      spent = VU.empty
    }

-- | The 46 bytes of 'joined' in a base file.
joinedBytes :: ByteString
joinedBytes =
  foldMap
    hex
    [ "0102030405060708090a0b0c",
      -- 33 bytes follow: 8 of numbers, 16 of one output, 9 of history
      "21",
      "04" <> "01",
      "868d20",
      -- the balance, 70,000 = 4 × 16,384 + 34 × 128 + 112: 04, 22 and 70
      "84a270",
      "000003e8" <> "00000003" <> "0000000000011170",
      -- the history: 2,000, then 1,000 = 7 × 128 + 104 less, 100 less and
      -- 895 less
      "000007d0" <> "8768" <> "64" <> "867f"
    ]

-- | 'twoUnspent' on Bitcoin Cash, when the output of transaction 900
-- holds tokens: its amount has the mark of the tokens, bit 62, and the
-- sums of the record do not. 5,000 + 2^62 = 5,000 +
-- 4,611,686,018,427,387,904.
withTokens :: AddressData
withTokens =
  AddressData
    { key = "0102030405060708090a0b0c",
      received = 100000,
      history = VU.fromList [1000, 900, 5],
      unspent = VU.fromList [Output 1000 3 70000, Output 900 0 4611686018427392904],
      spent = VU.empty
    }

-- | The 60 bytes of 'withTokens' in a base file: those of
-- 'twoUnspentBytes', with the first byte of the amount of the output of
-- transaction 900 40.
withTokensBytes :: ByteString
withTokensBytes =
  foldMap
    hex
    [ "0102030405060708090a0b0c",
      "2f",
      "03" <> "02",
      -- 100,000 received, and the balance, 75,000
      "868d20",
      "84c978",
      "000003e8" <> "00000003" <> "0000000000011170",
      -- 5,000 = 0x1388, and the mark: 0x4000000000001388
      "00000384" <> "00000000" <> "4000000000001388",
      "000003e8" <> "64" <> "867f"
    ]

-- | 'recentSpend' when the output that it spends holds tokens.
recentTokenSpend :: AddressData
recentTokenSpend =
  AddressData
    { key = "0102030405060708090a0b0c",
      received = 0,
      history = VU.fromList [2000],
      unspent = VU.empty,
      spent = VU.fromList [Output 900 0 4611686018427392904]
    }

-- | The 39 bytes of 'recentTokenSpend' in a recent file: those of
-- 'recentSpendBytes', with the mark in the amount of the output, and not
-- in the sum.
recentTokenSpendBytes :: ByteString
recentTokenSpendBytes =
  foldMap
    hex
    [ "0102030405060708090a0b0c",
      "1a",
      "01" <> "00" <> "00",
      -- 1 output of the base is spent: 5,000 = 39 × 128 + 8
      "01" <> "a708",
      "00000384" <> "00000000" <> "4000000000001388",
      "000007d0"
    ]

-- | The funding records of 'withTokens': 'threeFundings' with the mark of
-- the tokens on the output of transaction 900.
tokenFundings :: ByteString
tokenFundings =
  foldMap
    hex
    [ "0102030405060708090a0b0c" <> "00000005" <> "00000009" <> "00000000000061a8",
      "0102030405060708090a0b0c" <> "00000384" <> "00000000" <> "4000000000001388",
      "0102030405060708090a0b0c" <> "000003e8" <> "00000003" <> "0000000000011170"
    ]

-- | 'tokenFundings' with the marks of the unspent outputs of
-- 'threeFundingsMarked': the output of transaction 900 has both marks,
-- 80 + 40 = c0.
tokenFundingsMarked :: ByteString
tokenFundingsMarked =
  foldMap
    hex
    [ "0102030405060708090a0b0c" <> "00000005" <> "00000009" <> "00000000000061a8",
      "0102030405060708090a0b0c" <> "00000384" <> "00000000" <> "c000000000001388",
      "0102030405060708090a0b0c" <> "000003e8" <> "00000003" <> "8000000000011170"
    ]

-- | An address that received 1 satoshi, with this many transactions: the
-- numbers from this count down to 1.
countdown :: Int -> AddressData
countdown count =
  AddressData {key = "111111111111111111111111", received = 1, history = VU.fromList (reverse [1 .. fromIntegral count]), unspent = VU.empty, spent = VU.empty}

-- | The bytes of @countdown 1024@: one block, and no table.
oneBlockBytes :: ByteString
oneBlockBytes =
  foldMap
    hex
    [ "111111111111111111111111",
      -- 1,031 = 8 × 128 + 7 bytes follow: 4 of numbers, and the block
      "8807",
      -- 1,024 = 8 × 128 transactions, no unspent output, 1 received
      "8800" <> "00" <> "01",
      -- the newest number, 1,024 = 0x400
      "00000400"
    ]
    -- then 1,023 times 1 less
    <> BS.replicate 1023 1

-- | The bytes of @countdown 1025@: a table of two blocks, the block of
-- the newest transaction, and the block of the 1,024 oldest.
twoBlocksBytes :: ByteString
twoBlocksBytes =
  foldMap
    hex
    [ "111111111111111111111111",
      -- 1,047 = 8 × 128 + 23 bytes follow: 4 of numbers, 12 of table, 4
      -- of the first block and 1,027 of the second
      "8817",
      -- 1,025 = 8 × 128 + 1 transactions
      "8801" <> "00" <> "01",
      -- the table: the block that starts with 1,025 = 0x401 has 4 bytes,
      -- and the one that starts with 1,024 has 1,027 = 0x403
      "00000401" <> "0004",
      "00000400" <> "0403",
      -- the two blocks
      "00000401",
      "00000400"
    ]
    <> BS.replicate 1023 1

-- | The transactions of @countdown 1024@, and three newer ones: 4,000,
-- 4,990 and 5,000.
threeNewer :: AddressData
threeNewer =
  AddressData {key = "111111111111111111111111", received = 1, history = VU.fromList ([5000, 4990, 4000] <> reverse [1 .. 1024]), unspent = VU.empty, spent = VU.empty}

-- | The bytes of 'threeNewer': the three newest transactions are a block.
threeNewerBytes :: ByteString
threeNewerBytes =
  foldMap
    hex
    [ "111111111111111111111111",
      -- 1,050 = 8 × 128 + 26 bytes follow: 4 of numbers, 12 of table, 7
      -- of the first block and 1,027 of the second
      "881a",
      -- 1,027 = 8 × 128 + 3 transactions
      "8803" <> "00" <> "01",
      -- the table: the block that starts with 5,000 = 0x1388 has 7 bytes
      "00001388" <> "0007",
      "00000400" <> "0403",
      -- 5,000, then 10 less, then 990 = 7 × 128 + 94 less
      "00001388" <> "0a" <> "875e",
      "00000400"
    ]
    <> BS.replicate 1023 1

-- | An address with 100,000 unspent outputs of 1,000 satoshis: outputs 7
-- and 8 of the block of transaction 1,000,000 − 3 × N, for N from 0 to
-- 49,999 (1,000,000 − 3 × 49,999 = 850,003). Its history is these 50,000
-- transactions. Its outputs take 1.6 MB, far more than a block of a
-- file: a search among them takes several reads.
manyUnspent :: AddressData
manyUnspent =
  AddressData
    { key = AddressKey (SBS.pack (replicate 12 0x55)),
      received = 100000000,
      history = VU.fromList txs,
      unspent = VU.fromList [Output tx position 1000 | tx <- txs, position <- [7, 8]],
      spent = VU.empty
    }
  where
    txs = [1000000, 999997 .. 850003]

-- | Records of a kind of file: a history of a few transactions, or of up
-- to 3,000, which is three blocks, and outputs in their order. A record
-- of the base has no spent output.
addressDatas :: Kind -> Gen AddressData
addressDatas kind = do
  key <- AddressKey . SBS.pack <$> vectorOf 12 arbitrary
  received <- arbitrary
  history <- histories
  unspent <- outputLists
  spent <- if kind == Recent then outputLists else pure VU.empty
  pure AddressData {key, received, history, unspent, spent}

-- | Histories, newest first: a few transactions, or up to 3,000. The
-- numbers are a few apart, or millions.
histories :: Gen (VU.Vector Word32)
histories = do
  count <- frequency [(6, chooseInt (1, 5)), (1, chooseInt (1000, 1100)), (1, chooseInt (1, 3000))]
  steps <- vectorOf count (frequency [(5, choose (1, 200)), (2, choose (1, 30000)), (1, choose (1, 1000000))])
  pure (VU.fromList (reverse (scanl1 (+) steps)))

-- | Lists of outputs in the order of an address record: by falling
-- transaction number, and those of one transaction by rising position.
outputLists :: Gen (VU.Vector Output)
outputLists = do
  places <- Set.toList . Set.fromList <$> listOf ((,) <$> choose (0, 50) <*> choose (0, 5))
  amounts <- vectorOf (length places) (choose (0, 2100000000000000))
  pure (VU.fromList [Output tx position amount | ((tx, position), amount) <- zip (sortOn (\(tx, position) -> (Down tx, position)) places) amounts])

-- | Records of the base with 100 to 9,000 unspent outputs: 100 to 3,000
-- transactions, 1 to 5 numbers apart, with 1 to 3 outputs each. A search
-- of such a list for a start takes several reads of 256 outputs.
longUnspentDatas :: Gen AddressData
longUnspentDatas = do
  AddressData {key, received, history} <- addressDatas Base
  count <- chooseInt (100, 3000)
  txs <- reverse . scanl1 (+) <$> vectorOf count (choose (1, 5))
  sizes <- vectorOf count (choose (1, 3))
  amounts <- vectorOf (3 * count) (choose (0, 2100000000000000))
  let places = [(tx, position) | (tx, size) <- zip txs sizes, position <- [0 .. size - 1]]
      unspent = VU.fromList [Output tx position amount | ((tx, position), amount) <- zip places amounts]
  pure AddressData {key, received, history, unspent, spent = VU.empty}

-- | A record of the base and a record of the recent file of the same
-- address, which a join takes: the recent transactions are above those of
-- the base, a few or enough to fill one or two blocks; the recent outputs
-- are above those of the base, whose transactions are 50 at most; and the
-- recent record spends some of the unspent outputs of the base.
joinCases :: Gen (AddressData, AddressData)
joinCases = do
  base <- addressDatas Base
  let top = VU.head base.history
  count <- frequency [(4, chooseInt (1, 5)), (1, chooseInt (1000, 2100))]
  steps <- vectorOf count (choose (1, 1000))
  unspent <- outputLists
  spent <- sublistOf (VU.toList base.unspent)
  received <- choose (0, 2100000000000000)
  let recent =
        AddressData
          { key = base.key,
            received,
            history = VU.fromList (reverse (drop 1 (scanl (+) top steps))),
            unspent = VU.map (\output -> Output (output.tx + top + 51) output.position output.amount) unspent,
            spent = VU.fromList spent
          }
  pure (base, recent)

-- | A funding record of a bucket, 28 bytes: the key in hex, the
-- transaction number, the position of the output in its block, and the
-- amount.
fundingRecord :: Text -> Word32 -> Word32 -> Word64 -> ByteString
fundingRecord key tx position amount = hex key <> BL.toStrict (toLazyByteString (word32BE tx <> word32BE position <> word64BE amount))

-- | The same record with the mark of an unspent output: the most
-- significant bit of its amount, which is bit 63.
markedFunding :: Text -> Word32 -> Word32 -> Word64 -> ByteString
markedFunding key tx position amount = fundingRecord key tx position (amount .|. 1 `shiftL` 63)

-- | A history record of a bucket, 16 bytes: the key in hex, and the
-- transaction number.
historyRecord :: Text -> Word32 -> ByteString
historyRecord key tx = hex key <> BL.toStrict (toLazyByteString (word32BE tx))

-- | The funding record of 'spentOnce': output 1 of the block of
-- transaction 200 = 0xc8 pays 150,000 = 0x249f0.
spentOnceFunding :: ByteString
spentOnceFunding = hex ("aabbccddeeff001122334455" <> "000000c8" <> "00000001" <> "00000000000249f0")

-- | A history record of 'spentOnce': an input of transaction 300 = 0x12c.
spentOnceHistory :: ByteString
spentOnceHistory = hex ("aabbccddeeff001122334455" <> "0000012c")

-- | The funding records of 'twoUnspent', sorted: 25,000 = 0x61a8 in
-- transaction 5, 5,000 = 0x1388 in transaction 900 = 0x384, and 70,000 =
-- 0x11170 in transaction 1,000 = 0x3e8.
threeFundings :: ByteString
threeFundings =
  foldMap
    hex
    [ "0102030405060708090a0b0c" <> "00000005" <> "00000009" <> "00000000000061a8",
      "0102030405060708090a0b0c" <> "00000384" <> "00000000" <> "0000000000001388",
      "0102030405060708090a0b0c" <> "000003e8" <> "00000003" <> "0000000000011170"
    ]

-- | The same records with the marks of 'twoUnspent': the outputs of
-- transactions 900 and 1,000 are unspent, so the first byte of their
-- amount is 80.
threeFundingsMarked :: ByteString
threeFundingsMarked =
  foldMap
    hex
    [ "0102030405060708090a0b0c" <> "00000005" <> "00000009" <> "00000000000061a8",
      "0102030405060708090a0b0c" <> "00000384" <> "00000000" <> "8000000000001388",
      "0102030405060708090a0b0c" <> "000003e8" <> "00000003" <> "8000000000011170"
    ]

-- | The history record of 'twoUnspent': an input of transaction 900
-- spends the output of transaction 5.
oneHistory :: ByteString
oneHistory = hex ("0102030405060708090a0b0c" <> "00000384")

-- | An address of a generated bucket: its key, the outputs that pay it,
-- by rising transaction and position, and the transaction of each input
-- that spends from it, rising, some of them several times.
data BucketAddress = BucketAddress
  { key :: ByteString,
    funded :: [(Word32, Word32, Word64)],
    spending :: [Word32]
  }
  deriving (Eq, Show)

-- | Whether a generated output is unspent: a rule on its transaction
-- and its position, so that a test and the marks of the records say the
-- same with no table.
isUnspentPlace :: Word32 -> Word32 -> Bool
isUnspentPlace tx position = (tx + position) `mod` 3 == 0

-- | The addresses of a bucket, by rising key: up to 6, with keys that
-- often share their first bytes. Most have a few outputs and inputs,
-- and some have up to 1,500, which is more than a block of a history.
-- The transaction numbers are close, so one transaction often pays an
-- address twice, or pays it and spends from it.
bucketAddresses :: Gen [BucketAddress]
bucketAddresses = do
  count <- chooseInt (0, 6)
  keys <- Set.toList . Set.fromList <$> vectorOf count (BS.pack <$> vectorOf 12 (elements [0, 1, 255]))
  mapM address keys
  where
    address key = do
      size <- frequency [(12, chooseInt (1, 4)), (1, chooseInt (1000, 1500))]
      places <- Set.toList . Set.fromList <$> vectorOf size ((,) <$> choose (0, fromIntegral (3 * size)) <*> choose (0, 3))
      amounts <- vectorOf (length places) (frequency [(4, choose (0, 100000)), (1, choose (0, 2100000000000000))])
      spends <- frequency [(1, pure 0), (2, chooseInt (0, 2 * size))]
      spending <- sort <$> vectorOf spends (choose (0, fromIntegral (3 * size)))
      pure BucketAddress {key, funded = [(tx, position, amount) | ((tx, position), amount) <- zip places amounts], spending}

-- | The funding records of generated addresses, as a sorted bucket has
-- them. With marks, an output that 'isUnspentPlace' accepts has the
-- most significant bit of its amount set.
bucketFundings :: Bool -> [BucketAddress] -> ByteString
bucketFundings marks addresses =
  BS.concat
    [ address.key <> BL.toStrict (toLazyByteString (word32BE tx <> word32BE position <> word64BE (if marks && isUnspentPlace tx position then amount .|. 1 `shiftL` 63 else amount)))
    | address <- addresses,
      (tx, position, amount) <- address.funded
    ]

-- | The history records of generated addresses, as a sorted bucket has
-- them.
bucketHistories :: [BucketAddress] -> ByteString
bucketHistories addresses = BS.concat [address.key <> BL.toStrict (toLazyByteString (word32BE tx)) | address <- addresses, tx <- address.spending]
