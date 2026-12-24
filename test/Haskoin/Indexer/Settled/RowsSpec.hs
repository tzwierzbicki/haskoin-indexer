{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The rows of a page of an address: each unspent output as haskoin-store
-- answers it, from the index alone, but for the script field of an output
-- with tokens, from its transaction; the JSON of the pages, which the row
-- kernel writes, against the encoders of lists of values; and the rows that
-- the kernel fills itself, against the path in Haskell that waits for the
-- drive.
module Haskoin.Indexer.Settled.RowsSpec (spec) where

import Control.Monad (forM, forM_)
import Data.ByteString.Builder (toLazyByteString)
import Data.List (find)
import Data.Maybe (isJust)
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Vector.Unboxed qualified as VU
import Haskoin.Indexer.Answers (Limits (..), addressTxs, addressTxsBy, unspents, unspentsBy)
import Haskoin.Indexer.Files.Address.Record (Output (..))
import Haskoin.Indexer.Files.Manifest (Manifest (..))
import Haskoin.Indexer.Hex (hex, txHash)
import Haskoin.Indexer.Kernel.Rows (orderRows, outputRows, txRows, txRowsJson)
import Haskoin.Indexer.RegtestAddresses (NodeAddress (..), addressAs, named, namedAs, nodeAddresses, scriptAs)
import Haskoin.Indexer.RegtestIndex
import Haskoin.Indexer.Settled.Addresses (findRecords, settledUnspent)
import Haskoin.Indexer.Settled.Confirmed (settledOnly)
import Haskoin.Indexer.Settled.Index (Direct (..), Failure (..), Index (..), IndexFile (..), runLookup)
import Haskoin.Indexer.Settled.Rows (OutputRows (..), ownerOf, txParts, unspentParts, unspentsOf)
import Haskoin.Indexer.Web.Json (txRefsJson, txRefsPage, unspentsJson, unspentsPage, unspentsPart)
import Haskoin.Network.Constants (KnownNetwork, bchRegTest)
import Haskoin.Store.Data (BlockRef (..), Unspent (..))
import Haskoin.Transaction.Common (OutPoint (..), Satoshi (..))
import Test.Hspec

spec :: Spec
spec = do
  unspentSpec
  tokensSpec
  aroundAll withRegtestIndex . describe "the JSON of the pages of the regtest chain" $ pageSpec
  aroundAll withCashRegtestIndex . describe "the JSON of the pages of the chain of Bitcoin Cash Node, some of whose outputs hold tokens" $ pageSpec
  aroundAll withRegtestIndex . describe "the rows that the kernel fills on the regtest chain" $ kernelSpec
  aroundAll withCashRegtestIndex . describe "the rows that the kernel fills on the chain of Bitcoin Cash Node" $ kernelSpec

unspentSpec :: Spec
unspentSpec = aroundAll withRegtestIndex . describe "unspentsOf" $ do
  -- Tx 1 of block 121 is transaction 122, the last of its block. Its six
  -- outputs are outputs 1 to 6 of the block: the first pays 10 coins to
  -- mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx, the last 35.4999 coins to
  -- mnG2dfiJg7X23GFk2fLuwY6DN9wpijnB3X.
  it "gives an output of a record as haskoin-store does: the place and the id of its transaction, its index, its amount, the script of the address and the address" $ \regtest ->
    runLookup (unspentsOf (settledOnly regtest.index) mqxiScript [Output {tx = 122, position = 1, amount = 1000000000}])
      `shouldReturn` Right
        [ Unspent
            { block = BlockRef 121 1,
              outpoint = OutPoint (txHash "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81") 0,
              value = Satoshi 1000000000,
              script = mqxiScript,
              address = Just (named "mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx")
            }
        ]
  it "gives an output its index in its transaction: output 6 of the block is output 5 of a transaction whose outputs start at 1" $ \regtest ->
    fmap (map (\unspent -> unspent.outpoint.index)) <$> runLookup (unspentsOf (settledOnly regtest.index) mnG2Script [Output {tx = 122, position = 6, amount = 3549990000}])
      `shouldReturn` Right [5]
  it "takes the index of an output from its record, with no read of the file of transactions" $ \regtest -> do
    (index, readsSoFar) <- countedIndex regtest.index
    -- Output 5: 3,549,990,000 + 6 × 2^51
    found <- runLookup (unspentsOf (settledOnly index) mnG2Script [Output {tx = 122, position = 6, amount = 13510802432101488}])
    reads' <- readsSoFar
    (map (\unspent -> (unspent.outpoint.index, unspent.value)) <$> found, reads'.txs) `shouldBe` (Right [(5, Satoshi 3549990000)], [])
  it "refuses an index above the position of the output in its block" $ \regtest -> do
    -- Index 4 at position 3: 5 × 2^51
    found <- runLookup (unspentsOf (settledOnly regtest.index) mqxiScript [Output {tx = 122, position = 3, amount = 11258999068426240}])
    addressDefect found `shouldBe` True
  it "refuses a position after the outputs of its block, whatever the index of its record" $ \regtest -> do
    -- Block 121 has 7 outputs, 0 to 6. Index 0: 2^51
    found <- runLookup (unspentsOf (settledOnly regtest.index) mqxiScript [Output {tx = 122, position = 7, amount = 2251799813685248}])
    addressDefect found `shouldBe` True
  it "refuses a position of the block before the outputs of the transaction" $ \regtest -> do
    -- Output 0 of the block is the output of its coinbase
    found <- runLookup (unspentsOf (settledOnly regtest.index) mqxiScript [Output {tx = 122, position = 0, amount = 5000000000}])
    addressDefect found `shouldBe` True
  it "refuses a position after the outputs of the last transaction of its block" $ \regtest -> do
    -- Block 121 has 7 outputs, 0 to 6
    found <- runLookup (unspentsOf (settledOnly regtest.index) mqxiScript [Output {tx = 122, position = 7, amount = 1000000000}])
    addressDefect found `shouldBe` True
  it "refuses a position after the outputs of a transaction that the next one of its block follows" $ \regtest -> do
    -- Transaction 410 is the coinbase of block 133, with outputs 0 and 1;
    -- transaction 411 has output 2
    found <- runLookup (unspentsOf (settledOnly regtest.index) mqxiScript [Output {tx = 410, position = 2, amount = 499999223}])
    addressDefect found `shouldBe` True
  where
    mqxiScript = hex "76a9147290b1f3b73e06d05ba2ee5334b1a3e65e8e7cb388ac"
    mnG2Script = hex "76a91449f6432bcd4b9ea228756810bd715be31273105688ac"

-- | The outputs with tokens, on the regtest chain of Bitcoin Cash Node:
-- the record of such an output has the mark of the tokens, bit 62 of its
-- amount, 2^62 = 4611686018427387904.
tokensSpec :: Spec
tokensSpec = aroundAll withCashRegtestIndex . describe "unspentsOf on Bitcoin Cash" $ do
  -- Tx 2 of block 116 is transaction 123. Its outputs start at output 4
  -- of the block; its output 4, output 8 of the block, holds 1 fungible
  -- token and pays 10,000 satoshis to
  -- bchreg:qrvrq4wrxfaaem5nza27h6smhw4zexms8uyu0kf8jj.
  it "gives an output that holds tokens its whole script field, the token prefix then the script of the address, and its amount without the mark" $ \regtest ->
    -- 4611686018427387904 + 10000 = 4611686018427397904
    runLookup (unspentsOf (settledOnly regtest.index) qrvrScript [Output {tx = 123, position = 8, amount = 4611686018427397904}])
      `shouldReturn` Right
        [ Unspent
            { block = BlockRef 116 2,
              outpoint = OutPoint (txHash "5978ffc3f055a296b815a9c13a7c0f140ec59c94c6858e6ef2ca8aaac947fc8a") 4,
              value = Satoshi 10000,
              script = hex "efcffce2e27909504017a6f7a8ca4e8e038d2b31c2a028358c39307b2330334ca7300176a914d83055c3327bdcee931755ebea1bbbaa2c9b703f88ac",
              address = Just (namedAs bchRegTest "bchreg:qrvrq4wrxfaaem5nza27h6smhw4zexms8uyu0kf8jj")
            }
        ]
  -- Tx 1 of block 116 is transaction 122; its output 2, output 3 of the
  -- block, pays 4,999,970,000 satoshis to
  -- bchreg:qr9gqc9f8ur7emwpn9n0auv325xqza8vtvxx08zxmq, with no tokens.
  it "refuses an output that its record says holds tokens when its script field in its transaction holds none" $ \regtest -> do
    -- 4611686018427387904 + 4999970000 = 4611686023427357904
    found <- runLookup (unspentsOf (settledOnly regtest.index) qr9gScript [Output {tx = 122, position = 3, amount = 4611686023427357904}])
    addressDefect found `shouldBe` True
  where
    qrvrScript = hex "76a914d83055c3327bdcee931755ebea1bbbaa2c9b703f88ac"
    qr9gScript = hex "76a914ca8060a93f07ecedc19966fef191550c0174ec5b88ac"

-- | Whether a lookup ended with a defect of the address file.
addressDefect :: Either Failure a -> Bool
addressDefect = \case
  Left (IndexDefect AddressFile _) -> True
  _ -> False

-- | The page of each address of a chain, whole and cut, and the pages of
-- all the addresses in one question: the bytes that the encoders of lists
-- write for the same entries.
pageSpec :: (KnownNetwork n) => SpecWith (Regtest n)
pageSpec = do
  it "writes the transactions of each address as the encoder of a list of them does" $ \regtest -> do
    pages <- forM [(address, limits) | address <- addressesOf regtest, limits <- cuts] $ \(address, limits) -> do
      page <- addressTxsBy txRowsJson regtest.layers address limits
      values <- addressTxs regtest.layers address limits
      pure (toLazyByteString . txRefsPage <$> page, toLazyByteString . txRefsJson <$> values)
    firstDifferent pages `shouldBe` Nothing
  it "writes the unspent outputs of each address, and of all of them together, as the encoder of a list of them does" $ \regtest -> do
    let network = regtest.index.network
    pages <- forM [(asked, limits) | asked <- addressesOf regtest : map pure (addressesOf regtest), limits <- cuts] $ \(asked, limits) -> do
      page <- unspentsBy (unspentsPart network) regtest.layers asked limits
      values <- unspents regtest.layers asked limits
      pure (toLazyByteString . unspentsPage network <$> page, toLazyByteString . unspentsJson network <$> values)
    firstDifferent pages `shouldBe` Nothing
  where
    addressesOf regtest = map (addressAs regtest.index.network) (nodeAddresses regtest.chain)
    cuts = [Limits {limit, offset, start = Nothing} | (limit, offset) <- [(0, 0), (1, 0), (3, 2), (300, 7)]]
    firstDifferent pages = lookup False [(one == other, pair) | pair@(one, other) <- pages]

-- | The kernel against the path in Haskell, which an index without 'direct'
-- takes. The path in Haskell reads first, which brings the ids into memory:
-- the kernel then leaves nothing.
kernelSpec :: (KnownNetwork n) => SpecWith (Regtest n)
kernelSpec = do
  it "are those of the path in Haskell for every transaction of the chain, and for every seventh one, whose reads are apart" $ \regtest -> do
    (index, _) <- countedIndex regtest.index
    forM_ [1, 7] $ \step -> do
      let numbers = VU.fromList [last', last' - step .. 0]
          last' = fromIntegral regtest.index.manifest.txCount - 1 :: Int
      inHaskell <- runLookup (VS.concat <$> txParts (settledOnly index) id (VU.map fromIntegral numbers))
      inKernel <- (`txRows` VU.map fromIntegral numbers) =<< idsOfIndex regtest.index
      sameRows inHaskell inKernel
  it "are those of the path in Haskell for the unspent outputs of each address" $ \regtest -> do
    (index, _) <- countedIndex regtest.index
    ids <- idsOfIndex regtest.index
    forM_ (nodeAddresses regtest.chain) $ \address -> do
      outputs <- runLookup (findRecords index address.key >>= \records -> settledUnspent index records Nothing maxBound) >>= either (fail . show) pure
      inHaskell <- runLookup (VS.concat <$> unspentParts (settledOnly index) (V.singleton (ownerOf (scriptAs regtest.index.network address))) (.rows) 0 maxBound [outputs])
      inKernel <- outputRows ids outputs (VU.replicate (VU.length outputs) 0)
      mapM_ orderRows inKernel
      sameRows inHaskell inKernel
  it "are none when one of the transactions is not settled" $ \regtest -> do
    ids <- idsOfIndex regtest.index
    rows <- txRows ids (VU.fromList [regtest.index.manifest.txCount, 0])
    isJust rows `shouldBe` False
  it "are none when a record does not give the index of its output" $ \regtest -> do
    ids <- idsOfIndex regtest.index
    rows <- outputRows ids (VU.fromList [Output {tx = 0, position = 0, amount = 5000000000}]) (VU.fromList [0])
    isJust rows `shouldBe` False
  where
    idsOfIndex index = maybe (fail "an open index has its files for the kernel") (pure . (.ids)) index.direct
    sameRows inHaskell inKernel = do
      rows <- traverse VS.freeze inKernel
      -- The first row that differs, not the thousands of a whole chain
      case (inHaskell, rows) of
        (Right one, Just other) -> do
          VS.length other `shouldBe` VS.length one
          find (uncurry (/=)) (zip (VS.toList one) (VS.toList other)) `shouldBe` Nothing
        _ -> expectationFailure "a path gave no rows"
