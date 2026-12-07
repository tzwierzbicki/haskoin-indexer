{-# LANGUAGE OverloadedStrings #-}

-- | The accounts of an input of the user, and the file that holds them.
module Haskoin.Indexer.Wallet.InputSpec (spec) where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Text (Text)
import Data.Text.Encoding (encodeUtf8)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Wallet.Descriptor (accountLabel)
import Haskoin.Indexer.Wallet.Descriptor.Refusal (InputRefusal (..), Refusal (..))
import Haskoin.Indexer.Wallet.Input
import Haskoin.Indexer.Wallet.TestKeys
import Haskoin.Network.Constants (btc, btcRegTest)
import Haskoin.Network.Data (Network)
import System.Directory (createDirectory)
import System.FilePath ((</>))
import System.Posix.Files (setFileMode)
import System.Posix.Types (FileMode)
import Test.Hspec

spec :: Spec
spec = do
  describe "inputAccounts" $ do
    it "leaves empty lines, lines of spaces and comments" $
      labels btcRegTest ("\n   \n# the accounts of the wallet\n" <> wpkhLine <> "\n") `shouldBe` Right ["wpkh [0d434833/84h/1h/0h]"]
    it "leaves the spaces around a line and a carriage return at its end" $
      labels btcRegTest ("  " <> wpkhLine <> " \t\r\n") `shouldBe` Right ["wpkh [0d434833/84h/1h/0h]"]
    it "takes a last line without an end of line" $
      labels btcRegTest (pkhLine <> "\n" <> wpkhLine) `shouldBe` Right ["pkh [0d434833/44h/1h/0h]", "wpkh [0d434833/84h/1h/0h]"]
    it "leaves the mark of UTF-8 that some editors write at the start" $
      fmap (map accountLabel) (inputAccounts btcRegTest (BS.pack [0xef, 0xbb, 0xbf] <> encodeUtf8 wpkhLine)) `shouldBe` Right ["wpkh [0d434833/84h/1h/0h]"]
    it "takes descriptors and records of hw in one input" $
      labels btcRegTest (pkhLine <> "\n{\"type\":\"xpub\",\"ref\":\"" <> testWpkhKey <> "\",\"origin\":\"wpkh([0d434833/84'/1'/0'])\",\"network\":\"btcreg\"}\n")
        `shouldBe` Right ["pkh [0d434833/44h/1h/0h]", "wpkh [0d434833/84h/1h/0h]"]
    it "refuses every line that it cannot read, each with its number" $
      labels btc ("not a descriptor\n" <> "pkh(" <> mainPkhKey <> "/<0;1>/*)\n" <> "tr(" <> bip84Xpub <> "/<0;1>/*)\n")
        `shouldBe` Left [OnLine 1 KeyDamaged, OnLine 3 Taproot]
    it "refuses an account of one chain on its line, counting the comments" $
      labels btcRegTest ("# receiving only\n" <> "wpkh(" <> testWpkhKey <> "/0/*)\n") `shouldBe` Left [OnLine 2 (OneChain 0)]
    it "refuses an input with no account at all" $
      labels btc "# nothing yet\n\n" `shouldBe` Left [NoAccount "btc"]
    it "refuses an export of hw with no account of the network of the index" $
      labels btcRegTest ("{\"type\":\"xpub\",\"ref\":\"" <> mainPkhKey <> "\",\"origin\":\"pkh([0d434833/44'/0'/0'])\",\"network\":\"btc\"}\n")
        `shouldBe` Left [NoAccount "btcreg"]
    it "refuses an input that is not text in UTF-8" $
      fmap (map accountLabel) (inputAccounts btc (BS.pack [0x70, 0x6b, 0x68, 0xff, 0xfe])) `shouldBe` Left [NotUtf8]
  describe "readSource" $ do
    it "reads a file that only its owner can read and change" $
      withFolderOf [] $ \folder -> do
        path <- writtenWith folder 0o600
        readSource (FromFile path) `shouldReturn` Right contents
    it "reads a file that its owner can only read" $
      withFolderOf [] $ \folder -> do
        path <- writtenWith folder 0o400
        readSource (FromFile path) `shouldReturn` Right contents
    it "refuses a file that its group can read, with its mode" $
      withFolderOf [] $ \folder -> do
        path <- writtenWith folder 0o640
        readSource (FromFile path) `shouldReturn` Left (OpenToOthers path 0o640)
    it "refuses a file that other users can read, with its mode" $
      withFolderOf [] $ \folder -> do
        path <- writtenWith folder 0o604
        readSource (FromFile path) `shouldReturn` Left (OpenToOthers path 0o604)
    it "refuses a file that its group can change without reading it, with its mode" $
      withFolderOf [] $ \folder -> do
        path <- writtenWith folder 0o620
        readSource (FromFile path) `shouldReturn` Left (OpenToOthers path 0o620)
    it "refuses a file larger than 64 MiB, which is no file of accounts" $
      withFolderOf [] $ \folder -> do
        let path = folder </> "large.txt"
        -- 64 MiB = 67108864 bytes, and one more
        BS.writeFile path (BS.replicate 67108865 0x23)
        setFileMode path 0o600
        readSource (FromFile path) `shouldReturn` Left (TooLarge 64)
    it "refuses a file that does not exist, with the reason of the system" $
      withFolderOf [] $ \folder ->
        readSource (FromFile (folder </> "missing")) `shouldReturn` Left (CannotRead (folder </> "missing") "does not exist")
    it "refuses a folder" $
      withFolderOf [] $ \folder -> do
        createDirectory (folder </> "accounts")
        readSource (FromFile (folder </> "accounts")) `shouldReturn` Left (CannotRead (folder </> "accounts") "is a folder")

-- | The first pkh and wpkh accounts of the test networks of the wallet of
-- hw.
pkhLine, wpkhLine :: Text
pkhLine = "pkh([0d434833/44h/1h/0h]" <> testPkhKey <> "/<0;1>/*)#qk4k5905"
wpkhLine = "wpkh([0d434833/84h/1h/0h]" <> testWpkhKey <> "/<0;1>/*)#qvvkys3v"

-- | What the log says of the accounts of an input of text.
labels :: Network -> Text -> Either [InputRefusal] [Text]
labels network input = map accountLabel <$> inputAccounts network (encodeUtf8 input)

-- | The bytes of the files of the tests.
contents :: ByteString
contents = encodeUtf8 (wpkhLine <> "\n")

-- | A file of 'contents' in a folder, with a mode.
writtenWith :: FilePath -> FileMode -> IO FilePath
writtenWith folder mode = do
  let path = folder </> "accounts.txt"
  BS.writeFile path contents
  setFileMode path mode
  pure path
