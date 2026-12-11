{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The follower of wallet mode driven through its steps, as its chain
-- part runs them, on blocks made in the test and a node that the test
-- plays: for the specs of the follower, with no node. The wallet
-- watches the names w0, w1... with the small settings of
-- "Haskoin.Indexer.Wallet.WalletRun": a lookahead of 3, a fold of the 3
-- oldest blocks when the tip layer holds 6 (of the 6 oldest when it holds
-- 9, while the newest block is more than 10 blocks below the node's best
-- block), a journal of the 7 newest.
module Haskoin.Indexer.Wallet.Follow.FollowerRun
  ( followerIn,
    noLookups,
    coinsOf,
    entriesOf,
    follows,
    followsTo,
    undoes,
    chainPaying,
    madeSource,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString.Short (toShort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Serialize (encode)
import Data.Word (Word64)
import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.Layers.Mempool (Coin (..))
import Haskoin.Indexer.Wallet.Follow (shareWallet)
import Haskoin.Indexer.Wallet.Follow.Steps
import Haskoin.Indexer.Wallet.Index
import Haskoin.Indexer.Wallet.MadeChain hiding (Coin)
import Haskoin.Indexer.Wallet.Rest.Block (CheckedBlock)
import Haskoin.Indexer.Wallet.WalletRun
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Transaction.Common (OutPoint, Tx, TxHash, TxOut (..), txHash)

-- | The context of a follower of a wallet just opened in a folder, on
-- Bitcoin's regtest, given how the played node answers, the action at
-- each point of a write, and the blocks that it reads again.
followerIn :: FilePath -> Lookups -> (Point -> IO ()) -> BlockSource -> IO Context
followerIn folder lookups point source = do
  let kinds = addressKinds btcRegTest
  wallet <- openedWallet (smallSettings kinds) folder [namedChain kinds "w"] quietHooks
  readers <- shareWallet btcRegTest wallet
  pure Context {readers, point, source, lookups, logLine = \_ -> pure ()}

-- | A node whose mempool is empty: it gives no spent output, and holds
-- no transaction.
noLookups :: Lookups
noLookups = Lookups {coins = \_ -> pure (Right Map.empty), stillHeld = \_ -> pure (Right Map.empty)}

-- | The outputs of transactions, as the node gives them to 'coins'.
coinsOf :: [Tx] -> Map OutPoint Coin
coinsOf txs = Map.fromList [(outpoint, Coin {value = output.value, script = toShort output.script}) | (outpoint, output) <- Map.toList (outpointsOf txs)]

-- | Transactions as the node gives them: their bytes, and a second.
entriesOf :: [Tx] -> Map TxHash (ByteString, Word64)
entriesOf txs = Map.fromList [(txHash tx, (encode tx, 1750000000)) | tx <- txs]

-- | A block, then the folds that it made due, each step given to the
-- readers: as the follower reads a block of the node, which is the
-- node's best block, so the index is never far behind.
follows :: Context -> CheckedBlock -> IO ()
follows context block = currentState context >>= \follower -> followsTo context (newestHeight follower.wallet + 1) block

-- | 'follows' in a read up to the node's best block at a height: the
-- folds are those of an index far behind it, when the block is far below.
followsTo :: Context -> Int -> CheckedBlock -> IO ()
followsTo context best block = do
  connected <- currentState context >>= \follower -> connectStep context follower block >>= orFail
  () <$ (foldSteps context best connected >>= orFail)

-- | The newest block leaves, and the state after is given to the
-- readers: as the follower undoes a block that the node left.
undoes :: Context -> IO ()
undoes context = currentState context >>= disconnectStep context >>= orFail >>= \_ -> pure ()

-- | Blocks from height 0, whose coinbase of 50 coins pays each name in
-- turn.
chainPaying :: [String] -> [Made]
chainPaying names = madeChain (addressKinds btcRegTest) Map.empty genesisPrev 0 0 [[coinbaseOf height 0 name 5000000000] | (height, name) <- zip [0 ..] names]

-- | The blocks that a follower reads again, from made blocks.
madeSource :: [Made] -> BlockSource
madeSource made = sourceOf (Map.fromList [(one.hash, one.checked) | one <- made])
