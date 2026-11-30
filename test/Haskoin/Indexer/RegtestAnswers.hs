{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | Every question that the wallet asks, on the regtest chain, with its
-- answer: for a spec that compares two indexes of one chain, made two
-- ways, question by question.
module Haskoin.Indexer.RegtestAnswers
  ( everyAnswer,
    differences,
  )
where

import Haskoin.Indexer.Answers
import Haskoin.Indexer.Hex (blockHash, txHash)
import Haskoin.Indexer.Layers (Layers)
import Haskoin.Indexer.RegtestAddresses (addressOf, nodeAddresses)
import Haskoin.Indexer.RegtestData (NodeBlock (..), NodeTx (..), loadChain, loadStale)

-- | The answers of the layers to every question about the blocks and the
-- transactions of the chain and of the stale blocks, and about the
-- addresses of the chain: blocks by height, the best block, the latest
-- blocks, the transactions of each block, each transaction full and raw,
-- and the balance, the history and the unspent outputs of each address
-- with several limits and starts. Each answer comes with its question,
-- shown, so that a failed comparison names it.
everyAnswer :: Layers -> IO [(String, String)]
everyAnswer layers = do
  chain <- loadChain
  stale <- loadStale
  let blocks = chain <> stale
      txids = [txHash tx.txid | block <- blocks, tx <- block.transactions]
      addresses = map addressOf (nodeAddresses chain)
      -- Starts at the blocks of the reorganisations and of the folds of
      -- the specs, and at a transaction of an address of each kind
      starts = Nothing : map (Just . AtBlock) [150, 205, 211, 224, 230, 240, 1000] <> [Just (AtTx (txHash tx.txid)) | block <- take 3 (drop 204 chain), tx <- block.transactions]
      limits = [Limits {limit, offset, start} | (limit, offset) <- [(0, 0), (2, 1)], start <- starts]
  sequence $
    [ask ("best block " <> show list) (bestBlock layers list) | list <- [CoinbaseOnly, EveryTx]]
      <> [ask "latest blocks" (latestBlocks layers EveryTx)]
      <> [ask ("blocks at " <> show height) (blocksAtHeights layers EveryTx [height]) | height <- [0 .. 250]]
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

-- | The questions whose answers differ in two lists of answers to the
-- same questions, with both answers, and a line for each question that
-- one list asks and the other does not.
differences :: [(String, String)] -> [(String, String)] -> [(String, String, String)]
differences ours theirs =
  [(question, answer, other) | ((question, answer), (_, other)) <- zip ours theirs, answer /= other]
    <> [("the questions of the lists differ", show (map fst ours), show (map fst theirs)) | map fst ours /= map fst theirs]
