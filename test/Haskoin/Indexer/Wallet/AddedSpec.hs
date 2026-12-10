{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Accounts that a later start adds to a wallet index: what the check
-- before their question tells ("Haskoin.Indexer.Wallet.Added"), and what
-- the open of the index does with their chains, on blocks made in the
-- test and the small settings of "Haskoin.Indexer.Wallet.WalletRun": a
-- lookahead of 3 and a gap of 3, a fold of the 3 oldest blocks when the
-- tip layer holds 6.
--
-- The index followed the chain w on blocks whose coinbases pay in turn
-- w0, v1, w1, x3, x4, x5, w2 and u0. Blocks 0 to 2 are folded: the seen
-- set holds w0, v1 and w1. Block 7, which pays u0, is in the tip layer
-- only, which a start does not read: the follower reads it again from
-- the node. The accounts added are the chains v and u.
module Haskoin.Indexer.Wallet.AddedSpec (spec) where

import Control.Exception (bracket, throwIO, try)
import Control.Monad (forM_, when)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Haskoin.Address (Address)
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds, addressKinds)
import Haskoin.Indexer.Layers.Mempool (emptyMempool)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Wallet.Added (addedPast)
import Haskoin.Indexer.Wallet.Follow.FollowerRun (chainPaying, madeSource)
import Haskoin.Indexer.Wallet.Index (ChainSetting (..), Hooks (..), Wallet, WalletSettings, closeWallet, openWallet, quietHooks)
import Haskoin.Indexer.Wallet.MadeChain (Made (..), addressOfName, coinbaseOf)
import Haskoin.Indexer.Wallet.Record (Record (..))
import Haskoin.Indexer.Wallet.Seen.Coder (defaultWidth)
import Haskoin.Indexer.Wallet.Store.Small (ChainLine (..), readWindow)
import Haskoin.Indexer.Wallet.WalletRun (Step (..), Stop (..), namedChain, openedWallet, smallContents, smallSettings, stepsOf, walletRecords)
import Haskoin.Indexer.Wallet.Web.Refusals (Standing (..), standingsOf)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Transaction.Common (TxHash, txHash)
import System.Directory (createDirectory)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  pastSpec
  openSpec
  stopSpec

pastSpec :: Spec
pastSpec = describe "the check before the question of added accounts" $ do
  it "tells that a block that the index folded paid an address of the first window of an account" $
    withFollowed $ \folder -> addedPast settings defaultWidth folder [[chainV]] `shouldReturn` Right [True]
  it "tells that no folded block paid an account that only a block of the tip layer pays" $
    withFollowed $ \folder -> addedPast settings defaultWidth folder [[chainU]] `shouldReturn` Right [False]

openSpec :: Spec
openSpec = describe "the open of an index with the chains of added accounts" $ do
  it "adds their chains after the others, from no use, with a first window of the lookahead: 0 to 2" $
    withFollowed $ \folder -> do
      Right (Just saved) <- readWindow folder
      withWallet folder [chainW, chainV] (\_ -> pure ())
      readWindow folder `shouldReturn` Right (Just (saved <> [ChainLine {label = "v", used = -1, end = 2}]))
  it "refuses an address of an added account that a folded block paid, and answers the others of its window" $
    withFollowed $ \folder -> do
      standings <- withWallet folder [chainW, chainV] $ \wallet -> standingsOf wallet (emptyMempool btcRegTest) (map address ["v1", "v0", "v2"])
      standings `shouldBe` Right [PastUnknown, Watched, Watched]
  it "keeps a payment to an added account in a block of the tip layer, which the follower reads again after the open" $
    withFollowed $ \folder -> do
      ids <- withWallet folder [chainW, chainU] $ \wallet -> do
        -- The store holds blocks 0 to 2: the follower reads 3 to 7 again
        followed <- stepsOf quietHooks (madeSource oldChain) wallet [Connect one.checked | one <- drop 3 oldChain]
        map (\record -> record.txid) <$> walletRecords followed
      filter (== coinbaseId 7 "u0") ids `shouldBe` [coinbaseId 7 "u0"]
  it "keeps the added chains for the next open, which writes nothing" $
    withFollowed $ \folder -> do
      first <- withWallet folder [chainW, chainV] smallContents
      again <- withWallet folder [chainW, chainV] smallContents
      again `shouldBe` first
  it "refuses the chains of fewer accounts than its files hold: an account that it follows cannot be left out" $
    withFollowed $ \folder -> do
      withWallet folder [chainW, chainV] (\_ -> pure ())
      opened <- openWallet settings defaultWidth folder [chainW] quietHooks
      either Left (const (Right ())) opened `shouldBe` Left "the chains of the wallet are not those of its files"

stopSpec :: Spec
stopSpec = describe "an open that adds a chain, stopped at a point of its writes" $
  it "leaves files from which the next open writes those of an open that did not stop" $ do
    (clean, total) <- withFollowed $ \folder -> do
      points <- newIORef (0 :: Int)
      contents <- withHooks folder quietHooks {point = \_ -> modifyIORef' points (+ 1)} smallContents
      (contents,) <$> readIORef points
    -- At least the unknown addresses, the keys of chain v and the window
    total `shouldSatisfy` (>= 3)
    forM_ [1 .. total] $ \stopAt -> withFollowed $ \folder -> do
      count <- newIORef (0 :: Int)
      let stopping = quietHooks {point = \_ -> modifyIORef' count (+ 1) >> readIORef count >>= \n -> when (n == stopAt) (throwIO Stop)}
      stopped <- try (withHooks folder stopping (\_ -> pure ()))
      again <- withWallet folder [chainW, chainV] smallContents
      (stopAt, stopped, again == clean) `shouldBe` (stopAt, Left Stop, True)

-- | The kinds of address of regtest.
kinds :: AddressKinds
kinds = addressKinds btcRegTest

-- | The chain that the index followed, and the chains of the accounts
-- added: w0, w1...; v0, v1...; u0, u1...
chainW, chainV, chainU :: ChainSetting
chainW = namedChain kinds "w"
chainV = namedChain kinds "v"
chainU = namedChain kinds "u"

-- | The small settings.
settings :: WalletSettings
settings = smallSettings kinds

-- | The chain that the index followed.
oldChain :: [Made]
oldChain = chainPaying ["w0", "v1", "w1", "x3", "x4", "x5", "w2", "u0"]

-- | The address of a name.
address :: String -> Address
address = addressOfName btcRegTest

-- | The id of the coinbase of 'chainPaying' at a height, that pays a name.
coinbaseId :: Int -> String -> TxHash
coinbaseId height name = txHash (coinbaseOf height 0 name 5000000000)

-- | Runs a case on the folder of a generation that followed 'oldChain'
-- with the chain w, closed.
withFollowed :: (FilePath -> IO a) -> IO a
withFollowed action = withFolderOf [] $ \root -> do
  let folder = root </> "wallet-1"
  createDirectory folder
  _ <- withWallet folder [chainW] $ \wallet -> stepsOf quietHooks (madeSource oldChain) wallet [Connect one.checked | one <- oldChain]
  action folder

-- | An action on the wallet of a generation folder with chains, opened,
-- then closed: with the files of every wallet that the steps made from
-- it.
withWallet :: FilePath -> [ChainSetting] -> (Wallet -> IO a) -> IO a
withWallet folder chains = bracket (openedWallet settings folder chains quietHooks) closeWallet

-- | 'withWallet' with the chains w and v, and hooks: an open that adds
-- the chain v.
withHooks :: FilePath -> Hooks -> (Wallet -> IO a) -> IO a
withHooks folder hooks = bracket (openedWallet settings folder [chainW, chainV] hooks) closeWallet
