{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The scan of a block of the tip layer: the outputs that it spends, as
-- its summary keeps them, on a block of the Bitcoin Cash regtest node
-- that spends outputs of tokens. The keys are the start of the SHA-256 of
-- each locking script, from Python's hashlib, and the amounts are the
-- node's (@test\/data\/bch-regtest\/chain.json@).
module Haskoin.Indexer.Scan.SummarySpec (spec) where

import Data.ByteString qualified as BS
import Data.Bytewise (decode)
import Data.Function ((&))
import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.RegtestData (cashRegtest)
import Haskoin.Indexer.Scan.RecordCases (Asked (..), atIndex, loadAskedFrom, recordGroupSize)
import Haskoin.Indexer.Scan.Summary
import Haskoin.Network.Constants (bchRegTest)
import Test.Hspec

spec :: Spec
spec = describe "scanSummary" $
  it "gives each output that block 118 of the Bitcoin Cash regtest node spends the key of its locking script, and the amount of its funding record: with its index in its transaction, and the mark of bit 62 when it holds tokens, if it has an address" $ do
    asked <- snd . (!! 118) <$> loadAskedFrom cashRegtest
    Right header <- pure (decode (BS.take 80 asked.blockBytes))
    Just undo <- pure asked.undoRecord
    let at =
          BlockAt
            { header,
              block = Place 0 0 (BS.length asked.blockBytes),
              undo = Just (Place 0 0 (BS.length undo - 32)),
              height = 118,
              txCount = asked.expectedTxs,
              firstTx = 133,
              firstOutput = 0,
              work = 0
            }
    fmap (\scanned -> scanned.spent) (scanSummary (addressKinds bchRegTest) recordGroupSize at asked.blockBytes undo)
      `shouldBe` Right
        [ -- Tx 1, input 0: 10,000 satoshis and a minting NFT on a P2SH32
          -- script. 10,000 + 2^62 = 10,000 + 4,611,686,018,427,387,904
          SpentOutput {amount = 4611686018427397904 & atIndex 3, key = Just "d909e191c98289c31abffe9e"},
          -- Tx 1, input 1: 199.9999 coins and no token, on a key hash
          SpentOutput {amount = 19999990000 & atIndex 0, key = Just "3d66ea2c9b71fd4d3261e519"},
          -- Tx 2: 6,000 satoshis and tokens, on a key hash. 6,000 + 2^62
          SpentOutput {amount = 4611686018427393904 & atIndex 0, key = Just "68e77f5f0b3aefde76765c92"},
          -- Tx 3: on a script hash
          SpentOutput {amount = 4611686018427397904 & atIndex 2, key = Just "669266d265776f1553da8f72"},
          -- Tx 4: two on key hashes
          SpentOutput {amount = 4611686018427397904 & atIndex 0, key = Just "3d66ea2c9b71fd4d3261e519"},
          SpentOutput {amount = 4611686018427397904 & atIndex 1, key = Just "68e77f5f0b3aefde76765c92"},
          -- Tx 5: on OP_TRUE, which has no address, so no mark and no index
          SpentOutput {amount = 10000, key = Nothing},
          -- Tx 6: on a key hash, then on the P2SH32 script
          SpentOutput {amount = 4611686018427397904 & atIndex 0, key = Just "3d66ea2c9b71fd4d3261e519"},
          SpentOutput {amount = 4611686018427397904 & atIndex 1, key = Just "d909e191c98289c31abffe9e"}
        ]
