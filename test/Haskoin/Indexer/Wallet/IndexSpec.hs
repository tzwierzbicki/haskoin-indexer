{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The wallet index on the regtest chains of Bitcoin Core and of Bitcoin
-- Cash Node, against the blocks of the node and the whole index: the
-- wallet follows the node as it went ("Haskoin.Indexer.Wallet.Followed").
module Haskoin.Indexer.Wallet.IndexSpec (spec) where

import Control.Exception (bracket)
import Control.Monad (foldM, forM)
import Data.Maybe (isJust, mapMaybe)
import Data.Set qualified as Set
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word64)
import Haskoin.Indexer.Answers (Limits (..), addressTxs, balances, transactions, unspents)
import Haskoin.Indexer.Files.Address.Record (AddressData (..), Output (..))
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.RegtestAddresses (NodeAddress (..), nodeAddresses)
import Haskoin.Indexer.RegtestData (Fixture (..), NodeBlock (..), NodeOutput (..), NodeTx (..), bitcoinRegtest, cashRegtest, withFolderOf)
import Haskoin.Indexer.RegtestIndex (Regtest (..), withCashRegtestIndex, withRegtestIndex)
import Haskoin.Indexer.RestNode (RestChain (..), loadRestChain)
import Haskoin.Indexer.Scan.AddressKey (scriptKey)
import Haskoin.Indexer.Scan.Tokens (withoutMark)
import Haskoin.Indexer.Wallet.Followed
import Haskoin.Indexer.Wallet.Index
import Haskoin.Indexer.Wallet.Record (Record (..), RecordKind (..))
import Haskoin.Indexer.Wallet.View
import Haskoin.Indexer.Wallet.WalletRun
import Test.Hspec

spec :: Spec
spec = do
  describe "on the regtest chain of Bitcoin Core" $ do
    fixtureSpec bitcoinRegtest withRegtestIndex
    beforeAll (loadRestChain bitcoinRegtest) $
      it "pays an address of each of the two chains before it enters the window, which the comparisons then check" $ \rest ->
        length (lateOf rest) `shouldBe` 2
  describe "on the regtest chain of Bitcoin Cash Node" $ do
    fixtureSpec cashRegtest withCashRegtestIndex
    beforeAll (loadRestChain cashRegtest) $
      it "watches addresses that the chain pays with tokens, which the comparisons then check" $ \rest ->
        tokensToWatched rest `shouldNotBe` []

-- | The amounts of the outputs with tokens that pay a watched address of
-- a fixture: the script of an output, as the node gives it, is the one
-- after the token prefix.
tokensToWatched :: RestChain -> [Word64]
tokensToWatched rest =
  [ output.amount
  | block <- rest.chain,
    tx <- block.transactions,
    output <- tx.outputs,
    isJust output.tokenPrefix,
    Set.member (scriptKey (hex output.script)) keys
  ]
  where
    keys = Set.fromList [address.key | address <- watchedOf rest]

-- | The settings of the wallets: where the folds fall.
foldings :: [(String, Int, Int)]
foldings =
  [ ("with a tip layer of 10 blocks and folds of 12", 10, 12),
    ("with folds of 2 blocks that leave 1, below the branches", 1, 2),
    ("with folds of 5 blocks that leave none", 0, 5),
    ("with no fold: a tip layer of 100 blocks and folds of 144", 100, 144)
  ]

fixtureSpec :: Fixture -> ((Regtest -> IO ()) -> IO ()) -> Spec
fixtureSpec fixture withIndex = do
  describe "at each height of the main chain that the wallet reaches" $ beforeAll (loadRestChain fixture) $
    mapM_
      ( \(name, keep, foldSize) ->
          it ("gives every watched address the received total, transactions and coins of the node's blocks, " <> name) $ \rest ->
            withFolderOf [] $ \folder ->
              -- The steps share the store of the wallet opened: closing it
              -- closes the files of every wallet after it
              bracket (openedWallet (settingsOf fixture keep foldSize) folder (chainsOf fixture rest) quietHooks) closeWallet $ \wallet -> do
                wrong <- snd <$> foldM (stepAndCompare rest) (wallet, []) (historyOf rest)
                take 3 wrong `shouldBe` []
      )
      foldings
  describe "at the last block of the main chain" $ aroundAll (withFollowed fixture withIndex) $ do
    it "gives every watched address the balance of the whole index" $ \(regtest, rest, wallet) -> do
      let addresses = watched fixture rest wallet
      mine <- mapM (\address -> addressBalance wallet address >>= orFail) addresses
      balances regtest.layers addresses `shouldReturn` Right mine
    it "gives every watched address the transactions of the whole index, in its order" $ \(regtest, rest, wallet) ->
      mapM_ (\address -> (addressTxRefs wallet address >>= orFail) >>= \mine -> addressTxs regtest.layers address allOf `shouldReturn` Right mine) (watched fixture rest wallet)
    it "gives every watched address the coins of the whole index, in its order" $ \(regtest, rest, wallet) ->
      mapM_ (\address -> (addressUnspent fixture.network wallet address >>= orFail) >>= \mine -> unspents regtest.layers [address] allOf `shouldReturn` Right mine) (watched fixture rest wallet)
    it "gives each wallet transaction as the whole index does, with the spenders of its outputs" $ \(regtest, _, wallet) -> do
      records <- recordsOfKind WalletTx wallet
      mine <- mapM (\record -> walletTransaction fixture.network wallet record.txid >>= orFail) records
      transactions regtest.layers [record.txid | record <- records] `shouldReturn` Right (mapMaybe id mine)
    it "gives each transaction that spends from a wallet transaction as the whole index does, but the spenders of its outputs, which it does not follow" $ \(regtest, _, wallet) -> do
      records <- recordsOfKind SpenderRecord wallet
      mine <- mapM (\record -> walletTransaction fixture.network wallet record.txid >>= orFail) records
      whole <- transactions regtest.layers [record.txid | record <- records] >>= either (fail . show) pure
      map withoutSpenders whole `shouldBe` mapMaybe id mine
    it "keeps some transactions that only spend from a wallet transaction" $ \(_, _, wallet) -> do
      records <- recordsOfKind SpenderRecord wallet
      records `shouldNotBe` []
    it "answers the addresses that entered the window after a block of the tip layer paid them: the comparisons check them" $ \(_, rest, wallet) ->
      [address.name | address <- lateOf rest, not (answered wallet address)] `shouldBe` []

-- | One step, then the addresses compared at the height of the main
-- chain that it reaches: the differences so far.
stepAndCompare :: RestChain -> (Wallet, [(Int, String)]) -> (Step, Maybe Int) -> IO (Wallet, [(Int, String)])
stepAndCompare rest (wallet, wrong) (step, at) = do
  next <- stepWallet quietHooks (sourceOfRest rest) wallet step
  found <- case at of
    Nothing -> pure []
    Just height -> differencesAt rest next height
  pure (next, wrong <> found)

-- | The addresses of the chains that the wallet answers ('answered')
-- whose record differs from what the node's blocks up to a height give.
differencesAt :: RestChain -> Wallet -> Int -> IO [(Int, String)]
differencesAt rest wallet height = do
  let mine = Set.fromList [address.key | address <- watchedOf rest, answered wallet address]
      expected = [address | address <- nodeAddresses (take (height + 1) rest.chain), Set.member address.key mine]
  found <- forM expected $ \address -> do
    record <- addressRecord wallet address.key >>= orFail
    let held = (\a -> (a.received, VU.toList a.history, [(o.tx, o.position, withoutMark o.amount) | o <- VU.toList a.unspent])) <$> record
    pure [(height, address.name <> ": " <> show held) | held /= Just (address.received, address.history, address.unspent)]
  pure (concat found)

-- | No limit, from the newest.
allOf :: Limits
allOf = Limits {limit = 0, offset = 0, start = Nothing}
