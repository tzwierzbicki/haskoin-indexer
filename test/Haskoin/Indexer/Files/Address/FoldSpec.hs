{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The records of the recent address file after a fold, on the records
-- written out by hand: the address of 'twoUnspent' in the base, whose
-- recent record 'recentSpend' says that transaction 2000 spent its output
-- of transaction 900. Each fold here starts at transaction 3000.
module Haskoin.Indexer.Files.Address.FoldSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Data.Vector.Unboxed qualified as VU
import Haskoin.Indexer.Files.Address.Cases (recentSpendBytes, spentOnceBytes)
import Haskoin.Indexer.Files.Address.Fold (Changes (..), foldPart)
import Haskoin.Indexer.Files.Address.Record (AddressData (..), Kind (..), Output (..), decodeRecord, encodeRecord)
import Test.Hspec

spec :: Spec
spec = describe "foldPart" $ do
  it "keeps the record of an address that the fold does not touch, byte for byte" $
    foldPart 3000 recentSpendBytes [] `shouldBe` Right recentSpendBytes
  it "keeps the records around a record that it adds, byte for byte" $
    -- The key 0a0b... falls between 0102... and aabb..., the key of
    -- spentOnceBytes
    fmap (\bytes -> (recentSpendBytes `BS.isPrefixOf` bytes, spentOnceBytes `BS.isSuffixOf` bytes)) (foldPart 3000 (recentSpendBytes <> spentOnceBytes) [paid "0a0b0c0d0e0f101112131415"])
      `shouldBe` Right (True, True)
  it "refuses a part that ends inside a record that it walks" $
    foldPart 3000 (BS.take 20 recentSpendBytes) [paid "ffeeddccbbaa998877665544"] `shouldSatisfy` isLeft
  it "adds an output of the base that the fold spends to the spent outputs of the record" $
    -- Transaction 3001 spends the output 3 of transaction 1000, 70,000
    -- satoshis, which the base holds as unspent
    folded [Changes {key = "0102030405060708090a0b0c", funded = [], spent = [(Output 1000 3 70000, 3001)]}] [recentSpendBytes]
      `shouldBe` Right
        [ AddressData
            { key = "0102030405060708090a0b0c",
              received = 0,
              history = VU.fromList [3001, 2000],
              unspent = VU.empty,
              spent = VU.fromList [Output 1000 3 70000, Output 900 0 5000]
            }
        ]
  it "takes an unspent output of the record that the fold spends out of the unspent outputs, and not into the spent outputs of the base" $
    -- Transaction 2500, after the base and before the fold, paid 8,000
    -- satoshis; transaction 3001 spends them
    recordsOf [AddressData {key = "0102030405060708090a0b0c", received = 8000, history = VU.fromList [2500], unspent = VU.fromList [Output 2500 0 8000], spent = VU.empty}]
      >>= \records ->
        folded [Changes {key = "0102030405060708090a0b0c", funded = [], spent = [(Output 2500 0 8000, 3001)]}] records
          `shouldBe` Right
            [ AddressData
                { key = "0102030405060708090a0b0c",
                  received = 8000,
                  history = VU.fromList [3001, 2500],
                  unspent = VU.empty,
                  spent = VU.empty
                }
            ]
  it "gives an address that the fold pays and spends again a record with no unspent output and no spent output of the base" $
    -- Transaction 3000 pays 4,000 satoshis, and transaction 3002 spends
    -- them
    folded [Changes {key = "aabbccddeeff001122334455", funded = [Output 3000 1 4000], spent = [(Output 3000 1 4000, 3002)]}] []
      `shouldBe` Right
        [ AddressData
            { key = "aabbccddeeff001122334455",
              received = 4000,
              history = VU.fromList [3002, 3000],
              unspent = VU.empty,
              spent = VU.empty
            }
        ]
  it "puts the outputs that the fold pays before the unspent outputs of the record, newest first" $
    recordsOf [AddressData {key = "0102030405060708090a0b0c", received = 8000, history = VU.fromList [2500], unspent = VU.fromList [Output 2500 0 8000], spent = VU.empty}]
      >>= \records ->
        folded [Changes {key = "0102030405060708090a0b0c", funded = [Output 3000 2 100, Output 3004 0 200], spent = []}] records
          `shouldBe` Right
            [ AddressData
                { key = "0102030405060708090a0b0c",
                  -- 8,000 + 100 + 200
                  received = 8300,
                  history = VU.fromList [3004, 3000, 2500],
                  unspent = VU.fromList [Output 3004 0 200, Output 3000 2 100, Output 2500 0 8000],
                  spent = VU.empty
                }
            ]
  it "keeps the mark of the tokens in the amounts of the outputs that the fold pays and spends, and adds what it pays without the mark to what the address received" $
    -- The address has no recent record. Transaction 3000 pays it 4,000
    -- satoshis and tokens, and transaction 3001 spends its output of
    -- transaction 900 in the base, 5,000 satoshis and tokens. 4,000 + 2^62
    -- = 4,611,686,018,427,391,904, and 5,000 + 2^62 =
    -- 4,611,686,018,427,392,904
    folded [Changes {key = "0102030405060708090a0b0c", funded = [Output 3000 1 4611686018427391904], spent = [(Output 900 0 4611686018427392904, 3001)]}] []
      `shouldBe` Right
        [ AddressData
            { key = "0102030405060708090a0b0c",
              received = 4000,
              history = VU.fromList [3001, 3000],
              unspent = VU.fromList [Output 3000 1 4611686018427391904],
              spent = VU.fromList [Output 900 0 4611686018427392904]
            }
        ]
  it "puts the record of a new address among the records before in the order of the keys" $
    -- 0001... comes before 0102..., and ffee... after it
    fmap (map (\address -> address.key)) (folded [paid "000102030405060708090a0b", paid "ffeeddccbbaa998877665544"] [recentSpendBytes])
      `shouldBe` Right ["000102030405060708090a0b", "0102030405060708090a0b0c", "ffeeddccbbaa998877665544"]
  it "refuses changes whose keys do not rise" $
    foldPart 3000 recentSpendBytes [paid "ffeeddccbbaa998877665544", paid "000102030405060708090a0b"] `shouldSatisfy` isLeft
  where
    -- The records after the fold, decoded
    folded changes records = decodedAll =<< foldPart 3000 (BS.concat records) changes
    decodedAll :: ByteString -> Either String [AddressData]
    decodedAll bytes
      | BS.null bytes = Right []
      | otherwise = decodeRecord Recent bytes >>= \(address, rest) -> (address :) <$> decodedAll rest
    recordsOf addresses = either fail pure (mapM (encodeRecord Recent) addresses)
    paid key = Changes {key, funded = [Output 3000 0 1000], spent = []}
