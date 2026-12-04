{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedStrings #-}

-- | How far a node is with its chain, from what it answers.
module Haskoin.Indexer.Managed.SyncSpec (spec) where

import Data.Aeson (Value, decode)
import Data.ByteString.Lazy (ByteString)
import Data.Maybe (fromJust)
import Haskoin.Indexer.Managed.Sync
import Haskoin.Indexer.Node.Rpc (RpcFailure (..))
import Haskoin.Network.Constants (btc, btcRegTest)
import Test.Hspec

spec :: Spec
spec = describe "the first download of the chain" $ do
  it "is read from the answer of the node: its blocks, its headers, the part checked and whether it goes on" $
    chainStateOf (json "{\"chain\":\"main\",\"blocks\":412000,\"headers\":978160,\"verificationprogress\":0.3141,\"initialblockdownload\":true}")
      `shouldBe` Right ChainState {blocks = 412000, headers = 978160, progress = 0.3141, initial = True}
  it "is not read from an answer that lacks a field" $
    chainStateOf (json "{\"blocks\":1,\"headers\":1}") `shouldSatisfy` unreadable
  it "goes on while the node says so" $
    downloaded btc ChainState {blocks = 412000, headers = 978160, progress = 0.3141, initial = True} `shouldBe` False
  it "is over when the node says so" $
    downloaded btc ChainState {blocks = 978160, headers = 978160, progress = 0.999998, initial = False} `shouldBe` True
  it "is over at once on regtest, whose node says for ever that it goes on" $
    downloaded btcRegTest ChainState {blocks = 0, headers = 0, progress = 1, initial = True} `shouldBe` True
  it "is counted in hundredths of the chain, rounded down" $
    map (\progress -> percentOf ChainState {blocks = 0, headers = 0, progress, initial = True}) [0, 0.0099, 0.3141, 0.999998, 1] `shouldBe` [0, 0, 31, 99, 100]
  it "is said in one line: the part checked, the blocks and the headers" $
    describeChainState ChainState {blocks = 412000, headers = 978160, progress = 0.3141, initial = True}
      `shouldBe` "The node has checked 31% of the chain: blocks 0 to 412000, and the headers to 978160."
  where
    unreadable = \case
      Left (Unreadable _) -> True
      _ -> False

-- | A value of JSON.
json :: ByteString -> Value
json = fromJust . decode
