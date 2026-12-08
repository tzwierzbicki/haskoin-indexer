{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The wallet index on the regtest chains of Bitcoin Core and of Bitcoin
-- Cash Node, against the blocks of the node and the whole index.
--
-- The addresses of the fixtures come from fixed keys, not from an
-- account: a chain of keys given in a list stands for the public key of
-- an account ('listedChain'). The addresses paid on the main chain are
-- put in the order of their first payment, and dealt to two chains, as
-- receiving and change addresses, and to none: each watched address is
-- then in the window before its first payment, with a lookahead of 3.
--
-- The wallet follows the node as it went: the main chain, and each
-- branch that the node connected then left, connected after the block of
-- the main chain at its first height, which leaves first and comes back
-- after the branch.
module Haskoin.Indexer.Wallet.IndexSpec (spec) where

import Control.Monad (foldM, forM)
import Data.List (sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, mapMaybe)
import Data.Set qualified as Set
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word64)
import Haskoin.Address (Address)
import Haskoin.Block.Common (BlockHash)
import Haskoin.Indexer.Answers (Limits (..), addressTxs, balances, transactions, unspents)
import Haskoin.Indexer.Files.Address.Record (AddressData (..), Output (..))
import Haskoin.Indexer.Hex (blockHash, hex)
import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.RegtestAddresses (NodeAddress (..), addressAs, nodeAddresses, scriptAs)
import Haskoin.Indexer.RegtestData (Fixture (..), NodeBlock (..), NodeOutput (..), NodeTx (..), bitcoinRegtest, cashRegtest, withFolderOf)
import Haskoin.Indexer.RegtestIndex (Regtest (..), withCashRegtestIndex, withRegtestIndex)
import Haskoin.Indexer.RestNode (RestChain (..), loadRestChain)
import Haskoin.Indexer.Scan.AddressKey (scriptKey)
import Haskoin.Indexer.Scan.Tokens (withoutMark)
import Haskoin.Indexer.Wallet.Index
import Haskoin.Indexer.Wallet.Record (Record (..), RecordKind (..))
import Haskoin.Indexer.Wallet.Rest.Block (CheckedBlock, checkBlock, describeBlockFailure)
import Haskoin.Indexer.Wallet.View
import Haskoin.Indexer.Wallet.WalletRun
import Haskoin.Indexer.Wallet.Window (WindowSettings (..))
import Haskoin.Store.Data (StoreOutput (..), Transaction (..))
import Haskoin.Store.Data qualified as Store (Transaction (..))
import Test.Hspec

spec :: Spec
spec = do
  describe "on the regtest chain of Bitcoin Core" $ fixtureSpec bitcoinRegtest withRegtestIndex
  describe "on the regtest chain of Bitcoin Cash Node" $ do
    fixtureSpec cashRegtest withCashRegtestIndex
    beforeAll (loadRestChain cashRegtest) $
      it "watches addresses that the chain pays with tokens, which the comparisons then check" $ \rest ->
        tokensToWatched rest `shouldNotBe` []

-- | The amounts of the outputs with tokens that pay a watched address of
-- a fixture: the script of an output, as the node gives it, is the one
-- after the token prefix.
tokensToWatched :: RestChain -> [Word64]
tokensToWatched rest =
  [ output.amount
  | block <- rest.chain,
    tx <- block.transactions,
    output <- tx.outputs,
    isJust output.tokenPrefix,
    Set.member (scriptKey (hex output.script)) keys
  ]
  where
    keys = Set.fromList [address.key | address <- watchedOf rest]

-- | The settings of the wallets: where the folds fall.
foldings :: [(String, Int, Int)]
foldings =
  [ ("with a tip layer of 10 blocks and folds of 12", 10, 12),
    ("with folds of 2 blocks that leave 1, below the branches", 1, 2),
    ("with folds of 5 blocks that leave none", 0, 5),
    ("with no fold: a tip layer of 100 blocks and folds of 144", 100, 144)
  ]

fixtureSpec :: Fixture -> ((Regtest -> IO ()) -> IO ()) -> Spec
fixtureSpec fixture withIndex = do
  describe "at each height of the main chain that the wallet reaches" $ beforeAll (loadRestChain fixture) $
    mapM_
      ( \(name, keep, foldSize) ->
          it ("gives every watched address the received total, transactions and coins of the node's blocks, " <> name) $ \rest ->
            withFolderOf [] $ \folder -> do
              wallet <- openedWallet (settingsOf fixture keep foldSize) folder (chainsOf fixture rest) quietHooks
              wrong <- snd <$> foldM (stepAndCompare rest) (wallet, []) (historyOf rest)
              take 3 wrong `shouldBe` []
      )
      foldings
  describe "at the last block of the main chain" $ aroundAll (withFollowed fixture withIndex) $ do
    it "gives every watched address the balance of the whole index" $ \(regtest, rest, wallet) -> do
      let addresses = watched fixture rest
      mine <- mapM (\address -> addressBalance wallet address >>= orFail) addresses
      balances regtest.layers addresses `shouldReturn` Right mine
    it "gives every watched address the transactions of the whole index, in its order" $ \(regtest, rest, wallet) ->
      mapM_ (\address -> (addressTxRefs wallet address >>= orFail) >>= \mine -> addressTxs regtest.layers address allOf `shouldReturn` Right mine) (watched fixture rest)
    it "gives every watched address the coins of the whole index, in its order" $ \(regtest, rest, wallet) ->
      mapM_ (\address -> (addressUnspent fixture.network wallet address >>= orFail) >>= \mine -> unspents regtest.layers [address] allOf `shouldReturn` Right mine) (watched fixture rest)
    it "gives each wallet transaction as the whole index does, with the spenders of its outputs" $ \(regtest, _, wallet) -> do
      records <- recordsOfKind WalletTx wallet
      mine <- mapM (\record -> walletTransaction fixture.network wallet record.txid >>= orFail) records
      transactions regtest.layers [record.txid | record <- records] `shouldReturn` Right (mapMaybe id mine)
    it "gives each transaction that spends from a wallet transaction as the whole index does, but the spenders of its outputs, which it does not follow" $ \(regtest, _, wallet) -> do
      records <- recordsOfKind SpenderRecord wallet
      mine <- mapM (\record -> walletTransaction fixture.network wallet record.txid >>= orFail) records
      whole <- transactions regtest.layers [record.txid | record <- records] >>= either (fail . show) pure
      map withoutSpenders whole `shouldBe` mapMaybe id mine
    it "keeps some transactions that only spend from a wallet transaction" $ \(_, _, wallet) -> do
      records <- recordsOfKind SpenderRecord wallet
      records `shouldNotBe` []

-- | The wallet of a fixture after the whole history of its node, with the
-- whole index and the node's answers.
withFollowed :: Fixture -> ((Regtest -> IO ()) -> IO ()) -> ((Regtest, RestChain, Wallet) -> IO ()) -> IO ()
withFollowed fixture withIndex action = withIndex $ \regtest -> do
  rest <- loadRestChain fixture
  withFolderOf [] $ \folder -> do
    wallet <- openedWallet (settingsOf fixture 10 12) folder (chainsOf fixture rest) quietHooks
    followed <- foldM (\w (step, _) -> stepWallet quietHooks (sourceOfRest rest) w step) wallet (historyOf rest)
    action (regtest, rest, followed)

-- | The settings of a wallet of a fixture: a lookahead of 3, a step of 3
-- and a growth of 2; a journal of 288 blocks.
settingsOf :: Fixture -> Int -> Int -> WalletSettings
settingsOf fixture keep foldSize =
  (walletSettings (addressKinds fixture.network)) {window = WindowSettings {lookahead = 3, gap = 3, growth = 2}, keep, foldSize, journalKeep = Newest 288, cores = 2}

-- | The addresses paid on the main chain, in the order of their first
-- payment, then of their key.
paidInOrder :: RestChain -> [NodeAddress]
paidInOrder rest = sortOn (\address -> (minimum address.history, address.key)) (nodeAddresses rest.chain)

-- | The addresses paid on the main chain, in the order of their first
-- payment, dealt in turn to the receiving chain, to the change chain and
-- to no chain: the wallet then pays addresses that it does not watch,
-- and some transactions only spend from its transactions.
dealt :: RestChain -> Int -> [NodeAddress]
dealt rest group = [address | (n, address) <- zip [0 :: Int ..] (paidInOrder rest), n `mod` 3 == group]

-- | The two chains of the wallet.
chainsOf :: Fixture -> RestChain -> [ChainSetting]
chainsOf fixture rest = [listedChain "receiving" (scriptsOf 0), listedChain "change" (scriptsOf 1)]
  where
    scriptsOf group = map (scriptAs fixture.network) (dealt rest group)

-- | The watched addresses of a fixture.
watchedOf :: RestChain -> [NodeAddress]
watchedOf rest = dealt rest 0 <> dealt rest 1

-- | The watched addresses of a fixture, as addresses.
watched :: Fixture -> RestChain -> [Address]
watched fixture rest = map (addressAs fixture.network) (watchedOf rest)

-- | The steps of the node, each with the height of the main chain that
-- the wallet is at after it, when it is on the main chain.
historyOf :: RestChain -> [(Step, Maybe Int)]
historyOf rest = concatMap stepsAt rest.chain
  where
    connect node = Connect (checkedOf rest (blockHash node.hash))
    branches = branchesOf [node | node <- rest.stale, node.connected == Just True]
    stepsAt node = case [branch | branch@(first : _) <- branches, first.height == node.height] of
      [] -> [(connect node, Just node.height)]
      found ->
        [(connect node, Just node.height), (Disconnect, Just (node.height - 1))]
          <> concat [[(connect one, Nothing) | one <- branch] <> [(Disconnect, Nothing) | _ <- drop 1 branch] <> [(Disconnect, Just (node.height - 1))] | branch <- found]
          <> [(connect node, Just node.height)]

-- | Stale blocks in branches: each block on the one before it.
branchesOf :: [NodeBlock] -> [[NodeBlock]]
branchesOf = foldr place [] . sortOn (\node -> node.height)
  where
    place node (branch@(next : _) : others) | next.previous == Just node.hash = (node : branch) : others
    place node branches = [node] : branches

-- | A block of the node, checked as wallet mode checks it.
checkedOf :: RestChain -> BlockHash -> CheckedBlock
checkedOf rest hash =
  either (error . describeBlockFailure) id $
    checkBlock (addressKinds rest.fixture.network) hash (rest.blocks Map.! hash) (Map.findWithDefault (error "no spent outputs") hash rest.spent)

-- | The blocks of the node, for the reads again.
sourceOfRest :: RestChain -> BlockSource
sourceOfRest rest = sourceOf (Map.fromList [(hash, checkedOf rest hash) | hash <- Map.keys rest.spent])

-- | One step, then the addresses compared at the height of the main
-- chain that it reaches: the differences so far.
stepAndCompare :: RestChain -> (Wallet, [(Int, String)]) -> (Step, Maybe Int) -> IO (Wallet, [(Int, String)])
stepAndCompare rest (wallet, wrong) (step, at) = do
  next <- stepWallet quietHooks (sourceOfRest rest) wallet step
  found <- case at of
    Nothing -> pure []
    Just height -> differencesAt rest next height
  pure (next, wrong <> found)

-- | The watched addresses whose record differs from what the node's
-- blocks up to a height give.
differencesAt :: RestChain -> Wallet -> Int -> IO [(Int, String)]
differencesAt rest wallet height = do
  let mine = Set.fromList (map (\address -> address.key) (watchedOf rest))
      expected = [address | address <- nodeAddresses (take (height + 1) rest.chain), Set.member address.key mine]
  found <- forM expected $ \address -> do
    record <- addressRecord wallet address.key >>= orFail
    let held = (\a -> (a.received, VU.toList a.history, [(o.tx, o.position, withoutMark o.amount) | o <- VU.toList a.unspent])) <$> record
    pure [(height, address.name <> ": " <> show held) | held /= Just (address.received, address.history, address.unspent)]
  pure (concat found)

-- | The records of a kind, in the store and in the tip layer.
recordsOfKind :: RecordKind -> Wallet -> IO [Record]
recordsOfKind kind wallet = filter (\record -> record.kind == kind) <$> walletRecords wallet

-- | A transaction with no spender on its outputs.
withoutSpenders :: Transaction -> Transaction
withoutSpenders tx = tx {Store.outputs = [StoreOutput {value = o.value, script = o.script, spender = Nothing, address = o.address} | o <- tx.outputs]} :: Transaction

-- | No limit, from the newest.
allOf :: Limits
allOf = Limits {limit = 0, offset = 0, start = Nothing}
