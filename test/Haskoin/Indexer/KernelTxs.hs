{-# LANGUAGE OverloadedRecordDot #-}

-- | What the writer of the JSON of transactions in C gives alone, with no
-- encoder in Haskell to stand in for it: for the specs that compare the
-- two.
module Haskoin.Indexer.KernelTxs
  ( kernelJson,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal qualified as BI
import Foreign.Ptr (nullPtr)
import Haskoin.Indexer.Kernel.Json
import Haskoin.Indexer.Settled.FullTxs (TxRun (..))
import Haskoin.Network.Data (Network)

-- | The JSON of the transaction at a rank of a run, without the comma
-- before it, or 'Nothing' for one that the kernel leaves to the encoder.
-- The buffer has the room that the kernel asks for, and no more.
kernelJson :: Network n -> TxRun -> Int -> IO (Maybe ByteString)
kernelJson network txs rank = withRun txs.run $ \case
  Nothing -> fail "the arrays of the run do not fit together"
  Just run -> do
    let write buffer size = writeTxs (addressRules network) run rank (rank + 1) buffer size 0
    asked <- write nullPtr 0
    case asked.stop of
      ForEncoder -> pure Nothing
      Done -> fail "a transaction was written in no byte"
      Full needed -> do
        json <- BI.createUptoN needed $ \buffer -> do
          written <- write buffer needed
          case written.stop of
            Done -> pure written.used
            _ -> fail "the room that the kernel asked for was not enough"
        pure (Just (BS.drop 1 json))
