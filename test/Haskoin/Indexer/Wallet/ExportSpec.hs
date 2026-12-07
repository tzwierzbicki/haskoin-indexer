{-# LANGUAGE OverloadedStrings #-}

-- | The accounts of the file of @hw exportwallet@:
-- @test\/data\/wallet\/hw-export.jsonl@, which @hw@ wrote for a wallet of
-- two portfolios made for these tests (@test\/data\/wallet\/README.md@).
-- The descriptors expected are those that @hw portfolios --verbose@ gives
-- the same accounts, with the checksums of Bitcoin Core 32.1, or of the
-- reference code of BIP 380 for the second portfolio.
module Haskoin.Indexer.Wallet.ExportSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Text (Text)
import Data.Text qualified as Text
import Haskoin.Indexer.Wallet.Descriptor (descriptorText)
import Haskoin.Indexer.Wallet.Descriptor.Refusal (Refusal (..))
import Haskoin.Indexer.Wallet.Export (recordDescriptor)
import Haskoin.Indexer.Wallet.Input (inputAccounts)
import Haskoin.Indexer.Wallet.TestKeys
import Haskoin.Network.Constants (bch, bchRegTest, bchTest4, btc, btcRegTest, btcTest4)
import Haskoin.Network.Data (Network)
import Test.Hspec

spec :: Spec
spec = do
  beforeAll (BS.readFile "test/data/wallet/hw-export.jsonl") $ describe "the file of hw exportwallet" $ do
    it "gives the four accounts of the two portfolios on btc" $ \file ->
      descriptorsOf btc file
        `shouldBe` Right
          [ "pkh([0d434833/44h/0h/0h]" <> mainPkhKey <> "/<0;1>/*)#2smkdv2y",
            "wpkh([0d434833/84h/0h/0h]" <> mainWpkhKey <> "/<0;1>/*)#z0pxl6j3",
            "pkh([0d434833/44h/0h/1h]xpub6DXtddSPcqiwHv5hC7GUrbfsbAPwzC6Z8aLMs7vjF7caJfjZjoKew4mMwEu6svAJdrNvv18hopWXxkbLQB6gfpbHicAY1aGMR48Wv4fZiF7/<0;1>/*)#8937gjk0",
            "wpkh([0d434833/84h/0h/1h]xpub6BkrKHPPhozKTTht22RysazPreNcb3yyaWELcWi64DQtFbmGcBSdUNrzkJiRddU9M2H2MjmdoryHPnEPoPzQ9gtVKnQPuNnREX6ZqqPyqmY/<0;1>/*)#crmagy6g"
          ]
    it "gives the two pkh accounts of the two portfolios on bch" $ \file ->
      descriptorsOf bch file
        `shouldBe` Right
          [ "pkh([0d434833/44h/145h/0h]" <> cashPkhKey <> "/<0;1>/*)#26tt6n7t",
            "pkh([0d434833/44h/145h/1h]xpub6BtvKhK2TTUSWExid3VfsbpjUtYxtEad4pPuHDt2o8WRfeVxn6YcuXN4CmcRgXdwDnyjXs6rCLEATau4Ap3neLCwDN64wWg2wT4ciyeoACj/<0;1>/*)#vs5ctlvq"
          ]
    it "gives the four accounts of the two portfolios on btctest4" $ \file ->
      descriptorsOf btcTest4 file `shouldBe` Right testAccounts
    it "gives the four accounts of the two portfolios on btcreg" $ \file ->
      descriptorsOf btcRegTest file `shouldBe` Right testAccounts
    it "gives the two pkh accounts of the two portfolios on bchtest4" $ \file ->
      descriptorsOf bchTest4 file `shouldBe` Right testCashAccounts
    it "gives the two pkh accounts of the two portfolios on bchreg" $ \file ->
      descriptorsOf bchRegTest file `shouldBe` Right testCashAccounts
  describe "recordDescriptor" $ do
    it "leaves a record of another network" $
      recordDescriptor btc (record [("type", "xpub"), ("ref", testPkhKey), ("origin", "pkh([0d434833/44'/1'/0'])"), ("network", "btctest4")]) `shouldBe` Right Nothing
    it "leaves a record of the network of another type" $
      recordDescriptor btcRegTest (record [("type", "addr"), ("ref", "n2MzgYLaqbLDxZQsJpJHBJsn4mchseuwCa"), ("network", "btcreg")]) `shouldBe` Right Nothing
    it "takes a record with no network whose key is of the network" $
      fmap (fmap (descriptorText btc)) (recordDescriptor btc (record [("type", "xpub"), ("ref", mainWpkhKey), ("origin", "wpkh([0d434833/84'/0'/0'])")]))
        `shouldBe` Right (Just ("wpkh([0d434833/84h/0h/0h]" <> mainWpkhKey <> "/<0;1>/*)#z0pxl6j3"))
    it "leaves a record with no network whose key is of the other side, mainnet or the test networks" $
      recordDescriptor btcRegTest (record [("type", "xpub"), ("ref", mainWpkhKey), ("origin", "wpkh([0d434833/84'/0'/0'])")]) `shouldBe` Right Nothing
    it "leaves a record of segwit with no network on Bitcoin Cash" $
      recordDescriptor bch (record [("type", "xpub"), ("ref", mainWpkhKey), ("origin", "wpkh([0d434833/84'/0'/0'])")]) `shouldBe` Right Nothing
    it "takes a record with no network and no origin whose key says its type" $
      fmap (fmap (descriptorText btc)) (recordDescriptor btc (record [("type", "xpub"), ("ref", bip84Zpub)]))
        `shouldBe` Right (Just ("wpkh(" <> bip84Xpub <> "/<0;1>/*)#3r0wrtd9"))
    it "refuses a record of the network whose key says no type and that has no origin" $
      recordDescriptor btc (record [("type", "xpub"), ("ref", mainWpkhKey), ("network", "btc")]) `shouldBe` Left RecordWithoutOrigin
    it "refuses a record of the network with no key" $
      recordDescriptor btc (record [("type", "xpub"), ("origin", "pkh([0d434833/44'/0'/0'])"), ("network", "btc")]) `shouldBe` Left RecordWithoutKey
    it "refuses a record of the network whose origin is not a descriptor without its key" $
      recordDescriptor btc (record [("type", "xpub"), ("ref", mainPkhKey), ("origin", "[0d434833/44'/0'/0']"), ("network", "btc")]) `shouldBe` Left BadRecordOrigin
    it "refuses a record of the network whose descriptor is refused, rather than leave the account out" $
      recordDescriptor btc (record [("type", "xpub"), ("ref", mainPkhKey), ("origin", "tr([0d434833/86'/0'/0'])"), ("network", "btc")]) `shouldBe` Left Taproot
    it "refuses a line that is not a JSON object" $
      recordDescriptor btc "{\"type\":\"xpub\",\"ref\":" `shouldBe` Left BrokenJson
    it "refuses a record with no type" $
      recordDescriptor btc (record [("ref", mainPkhKey), ("network", "btc")]) `shouldBe` Left RecordWithoutType
    it "refuses a record whose network is not a text" $
      recordDescriptor btc "{\"type\":\"xpub\",\"network\":7}" `shouldBe` Left (FieldNotText "network")
    it "reads a record whose other fields are of any kind" $
      fmap (fmap (descriptorText btc)) (recordDescriptor btc ("{\"type\":\"xpub\",\"ref\":\"" <> bip84Zpub <> "\",\"label\":null,\"purpose\":84,\"spendable\":true,\"tags\":[\"kyc\"]}"))
        `shouldBe` Right (Just ("wpkh(" <> bip84Xpub <> "/<0;1>/*)#3r0wrtd9"))

-- | The descriptors that an input gives for a network, as written back.
descriptorsOf :: Network -> ByteString -> Either String [Text]
descriptorsOf network file = either (Left . show) (Right . map (descriptorText network)) (inputAccounts network file)

-- | The four accounts of the wallet of hw on each test network of Bitcoin.
testAccounts :: [Text]
testAccounts =
  [ "pkh([0d434833/44h/1h/0h]" <> testPkhKey <> "/<0;1>/*)#qk4k5905",
    "wpkh([0d434833/84h/1h/0h]" <> testWpkhKey <> "/<0;1>/*)#qvvkys3v",
    "pkh([0d434833/44h/1h/1h]" <> secondTestPkhKey <> "/<0;1>/*)#ke9x6dw7",
    "wpkh([0d434833/84h/1h/1h]tpubDD7F3M2NNQsKpZS116YKKiHPUq49ofoey4iFiKS4H5EPH9ydAhC5d3LDG3vaqsYZkMA9NEqF6ji4agJPhT4j398pu6qDV5VTR3k4h8s9dUP/<0;1>/*)#5uxzaccm"
  ]

-- | The two accounts of the wallet of hw on each test network of Bitcoin
-- Cash.
testCashAccounts :: [Text]
testCashAccounts =
  [ "pkh([0d434833/44h/1h/0h]" <> testPkhKey <> "/<0;1>/*)#qk4k5905",
    "pkh([0d434833/44h/1h/1h]" <> secondTestPkhKey <> "/<0;1>/*)#ke9x6dw7"
  ]

-- | A JSON record of fields of text, as one line.
record :: [(Text, Text)] -> Text
record fields = "{" <> Text.intercalate "," [quoted name <> ":" <> quoted value | (name, value) <- fields] <> "}"
  where
    quoted text = "\"" <> text <> "\""
