{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The routes of wallet mode against those of the whole index, on the
-- regtest chains of Bitcoin Core and of Bitcoin Cash Node: the same
-- bytes for every question of haskoin-wallet about the watched
-- addresses, but where wallet mode differs by its rules; then each rule,
-- with its status and its JSON.
--
-- The wallet follows the node as it went ("Haskoin.Indexer.Wallet.Followed")
-- to a state on the main chain, and the whole index is built at the same
-- height; both have the same mempool.
module Haskoin.Indexer.Wallet.WebSpec (spec) where

import Control.Exception (bracket)
import Control.Monad (forM, forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Builder (Builder, toLazyByteString)
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as L
import Data.Bytewise.Json (Value (..))
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Haskoin.Address (Address, addrToText)
import Haskoin.Block.Common (blockHashToHex)
import Haskoin.Indexer.Answers (TxList (..))
import Haskoin.Indexer.Answers qualified as Whole
import Haskoin.Indexer.Layers (Layers (..), setMempool)
import Haskoin.Indexer.MempoolTxs (Pooled (..), child, fromChainOf, mempoolOn, spend)
import Haskoin.Indexer.RegtestData (Fixture (..), NodeBlock (..), bitcoinRegtest, cashRegtest, cashRegtestFasterAt, withFolderOf)
import Haskoin.Indexer.RegtestIndex (Regtest (..), withIndexAt)
import Haskoin.Indexer.RestNode (RestChain (..), loadRestChain)
import Haskoin.Indexer.Settled.Blocks (ChainBlock (..))
import Haskoin.Indexer.Wallet.Followed
import Haskoin.Indexer.Wallet.Index (Wallet, closeWallet, walletStore, walletTip)
import Haskoin.Indexer.Wallet.Record (Record (..), RecordKind (..))
import Haskoin.Indexer.Wallet.Store (storeHeight)
import Haskoin.Indexer.Wallet.Tip (TipBlock (..))
import Haskoin.Indexer.Web.Json (blockJson, blocksJson, transactionsJson)
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Indexer.WebCalls (Reply (..), fieldOf, get, post, serveLayersOn, serveSource)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Store.Data (Transaction (txid), TxRef (txid))
import Haskoin.Transaction.Common (TxHash, txHashToHex)
import Network.Wai (Application)
import Test.Hspec

spec :: Spec
spec = do
  describe "on the regtest chain of Bitcoin Core" $ do
    sameAnswers "at the last block" (withState bitcoinRegtest atLastBlock noMempool)
    sameAnswers "at the last block, with transactions in the mempool" (withState bitcoinRegtest atLastBlock (\_ _ -> pure [spend, child]))
    sameAnswers "at a block before a fold" (withState bitcoinRegtest (beforeFold 150) noMempool)
    sameAnswers "at a block before a fold, with the 8 next transactions in the mempool" (withState bitcoinRegtest (beforeFold 150) nextTxs)
  describe "on the regtest chain of Bitcoin Cash Node" $ do
    sameAnswers "at the last block" (withState cashRegtest atLastBlock noMempool)
    sameAnswers "at a block before a fold" (withState cashRegtest (beforeFold 60) noMempool)
    sameAnswers "at a block before a fold, with the 8 next transactions in the mempool" (withState cashRegtest (beforeFold 60) nextTxs)
  -- The chain of Bitcoin Cash Node on a network that switches it to
  -- one-minute blocks ('cashRegtestFasterAt'): the block that switches is
  -- still a ten-minute block, and each block above it pays a tenth,
  -- 5,000,000,000 × 60 / 600 = 500,000,000
  describe "on the regtest chain of Bitcoin Cash Node, switched to one-minute blocks at block 25, which the folds wrote to the store" $
    aroundAll (withState (cashRegtestFasterAt 1750012000) atLastBlock noMempool) $ do
      it "pays block 25 50 coins and block 26 5 coins in /block/heights" $ \state ->
        (,) (storeHeight (walletStore state.wallet) >= 26) . fieldOf "subsidy" <$> bodyOf state.mine "/block/heights?heights=25,26&notx=true"
          `shouldReturn` (True, Just [Number 5000000000, Number 500000000])
      it "pays the best block, block 130, 5 coins in /block/best" $ \state ->
        fieldOf "subsidy" <$> bodyOf state.mine "/block/best?notx=true" `shouldReturn` Just [Number 500000000]
  describe "on the regtest chain of Bitcoin Cash Node, switched to one-minute blocks at block 125, in the tip layer" $
    aroundAll (withState (cashRegtestFasterAt 1750075000) atLastBlock noMempool) $ do
      it "pays block 125 50 coins and block 126 5 coins in /block/heights" $ \state ->
        (,) (storeHeight (walletStore state.wallet) < 125) . fieldOf "subsidy" <$> bodyOf state.mine "/block/heights?heights=125,126&notx=true"
          `shouldReturn` (True, Just [Number 5000000000, Number 500000000])
      it "pays blocks 130 to 126 5 coins, and the 95 blocks from 125 down to 31 50 coins, in /block/latest" $ \state ->
        fieldOf "subsidy" <$> bodyOf state.mine "/block/latest?notx=true"
          `shouldReturn` Just (replicate 5 (Number 500000000) <> replicate 95 (Number 5000000000))

-- | A wallet index and the whole index at the same block, with the same
-- mempool, each served by the routes.
data State n = State
  { fixture :: Fixture n,
    -- | the height of the main chain that both are at
    height :: Int,
    wallet :: Wallet n,
    -- | the layers of the whole index, with the mempool
    layers :: Layers n,
    whole :: Application,
    mine :: Application,
    -- | the watched addresses
    addresses :: [Address n],
    -- | the ids of the wallet transactions and of the spender records
    walletIds :: Set TxHash,
    spenderIds :: Set TxHash,
    -- | the ids of the mempool
    pooledIds :: [TxHash]
  }

-- | The wallet of a fixture at a state that a condition on its height and
-- its wallet picks, given the last height, and the whole index at the
-- same height, with the mempool of the transactions that a function
-- gives for the height.
withState ::
  (KnownNetwork n) =>
  Fixture n -> (Int -> Int -> Wallet n -> Bool) -> (Fixture n -> Int -> IO [Pooled n]) -> (State n -> IO ()) -> IO ()
withState fixture wanted pooledAt action = do
  rest <- loadRestChain fixture
  withFolderOf [] $ \folder -> do
    -- Closing the wallet closes the files of every wallet of its steps
    bracket (followedWhere fixture rest 10 12 (wanted (length rest.chain - 1)) folder) (closeWallet . snd) $ \(height, wallet) -> do
      pooled <- pooledAt fixture height
      withIndexAt fixture height $ \regtest -> do
        let mempool = mempoolOn fixture.network pooled
            layers = setMempool mempool regtest.layers
        whole <- serveLayersOn fixture.network defaultLimits layers
        (mine, _) <- serveSource defaultLimits =<< sourceOfFollowed rest wallet mempool
        walletTxs <- recordsOfKind WalletTx wallet
        spenders <- recordsOfKind SpenderRecord wallet
        action
          State
            { fixture,
              height,
              wallet,
              layers,
              whole,
              mine,
              addresses = watched fixture rest wallet,
              walletIds = Set.fromList [record.txid | record <- walletTxs],
              spenderIds = Set.fromList [record.txid | record <- spenders],
              pooledIds = [one.txid | one <- pooled]
            }

-- | The last block of the main chain.
atLastBlock :: Int -> Int -> Wallet n -> Bool
atLastBlock final height _ = height == final

-- | The first block of the main chain from a height on where the tip layer
-- holds 21 blocks: the next block makes it fold 12 of them.
beforeFold :: Int -> Int -> Int -> Wallet n -> Bool
beforeFold from _ height wallet = height >= from && length (walletTip wallet) == 21

-- | An empty mempool.
noMempool :: Fixture n -> Int -> IO [Pooled n]
noMempool _ _ = pure []

-- | The first 8 transactions after a height, but the coinbases, as
-- though they waited in the mempool, in their order, 100 seconds apart:
-- the outputs that each spends are in the chain at the height or in the
-- transactions before it.
nextTxs :: (KnownNetwork n) => Fixture n -> Int -> IO [Pooled n]
nextTxs fixture height = do
  rest <- loadRestChain fixture
  let places = take 8 [(at, place) | at <- [height + 1 .. length rest.chain - 1], place <- [1 .. length (rest.chain !! at).transactions - 1]]
  forM (zip [0 ..] places) $ \(n, (at, place)) -> fromChainOf fixture at place (1750150000 + 100 * n)

-- | The answers of both indexes to every question of haskoin-wallet about
-- the watched addresses.
sameAnswers :: (KnownNetwork n) => String -> ((State n -> IO ()) -> IO ()) -> Spec
sameAnswers name withIt = describe name $ aroundAll withIt $ do
  it "answers /address/balances as the whole index, a hundred addresses at a time" $ \state ->
    forM_ (batches state.addresses) $ \batch -> same state ("/address/balances?addresses=" <> listOf (map (addressOf state) batch))
  it "answers /address/ADDRESS/transactions as the whole index, with and without limits, offsets and starts" $ \state ->
    forM_ state.addresses $ \address ->
      forM_ ["", "?limit=0", "?limit=2", "?limit=2&offset=1", "?limit=0&height=" <> BC.pack (show (state.height - 5)), "?limit=0&height=1750100000"] $ \query ->
        same state ("/address/" <> addressOf state address <> "/transactions" <> query)
  it "answers /address/ADDRESS/transactions with a start at each of its transactions as the whole index" $ \state ->
    forM_ state.addresses $ \address -> do
      refs <- Whole.addressTxs state.layers address (Whole.Limits 0 0 Nothing) >>= either (fail . show) pure
      forM_ refs $ \ref -> same state ("/address/" <> addressOf state address <> "/transactions?limit=3&height=" <> hexOf (txHashToHex ref.txid))
  it "answers /address/unspent as the whole index, with and without limits and offsets" $ \state ->
    forM_ (batches state.addresses) $ \batch ->
      forM_ ["&limit=0", "&limit=2&offset=1", "&limit=0&height=" <> BC.pack (show (state.height - 5))] $ \query ->
        same state ("/address/unspent?addresses=" <> listOf (map (addressOf state) batch) <> query)
  it "answers /transactions/raw of the records and of the mempool as the whole index" $ \state ->
    forM_ (batches (Set.toList (state.walletIds <> state.spenderIds) <> state.pooledIds)) $ \batch ->
      same state ("/transactions/raw?txids=" <> listOf (map (hexOf . txHashToHex) batch))
  it "answers /transactions of the wallet transactions and of the mempool as the whole index" $ \state ->
    forM_ (batches (Set.toList state.walletIds <> state.pooledIds)) $ \batch ->
      same state ("/transactions?txids=" <> listOf (map (hexOf . txHashToHex) batch))
  it "answers /transactions of a spender record as the whole index, but with no spender on its outputs, which it does not follow" $ \state ->
    forM_ (Set.toList state.spenderIds) $ \txid -> do
      expected <- Whole.transactions state.layers [txid] >>= either (fail . show) pure
      bodyOf state.mine ("/transactions?txids=" <> hexOf (txHashToHex txid)) `shouldReturn` encoded (transactionsJson state.fixture.network (map withoutSpenders expected))
  it "answers /transactions/block of each block of its tip layer as the whole index, but with no spender on the outputs of the transactions that are not the wallet's" $ \state ->
    forM_ (walletTip state.wallet) $ \block -> do
      expected <- Whole.blockTransactions state.layers block.hash >>= either (fail . show) (maybe (fail "no block") pure)
      let kept tx = if Set.member tx.txid state.walletIds then tx else withoutSpenders tx
      bodyOf state.mine ("/transactions/block/" <> hexOf (blockHashToHex block.hash)) `shouldReturn` encoded (transactionsJson state.fixture.network (map kept expected))
  it "answers /block/best?notx=true as the whole index, but with no transaction listed and no sum of outputs, since it keeps no coinbase" $ \state -> do
    expected <- Whole.bestBlock state.layers CoinbaseOnly >>= either (fail . show) pure
    bodyOf state.mine "/block/best?notx=true" `shouldReturn` encoded (blockJson state.fixture.network (withoutCoinbase expected))
  it "answers /block/heights?notx=true of every height as the whole index, but with no transaction listed and no sum of outputs" $ \state ->
    forM_ (batches [0 .. fromIntegral state.height + 2]) $ \heights -> do
      expected <- Whole.blocksAtHeights state.layers CoinbaseOnly heights >>= either (fail . show) pure
      bodyOf state.mine ("/block/heights?heights=" <> listOf (map (BC.pack . show) heights) <> "&notx=true") `shouldReturn` encoded (blocksJson state.fixture.network (map withoutCoinbase expected))
  it "answers /block/latest?notx=true as the whole index, but with no transaction listed and no sum of outputs" $ \state -> do
    expected <- Whole.latestBlocks state.layers CoinbaseOnly >>= either (fail . show) pure
    bodyOf state.mine "/block/latest?notx=true" `shouldReturn` encoded (blocksJson state.fixture.network (map withoutCoinbase expected))
  it "answers POST /transactions of a wallet transaction, which a block holds, as the whole index" $ \state ->
    forM_ (take 5 (Set.toList state.walletIds)) $ \txid -> do
      raw <- bodyOf state.whole ("/transactions/raw?txids=" <> hexOf (txHashToHex txid))
      let hex = L.takeWhile (/= 0x22) (L.drop 2 raw)
      (,) <$> post state.mine "/transactions" "text/plain" hex <*> post state.whole "/transactions" "text/plain" hex >>= uncurry shouldBe

-- | The same reply from both indexes to a request.
same :: State n -> ByteString -> Expectation
same state target = do
  expected <- get state.whole target
  mine <- get state.mine target
  (target, mine) `shouldBe` (target, expected)

-- | The body of the reply to a request, which must be a success.
bodyOf :: Application -> ByteString -> IO L.ByteString
bodyOf app target = do
  reply <- get app target
  if reply.status == 200 then pure reply.body else fail (BC.unpack target <> " answered " <> show reply)

-- | The bytes of JSON.
encoded :: Builder -> L.ByteString
encoded = toLazyByteString

-- | A block with no transaction listed and a sum of outputs of 0, as
-- wallet mode gives it.
withoutCoinbase :: ChainBlock -> ChainBlock
withoutCoinbase block = block {ids = B.empty, outputs = 0}

-- | Items a hundred at a time, as haskoin-wallet asks them.
batches :: [a] -> [[a]]
batches [] = []
batches items = let (batch, more) = splitAt 100 items in batch : batches more

-- | Items separated by commas.
listOf :: [ByteString] -> ByteString
listOf = BC.intercalate ","

-- | The text of an address of the network of a state.
addressOf :: (KnownNetwork n) => State n -> Address n -> ByteString
addressOf _ address = T.encodeUtf8 (addrToText address)

-- | Hex as bytes.
hexOf :: T.Text -> ByteString
hexOf = T.encodeUtf8
