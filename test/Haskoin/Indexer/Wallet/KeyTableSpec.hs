{-# LANGUAGE OverloadedStrings #-}

module Haskoin.Indexer.Wallet.KeyTableSpec (spec) where

import Data.ByteString qualified as BS
import Data.ByteString.Short qualified as SBS
import Data.Serialize (putWord32be, putWord64be, runPut)
import Data.Word (Word32)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..))
import Haskoin.Indexer.Wallet.KeyTable
import Test.Hspec

spec :: Spec
spec = do
  describe "firstRank" $ do
    it "finds a key at the rank at which it was added: the third of 100 at rank 2" $
      let (a, b, c) = keyWords (keyAt 2) in firstRank hundred a b c `shouldBe` 2
    it "misses a key that was not added, with -1" $
      let (a, b, c) = keyWords (keyAt 100) in firstRank hundred a b c `shouldBe` (-1)
    it "finds a key from its bytes in a string, wherever they are: the 58th at rank 57" $
      let (a, b, c) = bytesWords ("xyz" <> SBS.fromShort (unKey (keyAt 57))) 3 in firstRank hundred a b c `shouldBe` 57
  describe "ranksOf" $
    it "gives both ranks of a key that was added twice: 1 and 4" $
      ranksOf (insertKeys emptyTable (map keyWords [keyAt 0, keyAt 1, keyAt 2, keyAt 3, keyAt 1])) (keyWords (keyAt 1)) `shouldMatchList` [1, 4]
  describe "memberKey" $
    it "says that a table holds each of its keys and no other" $
      (all (memberKey hundred) (map keyAt [0 .. 99]), any (memberKey hundred) (map keyAt [100 .. 199])) `shouldBe` (True, False)
  describe "tableBytes" $
    it "holds 100,001 keys in 3,297,164 bytes" $
      -- 12 bytes of words a key: 1,200,012; and 262,144 slots, the power
      -- of two at least twice 100,001, of 8 bytes: 2,097,152
      tableBytes (insertKeys emptyTable (map (keyWords . keyAt) [0 .. 100000])) `shouldBe` 3297164
  describe "wordsKey" $
    it "gives back the key of its words" $
      wordsKey (keyWords (keyAt 7)) `shouldBe` keyAt 7
  describe "insertBytes" $ do
    it "gives the keys of strings the ranks of their order: the 58th of 100, in the second of two strings, at rank 57" $
      let table = insertBytes emptyTable [packKeys (map keyAt [0 .. 49]), packKeys (map keyAt [50 .. 99])]
          (a, b, c) = keyWords (keyAt 57)
       in firstRank table a b c `shouldBe` 57
    it "adds after the keys that the table holds: key 12 at rank 12 after keys 0 to 9" $
      let table = insertBytes (insertKeys emptyTable (map (keyWords . keyAt) [0 .. 9])) [packKeys (map keyAt [10 .. 19])]
          (a, b, c) = keyWords (keyAt 12)
       in firstRank table a b c `shouldBe` 12
    it "holds 100,001 keys in 3,297,164 bytes, as from their words" $
      -- 12 bytes a key: 1,200,012; 262,144 slots of 8 bytes: 2,097,152
      tableBytes (insertBytes emptyTable [packKeys (map keyAt [0 .. 100000])]) `shouldBe` 3297164
  describe "packKeys" $
    it "gives 12 bytes a key in their order: the second key of three at bytes 12 to 23" $
      -- keyAt 1: 2654435761 = 0x9e3779b1, big-endian, then 1 in 8 bytes
      BS.take 12 (BS.drop 12 (packKeys (map keyAt [0, 1, 2]))) `shouldBe` BS.pack [0x9e, 0x37, 0x79, 0xb1, 0, 0, 0, 0, 0, 0, 0, 1]
  where
    hundred = insertKeys emptyTable (map (keyWords . keyAt) [0 .. 99])

-- | A key of 12 bytes for a number, its first word spread as the first
-- bytes of a SHA-256 are.
keyAt :: Word32 -> AddressKey
keyAt n = AddressKey (SBS.toShort (runPut (putWord32be (n * 2654435761) >> putWord64be (fromIntegral n))))

-- | The bytes of a key.
unKey :: AddressKey -> SBS.ShortByteString
unKey (AddressKey bytes) = bytes
