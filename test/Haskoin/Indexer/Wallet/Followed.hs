{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | A wallet index that followed the node of a regtest fixture as it
-- went, for the specs that compare wallet mode with the whole index.
--
-- The addresses of the fixtures come from fixed keys, not from an
-- account: a chain of scripts given in a list stands for the public key
-- of an account ('listedChain'). The addresses paid on the main chain are
-- put in the order of their first payment, and dealt to two chains, as
-- receiving and change addresses, and to none: the wallet pays addresses
-- that it does not watch. With a lookahead of 3, each address of a chain
-- is in the window before its first payment, but, in a chain of four
-- addresses or more, the first one paid, which is moved to index 3
-- ('lateOf'): it enters the window after the block that first paid it.
-- That block is read again when the tip layer holds it; when it was
-- folded, the address is unknown. A comparison with the whole index
-- checks the addresses that the wallet answers ('answered'). The chains
-- of Bitcoin Cash Node have two addresses each: no address of theirs
-- enters late.
--
-- The wallet follows the node as it went ('historyOf'): the main chain,
-- and each branch that the node connected then left, connected after the
-- block of the main chain at its first height, which leaves first and
-- comes back after the branch.
module Haskoin.Indexer.Wallet.Followed
  ( -- * A followed wallet
    withFollowed,
    followedWhere,
    settingsOf,
    chainsOf,

    -- * Its addresses
    paidInOrder,
    dealt,
    lateOf,
    watchedOf,
    watched,
    answered,

    -- * The node's history
    historyOf,
    checkedOf,
    sourceOfRest,

    -- * What it holds
    recordsOfKind,
    withoutSpenders,
  )
where

import Control.Exception (bracket)
import Control.Monad (foldM)
import Data.List (sortOn)
import Data.Map.Strict qualified as Map
import Haskoin.Address (Address)
import Haskoin.Block.Common (BlockHash)
import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.RegtestAddresses (NodeAddress (..), addressAs, nodeAddresses, scriptAs)
import Haskoin.Indexer.RegtestData (Fixture (..), NodeBlock (..), withFolderOf)
import Haskoin.Indexer.RegtestIndex (Regtest (..))
import Haskoin.Indexer.RestNode (RestChain (..), loadRestChain)
import Haskoin.Indexer.Wallet.Index
import Haskoin.Indexer.Wallet.Record (Record (..), RecordKind (..))
import Haskoin.Indexer.Wallet.Rest.Block (CheckedBlock, checkBlock, describeBlockFailure)
import Haskoin.Indexer.Wallet.WalletRun
import Haskoin.Indexer.Wallet.Window (WindowSettings (..), isWatched)
import Haskoin.Store.Data (StoreOutput (..), Transaction (..))
import Haskoin.Store.Data qualified as Store (Transaction (..))

-- | The wallet of a fixture after the whole history of its node, with the
-- whole index and the node's answers. Its files close after the action.
withFollowed :: Fixture -> ((Regtest -> IO ()) -> IO ()) -> ((Regtest, RestChain, Wallet) -> IO ()) -> IO ()
withFollowed fixture withIndex action = withIndex $ \regtest -> do
  rest <- loadRestChain fixture
  withFolderOf [] $ \folder ->
    -- The steps share the store of the wallet opened: closing it closes
    -- the files of every wallet after it
    bracket (openedWallet (settingsOf fixture 10 12) folder (chainsOf fixture rest) quietHooks) closeWallet $ \wallet -> do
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
-- and some transactions only spend from its transactions. Then the
-- first of each chain moves later ('later').
dealt :: RestChain -> Int -> [NodeAddress]
dealt rest group = later [address | (n, address) <- zip [0 :: Int ..] (paidInOrder rest), n `mod` 3 == group]

-- | Four items or more with the first moved to index 3: as the address
-- of a chain paid first, it is paid past the window of a lookahead of 3,
-- which reaches index 2 before any use.
later :: [a] -> [a]
later = \case
  first : next | length next >= 3 -> take 3 next <> [first] <> drop 3 next
  items -> items

-- | The watched addresses that 'later' moved: each enters the window
-- after the block that first paid it.
lateOf :: RestChain -> [NodeAddress]
lateOf rest = [address | group <- [0, 1], let chain = dealt rest group, length chain >= 4, address <- take 1 (drop 3 chain)]

-- | The two chains of the wallet.
chainsOf :: Fixture -> RestChain -> [ChainSetting]
chainsOf fixture rest = [listedChain "receiving" (scriptsOf 0), listedChain "change" (scriptsOf 1)]
  where
    scriptsOf group = map (scriptAs fixture.network) (dealt rest group)

-- | The watched addresses of a fixture.
watchedOf :: RestChain -> [NodeAddress]
watchedOf rest = dealt rest 0 <> dealt rest 1

-- | The addresses of the chains of a fixture that a wallet answers
-- ('answered'), as addresses.
watched :: Fixture -> RestChain -> Wallet -> [Address]
watched fixture rest wallet = [addressAs fixture.network address | address <- watchedOf rest, answered wallet address]

-- | Whether the window of a wallet watches an address, and it is not
-- unknown: the addresses that the answers must give as the whole index.
answered :: Wallet -> NodeAddress -> Bool
answered wallet address = isWatched (walletWindow wallet) address.key && Map.notMember address.key (walletUnknown wallet)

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

-- | The records of a kind, in the store and in the tip layer.
recordsOfKind :: RecordKind -> Wallet -> IO [Record]
recordsOfKind kind wallet = filter (\record -> record.kind == kind) <$> walletRecords wallet

-- | A transaction with no spender on its outputs.
withoutSpenders :: Transaction -> Transaction
withoutSpenders tx = tx {Store.outputs = [StoreOutput {value = o.value, script = o.script, spender = Nothing, address = o.address} | o <- tx.outputs]} :: Transaction

-- | The wallet of a fixture, with the settings of a tip layer and of a
-- fold, in a folder, after the first step of its node's history that
-- leaves it on the main chain at a height where a condition on that
-- height and the wallet holds, with that height; or after the whole
-- history, at the last block, when no step does. Closing the wallet
-- closes the files of every wallet of its steps.
followedWhere :: Fixture -> RestChain -> Int -> Int -> (Int -> Wallet -> Bool) -> FilePath -> IO (Int, Wallet)
followedWhere fixture rest keep foldSize wanted folder = do
  wallet <- openedWallet (settingsOf fixture keep foldSize) folder (chainsOf fixture rest) quietHooks
  go wallet (historyOf rest)
  where
    go wallet [] = pure (length rest.chain - 1, wallet)
    go wallet ((step, at) : more) = do
      next <- stepWallet quietHooks (sourceOfRest rest) wallet step
      case at of
        Just height | wanted height next -> pure (height, next)
        _ -> go next more
