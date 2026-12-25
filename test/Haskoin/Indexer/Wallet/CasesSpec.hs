{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The wallet index on blocks made in the test: cases worked by hand at
-- a small scale (a lookahead of 3, a tip layer of 3 blocks after a fold
-- of 3), which the regtest fixtures do not hold; then the properties of
-- the fold and of its undo, and a stop at each write.
module Haskoin.Indexer.Wallet.CasesSpec (spec) where

import Control.Concurrent.Async (async, asyncThreadId, mapConcurrently, wait)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (IOException, bracket, throwIO, try)
import Control.Monad (foldM, forM, forM_, unless, when)
import Data.ByteString qualified as BS
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isPrefixOf, sort)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, isNothing)
import Data.Set qualified as Set
import Data.Vector.Unboxed qualified as VU
import Haskoin.Indexer.Backoff (blockedOnStm)
import Haskoin.Indexer.Files.Address.Record (AddressData (..), Output (..))
import Haskoin.Indexer.Files.Manifest (fileNameText)
import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.OpenedFiles (filesOpenIn)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Wallet.Follow.FollowerRun (mergingSettings)
import Haskoin.Indexer.Wallet.Index
import Haskoin.Indexer.Wallet.MadeChain
import Haskoin.Indexer.Wallet.Record (Record (..))
import Haskoin.Indexer.Wallet.Seen.Coder (defaultWidth)
import Haskoin.Indexer.Wallet.Seen.Snapshot (seenAmong)
import Haskoin.Indexer.Wallet.Seen.Writer (SeenPoint (..))
import Haskoin.Indexer.Wallet.Store (StorePoint (..), storeHeight)
import Haskoin.Indexer.Wallet.Store.Small (Unknown (..), readIds, writeFirstSync)
import Haskoin.Indexer.Wallet.Tip (TipBlock (..))
import Haskoin.Indexer.Wallet.View
import Haskoin.Indexer.Wallet.WalletRun
import Haskoin.Indexer.Wallet.Window (WindowSettings (..), chainUsed)
import Haskoin.Network.Constants (bchRegTest, btcRegTest)
import Haskoin.Network.Data (KnownChain, Net (..), Network)
import Haskoin.Store.Data (Balance (..), BlockRef (..), Transaction (..), TxRef (..), Unspent (..))
import Haskoin.Transaction.Common (LockTime (..), OutPoint (..), Satoshi (..), Tx (..), TxHash, TxIn (..), TxOut (..), finalSequence, txHash)
import System.Directory (createFileLink, doesFileExist, listDirectory, removeFile, renameFile)
import System.FilePath ((</>))
import System.Posix.Files (createLink)
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess)
import Test.QuickCheck (Gen, chooseInt, forAll, ioProperty)

spec :: Spec
spec = do
  describe "a key that enters the window after its payment" $ aroundAll (ranOn enteredAfterPayment) $ do
    it "finds the payment in the tip layer, and its spend in a later block: w6 has two transactions" $ \ran -> do
      refs <- addressTxRefs ran.wallet (named "w6") >>= orFail
      -- The spend at height 2, position 1, then the coinbase of height 1
      [(ref.block.height, ref.block.position) | ref <- refs] `shouldBe` [(2, 1), (1, 0)]
    it "leaves w6 no coin" $ \ran ->
      addressUnspent btcRegTest ran.wallet (named "w6") `shouldReturn` Right []
    it "gives w6 a balance of 0, 50 coins received" $ \ran -> do
      balance <- addressBalance ran.wallet (named "w6") >>= orFail
      (balance.confirmed.get, balance.received.get, balance.txs, balance.utxo) `shouldBe` (0, 5000000000, 2, 0)

  describe "Bitcoin Cash, a child before its parent in a block" $ aroundAll (ranOn childFirst) $ do
    it "keeps both: w1 has the parent at position 2, then the child at position 1" $ \ran -> do
      refs <- addressTxRefs ran.wallet (namedAs bchRegTest "w1") >>= orFail
      [(ref.block.height, ref.block.position) | ref <- refs] `shouldBe` [(2, 2), (2, 1)]
    it "leaves w1 no coin" $ \ran ->
      addressUnspent bchRegTest ran.wallet (namedAs bchRegTest "w1") `shouldReturn` Right []

  describe "a reorganisation 4 deep, below the fold" $ aroundAll (ranOn deepReorganisation) $ do
    it "undoes the last folded block: 2 blocks stay folded" $ \ran ->
      storeHeight (walletStore ran.wallet) `shouldBe` 1
    it "holds the 5 blocks of the new branch in its tip layer, the newest at height 6" $ \ran ->
      (length (walletTip ran.wallet), newestHeight ran.wallet) `shouldBe` (5, 6)

  describe "a payment past the window, folded, then one inside it" $ aroundAll (ranOn pastTheWindow) $ do
    it "makes w4, which a folded block paid before it entered the window, unknown" $ \ran ->
      Map.keys (walletUnknown ran.wallet) `shouldBe` [keyOfName (addressKinds btcRegTest) "w4"]
    it "does not count the unknown w4 as a use: u is 1" $ \ran ->
      chainUsed (walletWindow ran.wallet) 0 `shouldBe` 1
    it "answers for w1: its coinbase of height 8" $ \ran -> do
      coins <- addressUnspent btcRegTest ran.wallet (named "w1") >>= orFail
      [(coin.block.height, coin.outpoint.index, coin.value.get) | coin <- coins] `shouldBe` [(8, 0, 5000000000)]

  describe "a key that enters the window after a payment by a transaction that spends an output of a wallet transaction" $
    aroundAll (ranOn paidBySpender) $ do
      it "gives w5 the payment: one transaction, at height 2, position 1" $ \ran -> do
        refs <- addressTxRefs ran.wallet (named "w5") >>= orFail
        [(ref.block.height, ref.block.position) | ref <- refs] `shouldBe` [(2, 1)]
      it "gives w5 its coin of 1999990000 satoshis" $ \ran -> do
        coins <- addressUnspent btcRegTest ran.wallet (named "w5") >>= orFail
        [(coin.block.height, coin.outpoint.index, coin.value.get) | coin <- coins] `shouldBe` [(2, 0, 1999990000)]

  describe "a spend of the coin of an unknown address that has no record" $
    it "folds the block of the spend like any other: the store holds the blocks up to height 11" $
      withFolderOf [] $ \folder -> do
        ran <- spentUnknown folder
        closeWallet ran.wallet
        storeHeight (walletStore ran.wallet) `shouldBe` 11

  describe "keys that enter during the read again of the tip, paid before the block read again and spent in it" $
    aroundAll (ranOn enteredDuringReread) $ do
      it "gives w6 its payment at height 1 and its spend at height 2" $ \ran -> do
        refs <- addressTxRefs ran.wallet (named "w6") >>= orFail
        [(ref.block.height, ref.block.position) | ref <- refs] `shouldBe` [(2, 1), (1, 0)]
      it "leaves w6 no coin" $ \ran ->
        addressUnspent btcRegTest ran.wallet (named "w6") `shouldReturn` Right []

  describe "a reader that still holds the wallet before a fold" $
    it "gets the answer of that wallet after the fold: w0 has its coinbases of heights 4 and 0" $
      withFolderOf [] $ \folder -> do
        let made = madeChain kinds Map.empty genesisPrev 0 0 ([[cb 0 "w0"]] <> settled [1 .. 3] <> [[cb 4 "w0"]] <> settled [5 .. 8])
            source = sourceOfMade made
            settings = smallSettings btcRegTest
        wallet <- openedWallet settings folder [namedChain kinds "w"] quietHooks
        -- Blocks 0 to 7: the first fold took blocks 0 to 2
        upTo7 <- stepsOf quietHooks source wallet (map (Connect . (.checked)) (take 8 made))
        -- Block 8: the tip layer holds blocks 3 to 8, and a fold is due
        held <- connectBlock quietHooks source upTo7 (made !! 8).checked >>= orFail
        readers <- newReaders id held
        (refs, folded) <- withReader readers $ \reader -> do
          (folded, _) <- foldTip quietHooks (newestHeight held) held >>= orFail
          giveReaders readers folded
          (,folded) <$> addressTxRefs reader (named "w0")
        closeWallet folded
        fmap (map (\ref -> (ref.block.height, ref.block.position))) refs `shouldBe` Right [(4, 0), (0, 0)]

  describe "answers at once" $
    it "gives threads that ask at once for the transactions of folded blocks the time of each block" $
      withFolderOf [] $ \folder -> do
        -- Each block of height h pays w0 with its coinbase; a made block
        -- has the time 1700000000 + 1000 h
        let made = madeChain kinds Map.empty genesisPrev 0 0 [[cb h "w0"] | h <- [0 .. 29]]
        wallet <- openedWallet (smallSettings btcRegTest) folder [namedChain kinds "w"] quietHooks
        done <- stepsOf quietHooks (sourceOfMade made) wallet (map (Connect . (.checked)) made)
        -- Heights 0 to 26 are folded: the last fold, after block 29,
        -- leaves blocks 27 to 29 in the tip layer
        let asked = [(t * 7 + i) `mod` 27 | t <- [0 .. 15 :: Int], i <- [0 .. 99]]
        answers <- mapConcurrently (\h -> fmap (fmap (\tx -> (tx.block, tx.timestamp))) <$> walletTransaction btcRegTest done (txHash (cb h "w0"))) asked
        closeWallet done
        let wrong = [(h, answer) | (h, answer) <- zip asked answers, answer /= Right (Just (BlockRef {height = fromIntegral h, position = 0}, 1700000000 + 1000 * fromIntegral h))]
        take 3 wrong `shouldBe` []

  describe "a transaction that spends from a wallet transaction, whose payee enters the window later" $ aroundAll (ranOn spenderThenWallet) $ do
    -- t2 spends an output of t1 to x1, which no chain watches, and pays
    -- w5, outside the window w0 to w3; then w3 is used and w5 enters
    it "gives w5 the coin of t2: height 2, output 0, 20 coins less the fee of 10,000" $ \ran -> do
      coins <- addressUnspent btcRegTest ran.wallet (named "w5") >>= orFail
      [(coin.block.height, coin.outpoint.index, coin.value.get) | coin <- coins] `shouldBe` [(2, 0, 1999990000)]
    it "gives w5 a balance of 1999990000 received and confirmed, in 1 transaction" $ \ran -> do
      balance <- addressBalance ran.wallet (named "w5") >>= orFail
      (balance.confirmed.get, balance.received.get, balance.txs, balance.utxo) `shouldBe` (1999990000, 1999990000, 1, 1)

  describe "a key that enters the window in the second round of a block, paid before the first round's earliest block and spent after it" $ aroundAll (ranOn twoRounds) $ do
    -- w2 is used at height 4: w3 to w5 enter, height 2 pays w5, w6 to
    -- w8 enter, height 1 paid w8 and height 3 spends its coin
    it "gives w8 the transaction that paid it and the one that spent it" $ \ran -> do
      refs <- addressTxRefs ran.wallet (named "w8") >>= orFail
      [(ref.block.height, ref.block.position) | ref <- refs] `shouldBe` [(3, 1), (1, 1)]
    it "gives w8 a balance of 0, 4999990000 received in 2 transactions" $ \ran -> do
      balance <- addressBalance ran.wallet (named "w8") >>= orFail
      (balance.confirmed.get, balance.received.get, balance.txs, balance.utxo) `shouldBe` (0, 4999990000, 2, 0)
    it "uses w8: the chain's used index is 8, reached by steps of 3 from -1" $ \ran ->
      chainUsed (walletWindow ran.wallet) 0 `shouldBe` 8

  describe "a coin of a key that a folded block paid before it entered the window, spent later" $ aroundAll (ranOn unknownCoinSpent) $ do
    -- w4 is unknown; its coin comes from a wallet transaction of the
    -- store, and a block of the tip layer spends it
    it "folds the block of the spend: the store holds the 9 blocks 0 to 8" $ \ran ->
      storeHeight (walletStore ran.wallet) `shouldBe` 8
    it "keeps w4 unknown" $ \ran ->
      Map.keys (walletUnknown ran.wallet) `shouldBe` [keyOfName (addressKinds btcRegTest) "w4"]
    it "gives w0 its coinbase and the transaction that spends it" $ \ran -> do
      refs <- addressTxRefs ran.wallet (named "w0") >>= orFail
      [(ref.block.height, ref.block.position) | ref <- refs] `shouldBe` [(1, 1), (0, 0)]

  describe "a chain with every kind of write: folds, a key made unknown, a spender, a reorganisation below the fold" $ do
    aroundAll (ranOn everyWrite) $ do
      it "gives w3 the spend of the rival block: its coinbase of height 4, then the spend at height 6" $ \ran -> do
        refs <- addressTxRefs ran.wallet (named "w3") >>= orFail
        [(ref.block.height, ref.block.position) | ref <- refs] `shouldBe` [(6, 1), (4, 0)]
      it "gives w4 the 20 coins of the rival block" $ \ran -> do
        coins <- addressUnspent btcRegTest ran.wallet (named "w4") >>= orFail
        [(coin.block.height, coin.value.get) | coin <- coins] `shouldBe` [(6, 2000000000)]
      it "keeps every id of the branch that left in the left ids" $ \ran ->
        all (`elem` walletLeft ran.wallet) [txHash t4, txHash (coinbaseOf 7 0 "w2" 5000000000)] `shouldBe` True
    it "starts after a stop at any write as before or after the step, and ends with the same files" (stopsAtEachWrite everySettings stepWallet)
  describe "the chain of every write, read up to the node's best block at height 9, with folds of 4 blocks while the newest block is more than 2 below it" $ do
    it "folds blocks 0 to 3 at block 4, blocks 4 to 6 at block 7, the first within 2 of height 9, and 2 blocks after: the folded height after each step" $
      withFolderOf [] $ \folder -> do
        wallet <- openedWallet everyFarSettings folder [namedChain (addressKinds btcRegTest) "w"] quietHooks
        heights <- foldHeights wallet [step | (step, _) <- everySteps]
        closeWallet wallet
        -- 10 blocks, then 4 undone, then 4 blocks of the rival branch
        heights `shouldBe` [-1, -1, -1, -1, 3, 3, 3, 6, 6, 8, 8, 7, 6, 5, 5, 5, 7, 7]
    it "starts after a stop at any write as before or after the step, and ends with the same files" (stopsAtEachWrite everyFarSettings (stepWalletTo 9))

  describe "a first sync of 8 blocks, one fold among them, stopped at each of its writes" $ do
    -- The tip layer ends with blocks 3 to 7: height 4 pays w1, height 6 w2
    let tipIds = Set.fromList [txHash (cb 4 "w1"), txHash (cb 6 "w2")]
    it "leaves its mark at every stop but the one after its last write, which finds the ids of the tip layer in recent-ids" $ do
      stops <- firstSyncStops
      [stop.atStop | stop <- stops, not stop.atStop.marked] `shouldBe` [OnDrive {marked = False, recentIds = Right tipIds}]
      (last stops).atStop.marked `shouldBe` False
    it "has the ids of the tip layer in recent-ids, and no mark, once a later start has ended it" $ do
      stops <- firstSyncStops
      [stop.stoppedAt | stop <- stops, stop.atEnd /= OnDrive {marked = False, recentIds = Right tipIds}] `shouldBe` []

  describe "a wallet that a reader holds" $ do
    -- w1 is paid at heights 1 and 3; the reader holds the wallet whose
    -- store holds blocks 0 to 2, and the next fold folds block 3
    it "keeps the answers of its moment after a fold and the publication of the wallet after it" $ withFolderOf [] $ \folder -> do
      let made = madeChain kinds Map.empty genesisPrev 0 0 ([[cb 0 "w0"], [cb 1 "w1"], [cb 2 "x2"], [cb 3 "w1"]] <> settled [4 .. 8])
      wallet <- openedWallet (smallSettings btcRegTest) folder [namedChain kinds "w"] quietHooks
      older <- stepsOf quietHooks (sourceOfMade made) wallet [Connect one.checked | one <- take 6 made]
      readers <- newReaders id older
      (refs, newer) <- withReader readers $ \held -> do
        newer <- stepsOf quietHooks (sourceOfMade made) older [Connect one.checked | one <- drop 6 made]
        giveReaders readers newer
        (,newer) <$> (addressTxRefs held (named "w1") >>= orFail)
      closeWallet newer
      [(ref.block.height, ref.block.position) | ref <- refs] `shouldBe` [(3, 0), (1, 0)]
    it "checks keys against the seen set of its moment after the merges of the seen set that the folds after it made due" $ withFolderOf [] $ \folder -> do
      -- The store of the wallet held holds blocks 0 to 2, and its seen set
      -- w0; the folds after it, up to block 17, add runs that a merge joins
      let made = madeChain kinds Map.empty genesisPrev 0 0 ([[cb 0 "w0"]] <> settled [1 .. 20])
      wallet <- openedWallet (smallSettings btcRegTest) folder [namedChain kinds "w"] quietHooks
      older <- stepsOf quietHooks (sourceOfMade made) wallet [Connect one.checked | one <- take 6 made]
      readers <- newReaders id older
      (seen, newer) <- withReader readers $ \held -> do
        newer <- stepsOf quietHooks (sourceOfMade made) older [Connect one.checked | one <- drop 6 made]
        giveReaders readers newer
        (,newer) <$> seenAmong (walletSeen held) [keyOfName kinds "w0"]
      closeWallet newer
      seen `shouldBe` Right [keyOfName kinds "w0"]
    aroundAll (doneOn heldThroughUndo) $ do
      -- The coinbase of height 2 pays w0; the store holds blocks 0 to 2,
      -- and 4 disconnects undo block 2
      it "keeps the answers of its moment through an undo below the fold: the coinbase of w0 at height 2" $ \held ->
        held.answer `shouldBe` Just BlockRef {height = 2, position = 0}
      it "makes the publication of the wallet after the undo wait for it" $ \held ->
        held.waited `shouldBe` True

  describe "a stranger's script with the key of w3, paid then spent" $ aroundAll (ranOn strangerPaid) $ do
    -- Index 3 of the chain has the key of the script of s, and keeps its
    -- own script: from the wallet's side, a collision of keys
    it "keeps no transaction that pays it" $ \ran ->
      (map (\record -> record.txid) <$> walletRecords ran.wallet) >>= (`shouldNotContain` [txHash (cb 1 "s")])
    it "keeps no transaction that spends its output" $ \ran ->
      (map (\record -> record.txid) <$> walletRecords ran.wallet) >>= (`shouldNotContain` [txHash strangerSpend])
    it "counts no use of w3: u stays 0" $ \ran ->
      chainUsed (walletWindow ran.wallet) 0 `shouldBe` 0
    it "gives the key of w3 no address record" $ \ran ->
      addressRecord ran.wallet (keyOfName kinds "s") `shouldReturn` Right Nothing

  describe "a wallet transaction that pays w2 and a stranger's script with the key of w3, and spends the stranger's output" $
    aroundAll (ranOn strangerMixed) $ do
      it "keeps the transaction, which pays w2" $ \ran ->
        (map (\record -> record.txid) <$> walletRecords ran.wallet) >>= (`shouldContain` [txHash mixedPayment])
      it "gives w2 its 30 coins: transaction 3, output 1 of block 2" $ \ran -> do
        -- Transactions 0 to 2 are the coinbases of blocks 0 to 2; the
        -- coinbase of block 2 has output 0
        record <- addressRecord ran.wallet (keyOfName kinds "w2") >>= orFail
        fmap (\one -> VU.toList one.unspent) record `shouldBe` Just [Output {tx = 3, position = 1, amount = 3000000000}]
      it "gives the key of w3 no address record: neither the output to the stranger nor the spend of the stranger's coin" $ \ran ->
        addressRecord ran.wallet (keyOfName kinds "s") `shouldReturn` Right Nothing
      it "counts the use of w2 alone: u is 2" $ \ran ->
        chainUsed (walletWindow ran.wallet) 0 `shouldBe` 2

  describe "Bitcoin Cash, tokens paid to w1 by a transaction that nothing else makes the wallet's" $ aroundAll (ranOn tokensPaid) $ do
    it "gives w1 the coin with the tokens: 20 coins, output 0 at height 1" $ \ran -> do
      coins <- addressUnspent bchRegTest ran.wallet (namedAs bchRegTest "w1") >>= orFail
      [(coin.block.height, coin.outpoint.index, coin.value.get) | coin <- coins] `shouldBe` [(1, 0, 2000000000)]
    it "counts the payment as a use of w1: u is 1" $ \ran ->
      chainUsed (walletWindow ran.wallet) 0 `shouldBe` 1

  describe "two addresses of the chain with different scripts and one key" $ do
    it "makes the key unknown when both are in the first window: index 2 has the key of w1" $ withFolderOf [] $ \folder -> do
      wallet <- openedWallet (smallSettings btcRegTest) folder [forcedChain kinds "w" [(2, "w1")]] quietHooks
      closeWallet wallet
      walletUnknown wallet `shouldBe` Map.fromList [(keyOfName kinds "w1", SharedKey)]
    it "makes the key unknown when the second one enters later: index 4 has the key of w0" $ withFolderOf [] $ \folder -> do
      -- The use of w1 makes the window reach index 4
      ran <- ranForced [(4, "w0")] [[cb 0 "w1"]] folder
      closeWallet ran.wallet
      walletUnknown ran.wallet `shouldBe` Map.fromList [(keyOfName kinds "w0", SharedKey)]
    it "counts no payment to the key: the coinbase to w1 leaves no record" $ withFolderOf [] $ \folder -> do
      ran <- ranForced [(2, "w1")] [[cb 0 "w1"]] folder
      record <- addressRecord ran.wallet (keyOfName kinds "w1")
      closeWallet ran.wallet
      record `shouldBe` Right Nothing
    it "keeps the key unknown after a start" $ withFolderOf [] $ \folder -> do
      ran <- ranForced [(2, "w1")] [[cb 0 "w1"]] folder
      closeWallet ran.wallet
      again <- openedWallet (smallSettings btcRegTest) folder [forcedChain kinds "w" [(2, "w1")]] quietHooks
      closeWallet again
      walletUnknown again `shouldBe` Map.fromList [(keyOfName kinds "w1", SharedKey)]
    it "gives no use to an address of the key after a start: u stays 4, the index of w4" $ withFolderOf [] $ \folder -> do
      -- w1 then w4 are paid: u is 4, and index 5 enters with the key of
      -- w1, which makes it unknown. The fold at height 5 puts both
      -- payments in the store, whose address records a start reads the
      -- uses of; w5 was never paid
      ran <- ranForced [(5, "w1")] ([[cb 0 "w1"], [cb 1 "w4"]] <> settled [2 .. 6]) folder
      closeWallet ran.wallet
      again <- openedWallet (smallSettings btcRegTest) folder [forcedChain kinds "w" [(5, "w1")]] quietHooks
      closeWallet again
      chainUsed (walletWindow again) 0 `shouldBe` 4

  describe "a payment to w4 past the gap, then index 6 enters with the key of w4 and a script of its own" $ do
    -- A lookahead of 6 and a gap of 3: the window is w0 to w5. The
    -- coinbase of height 0 pays w4, past the gap of u = -1. The coinbase
    -- of height 1 pays w0: u is 0, and index 6 enters with the key of w4,
    -- which then counts for no use. The fold at height 5 puts both
    -- payments in the store; the coinbase of height 6 pays w1. w0 and w1
    -- make u 1 by steps of 1; the use of w4, 3 past 1, would make it 4
    it "drops the use of w4: u is 1" $ withFolderOf [] $ \folder -> do
      wallet <- pastGapShared Nothing folder
      closeWallet wallet
      chainUsed (walletWindow wallet) 0 `shouldBe` 1
    it "gives the same u after a start between the payments to w0 and w1: 1" $ withFolderOf [] $ \folder -> do
      wallet <- pastGapShared (Just 5) folder
      closeWallet wallet
      chainUsed (walletWindow wallet) 0 `shouldBe` 1

  describe "an address of a list that is also w5 of the chain w, paid before w5 enters the window of w" $ do
    -- The list holds the script of w5. w5 is paid at height 0, when the
    -- window of w is w0 to w2; then w1 and w3 are paid, and w5 enters the
    -- window of w at height 2, within the gap 3 of w3. The list watched
    -- its key from the start. With one chain, the read again of height 0
    -- would count the payment when w5 enters
    it "counts the payment as a use of w5: u of the chain w is 5" $ withFolderOf [] $ \folder -> do
      ran <- ranListed [[cb 0 "w5"], [cb 1 "w1"], [cb 2 "w3"]] folder
      closeWallet ran.wallet
      chainUsed (walletWindow ran.wallet) 0 `shouldBe` 5
    it "follows w8, which the gap of w5 reaches: the coinbase of height 3 pays it" $ withFolderOf [] $ \folder -> do
      ran <- ranListed [[cb 0 "w5"], [cb 1 "w1"], [cb 2 "w3"], [cb 3 "w8"]] folder
      refs <- addressTxRefs ran.wallet (named "w8") >>= orFail
      closeWallet ran.wallet
      [(ref.block.height, ref.block.position) | ref <- refs] `shouldBe` [(3, 0)]

  describe "an address of a list that is also w5 of the chain w, paid in a block that a fold took before w5 enters the window of w" $ do
    -- w5 is paid at height 0, which the fold at height 5 takes. w1 is
    -- paid at height 6 and w3 at height 7: w5 enters the window of w,
    -- and the store holds its payment
    it "counts the payment as a use of w5: u of the chain w is 5" $ withFolderOf [] $ \folder -> do
      ran <- ranListed foldedW5 folder
      closeWallet ran.wallet
      chainUsed (walletWindow ran.wallet) 0 `shouldBe` 5
    it "keeps w5 known, since the store holds its past: no address is unknown" $ withFolderOf [] $ \folder -> do
      ran <- ranListed foldedW5 folder
      closeWallet ran.wallet
      walletUnknown ran.wallet `shouldBe` Map.empty
    it "gives the chain w the same u after a start: 5" $ withFolderOf [] $ \folder -> do
      ran <- ranListed foldedW5 folder
      closeWallet ran.wallet
      again <- openedWallet (smallSettings btcRegTest) folder [namedChain kinds "w", listedChain "l" [scriptOf "w5"]] quietHooks
      closeWallet again
      chainUsed (walletWindow again) 0 `shouldBe` 5

  describe "an address of a list that is also w5 of the chain w, which only a transaction of the caller's mempool pays" $
    -- The caller's pass over its mempool gives a use to w5 whenever it is
    -- asked about it; no block pays w5. w1 and w3 are paid at heights 1
    -- and 2, and w5 enters the window of w at height 2, within the gap 3
    -- of w3
    it "asks the mempool about w5 when it enters the window of w, and counts the use: u of the chain w is 5" $
      withFolderOf [] $ \folder -> do
        let hooks = quietHooks {mempoolUses = \_ keys _ -> pure (filter (== keyOfName kinds "w5") keys)}
            made = madeChain kinds Map.empty genesisPrev 0 0 [[cb 0 "x0"], [cb 1 "w1"], [cb 2 "w3"]]
        wallet <- openedWallet (smallSettings btcRegTest) folder [namedChain kinds "w", listedChain "l" [scriptOf "w5"]] hooks
        done <- stepsOf hooks (sourceOfMade made) wallet (map (Connect . (.checked)) made)
        closeWallet done
        chainUsed (walletWindow done) 0 `shouldBe` 5

  describe "a use in the mempool that makes a key enter the window, which a block of the tip layer paid" $ do
    -- The coinbase of height 0 pays w0: the window is w0 to w3. The
    -- coinbase of height 1 pays w5, outside it. A transaction of the
    -- mempool pays w3: w4 to w6 enter, and the read again of height 1
    -- finds the payment to w5
    aroundAll (ranOn mempoolUse) $ do
      it "answers w5 with that payment: the coinbase of height 1" $ \ran -> do
        refs <- addressTxRefs ran.wallet (named "w5") >>= orFail
        [(ref.block.height, ref.block.position) | ref <- refs] `shouldBe` [(1, 0)]
      it "puts the id of that payment among the recent ids, as a new record of a block" $ \ran ->
        Set.member (txHash (cb 1 "w5")) (walletRecent ran.wallet) `shouldBe` True
    -- After a stop the tip layer is empty until the node gives its blocks
    -- again, and the node may have left height 1 meanwhile
    it "finds the id of that payment among the recent ids after a stop" $ withFolderOf [] $ \folder -> do
      ran <- mempoolUse folder
      closeWallet ran.wallet
      reopened <- openedWallet (smallSettings btcRegTest) folder [namedChain kinds "w"] quietHooks
      closeWallet reopened
      Set.member (txHash (cb 1 "w5")) (walletRecent reopened) `shouldBe` True

  describe "a merge of the seen set that fails after its first step committed in the same call" $ aroundAll (doneOn mergeFailedMidway) $ do
    it "gives the reason why it failed" $ \run ->
      run.failure `shouldSatisfy` isJust
    it "gives a wallet whose seen set reads: it finds the key of each block folded before the call" $ \run ->
      fmap sort run.seenBack `shouldBe` Right (sort run.askedBack)
    it "gives the wallet of the step that committed: the folds go on from it, and a start after them finds the key of each folded block in the seen set" $ \run ->
      fmap sort run.seen `shouldBe` Right (sort run.asked)

  describe "a wallet transaction whose block left the chain, then a block of the new branch held it, and folded" $ aroundAll (ranOn confirmedAgain) $ do
    it "answers w1 with it, in the block of the new branch: height 1, position 1" $ \ran -> do
      refs <- addressTxRefs ran.wallet (named "w1") >>= orFail
      [(ref.block.height, ref.block.position) | ref <- refs] `shouldBe` [(1, 1)]
    it "drops its id from the left ids, as the store holds it" $ \ran ->
      Set.member (txHash backAgain) (walletLeft ran.wallet) `shouldBe` False

  describe "a start of a store that holds blocks, whose file window is missing" $ aroundAll (doneOn windowLost) $ do
    it "is refused with the reason" $ \lost ->
      lost.refusal `shouldBe` Just "the wallet store holds blocks, but its file window is missing"
    it "leaves no file of the folder open" $ \lost ->
      lost.openAfter `shouldBe` []

  describe "a start of a store that holds blocks, whose file of transaction ids is missing" $
    it "throws, and leaves no file of the folder open" $
      withFolderOf [] $ \folder -> do
        thrown <- txidsLost folder
        thrown.openAfter `shouldBe` []

  describe "a check of the seen set that throws while keys enter the window" $
    it "closes the files that it opened: the files open in the folder after it are those open before" $
      withFolderOf [] $ \folder -> do
        thrown <- seenThrows folder
        thrown.openAfter `shouldBe` thrown.openBefore

  describe "folds" $ do
    modifyMaxSuccess (const 20) $
      it "a fold then the undo of its blocks leaves the store as it was" $
        forAll ((,) <$> chainOf 12 <*> chooseInt (2, 11)) $ \(blocks, cut) -> ioProperty $ withFolderOf [] $ \folder -> do
          let made = madeChain kinds Map.empty genesisPrev 0 0 blocks
          bracket (openedWallet foldSettings folder [namedChain kinds "w"] quietHooks) closeWallet $ \wallet -> do
            grown <- stepsOf quietHooks (sourceOfMade made) wallet (map (Connect . (.checked)) (take cut made))
            kept <- storeContents grown
            let folded = storeHeight (walletStore grown)
            longer <- stepsOf quietHooks (sourceOfMade made) grown (map (Connect . (.checked)) (drop cut made))
            undone <- stepsOf quietHooks (sourceOfMade made) longer (replicate (newestHeight longer - folded) Disconnect)
            storeContents undone `shouldReturn` kept
    modifyMaxSuccess (const 20) $
      it "folds of 1, 2, 3, 4 or 6 blocks give the same files" $
        forAll (chainOf 12) $ \blocks -> ioProperty $ do
          let made = madeChain kinds Map.empty genesisPrev 0 0 blocks
          contents <-
            mapM
              ( \size -> withFolderOf [] $ \folder ->
                  bracket (openedWallet foldSettings {keep = 0, foldSize = size} folder [namedChain kinds "w"] quietHooks) closeWallet $ \wallet -> do
                    done <- stepsOf quietHooks (sourceOfMade made) wallet (map (Connect . (.checked)) made)
                    (,) <$> storeContents done <*> smallContents done
              )
              [1, 2, 3, 4, 6]
          case contents of
            first : rest -> rest `shouldBe` map (const first) rest
            [] -> expectationFailure "no run"

  -- The small settings: a fold is due at 3 + 3 = 6 blocks, or at 3 + 6 = 9
  -- while the newest block is more than 10 blocks below the node's best
  -- block, and leaves 3
  describe "folds while the index is far behind the node" $ do
    it "fold nothing before the tip layer holds 9 blocks: after blocks 0 to 7, read up to height 50, the store holds no block" $
      withFolderOf [] $ \folder ->
        readUpTo folder 50 8 `shouldReturn` (-1, [0, 1, 2, 3, 4, 5, 6, 7])
    it "take the 6 oldest blocks of 9 and leave 3: after blocks 0 to 8, read up to height 50, the store holds blocks 0 to 5" $
      withFolderOf [] $ \folder ->
        readUpTo folder 50 9 `shouldReturn` (5, [6, 7, 8])
    it "end when the newest block is 10 blocks below the node's best block: block 5, read up to height 15, folds blocks 0 to 2 at 3 + 3 blocks" $
      withFolderOf [] $ \folder ->
        readUpTo folder 15 6 `shouldReturn` (2, [3, 4, 5])
    it "go on while the newest block is 11 blocks below the node's best block: block 5, read up to height 16, folds nothing" $
      withFolderOf [] $ \folder ->
        readUpTo folder 16 6 `shouldReturn` (-1, [0, 1, 2, 3, 4, 5])
    it "give way, at the first block within 10 of the node's best block, to a fold of every block but the newest 3: block 13, read up to height 23, folds blocks 6 to 10" $
      -- Blocks 0 to 5 fold at block 8, 15 below; blocks 6 to 13 are 8 in
      -- the layer at block 13, 10 below
      withFolderOf [] $ \folder ->
        readUpTo folder 23 14 `shouldReturn` (10, [11, 12, 13])
  where
    kinds = addressKinds btcRegTest
    named = addressOfName btcRegTest
    namedAs = addressOfName
    -- Every name of the chain is in the window from the start
    foldSettings = (walletSettings btcRegTest) {window = WindowSettings {lookahead = 20, gap = 20, growth = 5}, keep = 1, foldSize = 2, journalKeep = Newest 1000, cores = 1}

-- | The folded height and the heights of the tip layer of a wallet of the
-- small settings in a folder, after so many blocks from height 0 that pay
-- strangers, read up to the node's best block at a height.
readUpTo :: FilePath -> Int -> Int -> IO (Int, [Int])
readUpTo folder best count = do
  let kinds = addressKinds btcRegTest
      made = madeChain kinds Map.empty genesisPrev 0 0 (settled [0 .. count - 1])
  bracket (openedWallet (smallSettings btcRegTest) folder [namedChain kinds "w"] quietHooks) closeWallet $ \wallet -> do
    done <- foldM (stepWalletTo best quietHooks (sourceOfMade made)) wallet [Connect one.checked | one <- made]
    pure (storeHeight (walletStore done), [block.height | block <- walletTip done])

-- | A wallet that followed a case.
newtype Ran n = Ran {wallet :: Wallet n}

-- | Runs an action with the wallet that followed a case, in a new
-- folder, and closes the wallet after.
ranOn :: (FilePath -> IO (Ran n)) -> (Ran n -> IO ()) -> IO ()
ranOn run action = withFolderOf [] $ \folder -> bracket (run folder) (\ran -> closeWallet ran.wallet) action

-- | Runs an action with what a case gives that closed its wallets
-- itself, in a new folder.
doneOn :: (FilePath -> IO a) -> (a -> IO ()) -> IO ()
doneOn run action = withFolderOf [] $ \folder -> run folder >>= action

-- | The wallet that followed blocks made from the first block.
ranMade :: (KnownChain n) => Network n -> FilePath -> WalletSettings n -> [[Tx n]] -> IO (Ran n)
ranMade network folder settings blocks = ranBlocks [namedChain (addressKinds network) "w"] folder settings (madeChain (addressKinds network) Map.empty genesisPrev 0 0 blocks) []

-- | The wallet of the chain w with keys forced by hand ('forcedChain')
-- that followed blocks made from the first block, on Bitcoin, with the
-- small settings.
ranForced :: [(Int, String)] -> [[Tx 'BtcRegTest]] -> FilePath -> IO (Ran 'BtcRegTest)
ranForced forced blocks folder = ranBlocks [forcedChain kinds "w" forced] folder (smallSettings btcRegTest) (madeChain kinds Map.empty genesisPrev 0 0 blocks) []
  where
    kinds = addressKinds btcRegTest

-- | The chain w whose index 6 has the key of w4, that followed the
-- blocks of the case "a payment to w4 past the gap" to their end: at
-- once, or with a start after a height, from which it connects the blocks
-- above its store again, as the follower does. Its lookahead, 6, reaches
-- past its gap, 3, as in wallet mode (100,000 and 1000).
pastGapShared :: Maybe Int -> FilePath -> IO (Wallet 'BtcRegTest)
pastGapShared start folder = do
  ran <- ranBlocks chains folder settings (maybe made (\height -> take (height + 1) made) start) []
  case start of
    Nothing -> pure ran.wallet
    Just _ -> do
      closeWallet ran.wallet
      again <- openedWallet settings folder chains quietHooks
      stepsOf quietHooks (sourceOfMade made) again [Connect one.checked | one <- drop (storeHeight (walletStore again) + 1) made]
  where
    kinds = addressKinds btcRegTest
    settings = (smallSettings btcRegTest) {window = WindowSettings {lookahead = 6, gap = 3, growth = 1}}
    chains = [forcedChain kinds "w" [(6, "w4")]]
    made = madeChain kinds Map.empty genesisPrev 0 0 ([[cb 0 "w4"], [cb 1 "w0"]] <> settled [2 .. 5] <> [[cb 6 "w1"]])

-- | w5 paid at height 0, then blocks that pay no watched address, until
-- w1 at height 6 and w3 at height 7.
foldedW5 :: [[Tx 'BtcRegTest]]
foldedW5 = [[cb 0 "w5"]] <> settled [1 .. 5] <> [[cb 6 "w1"], [cb 7 "w3"]]

-- | The wallet of the chain w and of a list that holds the script of w5,
-- in that order, that followed blocks made from the first block, on
-- Bitcoin, with the small settings.
ranListed :: [[Tx 'BtcRegTest]] -> FilePath -> IO (Ran 'BtcRegTest)
ranListed blocks folder = ranBlocks [namedChain kinds "w", listedChain "l" [scriptOf "w5"]] folder (smallSettings btcRegTest) (madeChain kinds Map.empty genesisPrev 0 0 blocks) []
  where
    kinds = addressKinds btcRegTest

-- | The wallet of chains that followed blocks, with the blocks of a list
-- for the reads again.
ranBlocks :: (KnownChain n) => [ChainSetting] -> FilePath -> WalletSettings n -> [Made] -> [Made] -> IO (Ran n)
ranBlocks chains folder settings made others = do
  wallet <- openedWallet settings folder chains quietHooks
  done <- stepsOf quietHooks (sourceOfMade (made <> others)) wallet (map (Connect . (.checked)) made)
  pure Ran {wallet = done}

-- | The blocks of a made chain, for the reads again.
sourceOfMade :: [Made] -> BlockSource
sourceOfMade made = sourceOf (Map.fromList [(one.hash, one.checked) | one <- made])

-- | A coinbase of 50 coins.
cb :: Int -> String -> Tx n
cb height name = coinbaseOf height 0 name 5000000000

-- | Blocks that each pay one name with their coinbase.
settled :: [Int] -> [[Tx n]]
settled heights = [[cb h ("x" <> show h)] | h <- heights]

-- | Index 3 has the key of s: w0 is used, and w3 enters; then a block
-- pays s, and a later block spends that coin.
strangerPaid :: FilePath -> IO (Ran 'BtcRegTest)
strangerPaid = ranForced [(3, "s")] ([[cb 0 "w0"], [cb 1 "s"], [cb 2 "x2", strangerSpend]] <> settled [3 .. 7])

-- | The spend of the coinbase that pays s at height 1.
strangerSpend :: Tx 'BtcRegTest
strangerSpend = spending [OutPoint (txHash (cb 1 "s")) 0] [("x9", 4999990000)]

-- | Index 3 has the key of s: w0 is used, and w3 enters; a block pays s;
-- then a transaction spends the coins of w0 and of s, and pays w2 and s.
strangerMixed :: FilePath -> IO (Ran 'BtcRegTest)
strangerMixed = ranForced [(3, "s")] ([[cb 0 "w0"], [cb 1 "s"], [cb 2 "x2", mixedPayment]] <> settled [3 .. 7])

-- | The transaction of 'strangerMixed' at height 2: 100 coins in, 30 to
-- w2 and 69.9999 to s.
mixedPayment :: Tx 'BtcRegTest
mixedPayment = spending [OutPoint (txHash (cb 0 "w0")) 0, OutPoint (txHash (cb 1 "s")) 0] [("w2", 3000000000), ("s", 6999990000)]

-- | On Bitcoin Cash, a transaction spends a coin of x0, which no chain
-- watches, and pays w1 20 coins with 1 token and x5 the rest: only its
-- output with tokens makes it the wallet's.
tokensPaid :: FilePath -> IO (Ran 'BchRegTest)
tokensPaid folder = ranMade bchRegTest folder (smallSettings bchRegTest) ([[cb 0 "x0"], [cb 1 "x1", withTokens]] <> settled [2 .. 9])
  where
    withTokens =
      Tx
        { version = 2,
          inputs = [TxIn {outpoint = OutPoint (txHash (cb 0 "x0")) 0, script = mempty, sequence = finalSequence}],
          outputs = [TxOut {value = Satoshi 2000000000, script = tokenPrefix <> scriptOf "w1"}, TxOut {value = Satoshi 2999990000, script = scriptOf "x5"}],
          witness = [],
          locktime = LockTime 0
        }

-- | w0 is used (window w0 to w3); a block pays w6, outside it;
-- a later block spends that coin; then w3 is used, and w4 to w6 enter.
enteredAfterPayment :: FilePath -> IO (Ran 'BtcRegTest)
enteredAfterPayment folder = ranMade btcRegTest folder (smallSettings btcRegTest) blocks
  where
    spend = spending [OutPoint (txHash (cb 1 "w6")) 0] [("x1", 4999990000)]
    blocks = [[cb 0 "w0"], [cb 1 "w6"], [cb 2 "x2", spend], [cb 3 "w3"]] <> settled [4 .. 11]

-- | A block holds a spend of the change of a payment before the
-- payment itself.
childFirst :: FilePath -> IO (Ran 'BchRegTest)
childFirst folder = ranMade bchRegTest folder (smallSettings bchRegTest) blocks
  where
    parent = spending [OutPoint (txHash (cb 0 "w0")) 0] [("w1", 2000000000), ("x5", 2999990000)]
    child = spending [OutPoint (txHash parent) 0] [("x6", 1999990000)]
    blocks = [[cb 0 "w0"], [cb 1 "x1"], [cb 2 "x2", child, parent]] <> settled [3 .. 10]

-- | Six blocks, then four of them replaced by five others.
deepReorganisation :: FilePath -> IO (Ran 'BtcRegTest)
deepReorganisation folder = do
  ran <- ranBlocks [namedChain (addressKinds btcRegTest) "w"] folder settings reorganisedMain reorganisingBranch
  Ran <$> stepsOf quietHooks (sourceOfMade (reorganisedMain <> reorganisingBranch)) ran.wallet (replicate 4 Disconnect <> map (Connect . (.checked)) reorganisingBranch)
  where
    settings = smallSettings btcRegTest

-- | The six blocks of 'deepReorganisation', and the five rival blocks on block 1.
reorganisedMain, reorganisingBranch :: [Made]
reorganisedMain = madeChain (addressKinds btcRegTest) Map.empty genesisPrev 0 0 [[cb h "x0"] | h <- [0 .. 5]]
reorganisingBranch = madeChain (addressKinds btcRegTest) Map.empty (reorganisedMain !! 1).hash 2 1 [[coinbaseOf h 1 "x1" 5000000000] | h <- [2 .. 6]]

-- | w4 is paid while the window is w0 to w3; the block folds;
-- then w1 is paid, and w4 enters.
pastTheWindow :: FilePath -> IO (Ran 'BtcRegTest)
pastTheWindow folder = ranMade btcRegTest folder (smallSettings btcRegTest) ([[cb 0 "w0"], [cb 1 "w4"]] <> settled [2 .. 7] <> [[cb 8 "w1"]] <> settled [9 .. 14])

-- | t1 spends w0's coin to x1 and x2; t2 spends the output to x1 and
-- pays w5, outside the window; then w3 is used, and w4 to w6 enter.
spenderThenWallet :: FilePath -> IO (Ran 'BtcRegTest)
spenderThenWallet folder = ranMade btcRegTest folder (smallSettings btcRegTest) blocks
  where
    t1 = spending [OutPoint (txHash (cb 0 "w0")) 0] [("x1", 2000000000), ("x2", 2999990000)]
    t2 = spending [OutPoint (txHash t1) 0] [("w5", 1999990000)]
    blocks = [[cb 0 "w0"], [cb 1 "x1", t1], [cb 2 "x2", t2], [cb 3 "w3"]] <> settled [4 .. 11]

-- | Height 1 pays w8 and height 3 spends its coin; the coinbase of
-- height 2 pays w5, and the coinbase of height 4 pays w2, in the first
-- window w0 to w2.
twoRounds :: FilePath -> IO (Ran 'BtcRegTest)
twoRounds folder = ranMade btcRegTest folder (smallSettings btcRegTest) blocks
  where
    paid = spending [OutPoint (txHash (cb 0 "x0")) 0] [("w8", 4999990000)]
    spend = spending [OutPoint (txHash paid) 0] [("x3", 4999980000)]
    blocks = [[cb 0 "x0"], [cb 1 "x1", paid], [cb 2 "w5"], [cb 3 "x3", spend], [cb 4 "w2"]] <> settled [5 .. 11]

-- | paid spends w0's coin and pays w4, outside the window w0 to w3; the
-- block folds; w1 is used and w4 enters, unknown; then a block spends
-- w4's coin, and folds.
unknownCoinSpent :: FilePath -> IO (Ran 'BtcRegTest)
unknownCoinSpent folder = ranMade btcRegTest folder (smallSettings btcRegTest) blocks
  where
    paid = spending [OutPoint (txHash (cb 0 "w0")) 0] [("x1", 1000000000), ("w4", 3999990000)]
    spend = spending [OutPoint (txHash paid) 1] [("x8", 3999980000)]
    blocks = [[cb 0 "w0"], [cb 1 "x1", paid]] <> settled [2 .. 5] <> [[cb 6 "w1"], [cb 7 "x7", spend]] <> settled [8 .. 11]

-- | What a reader that held a wallet through an undo saw: the block of
-- a transaction, and whether the publication after the undo was still
-- waiting for the reader 0.1 s after it started.
data Held = Held {answer :: Maybe BlockRef, waited :: Bool}

-- | A reader holds the wallet whose store holds blocks 0 to 2; the
-- follower disconnects 4 blocks, which undoes block 2, and publishes;
-- then the reader asks for the coinbase of height 2.
heldThroughUndo :: FilePath -> IO Held
heldThroughUndo folder = do
  let kinds = addressKinds btcRegTest
      made = madeChain kinds Map.empty genesisPrev 0 0 ([[cb 0 "x0"], [cb 1 "x1"], [cb 2 "w0"]] <> settled [3 .. 5])
  wallet <- openedWallet (smallSettings btcRegTest) folder [namedChain kinds "w"] quietHooks
  older <- stepsOf quietHooks (sourceOfMade made) wallet [Connect one.checked | one <- made]
  readers <- newReaders id older
  holding <- newEmptyMVar
  go <- newEmptyMVar
  reader <- async . withReader readers $ \held -> do
    putMVar holding ()
    takeMVar go
    walletTransaction btcRegTest held (txHash (cb 2 "w0")) >>= orFail
  takeMVar holding
  undone <- stepsOf quietHooks (sourceOfMade made) older (replicate 4 Disconnect)
  publishing <- async (giveReaders readers undone)
  -- It waits for the reader, in the memory of the thread
  waited <- blockedOnStm (asyncThreadId publishing)
  putMVar go ()
  answer <- fmap (\t -> t.block) <$> wait reader
  wait publishing
  closeWallet undone
  pure Held {answer, waited}

-- | w0 pays two strangers; one of them pays w5, past the window w0 to
-- w3; then w2 is used, and w4 and w5 enter while that payment is in the
-- tip layer.
paidBySpender :: FilePath -> IO (Ran 'BtcRegTest)
paidBySpender folder = ranMade btcRegTest folder (smallSettings btcRegTest) blocks
  where
    paid = spending [OutPoint (txHash (cb 0 "w0")) 0] [("x3", 2000000000), ("x4", 2999990000)]
    blocks = [[cb 0 "w0"], [cb 1 "x1", paid], [cb 2 "x2", spending [OutPoint (txHash paid) 0] [("w5", 1999990000)]], [cb 3 "w2"]] <> settled [4 .. 11]

-- | As 'pastTheWindow', but w4 is paid by a wallet transaction, which
-- spends w0's coin: w4 is paid past the window, folded, then enters and
-- is unknown; then a block spends w4's coin, and folds.
spentUnknown :: FilePath -> IO (Ran 'BtcRegTest)
spentUnknown folder = ranMade btcRegTest folder (smallSettings btcRegTest) blocks
  where
    paid = spending [OutPoint (txHash (cb 0 "w0")) 0] [("w4", 2000000000), ("x5", 2999990000)]
    spend = spending [OutPoint (txHash paid) 0] [("x10", 1999990000)]
    blocks = [[cb 0 "w0"], [cb 1 "x1", paid]] <> settled [2 .. 7] <> [[cb 8 "w1"], [cb 9 "x9", spend]] <> settled [10 .. 14]

-- | The window is w0 to w3; w6 is paid at height 1; at height 2, w4 is
-- paid and w6's coin pays w0; at height 3, w1 is used: w4 enters, the
-- read again of height 2 finds its payment, a use that makes w5 to w7
-- enter.
enteredDuringReread :: FilePath -> IO (Ran 'BtcRegTest)
enteredDuringReread folder = ranMade btcRegTest folder (smallSettings btcRegTest) blocks
  where
    spend = spending [OutPoint (txHash (cb 1 "w6")) 0] [("w0", 4999990000)]
    blocks = [[cb 0 "w0"], [cb 1 "w6"], [cb 2 "w4", spend], [cb 3 "w1"]] <> settled [4 .. 11]

-- | The coinbase of height 0 pays w0 and that of height 1 pays w5, past
-- the window w0 to w3; then the caller's pass over its mempool finds a
-- transaction that pays w3 ('useKeys').
mempoolUse :: FilePath -> IO (Ran 'BtcRegTest)
mempoolUse folder = do
  let kinds = addressKinds btcRegTest
      made = madeChain kinds Map.empty genesisPrev 0 0 [[cb 0 "w0"], [cb 1 "w5"]]
  ran <- ranBlocks [namedChain kinds "w"] folder (smallSettings btcRegTest) made []
  Ran <$> (useKeys quietHooks (sourceOfMade made) ran.wallet [keyOfName kinds "w3"] >>= orFail)

-- | What a merge of the seen set that failed in the middle of a call
-- leaves: the reason; the keys of the blocks folded before the call,
-- asked of the seen set of the wallet that the call gave back, and its
-- answer; the keys asked of the seen set of a start after more folds,
-- and its answer.
data MidwayFailure = MidwayFailure
  { failure :: Maybe String,
    askedBack :: [AddressKey],
    seenBack :: Either String [AddressKey],
    asked :: [AddressKey],
    seen :: Either String [AddressKey]
  }

-- | 100 blocks, each of which pays x0 to x99 in turn, followed one by
-- one, each fold followed by the merges of the seen set that it made due.
-- In each call of 'mergeSeenSteps' until one fails, the files of the
-- runs of the seen set are filled with zeros at the first commit, and
-- their bytes given back after the call: the next step of the same merge
-- reads zeros, and compares no checksum, which the first step does. The
-- size of each file stays, as a snapshot reads it once, and the bytes go
-- back through a link beside the folder, to the file that a snapshot
-- holds even if a merge deleted its name. The seen set of the wallet
-- that the failed call gave back is asked for the keys of the blocks
-- folded before the call. Then a start, whose
-- seen set is asked for x0 to x95, the blocks that the folds take (a fold
-- of 3 blocks at each block from 5 to 98).
mergeFailedMidway :: FilePath -> IO MidwayFailure
mergeFailedMidway folder = do
  let kinds = addressKinds btcRegTest
      made = madeChain kinds Map.empty genesisPrev 0 0 (settled [0 .. 99])
      pathOf name = folder </> fileNameText name
      asideOf name = folder <> "-" <> fileNameText name
  runs <- newIORef Set.empty
  armed <- newIORef False
  cut <- newIORef []
  failure <- newIORef Nothing
  back <- newIORef ([], Right [])
  foldsAfter <- newIORef (0 :: Int)
  let point = \case
        StoreAt (SeenAt (FileWritten name)) -> modifyIORef' runs (Set.insert name)
        StoreAt (SeenAt (FileDropped name)) -> modifyIORef' runs (Set.delete name)
        StoreAt Committed -> do
          now <- readIORef armed
          when now $ do
            writeIORef armed False
            names <- Set.toList <$> readIORef runs
            forM_ names $ \name -> do
              bytes <- BS.readFile (pathOf name)
              createLink (pathOf name) (asideOf name)
              modifyIORef' cut ((name, bytes) :)
              BS.writeFile (pathOf name) (BS.replicate (BS.length bytes) 0)
        _ -> pure ()
      hooks = Hooks {point, mempoolUses = \_ _ _ -> pure []}
      giveBack = do
        readIORef cut >>= mapM_ (\(name, bytes) -> BS.writeFile (asideOf name) bytes >> removeFile (asideOf name))
        writeIORef cut []
      -- The keys of the blocks that a wallet's store holds
      foldedKeys wallet = [keyOfName kinds ("x" <> show height) | height <- [0 .. storeHeight (walletStore wallet)]]
      folds wallet
        | not (foldDue (newestHeight wallet) wallet) = pure wallet
        | otherwise = do
            (folded, ids) <- foldTip hooks (newestHeight wallet) wallet >>= orFail
            forgotten <- forgetFolded hooks ids folded
            failedBefore <- readIORef failure
            when (isJust failedBefore) $ modifyIORef' foldsAfter (+ 1)
            writeIORef armed (isNothing failedBefore)
            (merged, failed) <- mergeSeenSteps hooks forgotten
            writeIORef armed False
            giveBack
            when (isNothing failedBefore && isJust failed) $
              seenAmong (walletSeen merged) (foldedKeys merged) >>= \found -> writeIORef back (foldedKeys merged, found)
            when (isNothing failedBefore) (writeIORef failure failed)
            folds merged
      connect wallet one = connectBlock hooks (sourceOfMade made) wallet one.checked >>= orFail >>= folds
  wallet <- openedWallet mergingSettings folder [namedChain kinds "w"] hooks
  done <- foldM connect wallet made
  closeWallet done
  later <- readIORef foldsAfter
  when (later == 0) (expectationFailure "no fold came after the merge that failed")
  reopened <- openedWallet mergingSettings folder [namedChain kinds "w"] quietHooks
  let asked = [keyOfName kinds ("x" <> show height) | height <- [0 .. 95 :: Int]]
  seen <- seenAmong (walletSeen reopened) asked
  closeWallet reopened
  reason <- readIORef failure
  (askedBack, seenBack) <- readIORef back
  pure MidwayFailure {failure = reason, askedBack, seenBack, asked, seen}

-- | The coinbase of height 0 pays w0, and 'backAgain' is in block 1. Block
-- 1 leaves the chain; a rival block 1 holds 'backAgain' too, and blocks 2
-- to 7 follow it: the fold after block 5 takes blocks 0 to 2.
confirmedAgain :: FilePath -> IO (Ran 'BtcRegTest)
confirmedAgain folder = do
  ran <- ranBlocks [namedChain kinds "w"] folder (smallSettings btcRegTest) first []
  Ran <$> stepsOf quietHooks (sourceOfMade (first <> rivals)) ran.wallet (Disconnect : map (Connect . (.checked)) rivals)
  where
    kinds = addressKinds btcRegTest
    first = madeChain kinds Map.empty genesisPrev 0 0 [[cb 0 "w0"], [cb 1 "x1", backAgain]]
    rivals = madeChain kinds (outpointsOf [cb 0 "w0"]) (first !! 0).hash 1 1 ([coinbaseOf 1 1 "x1" 5000000000, backAgain] : [[coinbaseOf h 1 ("x" <> show h) 5000000000] | h <- [2 .. 7]])

-- | A spend of the coin of w0 that pays w1 49.9999 coins.
backAgain :: Tx 'BtcRegTest
backAgain = spending [OutPoint (txHash (cb 0 "w0")) 0] [("w1", 4999990000)]

-- | What a start that was refused leaves: its reason, and the files of
-- the folder that stay open.
data Refused = Refused
  { refusal :: Maybe String,
    openAfter :: [FilePath]
  }

-- | Blocks 0 to 7, of which a fold took 0 to 2; a stop; the file
-- @window@ is lost; then a start.
windowLost :: FilePath -> IO Refused
windowLost folder = do
  let kinds = addressKinds btcRegTest
      settings = smallSettings btcRegTest
  ran <- ranMade btcRegTest folder settings (settled [0 .. 7])
  closeWallet ran.wallet
  removeFile (folder </> "window")
  opened <- openWallet settings defaultWidth folder [namedChain kinds "w"] quietHooks
  openAfter <- filesOpenIn folder
  either (\_ -> pure ()) closeWallet opened
  pure Refused {refusal = either Just (const Nothing) opened, openAfter}

-- | Blocks 0 to 7, of which a fold took 0 to 2; a stop; the file of the
-- transaction ids of the store is lost; then a start, which throws as it
-- reads the file. The files of the folder open after the start; the file
-- comes back after, from beside the folder (a start deletes the files of
-- the folder that its manifest does not name).
txidsLost :: FilePath -> IO OpenAround
txidsLost folder = do
  let kinds = addressKinds btcRegTest
      settings = smallSettings btcRegTest
  ran <- ranMade btcRegTest folder settings (settled [0 .. 7])
  closeWallet ran.wallet
  openBefore <- sort <$> filesOpenIn folder
  txids <- filter ("txids-" `isPrefixOf`) <$> listDirectory folder
  when (null txids) (expectationFailure "the store has no file of transaction ids")
  forM_ txids (\name -> renameFile (folder </> name) (folder <> "-" <> name))
  result <- try @IOException (openWallet settings defaultWidth folder [namedChain kinds "w"] quietHooks)
  openAfter <- sort <$> filesOpenIn folder
  forM_ txids (\name -> renameFile (folder <> "-" <> name) (folder </> name))
  case result of
    Left _ -> pure OpenAround {openBefore, openAfter}
    Right opened -> do
      either (\_ -> pure ()) closeWallet opened
      expectationFailure "the start did not throw" >> pure OpenAround {openBefore, openAfter}

-- | The files of a folder open before a step and after it.
data OpenAround = OpenAround
  { openBefore :: [FilePath],
    openAfter :: [FilePath]
  }

-- | Blocks 0 to 7, of which a fold took 0 to 2, whose keys the seen set
-- holds; then the mempool pays w2, and w3 to w5 enter the window. Before
-- the check of the seen set, each file of the seen set gives way to a
-- folder of its name, which a read refuses; after, the files come back.
seenThrows :: FilePath -> IO OpenAround
seenThrows folder = do
  let kinds = addressKinds btcRegTest
  ran <- ranMade btcRegTest folder (smallSettings btcRegTest) (settled [0 .. 7])
  runs <- filter ("seen-" `isPrefixOf`) <$> listDirectory folder
  when (null runs) (expectationFailure "the seen set has no file")
  openBefore <- sort <$> filesOpenIn folder
  swapped <- newIORef False
  let aside name = folder </> name <> ".aside"
      swap = do
        writeIORef swapped True
        -- A link to nothing: its open fails on every file system, where an
        -- empty folder in its place reads as no bytes on some (btrfs)
        forM_ runs (\name -> renameFile (folder </> name) (aside name) >> createFileLink (folder </> "nowhere") (folder </> name))
      hooks = quietHooks {mempoolUses = \_ _ _ -> (readIORef swapped >>= (`unless` swap)) >> pure []}
      noSource _ = pure (Left "no block is read again")
  result <- try @IOException (useKeys hooks noSource ran.wallet [keyOfName kinds "w2"])
  forM_ runs (\name -> removeFile (folder </> name) >> renameFile (aside name) (folder </> name))
  openAfter <- sort <$> filesOpenIn folder
  closeWallet ran.wallet
  case result of
    Left _ -> pure OpenAround {openBefore, openAfter}
    Right _ -> expectationFailure "the check of the seen set did not throw" >> pure OpenAround {openBefore, openAfter}

-- | The payment of w3's coin to w4, which the reorganisation replaces.
t4 :: Tx 'BtcRegTest
t4 = spending [OutPoint (txHash (cb 4 "w3")) 0] [("w4", 1000000000), ("x7", 3999990000)]

-- | The chain of every kind of write, and its rival branch.
everyBlocks, everyRivals :: [[Tx 'BtcRegTest]]
everyBlocks =
  [ [cb 0 "w0"],
    -- w5, past the window w0 to w3
    [cb 1 "w5"],
    [cb 2 "x2", t1],
    -- A spend of w1's coin
    [cb 3 "x3", spending [OutPoint (txHash t1) 0] [("x4", 1999990000)]],
    -- w3: w5 and w6 enter, and w5 is unknown
    [cb 4 "w3"],
    -- A spend of w5's coin, which its record does not hold
    [cb 5 "x5", spending [OutPoint (txHash (cb 1 "w5")) 0] [("x6", 4999990000)]],
    [cb 6 "x6", t4],
    [cb 7 "w2"],
    -- A spend of an output of a wallet transaction to another address
    [cb 8 "x8", spending [OutPoint (txHash t4) 1] [("x9", 3999980000)]],
    [cb 9 "x9"]
  ]
  where
    t1 = spending [OutPoint (txHash (cb 0 "w0")) 0] [("w1", 2000000000), ("x3", 2999990000)]
everyRivals =
  [ [coinbaseOf 6 1 "x6" 5000000000, spending [OutPoint (txHash (cb 4 "w3")) 0] [("w4", 2000000000), ("x7", 2999990000)]],
    [coinbaseOf 7 1 "w6" 5000000000],
    [coinbaseOf 8 1 "x8" 5000000000],
    [coinbaseOf 9 1 "x9" 5000000000]
  ]

-- | The settings of the chain of every write: folds of 2 blocks that
-- leave 1, so that the reorganisation undoes two folded blocks.
everySettings :: WalletSettings 'BtcRegTest
everySettings = (smallSettings btcRegTest) {keep = 1, foldSize = 2, journalKeep = Newest 1000}

-- | 'everySettings' with folds of 4 blocks while the newest block is more
-- than 2 blocks below the node's best block: read up to height 9, the
-- chain of every write folds 4 blocks, then every block but the newest at
-- the first block within 2 of it, which the reorganisation undoes.
everyFarSettings :: WalletSettings 'BtcRegTest
everyFarSettings = everySettings {farFoldSize = 4, farBehind = 2}

-- | The folded height after each step, read up to the node's best block
-- at height 9.
foldHeights :: Wallet 'BtcRegTest -> [Step] -> IO [Int]
foldHeights wallet = \case
  [] -> pure []
  step : rest -> do
    next <- stepWalletTo 9 quietHooks everySource wallet step
    (storeHeight (walletStore next) :) <$> foldHeights next rest

-- | The steps of the chain of every write, with the chain of the node
-- after each.
everySteps :: [(Step, [Made])]
everySteps =
  [(Connect one.checked, take n main) | (n, one) <- zip [1 ..] main]
    <> [(Disconnect, take n main) | n <- [9, 8, 7, 6]]
    <> [(Connect one.checked, take 6 main <> take n rivals) | (n, one) <- zip [1 ..] rivals]
  where
    kinds = addressKinds btcRegTest
    main = madeChain kinds Map.empty genesisPrev 0 0 everyBlocks
    rivals = madeChain kinds (outpointsOf (concat everyBlocks)) (main !! 5).hash 6 1 everyRivals

-- | Every block of the chain of every write.
everySource :: BlockSource
everySource = sourceOfMade (concatMap snd everySteps)

everyWrite :: FilePath -> IO (Ran 'BtcRegTest)
everyWrite folder = do
  wallet <- openedWallet everySettings folder [namedChain (addressKinds btcRegTest) "w"] quietHooks
  Ran <$> stepsOf quietHooks everySource wallet (map fst everySteps)

-- | For each point of a write of the chain of every write, with settings
-- and a step of the wallet: a run that stops there, a start, which must
-- find the store as it was before the step or after it, then the blocks
-- of the node's chain that the store does not hold and the steps after:
-- the files must be those of a run that did not stop.
stopsAtEachWrite ::
  WalletSettings 'BtcRegTest ->
  (Hooks -> BlockSource -> Wallet 'BtcRegTest -> Step -> IO (Wallet 'BtcRegTest)) ->
  Expectation
stopsAtEachWrite settings stepOf = do
  points <- newIORef (0 :: Int)
  (clean, afterSteps) <- withFolderOf [] $ \folder -> do
    let counting = quietHooks {point = \_ -> modifyIORef' points (+ 1)}
    wallet <- openedWallet settings folder chains counting
    start <- storeContents wallet
    (done, contents) <- foldSteps counting wallet [step | (step, _) <- everySteps]
    final <- (,) <$> storeContents done <*> smallContents done
    closeWallet done
    pure (final, start : contents)
  total <- readIORef points
  total `shouldSatisfy` (> 40)
  forM_ [1 .. total] $ \stopAt -> withFolderOf [] $ \folder -> do
    count <- newIORef (0 :: Int)
    stepsDone <- newIORef (0 :: Int)
    let stopping = quietHooks {point = \_ -> modifyIORef' count (+ 1) >> readIORef count >>= \n -> when (n == stopAt) (throwIO Stop)}
    opened <- newIORef Nothing
    stopped <- try $ do
      wallet <- openedWallet settings folder chains stopping
      writeIORef opened (Just wallet)
      let go w (n, (step, _)) = stepOf stopping everySource w step <* writeIORef stepsDone n
      foldlM' go wallet (zip [1 ..] everySteps)
    -- The steps share the store of the wallet opened: closing it closes
    -- the files of every wallet after it. A start that stops closes its own.
    readIORef opened >>= mapM_ closeWallet
    case stopped of
      Left Stop -> pure ()
      Right _ -> expectationFailure ("no stop at point " <> show stopAt)
    done <- readIORef stepsDone
    reopened <- openedWallet settings folder chains quietHooks
    contents <- storeContents reopened
    (stopAt, contents `elem` take 2 (drop done afterSteps)) `shouldBe` (stopAt, True)
    -- The node is at the chain after the step that stopped
    let node = if done < length everySteps then snd (everySteps !! done) else []
    rejoined <- rejoin (stepOf quietHooks everySource) node reopened
    finished <- foldM (stepOf quietHooks everySource) rejoined [step | (step, _) <- drop (done + 1) everySteps]
    final <- (,) <$> storeContents finished <*> smallContents finished
    (stopAt, final) `shouldBe` (stopAt, clean)
    closeWallet finished
  where
    chains = [namedChain (addressKinds btcRegTest) "w"]
    foldSteps hooks wallet = \case
      [] -> pure (wallet, [])
      step : rest -> do
        next <- stepOf hooks everySource wallet step
        here <- storeContents next
        (done, contents) <- foldSteps hooks next rest
        pure (done, here : contents)
    foldlM' f = go
      where
        go acc [] = pure acc
        go acc (x : xs) = f acc x >>= \acc' -> go acc' xs

-- | What the drive holds of a first sync: its mark, and the recent ids.
data OnDrive = OnDrive
  { marked :: Bool,
    recentIds :: Either String (Set.Set TxHash)
  }
  deriving (Eq, Show)

-- | A first sync stopped at a write, by its number from 1: what the drive
-- held then, and once a later start had ended the sync.
data SyncStop = SyncStop
  { stoppedAt :: Int,
    atStop :: OnDrive,
    atEnd :: OnDrive
  }

-- | A first sync of blocks 0 to 7, of which a fold takes 0 to 2, then its
-- end, stopped at each of its writes; each time a start again, which
-- reads the blocks that the store does not hold and ends the sync.
firstSyncStops :: IO [SyncStop]
firstSyncStops = do
  points <- newIORef (0 :: Int)
  withFolderOf [] $ \folder -> do
    writeFirstSync folder
    let counting = quietHooks {point = \_ -> modifyIORef' points (+ 1)}
    bracket (opened folder counting) closeWallet (synced counting)
  total <- readIORef points
  forM [1 .. total] $ \stoppedAt -> withFolderOf [] $ \folder -> do
    writeFirstSync folder
    count <- newIORef (0 :: Int)
    let stopping = quietHooks {point = \_ -> modifyIORef' count (+ 1) >> readIORef count >>= \n -> when (n == stoppedAt) (throwIO Stop)}
    stopped <- try (bracket (opened folder stopping) closeWallet (synced stopping))
    stopped `shouldBe` Left Stop
    atStop <- onDrive folder
    bracket (opened folder quietHooks) closeWallet $ \wallet ->
      rejoin (stepWallet quietHooks (sourceOfMade made)) made wallet >>= endFirstSync quietHooks >>= \_ -> pure ()
    atEnd <- onDrive folder
    pure SyncStop {stoppedAt, atStop, atEnd}
  where
    made = madeChain (addressKinds btcRegTest) Map.empty genesisPrev 0 0 ([[cb 0 "w0"]] <> settled [1 .. 3] <> [[cb 4 "w1"]] <> settled [5] <> [[cb 6 "w2"]] <> settled [7])
    opened folder = openedWallet (smallSettings btcRegTest) folder [namedChain (addressKinds btcRegTest) "w"]
    synced hooks wallet = stepsOf hooks (sourceOfMade made) wallet [Connect one.checked | one <- made] >>= endFirstSync hooks >>= \_ -> pure ()
    onDrive folder = OnDrive <$> doesFileExist (folder </> "first-sync") <*> readIds folder "recent-ids"

-- | A wallet just opened, brought to the chain of a node as its follower
-- does at a start, with a step of the wallet: the folded blocks that are
-- not on it undone, then the blocks of the node above.
rejoin ::
  (Wallet 'BtcRegTest -> Step -> IO (Wallet 'BtcRegTest)) ->
  [Made] ->
  Wallet 'BtcRegTest ->
  IO (Wallet 'BtcRegTest)
rejoin stepOf node wallet
  | storeHeight store >= 0 && (storeHeight store >= length node || newestHash wallet /= Just (node !! storeHeight store).hash) =
      disconnectBlock quietHooks wallet >>= orFail >>= rejoin stepOf node
  | otherwise = foldM stepOf wallet [Connect one.checked | one <- drop (storeHeight store + 1) node]
  where
    store = walletStore wallet

-- | Twelve blocks that pay w0 to w9 and x0 to x5.
chainOf :: Int -> Gen [[Tx 'BtcRegTest]]
chainOf count = fst <$> paymentBlocks ([("w" <> show n) | n <- [0 .. 9 :: Int]] <> [("x" <> show n) | n <- [0 .. 5 :: Int]]) 0 0 [] count
