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

    -- * Generated records
    addressDatas,
    histories,
    outputLists,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString.Short qualified as SBS
import Data.List (sortOn)
import Data.Ord (Down (..))
import Data.Set qualified as Set
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32)
import Haskoin.Indexer.Files.Address.Record (AddressData (..), Kind (..), Output (..))
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..))
import Test.QuickCheck (Gen, arbitrary, choose, chooseInt, frequency, listOf, vectorOf)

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
