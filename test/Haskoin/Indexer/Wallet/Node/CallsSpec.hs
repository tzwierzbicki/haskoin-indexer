{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The network of a node and the flag of the mode file, with a node that
-- the indexer cannot reach. "Haskoin.Indexer.Managed.WalletNodeSpec"
-- turns the network of a real node off.
module Haskoin.Indexer.Wallet.Node.CallsSpec (spec) where

import Data.Either (isLeft)
import Haskoin.Indexer.ModeFiles (firstWalletIndex)
import Haskoin.Indexer.Node.Rpc (Rpc, RpcAddress (..), newRpc)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Wallet.Mode.File (ModeFile (..), Offline (..), Reads (..))
import Haskoin.Indexer.Wallet.Mode.Folder (currentMode, newModeWriter)
import Haskoin.Indexer.Wallet.Node.Calls
import Haskoin.Network.Constants (btcRegTest)
import System.FilePath ((</>))
import System.IO (readFile')
import Test.Hspec

spec :: Spec
spec = describe "the network of a node" $ do
  it "is marked offline in the mode file before the call, so that a call that fails leaves the mark for the next start" $
    withFolderOf [] $ \folder -> do
      writer <- newModeWriter folder firstWalletIndex
      turned <- turnOff writer FirstNode =<< unreachable folder
      file <- readFile' (folder </> "wallet")
      (isLeft turned, file) `shouldBe` (True, "haskoin-indexer-wallet 1\nnetwork btcreg\nwidth 64\nlive wallet-1\noffline first\nend\n")
  it "keeps its mark when it cannot be turned on again" $
    withFolderOf [] $ \folder -> do
      writer <- newModeWriter folder firstWalletIndex {offline = Offline {first = True, second = False}}
      turned <- turnOn writer FirstNode =<< unreachable folder
      mode <- currentMode writer
      (isLeft turned, mode.offline) `shouldBe` (True, Offline {first = True, second = False})
  it "is not turned on at a start when the mode file has no mark, and the node is not asked" $
    withFolderOf [] $ \folder -> do
      writer <- newModeWriter folder firstWalletIndex
      (turnOnIfOff btcRegTest writer FirstNode =<< unreachable folder) `shouldReturn` Right False
  where
    -- Nothing listens on port 1, and the folder has no cookie
    unreachable :: FilePath -> IO Rpc
    unreachable folder = newRpc RpcAddress {host = "127.0.0.1", port = 1, user = Nothing} (folder </> ".cookie")
