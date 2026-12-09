{-# LANGUAGE DuplicateRecordFields #-}

-- | Which mode a start runs in, from what the folder of the index holds
-- and what the start asks, or why it is refused: one case for each row.
module Haskoin.Indexer.Wallet.Mode.StartSpec (spec) where

import Data.Maybe (isJust)
import Haskoin.Indexer.CommandLine (readLine)
import Haskoin.Indexer.ModeFiles (bits, firstWalletIndex, generation)
import Haskoin.Indexer.Wallet.Mode.File
import Haskoin.Indexer.Wallet.Mode.Start
import Haskoin.Network.Constants (btc, btcRegTest)
import Test.Hspec

spec :: Spec
spec = do
  rowsSpec
  walletOptionsSpec
  askedSpec
  sentencesSpec

rowsSpec :: Spec
rowsSpec = describe "a start" $ do
  it "builds or serves the whole index in an empty folder when nothing asks for wallet mode, as before wallet mode" $
    startOf nothing (asks Nothing []) `shouldBe` WholeIndex
  it "serves the whole index of a folder that holds one" $
    startOf whole (asks Nothing []) `shouldBe` WholeIndex
  it "takes the options of the whole index for the whole index" $
    startOf nothing (asks Nothing ["--temp"]) `shouldBe` WholeIndex
  it "is the first start of wallet mode, with 64 bits, when it asks for wallet mode without a width in an empty folder" $
    startOf nothing (asks (Just Nothing) []) `shouldBe` FirstWalletStart (bits 64)
  it "is the first start of wallet mode with the width that it gives" $
    startOf nothing (asks (Just (Just (bits 56))) []) `shouldBe` FirstWalletStart (bits 56)
  it "refuses wallet mode on a folder that holds a whole index" $
    startOf whole (asks (Just Nothing) []) `shouldBe` Refused WholeIndexThere
  it "refuses the options of the whole index at the first start of wallet mode" $
    startOf nothing (asks (Just Nothing) ["--build-memory", "--temp"]) `shouldBe` Refused (WholeOnlyAsked ["--build-memory", "--temp"])
  it "runs wallet mode on a folder that holds a wallet index, when nothing is asked: a later start asks nothing" $
    startOf (wallet (Right firstWalletIndex)) (asks Nothing []) `shouldBe` WalletStart firstWalletIndex
  it "runs wallet mode when it asks for the width of the index" $
    startOf (wallet (Right firstWalletIndex)) (asks (Just (Just (bits 64))) []) `shouldBe` WalletStart firstWalletIndex
  it "refuses another width than the one of the index, which it names" $
    startOf (wallet (Right firstWalletIndex)) (asks (Just (Just (bits 56))) []) `shouldBe` Refused (OtherWidth (bits 64))
  it "runs an index made at 56 bits at 56 bits when it asks for wallet mode without a width: the default is for a first start only" $
    startOf (wallet (Right (newModeFile btcRegTest (bits 56)))) (asks (Just Nothing) []) `shouldBe` WalletStart (newModeFile btcRegTest (bits 56))
  it "refuses a wallet index of another network" $
    startOf (wallet (Right ofBitcoin)) (asks Nothing []) `shouldBe` Refused (OtherNetwork btc btcRegTest)
  it "refuses an option of the whole index on a folder that holds a wallet index" $
    startOf (wallet (Right firstWalletIndex)) (asks Nothing ["--temp"]) `shouldBe` Refused (WholeOnlyHere ["--temp"])
  it "refuses a mode file that cannot be read, with its reason, and never takes it for no file" $
    startOf (wallet (Left CutShort)) (asks Nothing []) `shouldBe` Refused (DamagedModeFile CutShort)
  it "refuses a mode file with a field that this version does not act on, which a newer version wrote" $
    startOf (wallet (Right firstWalletIndex {waits = True})) (asks Nothing []) `shouldBe` Refused (DamagedModeFile (NotActedOn "waits"))
  it "refuses a folder that holds both a whole index and a wallet index, whatever it asks" $
    map (startOf both) [asks Nothing [], asks (Just Nothing) []]
      `shouldBe` [Refused BothIndexes, Refused BothIndexes]

-- What the folder of the index holds: nothing, a whole index, a wallet
-- index with this mode file, or both indexes
nothing, whole, both :: Holds
nothing = Holds {manifest = False, modeFile = Nothing}
whole = Holds {manifest = True, modeFile = Nothing}
both = Holds {manifest = True, modeFile = Just (Right firstWalletIndex)}

wallet :: Either ModeFileError ModeFile -> Holds
wallet file = Holds {manifest = False, modeFile = Just file}

-- | A start on regtest that asks this of wallet mode, with these options
-- of the whole index: 'Nothing' for nothing, or wallet mode with the
-- accounts and the width that it gives, if any.
asks :: Maybe (Maybe Width) -> [String] -> Asked
asks mode options =
  Asked
    { wallet = isJust mode,
      width = mode >>= id,
      network = btcRegTest,
      wholeOnly = options,
      walletOnly = ["--descriptors" | isJust mode],
      accounts = isJust mode,
      newSync = False,
      host = "127.0.0.1"
    }

-- | A start on regtest that gives these options of wallet mode, but not
-- @--wallet@.
givesOnly :: [String] -> Asked
givesOnly options = (asks Nothing []) {walletOnly = options, accounts = "--descriptors" `elem` options}

-- | The mode file of a wallet index of Bitcoin. The field network is also
-- one of Asked: the value is built whole.
ofBitcoin :: ModeFile
ofBitcoin = ModeFile {network = btc, width = bits 56, live = generation 1, background = Nothing, waits = False, offline = Offline {first = False, second = False}, reindex = Nothing}

askedSpec :: Spec
askedSpec = describe "what a command line asks" $ do
  it "names the options of the whole index that it gives, and asks for no wallet mode without --wallet" $
    fmap askedOf (readLine ["--net", "btcreg", "--temp", "/scratch", "--build-cores", "4"])
      `shouldBe` Right (asks Nothing ["--build-cores", "--temp"])
  it "names no option of the whole index when it gives none" $
    fmap askedOf (readLine ["--net", "btcreg", "--port", "3001"])
      `shouldBe` Right (asks Nothing [])
  it "asks for wallet mode with --wallet, and names the options of wallet mode that it gives" $
    fmap askedOf (readLine ["--net", "btcreg", "--wallet", "--descriptors", "-", "--fingerprint-bits", "56", "--yes", "--host", "0.0.0.0"])
      `shouldBe` Right Asked {wallet = True, width = Just (bits 56), network = btcRegTest, wholeOnly = [], walletOnly = ["--descriptors", "--fingerprint-bits", "--yes"], accounts = True, newSync = False, host = "0.0.0.0"}
  it "asks for a new first sync in place with its option, an option of wallet mode" $
    fmap askedOf (readLine ["--net", "btcreg", "--new-sync-in-place"])
      `shouldBe` Right (asks Nothing []) {walletOnly = ["--new-sync-in-place"], newSync = True}

walletOptionsSpec :: Spec
walletOptionsSpec = describe "a start with the options of wallet mode" $ do
  it "refuses them without --wallet in an empty folder: the first start must say the mode" $
    startOf nothing (givesOnly ["--descriptors", "--yes"]) `shouldBe` Refused (WalletOnlyAsked ["--descriptors", "--yes"])
  it "refuses them on a folder that holds a whole index" $
    startOf whole (givesOnly ["--fingerprint-bits"]) `shouldBe` Refused (WalletOnlyAsked ["--fingerprint-bits"])
  it "takes them without --wallet on a folder that holds a wallet index, which remembers its mode" $
    startOf (wallet (Right firstWalletIndex)) (givesOnly ["--descriptors", "--yes"]) `shouldBe` WalletStart firstWalletIndex
  it "refuses the first start of wallet mode without the accounts" $
    startOf nothing ((asks (Just Nothing) []) {accounts = False, walletOnly = []}) `shouldBe` Refused NoAccounts
  it "refuses a new first sync at the first start of wallet mode, which reads the whole chain anyway" $
    startOf nothing ((asks (Just Nothing) []) {newSync = True}) `shouldBe` Refused NewSyncAtFirst
  it "takes a new first sync at a later start of wallet mode" $
    startOf (wallet (Right firstWalletIndex)) ((asks Nothing []) {walletOnly = ["--new-sync-in-place"], newSync = True}) `shouldBe` WalletStart firstWalletIndex
  it "says why it refuses a new first sync at the first start" $
    describeRefusal "index" NewSyncAtFirst `shouldBe` "The first start of wallet mode reads the whole chain: --new-sync-in-place is for an index that has done so already. Start without it."
  it "refuses the first start of wallet mode on another address than 127.0.0.1" $
    startOf nothing ((asks (Just Nothing) []) {host = "0.0.0.0"}) `shouldBe` Refused (OtherHost "0.0.0.0")
  it "refuses a later start of wallet mode on another address than 127.0.0.1" $
    startOf (wallet (Right firstWalletIndex)) ((asks Nothing []) {host = "::1"}) `shouldBe` Refused (OtherHost "::1")
  it "lets the whole index listen on any address, as before wallet mode" $
    startOf whole ((asks Nothing []) {host = "0.0.0.0"}) `shouldBe` WholeIndex

sentencesSpec :: Spec
sentencesSpec = describe "what a refused start says" $ do
  it "says that wallet mode needs a folder of its own" $
    describeRefusal "/data/index" WholeIndexThere
      `shouldBe` "The folder /data/index holds a whole index: wallet mode needs a folder of its own. Give another folder with --dir."
  it "names both indexes of a folder, and deletes neither" $
    describeRefusal "/data/index" BothIndexes
      `shouldBe` "The folder /data/index holds both a whole index, in its file manifest, and a wallet index, in its file wallet. The indexer deletes neither: keep the one that you want, or give another folder with --dir."
  it "gives the reason of a mode file refused, and what to do" $
    describeRefusal "/data/index" (DamagedModeFile CutShort)
      `shouldBe` "The folder /data/index holds a wallet index, and its file wallet is refused: it is cut short: its last line is not end. Another version of the indexer made it, or the file is damaged: start the version that made it, or build a new index in another folder with --dir."
  it "names both networks" $
    describeRefusal "/data/index" (OtherNetwork btc btcRegTest)
      `shouldBe` "The folder /data/index holds a wallet index of btc, and --net is btcreg: it is the index of another network. Give the folder of an index of btcreg with --dir, or a new folder, or the network of the index with --net."
  it "names the width of the index" $
    describeRefusal "/data/index" (OtherWidth (bits 56))
      `shouldBe` "This index keeps fingerprints of 56 bits, chosen at its first start, and cannot change them. Start without the option, or build a new index in another folder with --dir."
  it "names one option of the whole index" $
    describeRefusal "/data/index" (WholeOnlyHere ["--temp"])
      `shouldBe` "The folder /data/index holds a wallet index, which does not take --temp, an option of the whole index only. Start without it."
  it "names several options of the whole index" $
    describeRefusal "/data/index" (WholeOnlyAsked ["--build-memory", "--build-cores", "--temp"])
      `shouldBe` "Wallet mode does not take --build-memory, --build-cores or --temp, options of the whole index only. Start without them."
  it "names one option of wallet mode given without --wallet" $
    describeRefusal "/data/index" (WalletOnlyAsked ["--descriptors"])
      `shouldBe` "--descriptors is an option of wallet mode, which the first start of an index asks for with --wallet. Give --wallet with it, in a folder of its own, or start without it."
  it "names several options of wallet mode given without --wallet" $
    describeRefusal "/data/index" (WalletOnlyAsked ["--descriptors", "--fingerprint-bits", "--yes"])
      `shouldBe` "--descriptors, --fingerprint-bits and --yes are options of wallet mode, which the first start of an index asks for with --wallet. Give --wallet with them, in a folder of its own, or start without them."
  it "says how to give the accounts at the first start" $
    describeRefusal "/data/index" NoAccounts
      `shouldBe` "Wallet mode needs the accounts of the wallet at its first start: give them with --descriptors FILE, a file of descriptors or the file of hw exportwallet, or with --descriptors - on standard input."
  it "names the address asked, and why wallet mode refuses it" $
    describeRefusal "/data/index" (OtherHost "0.0.0.0")
      `shouldBe` "Wallet mode listens on 127.0.0.1 only, and --host is 0.0.0.0: its answers are those of one wallet, which no other machine may ask. Start without --host."
  it "says why wallet mode needs hard links" $
    describeRefusal "/media/usb/index" (NoHardLinks "Operation not permitted")
      `shouldBe` "The filesystem of /media/usb/index makes no hard link: Operation not permitted. Wallet mode needs hard links for a new first sync beside the index that answers. Give a folder on another filesystem with --dir."
