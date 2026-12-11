{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The files of a generation of wallet mode: what each holds, that
-- each reads back as it was written, and the check of a step of a merge
-- of the seen set written apart before its commit.
module Haskoin.Indexer.Wallet.StoreSpec (spec) where

import Control.Concurrent.Async (forConcurrently)
import Control.Exception (IOException, bracket, try)
import Control.Monad (foldM, forM)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Haskoin.Indexer.Files.Address.Fold (Changes (..))
import Haskoin.Indexer.Files.Address.Record (Output (..))
import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Data.Word (Word32)
import Haskoin.Indexer.RegtestData (Fixture (..), NodeBlock (..), NodeInput (..), NodeTx (..), bitcoinRegtest, cutFile, withFolderOf)
import Haskoin.Indexer.RegtestIndex (Regtest (..), withRegtestIndex)
import Haskoin.Indexer.RestNode (RestChain (..), loadRestChain)
import Haskoin.Indexer.Wallet.Index
import Haskoin.Indexer.Wallet.Journal (JournalEntry (..), decodeJournal, encodeJournal)
import Haskoin.Indexer.Wallet.KeyTable (packKeys)
import Haskoin.Indexer.Wallet.MadeChain (keyOfName)
import Haskoin.Indexer.Wallet.Record (Record (..), RecordKind (..), decodeRecord, encodeRecord)
import Haskoin.Indexer.Wallet.Rest.Block (checkBlock)
import Haskoin.Indexer.Wallet.Seen.Coder (defaultWidth)
import Haskoin.Indexer.Wallet.Follow.FollowerRun (chainPaying)
import Haskoin.Indexer.Wallet.MadeChain (Made (..))
import Haskoin.Indexer.Wallet.Seen.Snapshot (seenAmong)
import Haskoin.Indexer.Wallet.Store (WrittenStep, allRecords, entryAt, storeFolder, storeHeight, writeSeenStep)
import Haskoin.Indexer.Wallet.Window (WindowSettings (..))
import Haskoin.Indexer.RegtestAddresses (NodeAddress (..), nodeAddresses, scriptAs)
import Haskoin.Indexer.Wallet.Store.Manifest (StoreManifest (..), decodeStoreManifest, emptyManifest, encodeStoreManifest, storeManifestPath)
import Haskoin.Indexer.Wallet.Store.Small
import Haskoin.Indexer.Wallet.WalletRun
import Haskoin.Block.Common (headerHash)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Transaction.Common (TxHash, hexToTxHash)
import Data.List (sort)
import Data.Maybe (fromJust)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  describe "the manifest" $ do
    it "of a store that folded no block names the files of commit 0, then the seen set" $
      BC.lines (encodeStoreManifest (emptyManifest defaultWidth)) `shouldStartWith` ["haskoin-indexer-wallet-store 1", "commit 0", "blocks 0", "records 0 0 0", "txids 0 0", "spenders 0 0", "addresses 0 0", "journal 0 0", "seen", "haskoin-indexer-seen 1"]
    it "reads back as it was written" $
      let m = (emptyManifest defaultWidth) {commit = 12, blocks = 241, recordsEnd = 18215, keysEnd = 30, lastBlock = 17980, txidsFile = 12, txidsCount = 26} :: StoreManifest
       in decodeStoreManifest (encodeStoreManifest m) `shouldBe` Right m
    it "refuses a manifest whose field of records has two counts" $
      decodeStoreManifest (BC.unlines ["haskoin-indexer-wallet-store 1", "commit 0", "blocks 0", "records 0 0", "txids 0 0", "spenders 0 0", "addresses 0 0", "journal 0 0", "seen"])
        `shouldBe` Left "the field records of the manifest of the wallet store is not 3 counts"

  describe "blocks.dat" $ aroundAll withFoldedChain $ do
    it "has the line of the whole index for each block, but the place of the block in the node's files, which is zero, and of its undo data, which is none" $ \(regtest, wallet) -> do
      whole <- BS.readFile (regtest.folder </> "index" </> "blocks.dat")
      mine <- BS.readFile (storeFolder (walletStore wallet) </> "blocks.dat")
      -- Each line of 180 bytes: the header (80), the file and the offset
      -- of the block (8), its size (4), the place of its undo data (12)
      let placeless line = BS.take 80 line <> BS.replicate 8 0 <> BS.take 4 (BS.drop 88 line) <> BS.replicate 12 0 <> BS.drop 104 line
      mine `shouldBe` BS.concat (map placeless (linesOf whole))
    it "has the 241 blocks of the chain" $ \(_, wallet) ->
      storeHeight (walletStore wallet) `shouldBe` 240
    it "gives each height the header of the node's block there, when 8 threads read at once" $ \(regtest, wallet) -> do
      let hashes = Map.fromList [(node.height, blockHash node.hash) | node <- regtest.chain]
          -- Each thread reads every height 20 times, from its own start
          heightsOf n = [(n * 31 + i) `mod` 241 | i <- [0 .. 241 * 20 - 1]]
          readAll n = forM (heightsOf n) $ \height -> do
            entry <- entryAt (walletStore wallet) height >>= orFail
            pure [height | Just (headerHash entry.header) /= Map.lookup height hashes]
      wrong <- concat . concat <$> forConcurrently [0 .. 7 :: Int] readAll
      take 5 wrong `shouldBe` []

  describe "records.dat" $ aroundAll withFoldedChain $ do
    it "reads each record back as it was written" $ \(_, wallet) -> do
      records <- allRecords (walletStore wallet) >>= orFail
      mapM (decodeRecord . encodeRecord) records `shouldBe` Right records
    it "keeps as wallet transactions those that pay or spend from an address of the chain, as the node's blocks give them" $ \(regtest, wallet) -> do
      records <- allRecords (walletStore wallet) >>= orFail
      Set.fromList [record.number | record <- records, record.kind == WalletTx] `shouldBe` Set.fromList (concatMap (\address -> address.history) (nodeAddresses regtest.chain))
    it "keeps as the other records the transactions that spend an output of a wallet transaction and are not one" $ \(regtest, wallet) -> do
      records <- allRecords (walletStore wallet) >>= orFail
      let numbered = zip [0 :: Word32 ..] (concatMap (\node -> node.transactions) regtest.chain)
          walletTxs = Set.fromList (concatMap (\address -> address.history) (nodeAddresses regtest.chain))
          walletIds = Set.fromList [tx.txid | (n, tx) <- numbered, Set.member n walletTxs]
          spenders = Set.fromList [n | (n, tx) <- numbered, Set.notMember n walletTxs, any (\input -> maybe False (`Set.member` walletIds) input.txid) tx.inputs]
      Set.fromList [record.number | record <- records, record.kind == SpenderRecord] `shouldBe` spenders

  describe "the journal" $
    it "reads back as it was written" $
      let entries =
            [ JournalEntry {height = 7, recordsEnd = 100, keysEnd = 18, lastBlock = 0, changes = []},
              JournalEntry {height = 8, recordsEnd = 312, keysEnd = 18, lastBlock = 0, changes = [Changes {key = keyOfName kinds "w1", funded = [Output {tx = 9, position = 3, amount = 5000}], spent = [(Output {tx = 4, position = 1, amount = 70}, 9)]}]}
            ]
       in decodeJournal (encodeJournal entries) `shouldBe` Right entries

  describe "the files of the window, the unknown addresses and the ids" $ do
    it "read back as they were written" $ withFolderOf [] $ \folder -> do
      let lines' = [ChainLine {label = "receiving", used = 4, end = 100004}, ChainLine {label = "change", used = -1, end = 99999}]
          unknown = Map.fromList [(keyOfName kinds "w4", SeenWhenEntered)]
      writeWindow folder lines'
      writeUnknown folder unknown
      writeIds folder "left-ids" Set.empty
      (,,) <$> readWindow folder <*> readUnknown folder <*> readIds folder "left-ids" `shouldReturn` (Right (Just lines'), Right unknown, Right Set.empty)
    it "a start cuts the keys of a chain past the end that the window gives" $ withFolderOf [] $ \folder -> do
      appendKeys folder 0 0 (packKeys (map (\n -> keyOfName kinds ("w" <> show n)) [0 .. 9 :: Int]))
      _ <- readKeys folder 0 4
      BS.length <$> BS.readFile (folder </> "window-0.dat") `shouldReturn` 60

  describe "the carried ids of a new first sync" $ do
    it "are 8 bytes of the height to reach, then each id of 32 bytes in its order" $ withFolderOf [] $ \folder -> do
      writeCarried folder Carried {reach = 1040, ids = Set.fromList [firstId]}
      -- 1040 = 0x0410; the id in the order of its bytes, the reverse of
      -- its hex
      BS.readFile (folder </> "carried-ids")
        `shouldReturn` BS.pack ([0, 0, 0, 0, 0, 0, 4, 16] <> reverse [0x4a, 0x5e, 0x1e, 0x4b, 0xaa, 0xb8, 0x9f, 0x3a, 0x32, 0x51, 0x8a, 0x88, 0xc3, 0x1b, 0xc8, 0x7f, 0x61, 0x8f, 0x76, 0x67, 0x3e, 0x2c, 0xc7, 0x7a, 0xb2, 0x12, 0x7b, 0x7a, 0xfd, 0xed, 0xa3, 0x3b])
    it "read back as they were written" $ withFolderOf [] $ \folder -> do
      writeCarried folder Carried {reach = -1, ids = Set.fromList [firstId, secondId]}
      readCarried folder `shouldReturn` Right (Just Carried {reach = -1, ids = Set.fromList [firstId, secondId]})
    it "are none without their file: no new first sync carries ids" $ withFolderOf [] $ \folder ->
      readCarried folder `shouldReturn` Right Nothing
    it "are refused when the file is too short for a height, and never read as height 0" $ withFolderOf [] $ \folder -> do
      BS.writeFile (folder </> "carried-ids") (BS.replicate 7 0)
      readCarried folder `shouldReturn` Left "carried-ids of the wallet is not whole"
    it "are refused when the file ends inside an id" $ withFolderOf [] $ \folder -> do
      BS.writeFile (folder </> "carried-ids") (BS.replicate (8 + 31) 0)
      readCarried folder `shouldReturn` Left "carried-ids of the wallet is not whole"

  -- The step is written after blocks 0 to 14 ('withWrittenStep'). Blocks
  -- 15 to 17 then make a fold at block 17, commit 5, whose run takes the
  -- next name of a file of the seen set: seen-0-4, the name of the step's
  -- file
  describe "a step of a merge of the seen set, written apart and committed after" $ do
    it "is refused after a fold that committed since it was written, and the manifest stays the fold's" $ withWrittenStep $ \folder wallet written -> do
      folded <- foldM (stepUnmerged quietHooks noSource) wallet (map (.checked) (drop 15 madeBlocks))
      refused <- try (commitWrittenStep quietHooks folded written)
      manifest <- decodeStoreManifest <$> BS.readFile (storeManifestPath folder)
      closeWallet folded
      (either (\e -> show (e :: IOException)) (const "committed") refused, (.commit) <$> manifest)
        `shouldBe` ("user error (a step of a merge of the seen set cannot be committed: it was planned at commit 4, and the store is at commit 5)", Right 5)
    it "leaves the run of that fold, in the file of the step's name: a start sees the keys of the 15 folded blocks" $ withWrittenStep $ \folder wallet written -> do
      folded <- foldM (stepUnmerged quietHooks noSource) wallet (map (.checked) (drop 15 madeBlocks))
      _ <- try @IOException (commitWrittenStep quietHooks folded written)
      closeWallet folded
      reopened <- openedWallet (smallSettings kinds) folder [namedChain kinds "w"] quietHooks
      -- Blocks 0 to 14 are folded, each paying x0 to x14
      let keys = [keyOfName kinds ("x" <> show h) | h <- [0 .. 14 :: Int]]
      seen <- seenAmong (walletSeen reopened) keys
      closeWallet reopened
      fmap sort seen `shouldBe` Right (sort keys)
    it "is refused when its file is not on the drive with its bytes, and the manifest stays at the commit before" $ withWrittenStep $ \folder wallet written -> do
      cutFile (folder </> "seen-0-4") 0
      refused <- try (commitWrittenStep quietHooks wallet written)
      manifest <- decodeStoreManifest <$> BS.readFile (storeManifestPath folder)
      closeWallet wallet
      -- The 12 keys of the four runs fit one block: 4,096 bytes, and its
      -- first fingerprint of 8 bytes, 4,104
      (either (\e -> show (e :: IOException)) (const "committed") refused, (.commit) <$> manifest)
        `shouldBe` ("user error (a step of a merge of the seen set cannot be committed: " <> (folder </> "seen-0-4") <> " is not on the drive with its 4104 bytes)", Right 4)
  where
    kinds = addressKinds btcRegTest

-- | Blocks 0 to 17, which pay x0 to x17.
madeBlocks :: [Made]
madeBlocks = chainPaying ["x" <> show h | h <- [0 .. 17 :: Int]]

-- | A block that no test reads again.
noSource :: BlockSource
noSource _ = pure (Left "no read again")

-- | A wallet of the small settings in a new folder that read blocks 0 to
-- 14 with no merge: folds at blocks 5, 8, 11 and 14, commits 1 to 4, made
-- four runs of tier 0 of the seen set, whose merge of one step the
-- default policy makes due. Then that step written apart, in seen-0-4,
-- and not committed.
withWrittenStep :: (FilePath -> Wallet -> WrittenStep -> IO ()) -> IO ()
withWrittenStep action = withFolderOf [] $ \folder -> do
  let kinds = addressKinds btcRegTest
  opened <- openedWallet (smallSettings kinds) folder [namedChain kinds "w"] quietHooks
  wallet <- foldM (stepUnmerged quietHooks noSource) opened (map (.checked) (take 15 madeBlocks))
  written <- writeSeenStep (walletStore wallet) >>= orFail >>= maybe (fail "no step of a merge is due after four folds") pure
  action folder wallet written

-- | Two ids of transactions: the coinbase of block 0 of Bitcoin, and of
-- block 1.
firstId, secondId :: TxHash
firstId = fromJust (hexToTxHash "4a5e1e4baab89f3a32518a88c31bc87f618f76673e2cc77ab2127b7afdeda33b")
secondId = fromJust (hexToTxHash "0e3e2357e806b6cdb1f70b54c3a3a17b6714ee1f0e68bebb44a74b1efd512098")

-- | The lines of 180 bytes of a file of blocks.
linesOf :: BS.ByteString -> [BS.ByteString]
linesOf bytes
  | BS.null bytes = []
  | otherwise = BS.take 180 bytes : linesOf (BS.drop 180 bytes)

-- | The whole index of the regtest chain of Bitcoin Core, and a wallet
-- that followed its main chain with a fold at each block: every block
-- is in its store.
withFoldedChain :: ((Regtest, Wallet) -> IO ()) -> IO ()
withFoldedChain action = withRegtestIndex $ \regtest -> withFolderOf [] $ \folder -> do
  rest <- loadRestChain bitcoinRegtest
  let kinds = addressKinds rest.fixture.network
      checked node = either (error . show) id (checkBlock kinds (blockHash node.hash) (rest.blocks Map.! blockHash node.hash) (rest.spent Map.! blockHash node.hash))
      -- Every address of the chain, watched from the start
      settings = (walletSettings kinds) {window = WindowSettings {lookahead = 1000, gap = 1000, growth = 1000}, keep = 0, foldSize = 1, journalKeep = Newest 288, cores = 1}
  -- The steps share the store of the wallet opened: closing it closes the
  -- files of every wallet after it
  bracket (openedWallet settings folder [listedChain "all" (map (scriptAs rest.fixture.network) (nodeAddresses rest.chain))] quietHooks) closeWallet $ \wallet -> do
    followed <- foldM (\w node -> stepWallet quietHooks (\_ -> pure (Left "no read again")) w (Connect (checked node))) wallet rest.chain
    action (regtest, followed)
