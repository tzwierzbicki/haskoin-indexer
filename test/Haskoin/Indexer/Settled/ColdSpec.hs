{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The answers from files that are not in the memory of the system, but on
-- the drive: they are those from memory, and a damaged file is named with
-- the same words. The answers from memory are compared with the node's
-- account of the chain by "Haskoin.Indexer.AnswersSpec". The files leave the
-- memory before each question.
module Haskoin.Indexer.Settled.ColdSpec (spec) where

import Control.Exception (bracket, try)
import Control.Monad (forM_)
import Data.Bifunctor (first)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy (ByteString)
import Data.List (isInfixOf)
import Haskoin.Indexer.Answers
import Haskoin.Indexer.Cold (ColdReads (..), readRange, readTogether)
import Haskoin.Indexer.Hex (txHash)
import Haskoin.Indexer.Layers (settledLayers)
import Haskoin.Indexer.RegtestAddresses (addressOf, nodeAddresses)
import Haskoin.Indexer.RegtestData (NodeBlock (..), NodeTx (..), changeByte, cutFile)
import Haskoin.Indexer.RegtestIndex
import Haskoin.Indexer.Settled.Index (Index, describeFailure)
import Haskoin.Indexer.Web.TxsJson (answerTxsJson)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Network.Data (Net (..))
import Haskoin.Transaction.Common (TxHash)
import Sediment.CacheFirst (fromMemory)
import System.Directory (removeDirectoryRecursive)
import System.FilePath ((</>))
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)
import System.Posix.Temp (mkdtemp)
import Test.Hspec

spec :: Spec
spec = aroundAll withRegtestIndex . describe "files that are not in memory" $ do
  it "give the same transactions, each alone and all in one answer, as JSON and as raw bytes" $ \regtest -> do
    let ids = [txHash tx.txid | block <- regtest.chain, tx <- block.transactions]
    sameAnswers regtest (ids : map pure ids) json
    sameAnswers regtest [ids] (\index -> rawTransactions (settledLayers index))
  it "give the same balances, histories and unspent outputs, of each address alone and of all of them" $ \regtest -> do
    let addresses = map addressOf (nodeAddresses regtest.chain)
    sameAnswers regtest (addresses : map pure addresses) (\index -> balances (settledLayers index))
    sameAnswers regtest addresses (\index address -> addressTxs (settledLayers index) address allOf)
    sameAnswers regtest (addresses : map pure addresses) (\index asked -> unspents (settledLayers index) asked allOf)
  it "name undo entries of the node that changed since the index was built, with the words of a file in memory" $ \regtest ->
    -- The undo data of block 123 is at byte 5,192 of rev00000.dat: the
    -- count of its entries, then the entry of transaction 1
    withColdCopy regtest.folder noChange (\node -> changeByte (node </> "rev00000.dat") 5193) $ \forget index ->
      forM_ [json index [tx6526], json index [tx6526, tx97f6]] $ \ask -> do
        forget
        ask `shouldReturn` Left "The node's files do not hold what the index says, in file 0 at byte 5193: the undo entries there do not have the CRC that the file of undo groups gives them"
  it "name a file of the node that lost its end since the index was built" $ \regtest ->
    withColdCopy regtest.folder noChange (\node -> cutFile (node </> "rev00000.dat") 5200) $ \forget index ->
      forM_ [json index [tx6526], json index [tx6526, tx97f6]] $ \ask -> do
        forget
        answer <- ask
        answer `shouldSatisfy` either ("rev00000.dat ends before byte" `isInfixOf`) (const False)
  it "are in memory after one wait, all the bytes of a read of 4 MiB" . const $
    bracket (mkdtemp "/var/tmp/haskoin-indexer-cold") removeDirectoryRecursive $ \folder -> do
      let file = folder </> "large"
          large = 4194304
      BS.writeFile file (BS.replicate large 7)
      takeFromMemory file
      bracket (openFd file ReadOnly defaultFileFlags) closeFd $ \fd -> do
        let ask = fromMemory (BS.length <$> readRange file fd 0 large)
        try ask >>= \case
          Left (ColdReads reads') -> readTogether reads' >> (ask `shouldReturn` Just large)
          Right _ -> pendingWith "the system keeps the files of /var/tmp in memory"
  where
    noChange _ = pure ()
    -- Transaction 1 of block 123, and transaction 1 of block 121
    tx6526 = txHash "6526c3211ff679e93643f066f9d42acc7d661c2b3a0378773231cc5403881d1f"
    tx97f6 = txHash "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81"

-- | Asks each question of an index whose files are not in memory, and
-- compares its answer with the one from memory.
sameAnswers :: (Eq answer, Show answer) => Regtest 'BtcRegTest -> [question] -> (Index 'BtcRegTest -> question -> IO answer) -> IO ()
sameAnswers regtest questions ask =
  withColdCopy regtest.folder (const (pure ())) (const (pure ())) $ \forget index ->
    forM_ questions $ \question -> do
      warm <- ask regtest.index question
      forget
      ask index question `shouldReturn` warm

-- | The body of the answer of the server for transactions, or the sentence
-- that says why there is none.
json :: Index 'BtcRegTest -> [TxHash] -> IO (Either String ByteString)
json index txids =
  answerByIds (settledLayers index) txids >>= \case
    Left failure -> pure (Left (describeFailure failure))
    Right found -> first describeFailure <$> answerTxsJson btcRegTest found

-- | A list of an address, all of it.
allOf :: Limits
allOf = Limits {limit = 0, offset = 0, start = Nothing}
