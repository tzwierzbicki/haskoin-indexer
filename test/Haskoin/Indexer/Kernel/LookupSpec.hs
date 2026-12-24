{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The lookup kernel against the path in Haskell that runs when the
-- kernel does not decide, on every address and every transaction of the
-- regtest chains of both nodes, and on keys that no file has; and the
-- records of an array in memory. What the path in Haskell finds is
-- checked against the node by the specs of the files.
module Haskoin.Indexer.Kernel.LookupSpec (spec) where

import Control.Monad (forM_)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Short qualified as SBS
import Data.Word (Word32)
import Haskoin.Indexer.Files.Address.Lookup (Found (..), findAddress)
import Haskoin.Indexer.Files.Address.Record (Kind (..), Start (..))
import Haskoin.Indexer.Files.Txids (candidates, idPrefix)
import Haskoin.Indexer.Hex (txHash)
import Haskoin.Indexer.Kernel.Lookup
import Haskoin.Indexer.RegtestAddresses (NodeAddress (..), nodeAddresses)
import Haskoin.Indexer.RegtestData (NodeBlock (..), NodeTx (..))
import Haskoin.Indexer.RegtestIndex (Regtest (..), withCashRegtestIndex, withRegtestIndex)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..))
import Haskoin.Indexer.Scan.BuildRecord (IdPrefix (..))
import Haskoin.Indexer.Settled.Index (Direct (..), DirectPair (..), Index (..), Sorted (..), SortedPair (..))
import Sediment.Packed (joinRecords, noRecords)
import Test.Hspec

spec :: Spec
spec = do
  aroundAll withRegtestIndex . describe "on the chain of Bitcoin Core" $ sameAsHaskell
  aroundAll withCashRegtestIndex . describe "on the chain of Bitcoin Cash Node" $ sameAsHaskell
  describe "recordsOf" $ do
    it "gives the records that start with a key, in their order" $
      recordsOf (short "bbbbbbbb") records `shouldBe` [C.pack "bbbbbbbb1", C.pack "bbbbbbbb2"]
    it "gives none for a key between two records" $
      recordsOf (short "bbbbbbbc") records `shouldBe` []
    it "gives none for a key after all records" $
      recordsOf (short "zzzzzzzz") records `shouldBe` []
  where
    short = SBS.toShort . C.pack
    records = joinRecords (noRecords 9) (C.pack "aaaaaaaa1bbbbbbbb1bbbbbbbb2cccccccc1")

-- | Each key is looked up through the file first, which brings its page
-- into memory: the kernel then decides.
sameAsHaskell :: SpecWith (Regtest n)
sameAsHaskell = do
  it "finds the start and the first bytes of the record of each address, as findAddress" $ \regtest ->
    forM_ (nodeAddresses regtest.chain) $ \address -> do
      found <- addressBoth regtest.index address.key
      (.start) <$> found `shouldNotBe` Nothing
  it "finds no address for a key that no address has" $ \regtest ->
    forM_ (nodeAddresses regtest.chain) $ \address -> do
      found <- addressBoth regtest.index (otherKey address.key)
      (.start) <$> found `shouldBe` Nothing
  it "finds the number of each transaction by its id, as candidates" $ \regtest ->
    forM_ (zip [0 ..] (concatMap (.transactions) regtest.chain)) $ \(number, tx) -> do
      numbers <- numbersBoth regtest.index (idPrefix (txHash tx.txid))
      numbers `shouldBe` [number]
  it "finds no transaction for an id that none has" $ \regtest ->
    forM_ (concatMap (.transactions) regtest.chain) $ \tx -> do
      let IdPrefix prefix = idPrefix (txHash tx.txid)
      numbersBoth regtest.index (IdPrefix (lastChanged prefix)) `shouldReturn` []
  where
    otherKey (AddressKey key) = AddressKey (lastChanged key)
    lastChanged key = SBS.pack (init (SBS.unpack key) <> [SBS.last key + 1])

-- | The record of an address in the base file by the path in Haskell, once
-- the kernel gave the same.
addressBoth :: Index n -> AddressKey -> IO (Maybe Found)
addressBoth index key = do
  byHaskell <- findAddress Base index.addresses.base.keys index.addresses.base.file key >>= either fail pure
  file <- (.addresses.base) <$> directOf index
  startIn Base file key `shouldReturn` Just ((.start) <$> byHaskell)
  let kept found = found {loaded = BS.take (min 3072 found.start.size) found.loaded} :: Found
  foundIn Base file key `shouldReturn` Just (kept <$> byHaskell)
  pure byHaskell

-- | The transactions of the base file whose id starts with 8 bytes by the
-- path in Haskell, once the kernel gave the same.
numbersBoth :: Index n -> IdPrefix -> IO [Word32]
numbersBoth index prefix = do
  byHaskell <- candidates index.txids.base.keys index.txids.base.file prefix >>= either fail pure
  file <- (.txids.base) <$> directOf index
  numbersIn file prefix `shouldReturn` Just byHaskell
  pure byHaskell

directOf :: Index n -> IO Direct
directOf index = maybe (fail "an open index has its files for the kernel") pure index.direct
