{-# LANGUAGE DuplicateRecordFields #-}

-- | The mode file of wallet mode, byte for byte: what a start writes,
-- what it reads back, and each file that it refuses, with its reason.
module Haskoin.Indexer.Wallet.Mode.FileSpec (spec) where

import Haskoin.Indexer.ModeFiles (bits, firstWalletFile, firstWalletIndex, generation)
import Haskoin.Indexer.Wallet.Mode.File
import Haskoin.Indexer.Wallet.Seen.Coder qualified as Coder
import Haskoin.Network.Constants (btc, btcRegTest)
import Test.Hspec

spec :: Spec
spec = do
  writeSpec
  readSpec
  refusalSpec
  partsSpec
  reindexSpec

-- | A file with every field: generation 7 is a new first sync that the
-- node has started, and the indexer turned the node's network off.
fullFile :: String
fullFile = "haskoin-indexer-wallet 1\nnetwork btc\nwidth 64\nlive wallet-7\nreindex started\noffline first\nend\n"

-- | What 'fullFile' says.
fullMode :: ModeFile
fullMode =
  ModeFile
    { network = btc,
      width = bits 64,
      live = generation 7,
      reindex = Just ReindexStarted,
      offline = True
    }

writeSpec :: Spec
writeSpec = describe "the mode file that a start writes" $ do
  it "is, at the first start, the first line, the network, the width, the first generation, and end" $
    renderModeFile (newModeFile btcRegTest defaultWidth) `shouldBe` firstWalletFile
  it "holds every field, in its order, during a new first sync with every flag set" $
    renderModeFile fullMode `shouldBe` fullFile
  it "holds offline first when the indexer turned the node's network off" $
    renderModeFile firstWalletIndex {offline = True}
      `shouldBe` "haskoin-indexer-wallet 1\nnetwork btcreg\nwidth 64\nlive wallet-1\noffline first\nend\n"
  it "holds reindex wanted after live, during a new first sync in place that the node has not started" $
    renderModeFile firstWalletIndex {live = generation 2, reindex = Just ReindexWanted}
      `shouldBe` "haskoin-indexer-wallet 1\nnetwork btcreg\nwidth 64\nlive wallet-2\nreindex wanted\nend\n"

readSpec :: Spec
readSpec = describe "a mode file read" $ do
  it "is the one of a first start" $
    parseModeFile firstWalletFile `shouldBe` Right (newModeFile btcRegTest defaultWidth)
  it "gives back every field that a start writes" $
    parseModeFile fullFile `shouldBe` Right fullMode
  it "reads offline first as the node's network that the indexer turned off" $
    parseModeFile "haskoin-indexer-wallet 1\nnetwork btcreg\nwidth 64\nlive wallet-1\noffline first\nend\n"
      `shouldBe` Right firstWalletIndex {offline = True}
  it "reads reindex started, after the node answered with the option" $
    parseModeFile "haskoin-indexer-wallet 1\nnetwork btcreg\nwidth 64\nlive wallet-2\nreindex started\nend\n"
      `shouldBe` Right firstWalletIndex {live = generation 2, reindex = Just ReindexStarted}
  it "reads each width of 48 to 96 bits by 8, and no other" $
    map (fmap widthBits . widthOf) [40, 48, 60, 64, 96, 104] `shouldBe` [Nothing, Just 48, Nothing, Just 64, Just 96, Nothing]

refusalSpec :: Spec
refusalSpec = describe "a mode file refused" $ do
  it "is an empty file" $
    refusal "" `shouldBe` "it is empty"
  it "is a file whose last line has no end of line" $
    refusal "haskoin-indexer-wallet 1\nnetwork btcreg\nwidth 56\nlive wallet-1\nend" `shouldBe` "it is cut short: its last line is not end"
  it "is a file cut at the end of a line, which would read as one with fewer fields" $
    refusal "haskoin-indexer-wallet 1\nnetwork btcreg\nwidth 56\nlive wallet-1\n" `shouldBe` "it is cut short: its last line is not end"
  it "is the file of another format" $
    refusal "haskoin-indexer-manifest 1\nheight 240\nend\n" `shouldBe` "its first line is \"haskoin-indexer-manifest 1\", and not haskoin-indexer-wallet 1"
  it "is a file of a later version of the format" $
    refusal "haskoin-indexer-wallet 2\nnetwork btcreg\nend\n" `shouldBe` "it is in version 2 of its format, and this indexer reads version 1 only"
  it "is a file of a newer indexer, with a field that this one does not know" $
    refusal (fields ["network btcreg", "width 56", "live wallet-1", "rebuild wallet-2"]) `shouldBe` "it has the field rebuild, which this indexer does not know"
  it "is a file with a field twice" $
    refusal (fields ["network btcreg", "width 56", "width 64", "live wallet-1"]) `shouldBe` "it has the field width twice"
  it "is a file without a field that is required" $
    refusal (fields ["network btcreg", "width 56"]) `shouldBe` "it has no field live"
  it "is a file of a network that the indexer does not know" $
    refusal (fields ["network bitcoin", "width 56", "live wallet-1"])
      `shouldBe` "its field network is \"bitcoin\", where the name of a network, btc, btctest4, btcreg, bch, bchtest4 or bchreg is expected"
  it "is a width that is not a whole count of bytes" $
    refusal (fields ["network btcreg", "width 60", "live wallet-1"]) `shouldBe` "its field width is \"60\", where 48, 56, 64, 72, 80, 88 or 96 is expected"
  it "is a width above 96 bits" $
    refusal (fields ["network btcreg", "width 104", "live wallet-1"]) `shouldBe` "its field width is \"104\", where 48, 56, 64, 72, 80, 88 or 96 is expected"
  it "is a generation 0" $
    refusal (fields ["network btcreg", "width 56", "live wallet-0"]) `shouldBe` "its field live is \"wallet-0\", where wallet- and a number from 1 is expected"
  it "is a generation written with a zero in front, which would give one folder two names" $
    refusal (fields ["network btcreg", "width 56", "live wallet-01"]) `shouldBe` "its field live is \"wallet-01\", where wallet- and a number from 1 is expected"
  it "is a field with two spaces before its value" $
    refusal (fields ["network btcreg", "width  56", "live wallet-1"]) `shouldBe` "its field width is \" 56\", where 48, 56, 64, 72, 80, 88 or 96 is expected"
  it "is a field with a space after its value" $
    refusal (fields ["network btcreg ", "width 56", "live wallet-1"])
      `shouldBe` "its field network is \"btcreg \", where the name of a network, btc, btctest4, btcreg, bch, bchtest4 or bchreg is expected"
  it "is a line without a value" $
    refusal (fields ["network btcreg", "width 56", "live wallet-1", "offline"]) `shouldBe` "its line \"offline\" is not a field and its value"
  it "is a line that starts with a space" $
    refusal (fields [" network btcreg", "width 56", "live wallet-1"]) `shouldBe` "its line \" network btcreg\" is not a field and its value"
  it "is a field of a sync beside the index, which no version acts on" $
    refusal (fields ["network btcreg", "width 56", "live wallet-1", "new wallet-2"]) `shouldBe` "it has the field new, which this indexer does not know"
  it "is a second node offline, which the indexer never runs" $
    refusal (fields ["network btcreg", "width 56", "live wallet-1", "offline first second"])
      `shouldBe` "its field offline is \"first second\", where first is expected"
  it "is reindex with another word than wanted or started" $
    refusal (fields ["network btcreg", "width 56", "live wallet-2", "reindex yes"]) `shouldBe` "its field reindex is \"yes\", where wanted or started is expected"
  where
    refusal = either describeModeFileError (const "read") . parseModeFile
    fields lines' = unlines (["haskoin-indexer-wallet 1"] <> lines' <> ["end"])

partsSpec :: Spec
partsSpec = describe "the parts of a mode file" $ do
  it "is the file wallet of the folder of the index" $
    modeFilePath "/data/index" `shouldBe` "/data/index/wallet"
  it "names the folder of a generation wallet- and its number" $
    generationFolder (generation 12) `shouldBe` "wallet-12"
  it "has no generation 0" $
    fmap generationFolder (generationOf 0) `shouldBe` Nothing
  it "has 64 bits by default" $
    widthBits defaultWidth `shouldBe` 64
  it "gives the seen set the bits of each of its seven widths" $
    map (Coder.widthBits . seenWidth . bits) [48, 56, 64, 72, 80, 88, 96] `shouldBe` [48, 56, 64, 72, 80, 88, 96]
  it "says that a file that cannot be read cannot be read, with the reason of the system" $
    describeModeFileError (Unreadable "is a directory") `shouldBe` "it cannot be read: is a directory"

reindexSpec :: Spec
reindexSpec = describe "the arguments of the node for the field reindex" $ do
  it "are -reindex while the sync wants it" $
    reindexArguments (Just ReindexWanted) `shouldBe` ["-reindex"]
  it "are none once the node has started it, which a second -reindex would start again from the first block" $
    reindexArguments (Just ReindexStarted) `shouldBe` []
  it "are none without a new first sync" $
    reindexArguments Nothing `shouldBe` []
