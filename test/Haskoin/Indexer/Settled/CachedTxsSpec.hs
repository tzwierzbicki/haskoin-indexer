{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Which transactions the fetch kernel answers, on the regtest chains of
-- both nodes, whose files are in memory once they were read: the raw bytes
-- and the JSON that it writes are those of the readers in Haskell, and it
-- leaves to them the ids that it must. What the readers in Haskell find is
-- checked against the node by their own specs, and the whole answers, with
-- the tip layer and the mempool, by "Haskoin.Indexer.Web.TxsJsonSpec".
module Haskoin.Indexer.Settled.CachedTxsSpec (spec) where

import Control.Monad (forM, unless)
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as L
import Data.IORef (modifyIORef, newIORef, readIORef, writeIORef)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Indexer.Answers (foundByIds, rawTransactions)
import Haskoin.Indexer.Backoff (waitFor)
import Haskoin.Indexer.Hex (txHash)
import Haskoin.Indexer.Layers (settledLayers)
import Haskoin.Indexer.RegtestData (Fixture (..), NodeBlock (..), NodeTx (..), bitcoinRegtest, cashRegtest)
import Haskoin.Indexer.RegtestIndex (Regtest (..), countedIndex, withCashRegtestIndex, withChangedCopy, withRegtestIndex)
import Haskoin.Indexer.Settled.CachedTxs (LeftOut (..), cachedJson, cachedRaw)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..), settledOnly)
import Haskoin.Indexer.Web.TxsJson (foundTxsJson)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (Net (..))
import Haskoin.Transaction.Common (TxHash)
import System.Directory (removeFile)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  describe "on the chain of Bitcoin Core" . aroundAll withRegtestIndex $ do
    -- Those that spend an output of an uncompressed public key, one of 302
    -- outputs (block 126), one of 256 (128) and one of 37,616 bytes (209)
    everyTransaction bitcoinRegtest [(123, 2), (123, 3), (126, 1), (128, 1), (130, 1), (204, 1), (209, 1)]
    otherIds
  describe "on the chain of Bitcoin Cash Node" . aroundAll withCashRegtestIndex $
    -- Those with tokens (blocks 111, 116 and 118), those that spend an
    -- output of an uncompressed public key (112), and one of 256 outputs
    -- (119)
    everyTransaction cashRegtest [(111, 1), (112, 1), (112, 4), (116, 1), (116, 2), (118, 1), (118, 2), (118, 3), (118, 4), (118, 5), (118, 6), (119, 195)]

-- | The tests of the chain of a fixture, with the transactions whose JSON
-- the kernel must leave, by the height of the block and the position.
everyTransaction :: (KnownNetwork n) => Fixture n -> [(BlockHeight, Int)] -> SpecWith (Regtest n)
everyTransaction fixture left = do
  it "gives the raw bytes of every transaction, as the readers in Haskell do" $ \regtest -> do
    (index, _) <- countedIndex regtest.index
    raws <- rawTransactions (settledLayers index) (map snd (placed regtest)) >>= either (fail . show) pure
    cachedRaw (settledOnly regtest.index) (const False) (map snd (placed regtest)) `shouldReturn` map Right raws
  it "writes every transaction as the readers in Haskell do, but leaves those with tokens, those that spend an uncompressed public key, and those of more than 128 outputs or 16 KiB" $ \regtest -> do
    leftOut <- forM (placed regtest) $ \(place, txid) -> do
      json <- foundByIds regtest.layers [txid] >>= either (fail . show) (foundTxsJson fixture.network) >>= either (fail . show) (pure . L.toStrict)
      cachedJson (settledOnly regtest.index) (const False) [txid] >>= \case
        [Right written] -> [] <$ (asList written `shouldBe` json)
        [Left other] -> [place] <$ (other `shouldBe` LeftOut {txid, cold = False})
        pieces -> fail (show pieces)
    concat leftOut `shouldBe` left
  where
    asList written = "[" <> L.toStrict (L.drop 1 (L.fromStrict written)) <> "]"

otherIds :: SpecWith (Regtest 'BtcRegTest)
otherIds = do
  it "gives nothing for an id that no transaction has" $ \regtest ->
    bothOf (settledOnly regtest.index) (const False) unknown `shouldReturn` ([], [])
  it "leaves a transaction that the mempool holds or of which it spends an output" $ \regtest ->
    bothOf (settledOnly regtest.index) (== tx97f6) tx97f6 `shouldReturn` ([Left left97f6], [Left left97f6])
  it "leaves a transaction that the tip layer may hold" $ \regtest ->
    bothOf (settledOnly regtest.index) {heldAbove = const True} (const False) tx97f6 `shouldReturn` ([Left left97f6], [Left left97f6])
  it "leaves the JSON of a transaction of which the tip layer spends an output, and gives its raw bytes, which no spender changes" $ \regtest -> do
    (json, raw) <- bothOf (settledOnly regtest.index) {spentAbove = \_ _ -> True} (const False) tx97f6
    (json, length raw, [() | Left _ <- raw]) `shouldBe` ([Left left97f6], 1, [])
  it "gives the same transaction after the node deleted its block file, which is open, until the file is let go, and then leaves it" $ \regtest -> do
    folder <- newIORef ""
    answer <- withChangedCopy regtest.folder (const (pure ())) (writeIORef folder) $ \index -> do
      let asked = bothOf (settledOnly index) (const False) tx97f6
          left = ([Left left97f6], [Left left97f6])
      whole <- asked
      readIORef folder >>= mapM_ removeFile . (\node -> [node </> "blk0000" <> show number <> ".dat" | number <- [0 .. 2 :: Int]])
      wrong <- newIORef []
      -- The two answers are two reads: the file may be let go between them
      _ <- waitFor "the deleted file to be let go" (== left) $ do
        now <- asked
        now <$ unless (now `elem` [whole, left, (fst whole, snd left)]) (modifyIORef wrong (now :))
      (,) (whole == left) <$> readIORef wrong
    either (fail . show) pure answer `shouldReturn` (False, [])
  where
    -- Transaction 1 of block 121
    tx97f6 = txHash "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81"
    left97f6 = LeftOut {txid = tx97f6, cold = False}
    unknown = txHash "00000000000000000000000000000000000000000000000000000000000000aa"

-- | What the kernel gives for one id, or that it leaves it, though its bytes
-- are in memory: the JSON, and the raw bytes.
bothOf :: Confirmed n -> (TxHash -> Bool) -> TxHash -> IO ([Either LeftOut ByteString], [Either LeftOut ByteString])
bothOf confirmed inPool txid = (,) <$> cachedJson confirmed inPool [txid] <*> cachedRaw confirmed inPool [txid]

-- | The transactions of a chain, each at the height of its block and its
-- position in it.
placed :: Regtest n -> [((BlockHeight, Int), TxHash)]
placed regtest = [((height, position), txHash tx.txid) | (height, block) <- zip [0 ..] regtest.chain, (position, tx) <- zip [0 ..] block.transactions]
