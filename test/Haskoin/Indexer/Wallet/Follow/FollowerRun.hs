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
--
-- The merges of the seen set run beside the steps, in a worker, while
-- the follower reads a range of several blocks
-- ("Haskoin.Indexer.Wallet.Follow.SeenMerges"). A spec runs them in a
-- fixed order with a t'Schedule'.
module Haskoin.Indexer.Wallet.Follow.FollowerRun
  ( followerIn,
    followerWith,
    noLookups,
    coinsOf,
    entriesOf,
    follows,
    followsTo,
    readsTo,
    undoes,
    chainPaying,
    madeSource,

    -- * The merges beside the steps
    Schedule (..),
    scheduled,
    within,
    mergingSettings,
    mergingChain,
    mergingRanges,
    readsUpTo,
  )
where

import Control.Concurrent.MVar (newEmptyMVar, takeMVar, tryPutMVar)
import Control.Monad (forM_, void)
import Data.IORef (newIORef)

import Data.ByteString (ByteString)
import Data.ByteString.Short (toShort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Serialize (encode)
import Data.Word (Word64)
import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.Layers.Mempool (Coin (..))
import Haskoin.Indexer.Wallet.Follow (shareWallet)
import Haskoin.Indexer.Wallet.Follow.SeenMerges (afterBlock, rangeEnds, withWorker)
import Haskoin.Indexer.Wallet.Follow.Steps
import Haskoin.Indexer.Wallet.Index
import Haskoin.Indexer.Wallet.MadeChain hiding (Coin)
import Haskoin.Indexer.Wallet.Seen.State (Policy (..))
import Haskoin.Indexer.Wallet.Rest.Block (CheckedBlock)
import Haskoin.Indexer.Wallet.WalletRun
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Transaction.Common (OutPoint, Tx, TxHash, TxOut (..), txHash)
import System.Timeout (timeout)

-- | The context of a follower of a wallet just opened in a folder, on
-- Bitcoin's regtest, given how the played node answers, the action at
-- each point of a write, and the blocks that it reads again: with the
-- small settings, which log nothing, and whose merges run in any order.
followerIn :: FilePath -> Lookups -> (Point -> IO ()) -> BlockSource -> IO Context
followerIn = followerWith (smallSettings (addressKinds btcRegTest)) (\_ -> pure ()) (\_ -> pure ())

-- | 'followerIn' with settings of the wallet, the gate of the merges of
-- the seen set beside the steps ('scheduled'), and the action that logs
-- a line.
followerWith :: WalletSettings -> (Gate -> IO ()) -> (String -> IO ()) -> FilePath -> Lookups -> (Point -> IO ()) -> BlockSource -> IO Context
followerWith settings gate logLine folder lookups point source = do
  wallet <- openedWallet settings folder [namedChain settings.kinds "w"] quietHooks
  readers <- shareWallet btcRegTest wallet
  mergeRefused <- newIORef False
  pure Context {readers, point, source, lookups, logLine, gate, mergeRefused}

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
followsTo context best block = readsTo context best [block]

-- | Blocks that follow the newest one read in one range, up to the
-- node's best block at a height, as the follower reads a range: after
-- each block, the folds and the merges of the seen set
-- ('Haskoin.Indexer.Wallet.Follow.SeenMerges.afterBlock'), the block at
-- that height being the last of the range; then the end of the range,
-- level with the node when the newest block is at that height.
readsTo :: Context -> Int -> [CheckedBlock] -> IO ()
readsTo context best blocks = withWorker context $ \worker -> do
  forM_ blocks $ \block -> do
    connected <- currentState context >>= \follower -> connectStep context follower block >>= orFail
    () <$ (afterBlock context worker best (newestHeight connected.wallet == best) >>= orFail)
  final <- currentState context
  rangeEnds context worker (newestHeight final.wallet == best)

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

-- | A fixed order of the merges of the seen set beside the steps, so that
-- the n-th point of a write is the same write in each run of a spec.
data Schedule
  = -- | the thread of the steps takes each step as soon as it gave it:
    -- the order of the merges run in line
    Early
  | -- | the worker writes a step only once the thread of the steps waits
    -- for it, at a fold or at the end of a range: every block between
    -- two folds is connected with a step in flight
    Late
  | -- | the worker writes a step as soon as it is given, and the thread
    -- of the steps goes on once the file is whole; the worker puts its
    -- result only once the thread of the steps waits for it: every block
    -- between two folds is connected with the whole file of a step that
    -- no state names
    Held
  deriving (Eq, Show)

-- | The gate of a schedule, for one follower.
scheduled :: Schedule -> IO (Gate -> IO ())
scheduled = \case
  Early -> pure $ \case
    StepGiven ended -> within "the worker to write the step that it was given" ended
    _ -> pure ()
  Late -> do
    waits <- newEmptyMVar
    pure $ \case
      StepAwaited -> void (tryPutMVar waits ())
      BeforeWrite -> within "the thread of the steps to wait for the step in flight" (takeMVar waits)
      _ -> pure ()
  Held -> do
    written <- newEmptyMVar
    waits <- newEmptyMVar
    pure $ \case
      StepGiven _ -> within "the worker to write the file of the step that it was given" (takeMVar written)
      AfterWrite -> void (tryPutMVar written ()) >> within "the thread of the steps to wait for the step in flight" (takeMVar waits)
      StepAwaited -> void (tryPutMVar waits ())
      _ -> pure ()

-- | The small settings, with a policy of the seen set that makes every
-- kind of merge in a few blocks: a fold writes runs of 2 keys at most,
-- 3 runs of a tier merge, a part holds 3 blocks of 4,104 bytes (4,096
-- and a first fingerprint of 8 bytes), and the base is flushed once the
-- other runs hold more bytes than it.
mergingSettings :: WalletSettings
mergingSettings = (smallSettings (addressKinds btcRegTest)) {seenPolicy = Policy {fanIn = 3, flushShare = 1, partBytes = 3 * 4104, foldKeys = 2}}

-- | Blocks 0 to 26, whose coinbase pays w0 at height 0, w1 at height 25,
-- and a stranger x1, x2... at each other height.
mergingChain :: [Made]
mergingChain = chainPaying (map payee [0 .. 26 :: Int])
  where
    payee 0 = "w0"
    payee 25 = "w1"
    payee height = "x" <> show height

-- | The node's best block as it moves while the follower reads
-- 'mergingChain', each a range: up to height 5, then 10, then 26. With
-- 'mergingSettings', the folds of 3 blocks at blocks 5, 8, 17, 20, 23
-- and 26, and of 6 at block 14 (more than 10 below 26), make merges of
-- one step, flushes of the base in 2 and 4 parts, and a merge of 2 parts
-- of the runs of tier 0, in the order of either schedule.
mergingRanges :: [Int]
mergingRanges = [5, 10, 26]

-- | Reads the blocks of a chain above the follower's newest one in one
-- range, up to the node's best block at a height ('readsTo').
readsUpTo :: Context -> [Made] -> Int -> IO ()
readsUpTo context chain best = do
  follower <- currentState context
  readsTo context best [one.checked | one <- take (best - newestHeight follower.wallet) (drop (newestHeight follower.wallet + 1) chain)]

-- | Runs an action that waits, and fails when it waited 20 seconds, with
-- what it waited for.
within :: String -> IO a -> IO a
within what action = timeout 20000000 action >>= maybe (fail ("A spec waited 20 seconds for " <> what <> ".")) pure
