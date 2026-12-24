{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | Every question that the wallet asks, on the regtest chain, with its
-- answer: for a spec that compares two indexes of one chain, made two
-- ways, question by question. 'everyAnswerOf' asks them on the chain of
-- another fixture.
module Haskoin.Indexer.RegtestAnswers
  ( everyAnswer,
    Starts (..),
    everyAnswerOf,
    differences,
    bestData,
    dataAtHeights,
    latestData,
    addressTxsFrom,
    unspentsFrom,
    transactionsFrom,
  )
where

import Data.ByteString.Builder (toLazyByteString)
import Data.Bytewise.Json (decode)
import Data.Maybe (fromMaybe)
import Haskoin.Address (Address)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Indexer.Answers
import Haskoin.Indexer.Hex (blockHash, txHash)
import Haskoin.Indexer.Layers (Layers (..))
import Haskoin.Indexer.RegtestAddresses (addressAs, nodeAddresses)
import Haskoin.Indexer.RegtestData (Fixture (..), NodeBlock (..), NodeTx (..), bitcoinRegtest, loadChainFrom, loadStaleFrom)
import Haskoin.Indexer.Settled.Blocks (storeBlock)
import Haskoin.Indexer.Settled.Index (Failure, Index (..))
import Haskoin.Indexer.Web.Answers qualified as Web
import Haskoin.Indexer.Web.TxsJson (answerTxsJson)
import Haskoin.Network.Constants (KnownNetwork (..))
import Haskoin.Network.Data (Net (..))
import Haskoin.Store.Data (BlockData, Transaction, TxRef, Unspent)
import Haskoin.Transaction.Common (TxHash)

-- | The answers of the layers to every question about the blocks and the
-- transactions of the chain and of the stale blocks, and about the
-- addresses of the chain: blocks by height, the best block, the latest
-- blocks, the transactions of each block, each transaction full and raw,
-- and the balance, the history and the unspent outputs of each address
-- with several limits and starts. Each answer comes with its question,
-- shown, so that a failed comparison names it.
everyAnswer :: Layers 'BtcRegTest -> IO [(String, String)]
everyAnswer = everyAnswerOf bitcoinRegtest Starts {heights = [150, 205, 211, 224, 230, 240, 1000], txsOf = [204, 205, 206]}

-- | Where the lists of an address start, beside their newest entry: at
-- the last transaction of blocks, and at each transaction of others.
-- They are the blocks of the reorganisations and of the folds of the
-- specs, and blocks with transactions of an address of each kind.
data Starts = Starts
  { heights :: [BlockHeight],
    -- | the heights of the blocks whose transactions are starts
    txsOf :: [Int]
  }

-- | 'everyAnswer' on the chain of a fixture, with these starts. The
-- blocks are asked at each height of the chain and at 10 heights above
-- it.
everyAnswerOf :: (KnownNetwork n) => Fixture n -> Starts -> Layers n -> IO [(String, String)]
everyAnswerOf fixture at layers = do
  chain <- loadChainFrom fixture
  stale <- loadStaleFrom fixture
  let blocks = chain <> stale
      txids = [txHash tx.txid | block <- blocks, tx <- block.transactions]
      addresses = map (addressAs fixture.network) (nodeAddresses chain)
      starts = Nothing : map (Just . AtBlock) at.heights <> [Just (AtTx (txHash tx.txid)) | height <- at.txsOf, tx <- (chain !! height).transactions]
      limits = [Limits {limit, offset, start} | (limit, offset) <- [(0, 0), (2, 1)], start <- starts]
  sequence $
    [ask ("best block " <> show list) (bestData layers list) | list <- [CoinbaseOnly, EveryTx]]
      <> [ask "latest blocks" (latestData layers EveryTx)]
      <> [ask ("blocks at " <> show height) (dataAtHeights layers EveryTx [height]) | height <- [0 .. fromIntegral (length chain) + 9]]
      <> [ask ("transactions of " <> show block.hash) (blockTransactions layers (blockHash block.hash)) | block <- blocks]
      <> [ask ("transaction " <> show txid) (transactions layers [txid]) | txid <- txids]
      <> [ask ("raw transaction " <> show txid) (rawTransactions layers [txid]) | txid <- txids]
      <> [ask "every balance" (balances layers addresses)]
      <> [ask ("history " <> show address <> " " <> show limits') (addressTxs layers address limits') | address <- addresses, limits' <- limits]
      <> [ask ("unspent " <> show address <> " " <> show limits') (unspents layers [address] limits') | address <- addresses, limits' <- limits]
      <> [ask ("every unspent " <> show limits') (unspents layers addresses limits') | limits' <- limits]
  where
    ask :: (Show a) => String -> IO a -> IO (String, String)
    ask question answer = (question,) . show <$> answer

-- | The best block of the layers, in the type of haskoin-core.
bestData :: (KnownNetwork n) => Layers n -> TxList -> IO (Either Failure (BlockData n))
bestData layers list = fmap (storeBlock layers.settled.network) <$> bestBlock layers list

-- | The blocks at heights, the same.
dataAtHeights :: (KnownNetwork n) => Layers n -> TxList -> [BlockHeight] -> IO (Either Failure [BlockData n])
dataAtHeights layers list heights = fmap (map (storeBlock layers.settled.network)) <$> blocksAtHeights layers list heights

-- | The latest blocks, the same.
latestData :: (KnownNetwork n) => Layers n -> TxList -> IO (Either Failure [BlockData n])
latestData layers list = fmap (map (storeBlock layers.settled.network)) <$> latestBlocks layers list

-- | The questions whose answers differ in two lists of answers to the
-- same questions, with both answers, and a line for each question that
-- one list asks and the other does not.
differences :: [(String, String)] -> [(String, String)] -> [(String, String, String)]
differences ours theirs =
  [(question, answer, other) | ((question, answer), (_, other)) <- zip ours theirs, answer /= other]
    <> [("the questions of the lists differ", show (map fst ours), show (map fst theirs)) | map fst ours /= map fst theirs]

-- | The transactions of an address that the routes give, read from their
-- JSON as a client reads them.
addressTxsFrom :: Web.Answers n -> Address n -> Limits -> IO (Either Failure [TxRef])
addressTxsFrom answers address = fmap (fmap (entriesOf . toLazyByteString)) . answers.addressTxs address
  where
    entriesOf = fromMaybe (error "the transactions of an address are not a list in JSON") . decode

-- | The unspent outputs of addresses that the routes give, read from their
-- JSON as a client reads them.
unspentsFrom :: (KnownNetwork n) => Web.Answers n -> [Address n] -> Limits -> IO (Either Failure [Unspent n])
unspentsFrom answers addresses = fmap (fmap (entriesOf . toLazyByteString)) . answers.unspents addresses
  where
    entriesOf = fromMaybe (error "the unspent outputs are not a list in JSON") . decode

-- | The transactions of ids that the routes give, the same.
transactionsFrom :: forall n. (KnownNetwork n) => Web.Answers n -> [TxHash] -> IO (Either Failure [Transaction n])
transactionsFrom answers txids =
  answers.transactions txids >>= either (pure . Left) (fmap (fmap entriesOf) . answerTxsJson (network @n))
  where
    entriesOf = fromMaybe (error "the transactions are not a list in JSON") . decode
