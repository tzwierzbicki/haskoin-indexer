{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Follow.Steps
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The steps of the follower of wallet mode: a block that comes, the
-- folds that it makes due, the commits of the merges of the seen set
-- ("Haskoin.Indexer.Wallet.Follow.SeenMerges" decides when), a block that
-- leaves, and the changes of the mempool; each writes what it must, in
-- the order of
-- "Haskoin.Indexer.Wallet.Index", and gives its state to the answers
-- before the next, by the contract of the readers there.
--
-- == The problem
--
-- A block and the mempool change the same answers: a block takes its
-- transactions out of the mempool, a transaction of the mempool may
-- spend an output of a block, and a use in either moves the window,
-- whose new keys must then be looked for in both. The answers must see
-- each step whole, and a stop between two writes must lose no id that
-- an answer showed.
--
-- == The design
--
-- One thread at a time runs the steps, on a t'Follower' that holds the
-- wallet index and the mempool ("Haskoin.Indexer.Wallet.Follow.Pool"):
-- the blocks of a range in the thread that the reading starts for them,
-- the other steps in the thread of the follower, which waits for the
-- reading ("Haskoin.Indexer.Wallet.Follow.SeenMerges"). Each step:
--
-- 1. changes the mempool first, when a block comes: its transactions
--    leave the layer before the block's passes, so that a spender of a
--    new wallet transaction is never looked for in the mempool among the
--    block's own;
-- 2. runs the steps of the wallet index, whose pass over the mempool
--    ('Haskoin.Indexer.Wallet.Index.Hooks') gives the uses that the
--    layer counts at the keys that enter the window, and notes them;
-- 3. adds to the recent ids every transaction of the layer that the
--    step made a record: those that came, those at the keys that
--    entered, and those that spend an output of a new wallet
--    transaction, of a block or of the mempool;
-- 4. writes to the left ids the transactions that left the mempool with
--    no block, and that an answer may have shown;
-- 5. gives the readers the new state.
--
-- == The state is what the readers were given
--
-- The follower keeps no state of its own: its state is the value that
-- it gave the readers last ('currentState'), and a step that ends gives
-- its state before it returns. So a step that fails half way leaves the
-- follower where the answers are: never on an older value whose files a
-- later commit replaced, nor on one that lacks ids that an answer
-- showed. The follower reads the files of that value's wallet: they stay
-- open until it gives a newer one, and only it gives.
--
-- The node is asked through t'Lookups', which a test gives.
module Haskoin.Indexer.Wallet.Follow.Steps
  ( -- * The follower
    Follower (..),
    newFollower,
    holdsBlock,
    bestOf,

    -- * What the steps need
    Context (..),
    Lookups (..),
    Gate (..),

    -- * Blocks
    BlockSorts (..),
    blockSorts,
    connectStep,
    connectStepWith,
    foldStep,
    disconnectStep,
    lineHash,

    -- * The merges of the seen set
    mergeStep,
    planStep,
    commitStep,

    -- * The mempool
    takeEntries,
    leaveStep,
    replaceStep,
    mendStep,
    carryStep,
    firstSyncStep,
    sweepStep,

    -- * The state
    currentState,
    give,
  )
where

import Control.DeepSeq (NFData (..), rwhnf)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Bytewise (decode, encode)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Word (Word64)
import Haskoin.Block.Common (BlockHash, BlockHeader (..), BlockHeight, headerHash)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds)
import Haskoin.Indexer.Layers.Mempool (Coin, Mempool, hasTx, memberIds, mempoolNetwork, mempoolSize)
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Scan.Record (BlockScan (..))
import Haskoin.Indexer.Wallet.Follow.Course (Stage (..))
import Haskoin.Indexer.Wallet.Follow.Pool hiding (Joined (..))
import Haskoin.Indexer.Wallet.Follow.Pool qualified as Pool (Joined (..))
import Haskoin.Indexer.Wallet.Follow.TipTxids (BlockTxids, TipTxids, blockTxids, emptyTipTxids, holdsTxid, keepBlocks, withBlockTxids)
import Haskoin.Indexer.Wallet.Index
import Haskoin.Indexer.Wallet.KeyTable (bytesWords, firstRank)
import Haskoin.Indexer.Wallet.Record (Record (..), RecordKind (..))
import Haskoin.Indexer.Wallet.Rest.Block (CheckedBlock (..), txBytes, txIds)
import Haskoin.Indexer.Wallet.Rest.Lent (Lent, copied, lend, look)
import Haskoin.Indexer.Wallet.Store (PlannedStep, WrittenStep, entryAt, lookupFundings, storeHeight, storeLastEntry, storeWalletIds)
import Haskoin.Indexer.Wallet.Tip (TipBlock (..))
import Haskoin.Indexer.Wallet.Tip.KeySets (KeySets, sortedKeySets)
import Haskoin.Indexer.Wallet.View (walletSwitch)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (KnownChain, Net, Network)
import Haskoin.Transaction.Common (OutPoint, Tx, TxHash, decodeTx)

-- | The state of the follower, which only the thread of its steps
-- changes, and which it gives the readers: what the answers read at one
-- moment.
data Follower (n :: Net) = Follower
  { wallet :: !(Wallet n),
    pool :: !(Pool n),
    tipTxids :: !TipTxids,
    -- | the height of the node's best block, when it was last read
    nodeHeight :: !(Maybe Int),
    stage :: !Stage,
    -- | The ids of the node's mempool, as the node last listed them while
    -- it was behind the index; empty otherwise. The answers leave them
    -- out, never refuse them, as the ids of the layer then
    -- ("Haskoin.Indexer.Wallet.Follow.Web"): a transaction that comes
    -- while the node is behind may never reach the layer.
    heldIds :: !(Set TxHash),
    -- | The height of the block that switched the chain of the wallet to
    -- one-minute blocks, if it has, on Bitcoin Cash from May 2027: what
    -- the subsidy of a block answer and the age limit of @\/health@
    -- follow from ("Haskoin.Indexer.FasterBlocks"). The steps that change
    -- the chain find it ('connectStepWith', 'disconnectStep'), so that no
    -- question searches it; every other step keeps it.
    switched :: !(Maybe BlockHeight)
  }

-- | The follower of a wallet just opened, with an empty mempool, and
-- where the chain of its store switched to one-minute blocks, searched
-- once ('walletSwitch'); or why a line of its blocks does not read.
newFollower :: Network n -> Wallet n -> IO (Either String (Follower n))
newFollower network wallet = fmap follower <$> walletSwitch network wallet Nothing (newestHeight wallet) Nothing
  where
    follower switched = Follower {wallet, pool = emptyPool network, tipTxids = emptyTipTxids, nodeHeight = Nothing, stage = Syncing, heldIds = Set.empty, switched}

-- | The network of a follower: the one of its mempool layer.
networkOf :: Follower n -> Network n
networkOf follower = mempoolNetwork follower.pool.layer

-- | Whether the chain of a follower holds the block of a hash, as far as
-- it knows without a read: a block of the tip layer, or the last folded
-- block. An older folded block is told absent, which costs the follower
-- of the node a look at the node's chain, never a block missed.
--
-- While the node is behind, no block is held. Such a node catches up
-- through blocks that the index holds already, and the follower of the
-- node names only the blocks that are not held: the follower would wait
-- for the first block above the index's newest, and say meanwhile that
-- the node is behind.
holdsBlock :: Follower n -> BlockHash -> Bool
holdsBlock follower hash = case follower.stage of
  NodeBehind _ _ -> False
  _ -> any (\block -> block.hash == hash) (walletTip follower.wallet) || Just hash == lastFolded
  where
    lastFolded = headerHash . (\entry -> entry.header) <$> storeLastEntry (walletStore follower.wallet)

-- | The newest block of a follower, or a hash of zeros before the first.
bestOf :: Follower n -> BlockHash
bestOf follower = fromMaybe zeroHash (newestHash follower.wallet)
  where
    zeroHash = either error id (decode (BS.replicate 32 0))

-- | How the steps ask the node: a test gives its own.
data Lookups = Lookups
  { -- | the outputs that these outpoints name, where the node has them
    -- now: in its chain, or in a transaction of its mempool; those found
    -- ('Haskoin.Indexer.Node.Rest.spentCoins')
    coins :: [OutPoint] -> IO (Either String (Map OutPoint Coin)),
    -- | which of these transactions the node's mempool holds now, with
    -- its bytes and the second it came (@getmempoolentry@)
    stillHeld :: [TxHash] -> IO (Either String (Map TxHash (ByteString, Word64)))
  }

-- | What the steps need besides the follower.
data Context (n :: Net) = Context
  { -- | the readers, whose value is the state of the follower
    readers :: !(Readers n (Follower n)),
    -- | the action at each point of a write, which a test stops at
    point :: Point -> IO (),
    -- | the blocks of the tip layer read again, from the node
    source :: BlockSource,
    lookups :: !Lookups,
    logLine :: String -> IO (),
    -- | the action at each t'Gate' of the merges of the seen set beside
    -- the steps, which a test holds them at; nothing in the program
    gate :: Gate -> IO (),
    -- | whether a step of a merge of the seen set was refused since the
    -- last fold: no step starts again before the next fold, and the
    -- refusal is logged once ("Haskoin.Indexer.Wallet.Follow.SeenMerges")
    mergeRefused :: !(IORef Bool)
  }

-- | The places where a test may hold the merges of the seen set that run
-- beside the steps ("Haskoin.Indexer.Wallet.Follow.SeenMerges"), so that
-- a spec runs them in a fixed order: the order of the threads is not
-- fixed otherwise. The program holds none.
data Gate
  = -- | The thread of the steps gave a step to the worker. The action
    -- waits until the worker has put its result: a test that runs it
    -- makes the thread of the steps take every step at once.
    StepGiven (IO ())
  | -- | the thread of the steps is about to wait for the result of the
    -- step in flight
    StepAwaited
  | -- | The thread of the steps committed a fold while a step is in
    -- flight. The action waits until the worker has put its result: a
    -- test that runs it makes each step in flight see one fold.
    FoldBeside (IO ())
  | -- | the worker is about to write the file of a step: a stop there
    -- leaves no file
    BeforeWrite
  | -- | the worker ended the write of a step, and has not put its result
    -- yet: after a write that succeeded, the file is whole, and a stop
    -- there leaves it
    AfterWrite

-- | The state of the follower: what it gave the readers last. See the
-- head of the module.
currentState :: Context n -> IO (Follower n)
currentState context = peekReaders context.readers

-- | Gives the readers a new state of the follower, which is then its
-- state. After an undo of a folded block, waits until no reader holds a
-- state from before it.
give :: Context n -> Follower n -> IO ()
give context = giveReaders context.readers

-- | The hooks of a step of a wallet, given the layer that it sees: the
-- uses that the layer counts at the keys that enter the window, which are
-- noted.
stepHooks :: Context n -> Wallet n -> Mempool n -> (AddressKey -> IO ()) -> Hooks
stepHooks context wallet layer note = Hooks {point = context.point, mempoolUses = \window keys _ -> mapM_ note keys >> pure (usesAtKeys (kindsOf wallet) window layer keys)}

-- | The kinds of address of a wallet's network.
kindsOf :: Wallet n -> AddressKinds
kindsOf wallet = (walletSettingsOf wallet).kinds

-- | Runs a step of a wallet with the hooks of a layer: its result, and
-- the keys that entered the window during it.
withEntered ::
  Context n ->
  Wallet n ->
  Mempool n ->
  (Hooks -> IO (Either String a)) ->
  IO (Either String (a, [AddressKey]))
withEntered context wallet layer step = do
  entered <- newIORef []
  result <- step (stepHooks context wallet layer (\key -> modifyIORef' entered (key :)))
  keys <- readIORef entered
  pure ((,keys) <$> result)

-- | The ids of the wallet transactions of the tip layer of a wallet.
tipWalletIds :: Wallet n -> Set TxHash
tipWalletIds wallet = Set.fromList [record.txid | block <- walletTip wallet, record <- block.records, record.kind == WalletTx]

-- | Whether a transaction outside the mempool is a wallet transaction: in
-- the tip layer, or in the store by the first 12 bytes of its id, as
-- the passes of a block ask ("Haskoin.Indexer.Wallet.Tip").
outsideWalletTx :: Wallet n -> TxHash -> Bool
outsideWalletTx wallet = \txid -> Set.member txid tip || inStore txid
  where
    tip = tipWalletIds wallet
    inStore txid = let (a, b, c) = bytesWords (encode txid) 0 in firstRank (storeWalletIds (walletStore wallet)) a b c >= 0

-- | Step 3 of the head of the module: the transactions of the layer that
-- the step made records go to the recent ids, given the keys that
-- entered, the wallet transactions of the tip layer before the step, and
-- the transactions that joined the layer.
noteRecords :: (KnownChain n) => Context n -> [AddressKey] -> Set TxHash -> [TxHash] -> Follower n -> IO (Follower n)
noteRecords context entered tipBefore joined follower
  | mempoolSize layer == 0 = pure follower
  | otherwise = do
      let records = recordIds (kindsOf follower.wallet) (walletWindow follower.wallet) (outsideWalletTx follower.wallet) layer
          first = records (joined <> membersAtKeys layer entered)
          newWallet = Set.toList first <> Set.toList (Set.difference (tipWalletIds follower.wallet) tipBefore)
          spenders = records (spendersOf layer newWallet)
      wallet <- noteRecent (quiet context) (Set.union first spenders) follower.wallet
      pure follower {wallet}
  where
    layer = follower.pool.layer

-- | Step 4 of the head of the module.
noteExits :: Context n -> [TxHash] -> Follower n -> IO (Follower n)
noteExits context exits follower
  | null exits = pure follower
  | otherwise = (\wallet -> follower {wallet}) <$> noteLeft (quiet context) (Set.fromList exits) follower.wallet

-- | Hooks with no pass over the mempool, for the writes alone.
quiet :: Context n -> Hooks
quiet context = Hooks {point = context.point, mempoolUses = \_ _ _ -> pure []}

-- | What the step of a block needs that depends on the block alone, and
-- on nothing that the steps change: the sorted ids of its transactions,
-- and its sorted key sets. During a first sync the thread of the steps
-- is the limit, and the threads that read the blocks have time to spare:
-- the follower makes these in the reader thread of the block
-- ('Haskoin.Indexer.Wallet.Rest.Range.readRange'), and the step only
-- inserts them. The step uses the same bytes as when it sorts them
-- itself ('connectStep'). The key sets are written to the drive by the
-- step, which keeps the rule of its failures
-- ("Haskoin.Indexer.Wallet.Tip.KeySets").
data BlockSorts = BlockSorts
  { txids :: !BlockTxids,
    keySets :: !KeySets
  }

-- | Every field is strict and of strict bytes: a value in weak head
-- normal form is whole, so that the reader thread does all the work.
instance NFData BlockSorts where
  rnf = rwhnf

-- | The sorted ids and key sets of a block: pure, for any thread.
blockSorts :: CheckedBlock -> BlockSorts
blockSorts block = BlockSorts {txids = blockTxids block.scan.txs, keySets = sortedKeySets block}

-- | A block that follows the newest one: its transactions leave the
-- mempool, it joins the tip layer, the records that it makes in the
-- mempool are noted, and the state is given. The folds that it makes
-- due are the caller's ('foldStep'). It sorts the ids and the key sets
-- of the block itself: 'connectStepWith' takes them sorted.
connectStep :: (KnownNetwork n) => Context n -> Follower n -> CheckedBlock -> IO (Either String (Follower n))
connectStep context follower block = connectStepWith context follower (lend block) (blockSorts block)

-- | 'connectStep' with the sorted ids and key sets of the block, made
-- in another thread: see t'BlockSorts'. The block is lent: the follower
-- keeps nothing that reads it later. The mempool holds nothing during a
-- first sync; when it does, its transactions are looked for in a copy of
-- the block, as the layer that they leave is evaluated when it is asked.
connectStepWith ::
  (KnownNetwork n) =>
  Context n ->
  Follower n ->
  Lent ->
  BlockSorts ->
  IO (Either String (Follower n))
connectStepWith context follower lent sorts = runExceptT $ do
  (hash, timestamp) <- lift (look lent (\block -> (block.hash, block.header.timestamp)))
  (pool, exits) <-
    if mempoolSize follower.pool.layer == 0 && Map.null follower.pool.pending
      then pure (follower.pool, [])
      else (\block -> afterConfirm (blockTxs block) follower.pool) <$> lift (copied lent)
  -- Before the block joins: a read that fails then changes nothing
  switched <- ExceptT (walletSwitch (networkOf follower) follower.wallet follower.switched (newestHeight follower.wallet) (Just timestamp))
  (wallet, entered) <- ExceptT (withEntered context follower.wallet pool.layer (\hooks -> connectBlockWith hooks context.source follower.wallet lent sorts.keySets))
  let moved = follower {wallet, pool, tipTxids = withBlockTxids hash sorts.txids follower.tipTxids, nodeHeight = max (Just (newestHeight wallet)) follower.nodeHeight, switched}
  noted <- lift (noteRecords context entered (tipWalletIds follower.wallet) [] moved >>= noteExits context exits)
  lift (give context noted)
  pure noted

-- | The transactions of a block, decoded.
blockTxs :: (KnownNetwork n) => CheckedBlock -> [(TxHash, Tx n)]
blockTxs block = [(txid, tx) | (at, txid) <- zip [0 ..] (txIds block), Right tx <- [decodeTx (txBytes block at)]]

-- | The fold that is due, given the height of the node's best block for
-- the read that runs, which makes it larger while the index is far
-- behind it ('Haskoin.Indexer.Wallet.Index.foldDue'): given before its
-- ids leave the recent ids, and again after. The caller says when a fold
-- is due, and runs the merges of the seen set that it makes due
-- ("Haskoin.Indexer.Wallet.Follow.SeenMerges"). A fold that is refused
-- committed nothing: the state given before it stays the follower's.
foldStep :: Context n -> Int -> Follower n -> IO (Either String (Follower n))
foldStep context best follower = runExceptT $ do
  (folded, ids) <- ExceptT (foldTip hooks best follower.wallet)
  let after = follower {wallet = folded, tipTxids = keepBlocks (tipHashes folded) follower.tipTxids}
  lift (give context after)
  forgotten <- lift (forgetFolded hooks ids after.wallet)
  let done = after {wallet = forgotten}
  lift (give context done)
  pure done
  where
    hooks = quiet context

-- | The next step of a merge of the seen set that is due, written and
-- committed in the thread of the steps, and its state given: why it was
-- refused, if it was, and then it committed nothing.
mergeStep :: Context n -> Follower n -> IO (Maybe String)
mergeStep context follower =
  mergeSeenStep (quiet context) follower.wallet >>= \case
    Left why -> pure (Just why)
    Right Nothing -> pure Nothing
    Right (Just wallet) -> Nothing <$ give context follower {wallet}

-- | The next step of a merge of the seen set that is due, if any,
-- planned on the wallet of the follower, and the state whose wallet
-- holds the names of the step given ('Haskoin.Indexer.Wallet.Index.planMergeStep'):
-- the caller hands the step to another thread only after, so that the
-- state of the follower is always the one that it gave, and the folds
-- after the plan take later names.
planStep :: Context n -> Follower n -> IO (Maybe PlannedStep)
planStep context follower = case planMergeStep follower.wallet of
  Nothing -> pure Nothing
  Just (planned, wallet) -> Just planned <$ give context follower {wallet}

-- | A step of a merge of the seen set that the worker wrote beside the
-- steps, committed on the wallet of the follower, with the folds since
-- its plan, never on the one that it was planned on, and its state
-- given. Throws, and commits nothing, when more than folds came since
-- the step was planned, or its file is not whole: a defect
-- ('Haskoin.Indexer.Wallet.Index.commitWrittenStep').
commitStep :: Context n -> Follower n -> WrittenStep -> IO ()
commitStep context follower written = commitWrittenStep (quiet context) follower.wallet written >>= \wallet -> give context follower {wallet}

-- | The hashes of the blocks of the tip layer.
tipHashes :: Wallet n -> Set BlockHash
tipHashes wallet = Set.fromList [block.hash | block <- walletTip wallet]

-- | The newest block leaves: from the tip layer, or from the store by its
-- journal, and the state is given, before any other undo or fold.
disconnectStep :: Context n -> Follower n -> IO (Either String (Follower n))
disconnectStep context follower = runExceptT $ do
  -- Before the block leaves, as in 'connectStepWith'
  switched <- ExceptT (walletSwitch (networkOf follower) follower.wallet follower.switched (newestHeight follower.wallet - 1) Nothing)
  wallet <- ExceptT (disconnectBlock (quiet context) follower.wallet)
  let after = follower {wallet, tipTxids = keepBlocks (tipHashes wallet) follower.tipTxids, switched}
  lift (give context after)
  pure after

-- | The hash of the block of the index's line at a height: of the tip
-- layer, or of @blocks.dat@ for a folded one. 'Nothing' above the newest.
lineHash :: Wallet n -> Int -> IO (Either String (Maybe BlockHash))
lineHash wallet height
  | height > newestHeight wallet || height < 0 = pure (Right Nothing)
  | height > storeHeight (walletStore wallet) = pure (Right (lookup height [(block.height, block.hash) | block <- walletTip wallet]))
  | otherwise = fmap (Just . headerHash . (\entry -> entry.header)) <$> entryAt (walletStore wallet) height

-- | Transactions that came, by id, as the node gave them, with the
-- pending entries tried again: those whose outputs are all found join
-- the layer; of the others, those that the node still holds wait as
-- pending entries, with the transactions of the layer that spend theirs,
-- and those that it no longer holds are dropped. The uses of those that
-- joined move the window, whose new keys are looked for; then steps 3 to
-- 5 of the head of the module. Says why the window could not move, if it
-- could not: those that joined then wait as pending entries, to be tried
-- again with the next change.
takeEntries ::
  (KnownNetwork n) =>
  Context n ->
  Follower n ->
  Map TxHash (ByteString, Word64) ->
  IO (Follower n, Maybe String)
takeEntries context follower entries = do
  (settled, why) <- settle context follower entries
  give context settled
  pure (settled, why)

-- | 'takeEntries' without the give.
settle ::
  (KnownNetwork n) =>
  Context n ->
  Follower n ->
  Map TxHash (ByteString, Word64) ->
  IO (Follower n, Maybe String)
settle context follower entries = do
  let start = follower.pool {pending = Map.empty}
      batch = Map.union (Map.mapMaybe cameOf entries) follower.pool.pending
  found <- either (const Map.empty) id <$> context.lookups.coins (wanted start batch)
  let joined = joinCame start batch found
  held <- if Map.null joined.lacking then pure (Right Map.empty) else context.lookups.stillHeld (Map.keys joined.lacking)
  let waiting = either (const joined.lacking) (\now -> Map.restrictKeys joined.lacking (Map.keysSet now)) held
      dropped = either (const []) (\now -> Map.keys (Map.withoutKeys joined.lacking (Map.keysSet now))) held
      (pool, moved) = pendAll waiting joined.pool
      came = filter (`notElem` moved) joined.joined
      uses = usesOf (kindsOf follower.wallet) (walletWindow follower.wallet) pool.layer came
      before = follower {pool}
  moving <-
    if null uses
      then pure (Right (follower.wallet, []))
      else withEntered context follower.wallet pool.layer (\hooks -> useKeys hooks context.source follower.wallet uses)
  case moving of
    Left why -> do
      -- The uses are not lost: what joined waits, and is tried again
      let (pool', _) = pendAll (Map.restrictKeys batch (Set.fromList came)) (fst (leaveTxs came pool))
      done <- noteExits context dropped before {pool = pool'}
      pure (done, Just why)
    Right (wallet, entered) -> do
      done <- noteRecords context entered (tipWalletIds follower.wallet) came before {wallet} >>= noteExits context dropped
      pure (done, Nothing)

-- | Transactions that left the node's mempool with no block: out of the
-- layer and the pending entries, their ids to the left ids when an answer
-- may have shown them; then given.
leaveStep :: (KnownNetwork n) => Context n -> Follower n -> [TxHash] -> IO (Follower n)
leaveStep context follower txids = do
  done <- leaving context follower txids
  give context done
  pure done

-- | 'leaveStep' without the give.
leaving :: (KnownNetwork n) => Context n -> Follower n -> [TxHash] -> IO (Follower n)
leaving context follower txids = do
  let (pool, held) = leaveTxs txids follower.pool
  noteExits context held follower {pool}

-- | A whole list of the node's mempool, read at a connection to it or
-- after a lost message, replaces the mempool: what is not in it left,
-- and what it holds comes ('takeEntries'). Then every recent id that is
-- now neither recorded, nor in the layer, nor a pending entry, left while
-- the follower did not hear the node: to the left ids. Then given:
-- every id that leaves the answers is in the left ids before.
replaceStep ::
  (KnownNetwork n) =>
  Context n ->
  Follower n ->
  Map TxHash (ByteString, Word64) ->
  IO (Follower n, Maybe String)
replaceStep context follower entries = do
  let before = follower.pool
      gone = [txid | txid <- Map.keys before.pending <> memberIds before.layer, Map.notMember txid entries]
      emptied = follower {pool = (emptyPool (mempoolNetwork before.layer)) {pending = Map.restrictKeys before.pending (Map.keysSet entries)}}
  (taken, why) <- settle context emptied entries
  done <- noteExits context gone taken >>= unheard context
  give context done
  pure (done, why)

-- | The node was behind the index, and is no longer: the transactions
-- of the layer and the pending entries that the node's mempool no longer
-- holds leave; then given. The node caught up through blocks that the
-- index holds already, which no step follows, so the transactions of its
-- mempool that those blocks confirm would stay in the layer, counted
-- twice. Those that a block of the tip layer holds stay in the answers,
-- and are not left ids. Asks the node about each transaction of the
-- layer: a cost that comes only after the node was behind.
sweepStep :: (KnownNetwork n) => Context n -> Follower n -> IO (Either String (Follower n))
sweepStep context follower
  | null ids = pure (Right follower)
  | otherwise =
      context.lookups.stillHeld ids >>= traverse (\held -> sweep [txid | txid <- ids, Map.notMember txid held])
  where
    ids = Map.keys follower.pool.pending <> memberIds follower.pool.layer
    sweep gone = do
      let (pool, _) = leaveTxs gone follower.pool
      done <- noteExits context (filter (not . holdsTxid follower.tipTxids) gone) follower {pool}
      give context done
      pure done

-- | A comparison with the node's list found transactions gone and others
-- missing: the first leave, the second come. Then, as after a whole
-- list, every recent id that nothing holds any more goes to the left
-- ids; then given. A node of Bitcoin Cash Node is compared at each
-- connection, where Bitcoin Core gives a whole list: the comparison at a
-- start is the one step that names what left while the follower was
-- stopped.
mendStep ::
  (KnownNetwork n) =>
  Context n ->
  Follower n ->
  [TxHash] ->
  Map TxHash (ByteString, Word64) ->
  IO (Follower n, Maybe String)
mendStep context follower gone entries = do
  left <- leaving context follower gone
  (taken, why) <- settle context left entries
  done <- unheard context taken
  give context done
  pure (done, why)

-- | The end of the ids that a new first sync carried: they join the
-- recent ids ('Haskoin.Indexer.Wallet.Index.endCarry'), and those that
-- are neither recorded, nor in the layer, nor pending entries, go to the
-- left ids; then given. The caller runs it once the sync has read the
-- chain again past their height, from a node that holds every block
-- that it knows, with the mempool of the node in the layer.
carryStep :: Context n -> Follower n -> IO (Follower n)
carryStep context follower = do
  wallet <- endCarry (quiet context) follower.wallet
  done <- unheard context follower {wallet}
  give context done
  pure done

-- | The end of the first sync of the index
-- ('Haskoin.Indexer.Wallet.Index.endFirstSync'), then given: the
-- answers take questions about addresses and transactions from then on.
-- The caller runs it once the sync has read the node's whole chain, as
-- 'carryStep'.
firstSyncStep :: Context n -> Follower n -> IO (Follower n)
firstSyncStep context follower = do
  wallet <- endFirstSync (quiet context) follower.wallet
  let done = follower {wallet}
  give context done
  pure done

-- | The recent ids that are neither recorded, nor in the layer, nor
-- pending entries, to the left ids.
unheard :: Context n -> Follower n -> IO (Follower n)
unheard context follower = do
  let wallet = follower.wallet
      candidates = [txid | txid <- Set.toList (walletRecent wallet), not (hasTx follower.pool.layer txid), Map.notMember txid follower.pool.pending, Set.notMember txid tipRecorded]
      tipRecorded = Set.fromList [record.txid | block <- walletTip wallet, record <- block.records]
  stored <- lookupFundings (walletStore wallet) candidates
  noteExits context [txid | txid <- candidates, Map.notMember txid stored] follower
