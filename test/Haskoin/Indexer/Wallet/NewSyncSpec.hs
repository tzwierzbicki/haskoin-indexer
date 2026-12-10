{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The start of a new first sync: where each chain starts, the files of
-- the new generation, and what the sync then answers, on blocks made in
-- the test and the small settings of "Haskoin.Indexer.Wallet.WalletRun":
-- a lookahead of 3 and a gap of 3, a fold of the 3 oldest blocks when
-- the tip layer holds 6.
--
-- The generation before followed 'oldChain', whose coinbases pay in turn
-- w0, w5, w10, x3, x4, x5, w3 and w7. Its window was w0 to w3 until
-- block 6 paid w3. Blocks 0 to 2 are folded: the seen set holds w0, w5
-- and w10. Block 6 made w4 to w6 enter the window, and w5, which the seen
-- set holds, is refused since. Block 7 pays w7, outside the window, and
-- only its tip layer holds it, which a start does not read.
module Haskoin.Indexer.Wallet.NewSyncSpec (spec) where

import Control.Exception (bracket)
import Data.Bits ((.&.))
import Data.ByteString qualified as BS
import Data.ByteString.Short (fromShort)
import Data.Maybe (fromJust)
import Data.Set qualified as Set
import Haskoin.Address (Address)
import Haskoin.Block.Common (headerHash)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..), decodeEntry, entrySize)
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds, addressKinds)
import Haskoin.Indexer.Layers.Mempool (emptyMempool)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..))
import Haskoin.Indexer.Wallet.Follow.FollowerRun (chainPaying, madeSource)
import Haskoin.Indexer.Wallet.Added (addedPast)
import Haskoin.Indexer.Wallet.Index (ChainSetting (..), Wallet, WalletSettings, closeWallet, quietHooks, walletSeen, walletStore)
import Haskoin.Indexer.Wallet.MadeChain (Made (..), addressOfName, coinbaseOf, keyOfName)
import Haskoin.Indexer.Wallet.NewSync
import Haskoin.Indexer.Wallet.Seen.Coder (defaultWidth)
import Haskoin.Indexer.Wallet.Seen.Snapshot (seenAmong)
import Haskoin.Indexer.Wallet.Seen.State (SeenState (..))
import Haskoin.Indexer.Wallet.Store (storeManifest)
import Haskoin.Indexer.Wallet.Store.Manifest (StoreManifest (..))
import Haskoin.Indexer.Wallet.Store.Small (Carried (..), ChainLine (..), readCarried, readIds, readKeys, readWindow, writeIds)
import Haskoin.Indexer.Wallet.WalletRun (Step (..), namedChain, openedWallet, smallSettings, stepsOf)
import Haskoin.Indexer.Wallet.Web.Refusals (Standing (..), standingsOf)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Transaction.Common (TxHash, hexToTxHash, txHash)
import System.Directory (createDirectory, doesFileExist)
import System.FilePath (takeDirectory, (</>))
import System.IO.Error (doesNotExistErrorType, fullErrorType, mkIOError)
import System.Posix.Files (fileMode, getFileStatus)
import Test.Hspec

spec :: Spec
spec = do
  fixedPointSpec
  startSpec
  filesSpec
  answersSpec
  frozenSpec
  addedDuringSpec
  roomSpec

fixedPointSpec :: Spec
fixedPointSpec = describe "where a chain starts" $ do
  it "is the highest held index at most a gap past the last one, again until none is" $
    -- From -1: w1 among 0 to 2, then w4 among 2 to 4, then none among 5
    -- to 7: w9 is 5 past w4
    fixedPoint 3 chain.source (holding ["w1", "w4", "w9"]) (-1) `shouldReturn` Right 4
  it "stays where it was when no index a gap past it is held" $
    fixedPoint 3 chain.source (holding ["w9"]) 4 `shouldReturn` Right 4
  it "is refused with the reason of a source that cannot tell" $
    fixedPoint 3 chain.source (\_ -> pure (Left "the seen set cannot be read")) 4 `shouldReturn` Left "the seen set cannot be read"

startSpec :: Spec
startSpec = describe "the window of the new generation" $ do
  it "starts each chain at the highest use that the seen set holds, a gap at a time, from where the generation before stood" $
    -- From w3: w5 among w4 to w6, then none among w6 to w8; the window
    -- ends 3 past w5
    withBefore $ \(old, next) -> do
      newGeneration settings defaultWidth old next [chain] `shouldReturn` Right ()
      readWindow next `shouldReturn` Right (Just [ChainLine {label = "w", used = 5, end = 8}])
  it "writes the keys of each chain to its end in the order of their indexes: those of the generation before, then derived ones" $
    -- w0 to w6 from the generation before, whose window ended at w6; w7
    -- and w8 derived, to the end at w8: 9 keys × 12 bytes = 108 bytes
    withBefore $ \(old, next) -> do
      _ <- newGeneration settings defaultWidth old next [chain]
      readKeys next 0 8 `shouldReturn` Right (BS.concat [fromShort bytes | n <- [0 .. 8 :: Int], let AddressKey bytes = key ("w" <> show n)])
  it "starts a chain that the generation before did not have from no use" $
    withBefore $ \(old, next) -> do
      newGeneration settings defaultWidth old next [chain, namedChain kinds "v"] `shouldReturn` Right ()
      readWindow next `shouldReturn` Right (Just [ChainLine {label = "w", used = 5, end = 8}, ChainLine {label = "v", used = -1, end = 2}])

filesSpec :: Spec
filesSpec = describe "the files of the new generation" $ do
  it "carry the ids of the records of the generation before, folded and in its tip layer, to its folded height" $
    -- The coinbase of block 0 pays w0, and is folded; the one of block 6
    -- pays w3, in the tip layer. Blocks 0 to 2 are folded.
    withBefore $ \(old, next) -> do
      _ <- newGeneration settings defaultWidth old next [chain]
      readCarried next `shouldReturn` Right (Just Carried {reach = 2, ids = Set.fromList [coinbaseId 0 "w0", coinbaseId 6 "w3"]})
  it "carry no id, but the folded height, after a generation before that held no transaction: the end of the sync is told all the same" $
    -- Blocks 0 to 7 pay x0 to x7, which the chain w does not watch;
    -- blocks 0 to 2 are folded
    withBeforeOf (chainPaying ["x" <> show n | n <- [0 .. 7 :: Int]]) $ \(old, next) -> do
      _ <- newGeneration settings defaultWidth old next [chain]
      readCarried next `shouldReturn` Right (Just Carried {reach = 2, ids = Set.empty})
  it "keep the left ids of the generation before" $
    withBefore $ \(old, next) -> do
      writeIds old "left-ids" (Set.fromList [goneId])
      _ <- newGeneration settings defaultWidth old next [chain]
      readIds next "left-ids" `shouldReturn` Right (Set.fromList [goneId])
  it "freeze the lines of the blocks that the generation before folded" $
    withBefore $ \(old, next) -> do
      _ <- newGeneration settings defaultWidth old next [chain]
      frozen <- BS.readFile (next </> "frozen.dat")
      map (fmap (headerHash . (.header)) . decodeEntry) (linesOf frozen) `shouldBe` map (Right . (.hash)) (take 3 oldChain)
  it "are in a folder of its owner's only" $
    withBefore $ \(old, next) -> do
      _ <- newGeneration settings defaultWidth old next [chain]
      (.&. 0o777) . fileMode <$> getFileStatus next `shouldReturn` 0o700
  it "hold, in the seen set, the keys that the blocks folded before paid, and not those of its tip layer" $
    withBefore $ \(old, next) -> do
      _ <- newGeneration settings defaultWidth old next [chain]
      seen <- withWallet next $ \wallet -> seenAmong (walletSeen wallet) (map key ["w0", "w5", "w10", "w7"])
      seen `shouldBe` Right (map key ["w0", "w5", "w10"])

answersSpec :: Spec
answersSpec = describe "what the new first sync answers once it has read the chain again" $ do
  it "refuses an address that enters the window after a folded block paid it, when only the tip layer held the use that moves the window: never answered without its past" $
    -- The window w0 to w8: block 2 pays w10, outside it, and block 7 pays
    -- w7, which makes w10 enter, with its key in the seen set
    withBefore $ \(old, next) -> do
      _ <- newGeneration settings defaultWidth old next [chain]
      standings <- followedAgain next oldChain $ \wallet -> standingsOf wallet (emptyMempool btcRegTest) (map address ["w10", "w5", "w7"])
      standings `shouldBe` Right [PastUnknown, Watched, Watched]

frozenSpec :: Spec
frozenSpec = describe "a fold of the new first sync" $ do
  it "adds no run to the seen set for blocks that the generation before folded" $
    withBefore $ \(old, next) -> do
      _ <- newGeneration settings defaultWidth old next [chain]
      runs <- withWallet next $ \wallet -> do
        let start = (storeManifest (walletStore wallet)).seen.runs
        followed <- stepsOf quietHooks (madeSource oldChain) wallet (take 6 (connects oldChain))
        pure (start == (storeManifest (walletStore followed)).seen.runs)
      runs `shouldBe` True
  it "adds the keys of a block that differs from the one that the generation before folded at its height" $
    -- Block 1 of another chain pays y1, and block 2, after it, differs too
    withBefore $ \(old, next) -> do
      _ <- newGeneration settings defaultWidth old next [chain]
      let other = chainPaying ["w0", "y1", "w10", "x3", "x4", "x5"]
      seen <- withWallet next $ \wallet -> do
        followed <- stepsOf quietHooks (madeSource other) wallet (connects other)
        seenAmong (walletSeen followed) [key "y1"]
      seen `shouldBe` Right [key "y1"]
  it "deletes the frozen lines once the store holds a block at the height of each" $
    withBefore $ \(old, next) -> do
      _ <- newGeneration settings defaultWidth old next [chain]
      there <- withWallet next $ \wallet -> do
        early <- stepsOf quietHooks (madeSource oldChain) wallet (take 5 (connects oldChain))
        beforeFold <- doesFileExist (next </> "frozen.dat")
        _ <- stepsOf quietHooks (madeSource oldChain) early (take 1 (drop 5 (connects oldChain)))
        (beforeFold,) <$> doesFileExist (next </> "frozen.dat")
      there `shouldBe` (True, False)

-- | An account that a later start adds while the new first sync runs.
-- 'paidV': block 1 pays v1, which the generation before folded, so the
-- seen set that the sync linked holds v1. 'lateV': block 7 pays v1, which
-- only the tip layer of the generation before held, so no seen set holds
-- it.
addedDuringSpec :: Spec
addedDuringSpec = describe "an account added at a start during the new first sync" $ do
  it "has a past when the seen set that the sync linked holds a key of it" $
    withBeforeOf paidV $ \(old, next) -> do
      _ <- newGeneration settings defaultWidth old next [chain]
      addedPast settings defaultWidth next [[accountV]] `shouldReturn` Right [True]
  it "has no past when only the tip layer of the generation before held a key of it" $
    withBeforeOf lateV $ \(old, next) -> do
      _ <- newGeneration settings defaultWidth old next [chain]
      addedPast settings defaultWidth next [[accountV]] `shouldReturn` Right [False]
  it "with a past, is answered with its past once the sync, started again from its first block with every account, has read the chain again" $
    -- The new first sync starts with w; a later start adds v, and the
    -- sync starts again, from the generation of the sync, with w and v
    withBeforeOf paidV $ \(old, next) -> do
      _ <- newGeneration settings defaultWidth old next [chain]
      let again = takeDirectory next </> "wallet-3"
      _ <- newGeneration settings defaultWidth next again [chain, accountV]
      standings <- bracket (openedWallet settings again [chain, accountV] quietHooks) closeWallet $ \wallet -> do
        followed <- stepsOf quietHooks (madeSource paidV) wallet (connects paidV)
        standingsOf followed (emptyMempool btcRegTest) (map address ["v1", "v0"])
      standings `shouldBe` Right [Watched, Watched]
  it "with no past, added in place, is answered whole once the sync has read the chain" $
    withBeforeOf lateV $ \(old, next) -> do
      _ <- newGeneration settings defaultWidth old next [chain]
      standings <- bracket (openedWallet settings next [chain, accountV] quietHooks) closeWallet $ \wallet -> do
        followed <- stepsOf quietHooks (madeSource lateV) wallet (connects lateV)
        standingsOf followed (emptyMempool btcRegTest) (map address ["v1", "v0"])
      standings `shouldBe` Right [Watched, Watched]
  where
    paidV = chainPaying ["w0", "v1", "w1", "x3", "x4", "x5", "w2", "w3"]
    lateV = chainPaying ["w0", "w1", "w2", "x3", "x4", "x5", "w3", "v1"]
    accountV = namedChain kinds "v"

-- | The kinds of address of regtest.
kinds :: AddressKinds
kinds = addressKinds btcRegTest

-- | The chain of the wallet: w0, w1...
chain :: ChainSetting
chain = namedChain kinds "w"

-- | The small settings.
settings :: WalletSettings
settings = smallSettings kinds

-- | The chain that the generation before followed.
oldChain :: [Made]
oldChain = chainPaying ["w0", "w5", "w10", "x3", "x4", "x5", "w3", "w7"]

-- | The steps that read blocks, in their order.
connects :: [Made] -> [Step]
connects made = [Connect one.checked | one <- made]

-- | The key of a name, and its address.
key :: String -> AddressKey
key = keyOfName kinds

address :: String -> Address
address = addressOfName btcRegTest

-- | A source that holds the keys of these names.
holding :: [String] -> Held
holding names keys = pure (Right (Set.intersection (Set.fromList keys) (Set.fromList (map key names))))

-- | The id of the coinbase of 'chainPaying' at a height, that pays a name.
coinbaseId :: Int -> String -> TxHash
coinbaseId height name = txHash (coinbaseOf height 0 name 5000000000)

-- | An id that the generation before named gone: the coinbase of block 0
-- of Bitcoin.
goneId :: TxHash
goneId = fromJust (hexToTxHash "4a5e1e4baab89f3a32518a88c31bc87f618f76673e2cc77ab2127b7afdeda33b")

-- | Runs a case on the folder of a generation that followed 'oldChain',
-- closed, and the folder of the next one, not made.
withBefore :: ((FilePath, FilePath) -> IO a) -> IO a
withBefore = withBeforeOf oldChain

-- | 'withBefore', with the generation before at the end of another chain.
withBeforeOf :: [Made] -> ((FilePath, FilePath) -> IO a) -> IO a
withBeforeOf made action = withFolderOf [] $ \root -> do
  let old = root </> "wallet-1"
  createDirectory old
  _ <- withWallet old $ \wallet -> stepsOf quietHooks (madeSource made) wallet (connects made)
  action (old, root </> "wallet-2")

-- | An action on the wallet of a generation folder, opened, then closed:
-- with the files of every wallet that the steps made from it.
withWallet :: FilePath -> (Wallet -> IO a) -> IO a
withWallet folder = bracket (openedWallet settings folder [chain] quietHooks) closeWallet

-- | An action on the wallet of a generation folder once it has read
-- blocks.
followedAgain :: FilePath -> [Made] -> (Wallet -> IO a) -> IO a
followedAgain folder made action = withWallet folder $ \wallet -> stepsOf quietHooks (madeSource made) wallet (connects made) >>= action

-- | The lines of a file of blocks.
linesOf :: BS.ByteString -> [BS.ByteString]
linesOf bytes
  | BS.null bytes = []
  | otherwise = BS.take entrySize bytes : linesOf (BS.drop entrySize bytes)

roomSpec :: Spec
roomSpec = describe "the room of the start of a new first sync" $ do
  it "is the frozen lines, the keys of each chain from index 0 to its end, the ids, and 1 MiB for the small files" $
    -- 4000 + (9 + 11) keys × 12 = 240 + 3 ids × 32 = 96 + 8 for the
    -- height + 1048576 = 1052920
    startBytes 4000 [8, 10] 3 `shouldBe` 1052920
  it "refuses a drive with less room free than the start writes, in megabytes, and says that nothing was changed" $
    startShort 40000000 2500000
      `shouldBe` Just "its drive has 2 MB free, and the start of the sync writes 40 MB there. Nothing was changed: free some room, then start the indexer again"
  it "counts the room free down and the room needed up, so that a drive short of one byte does not show the two equal" $
    startShort 2000001 2000000
      `shouldBe` Just "its drive has 2 MB free, and the start of the sync writes 3 MB there. Nothing was changed: free some room, then start the indexer again"
  it "lets a drive with the room that the start writes start" $
    startShort 2000000 2000000 `shouldBe` Nothing
  it "says, after a write that fails on a full drive, that nothing was changed and that the next start deletes what was written" $
    startFailed (mkIOError fullErrorType "writing" Nothing (Just "index/wallet-2/frozen.dat"))
      `shouldBe` "the drive is full. Nothing was changed, and the next start deletes what was written: free some room, then start the indexer again"
  it "gives the reason of the system after another failed write" $
    startFailed (mkIOError doesNotExistErrorType "writing" Nothing (Just "index/wallet-2/frozen.dat"))
      `shouldBe` "a write failed (index/wallet-2/frozen.dat: writing: does not exist). Nothing was changed, and the next start deletes what was written"
