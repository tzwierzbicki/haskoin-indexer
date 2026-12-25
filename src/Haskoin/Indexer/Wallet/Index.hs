{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Index
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The wallet index of one generation: its watched window, its tip layer
-- and its store, and the steps of the algorithm of wallet mode that
-- change them as blocks come and go. The follower of wallet mode calls
-- these, one thread at a time, and gives the t'Wallet' that each step
-- gives to the answers ("Haskoin.Indexer.Wallet.View"), by the contract
-- of the readers below.
--
-- == The steps
--
-- * 'connectBlock': a block that follows the newest one
--   (@docs\/design\/wallet\/wallet-index.md@, "The wallet index"). It joins the tip layer; its
--   transactions are read in passes until a pass keeps nothing new and
--   moves no @u@ ("Haskoin.Indexer.Wallet.Tip"); each pass that makes
--   addresses enter the window runs 'enterKeys' for all of them before
--   the next pass.
-- * 'enterKeys': the blocks of the tip layer from the earliest
--   whose key sets hold one of the keys to the newest are read again
--   through the caller's 'BlockSource', each in passes; then the store
--   gives a use for each key that joined and has a record, as a start
--   counts it; then the caller's pass over its mempool, in t'Hooks';
--   then the new keys that the seen set holds become unknown, refused
--   alone. The store holds the past of a key that joined, t'Entered'.
--   Uses that these find make more keys enter: one more round for them.
--   The effects of
--   the blocks read are computed after the last round: a key of a later
--   round may have been paid in a block before the earliest of this one
--   and spent after it, and its payment is kept only when that round
--   reads the block.
-- * 'foldTip': when the layer holds 'keep' + 'foldSize' blocks, or
--   'keep' + 'farFoldSize' while the index is far behind its node (below),
--   every block but the newest 'keep' goes to the store
--   ("Haskoin.Indexer.Wallet.Store"), committed by one rename.
-- * 'disconnectBlock': the newest block leaves: from the tip
--   layer, or, when the layer is empty, from the store by its journal.
-- * 'openWallet': a start, for the part of the index: the store,
--   the window from its files, the unknown addresses and the ids, and
--   the uses that the address records of the store hold.
--
-- == The order of the calls and of the writes
--
-- An id that @hw@ may hold must always be in a record, in the left ids
-- or in the recent ids, after a stop at any moment. So:
--
-- 1. 'connectBlock' writes the window, the unknown addresses and the
--    recent ids (with the id of each new record) before it returns: the
--    caller publishes the wallet only after it. 'enterKeys' writes the
--    ids of the records that its reads again add to blocks of the tip
--    layer, whoever calls it: after a stop the layer is empty until the
--    node gives its blocks again, which it never does for a block that
--    left the chain meanwhile. The window is on the drive before any
--    fold that holds a payment to a key that entered it, so a start
--    never finds such a key "seen". While a sync has not ended, the
--    recent ids stay in memory (below, "A sync that has not ended").
-- 2. 'foldTip' commits the store; the caller then publishes the wallet,
--    whose tip layer no longer holds the folded blocks and whose seen set
--    holds their keys, at one moment for every reader; only then
--    'forgetFolded' drops their ids from the recent ids and the left ids.
-- 3. The node may be pruned only up to the folded height, after
--    'foldTip', and the journal kept from the prune height that the node
--    gives back on: 'setPrunedBelow' after each prune. On a node that
--    keeps its blocks the journal keeps the folds of the newest 288
--    blocks ('journalKeep').
-- 4. 'disconnectBlock' writes the ids of the block's records to the left
--    ids before they leave the layer or the store, and drops them from
--    the recent ids after.
-- 5. The seen set holds the keys of a folded block from the commit of
--    its fold on; 'enterKeys' checks the keys that enter against the seen
--    set of the store that the caller gives, which is the committed one.
--
-- The merges of the seen set that a fold made due commit each step alone,
-- and may run between two blocks: 'mergeSeenStep' writes and commits one
-- in the thread of the caller, and 'mergeSeenSteps' all that are due. A
-- step may also be planned ('planMergeStep'), written in another thread
-- while the caller goes on and folds
-- ('Haskoin.Indexer.Wallet.Store.writeSeenStep'), and committed after on
-- the wallet of that moment by 'commitWrittenStep', which checks that
-- only folds came between: the follower of wallet mode does so while it
-- reads a range of blocks ("Haskoin.Indexer.Wallet.Follow.SeenMerges").
--
-- == Larger folds far behind the node
--
-- A fold has a fixed cost, whatever its size: its waits for the drive,
-- one for its files synced together and one for the rename of its
-- manifest ("Haskoin.Indexer.Wallet.Store", "A fold on the drive"), and
-- its files of ids, spenders, addresses and journal, written whole
-- again. A first sync of Bitcoin with folds of 144 blocks makes about
-- 6,800 folds.
-- So while the index is far behind its node, a fold is due when the layer
-- holds 'keep' + 'farFoldSize' blocks (100 + 432), not 'keep' +
-- 'foldSize' (100 + 144): 3 times fewer folds. The writes of a fold, their
-- order and its one commit do not depend on its size, nor does the
-- journal ('journalKeep').
--
-- The index is far behind when its newest block is more than 'farBehind'
-- blocks (4,032) below the node's best block, as the read that runs names
-- it: the caller gives that height to 'foldDue' and 'foldTip'. Not the
-- node's headers: a node that downloads the chain has its headers days
-- ahead of its blocks, and larger folds would keep more blocks on a pruned
-- node for no gain, since the download is then the limit. Below the
-- threshold, a catch-up makes at most 28 folds of 144 blocks (4,032 \/
-- 144): little to gain, and every ordinary start folds as before.
--
-- Why not larger: the layer holds up to 'keep' + 'farFoldSize' - 1
-- blocks, 531 in place of 243. Their key sets on the drive
-- ("Haskoin.Indexer.Wallet.Tip.KeySets") take up to 0.72 GB on Bitcoin,
-- and 2.4 GB with full blocks of 32 MB of Bitcoin Cash; the ids that the
-- follower keeps of their transactions, about 79 MB on Bitcoin; and a
-- pruned node keeps them, since the index prunes it only up to its
-- folded height. Folds of 1,008 blocks would save about 1,300 folds more
-- (6,800 \/ 3 - 6,800 \/ 7), for a layer twice as large again.
--
-- A fold takes every block but the newest 'keep'. A caller that folds
-- after each block finds the layer at 'keep' + the size that made the
-- fold due, so a fold takes that size, but at the switch: when the index
-- comes within the threshold, the layer may hold up to 531 blocks, and
-- the fold that is due at once takes up to 431 of them. It leaves 'keep'
-- blocks, as every fold does, and the next folds take 'foldSize' blocks.
-- Rejected: folds of 'foldSize' at the switch, one after the other while
-- one is due, which commit twice and leave up to 243 blocks.
--
-- == A step that is refused
--
-- A step that commits the store ('foldTip', 'disconnectBlock', each step
-- of a merge) is refused only before its commit (the refusals
-- of "Haskoin.Indexer.Wallet.Store"): the wallet that the caller holds
-- stays the current one, and it may run the step again. A store that does
-- not read back what it committed throws. 'mergeSeenSteps' gives the
-- wallet of its last commit with the reason why the next merge failed:
-- the merges before it in the same call committed.
--
-- == The mempool
--
-- The mempool is the caller's, which keeps the same order with three
-- more steps: 'useKeys' for the uses that transactions of the mempool
-- count, which writes the window, the unknown addresses and the ids of
-- the records that its reads again add before it returns, as
-- 'connectBlock' does; 'noteRecent' for the ids of the
-- transactions of the mempool that an answer may show, before it shows
-- them; and 'noteLeft' for those that left the mempool with no block, to
-- the left ids before they leave the recent ids.
--
-- == The ids that a new first sync carries
--
-- A new first sync starts a generation from the first block, with the
-- ids of the generation before as t'Carried' ids, apart from the recent
-- ids: until the sync has read the chain again, an id of a block that it
-- has not reached would look like one that left. 'endCarry' makes them
-- recent ids once the caller has seen the sync reach the folded height of
-- the generation before, on a node that holds every block that it
-- knows; the caller then names left those that nothing holds, as after a
-- start. A stop between the two writes of 'endCarry' finds the carried
-- ids among the recent ids again at the open: they are taken out of them
-- until the end comes again.
--
-- After a start, the tip layer is empty until the node gives its blocks
-- again, and a block of the layer that left the chain while the indexer
-- was stopped never comes back: the ids of its records stay among the
-- recent ids, and no record holds them. Only the caller can tell them,
-- once its tip layer has reached the node's chain and it holds the
-- node's mempool: it gives 'noteLeft' every recent id that no record of
-- the store or of the tip layer and no transaction of its mempool holds.
-- The follower of wallet mode does so with the first mempool step of
-- each start ("Haskoin.Indexer.Wallet.Follow.Steps"). Until then, the
-- wallet knows such an id as no transaction and no left one.
--
-- == A sync that has not ended
--
-- A first sync, and a new first sync, last until the follower has seen
-- the index reach the node's whole chain once ("Haskoin.Indexer.Wallet.Follow"):
-- until then an address whose blocks the index has not read looks never
-- used, and the answers refuse every question about addresses and
-- transactions ("Haskoin.Indexer.Wallet.Web.Refusals"). The mark of the
-- first sync is a file of the generation that the first start writes
-- ('firstSyncName'), and that of a new first sync its carried ids: both
-- are facts of the index, which a stop leaves for the next start
-- ('walletSync'). 'endFirstSync' deletes the mark of the first sync.
--
-- So no client learns an id from the index during a sync, and the recent
-- ids then need no place on the drive: a step changes them in memory
-- only (@withRecent@), and the end of the sync writes them all before
-- its mark goes. Written at each step, they cost two waits for the drive
-- for each block that holds a transaction of the wallet, in the one
-- thread that applies the blocks, thousands of times in the first sync
-- of a busy wallet. What the drive holds meanwhile:
--
-- * After a stop during a sync, @recent-ids@ is missing or old. The next
--   start reads the blocks above the store again, and their ids come
--   back. The id of a block that left the chain meanwhile does not, and
--   is never named left: no client can ask about it.
-- * An id that a client learnt before a new first sync is among its
--   carried ids or its left ids, which stay on the drive.
-- * The left ids are written at each step, as ever.
-- * No mark on the drive means that @recent-ids@ holds every id that a
--   client can have learnt. The opposite may fail: the deletion of the
--   mark is not synced, so a loss of power may bring the mark back once
--   clients have learnt ids. Those are in
--   the file, so a start reads it during a sync too, and no step of the
--   sync that then goes on takes them out of it.
--
-- == Readers
--
-- The answers read a wallet from many threads while the follower goes
-- on. A t'Wallet' is a value, but its store reads files that a fold
-- replaces, that an undo leaves to be written over, and that a merge of
-- the seen set deletes. The contract, as the whole index shares its
-- layers ("Haskoin.Indexer.Follow"):
--
-- * __What is shared.__ One t'Readers' holds what the answers read at
--   one moment: the caller's own value, of which a wallet is part (with
--   its mempool, say). 'newReaders' makes it with the first wallet; the
--   caller gives the function that finds the wallet in its value.
-- * __A reader__ runs in 'withReader': it gets the value given last,
--   and the store of its wallet, with the seen set of its commit
--   ('walletSeen'), answers as at that moment until the action ends,
--   whatever the follower does meanwhile. It holds the value for one
--   question: a reader that waits keeps old files open, and makes the
--   follower wait after an undo. So the action computes its whole
--   answer, to the bytes that the client gets, and the caller sends them
--   after it: a client that reads slowly then holds nothing. It keeps
--   nothing of the value after the action. 'peekReaders' gives the value
--   without holding it, for what reads no file of the store
--   (@\/health@).
-- * __The follower__ alone runs the steps, one at a time, and gives the
--   readers the value of each step's wallet with 'giveReaders' before the
--   next step that commits the store: 'foldTip', 'disconnectBlock',
--   'mergeSeenStep', 'mergeSeenSteps' and 'commitWrittenStep'. Other
--   steps commit nothing, and their wallets may
--   be given or not, but for 'planMergeStep': its wallet holds the names
--   of the step, and is given before the step goes to another thread, so
--   that the value of the follower is always one that was given. Only
--   the write of a step of a merge of the seen set may run in another
--   thread meanwhile ('Haskoin.Indexer.Wallet.Store.writeSeenStep'): it
--   commits nothing, and writes a file that no state names, under a name
--   that no other change takes. 'giveReaders' after an undo returns once no reader
--   holds a value from before it: the next fold writes over the lines
--   that those read.
-- * __When a wallet stops being readable.__ Once a newer one was given,
--   when the last reader that holds it is done. A wallet that was never
--   given stops being readable at the next commit: the follower must not
--   give it after that, nor read it.
-- * __At the end__, after the last reader and the follower:
--   'closeWallet' on the newest wallet closes the files of every wallet
--   of its store.
module Haskoin.Indexer.Wallet.Index
  ( -- * Settings
    WalletSettings (..),
    walletSettings,
    JournalKeep (..),

    -- * A wallet index
    Wallet,
    ChainSetting (..),
    openWallet,
    closeWallet,
    walletStore,
    walletWindow,
    walletTip,
    walletTipAt,
    walletUnknown,
    walletRecent,
    walletLeft,
    walletCarried,
    WalletSync (..),
    walletSync,
    walletSettingsOf,
    newestHeight,
    newestHash,

    -- * Readers
    Readers,
    newReaders,
    giveReaders,
    withReader,
    peekReaders,
    walletSeen,

    -- * The steps
    BlockSource,
    Point (..),
    Hooks (..),
    quietHooks,
    connectBlock,
    connectBlockWith,
    enterKeys,
    foldDue,
    foldTip,
    forgetFolded,
    disconnectBlock,
    setPrunedBelow,
    setJournalKeep,

    -- * The merges of the seen set
    mergeSeenStep,
    mergeSeenSteps,
    planMergeStep,
    commitWrittenStep,
    walletMergeDue,
    walletPile,

    -- * The steps of the mempool
    useKeys,
    noteRecent,
    noteLeft,
    endCarry,
    endFirstSync,
  )
where

import Control.Applicative ((<|>))
import Control.Concurrent (getNumCapabilities)
import Control.Concurrent.STM (TVar, atomically, newTVar, readTVar, readTVarIO, writeTVar)
import Control.Exception (bracket, onException)
import Control.Monad (foldM, forM, forM_, unless, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, throwE)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Bytewise (encode)
import Data.Foldable (toList)
import Data.IntMap.Strict qualified as IntMap
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isNothing)
import Data.Sequence (Seq (..))
import Data.Sequence qualified as Seq
import Data.Set (Set)
import Data.Set qualified as Set
import Haskoin.Block.Common (BlockHash, BlockHeader (..), headerHash)
import Haskoin.Indexer.Exceptions (closeEach)
import Haskoin.Indexer.Files.Address.Record (AddressData (..))
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds, addressKinds)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..))
import Haskoin.Indexer.Wallet.KeyTable (KeyTable, bytesWords, emptyTable, insertKeys, packKeys, unpackKeys)
import Haskoin.Indexer.Wallet.Record (Record (..), RecordKind (..))
import Haskoin.Indexer.Wallet.Rest.Block (CheckedBlock (..))
import Haskoin.Indexer.Wallet.Rest.Lent (Lent, copied, lend, look)
import Haskoin.Indexer.Wallet.Seen.Coder (Width)
import Haskoin.Indexer.Wallet.Seen.Snapshot (Snapshot, closeSnapshot, openSnapshot, seenAmong, seenAmongBytes)
import Haskoin.Indexer.Wallet.Seen.State (Policy, defaultPolicy)
import Haskoin.Indexer.Wallet.Store
import Haskoin.Indexer.Wallet.Store.Small
import Haskoin.Indexer.Wallet.Tip
import Haskoin.Indexer.Wallet.Tip.KeySets (KeySetRoom, KeySets, closeKeySetRoom, mappedKeySets, newKeySetRoom, sortedKeySets)
import Haskoin.Indexer.Wallet.Tip.Match (Match (..), blockMatch)
import Haskoin.Indexer.Wallet.Window
import Haskoin.Network.Data (KnownChain, Net, Network)
import Haskoin.Transaction.Common (TxHash)
import Sediment.Drive (removeIfThere)
import System.Directory (doesFileExist)
import System.FilePath ((</>))

-- | How deep the journal of the store reaches.
data JournalKeep
  = -- | down to the prune height of a pruned node ('setPrunedBelow')
    ToPruneHeight
  | -- | the folds of so many newest blocks: 288 on a node that keeps its
    -- blocks
    Newest !Int
  deriving (Eq, Show)

-- | The settings of a wallet index.
data WalletSettings (n :: Net) = WalletSettings
  { -- | the network of the index: its records hold transactions in the
    -- format of this network
    network :: !(Network n),
    window :: !WindowSettings,
    -- | the blocks that the tip layer keeps after a fold: 100
    keep :: !Int,
    -- | the blocks of a fold: 144
    foldSize :: !Int,
    -- | the blocks of a fold while the index is far behind its node: 432
    -- (the head of the module, "Larger folds far behind the node")
    farFoldSize :: !Int,
    -- | the index is far behind its node when its newest block is more
    -- than so many blocks below the node's best block: 4,032
    farBehind :: !Int,
    journalKeep :: !JournalKeep,
    -- | the kinds of address of the network, for the keys of outputs
    kinds :: !AddressKinds,
    -- | the cores that derive the first window of a chain
    cores :: !Int,
    -- | when the runs of the seen set merge, and how large a part is:
    -- 'defaultPolicy'; the specs set it small, to reach merges of several
    -- steps and flushes with a few blocks
    seenPolicy :: !Policy,
    -- | The most parts of a merge of the seen set that a step run in line
    -- writes at once ('mergeSeenStep'), each in a thread and with some 30
    -- MB of its own: 4, and no more than the cores that the program may
    -- use. The specs set 1, to know each step.
    partsAtOnce :: !Int,
    -- | The most runs of the seen set in the pile ('walletPile') with
    -- which the follower of wallet mode goes on while a step of a merge
    -- is written beside it: 32. Over it, the follower runs the steps that
    -- are due in line ("Haskoin.Indexer.Wallet.Follow.SeenMerges"). A
    -- check of a key reads at most one block of 4 kB in each run.
    pileBound :: !Int
  }

-- | The settings of wallet mode, for a network and its kinds of address.
walletSettings :: Network n -> WalletSettings n
walletSettings network = WalletSettings {network, window = windowSettings, keep = 100, foldSize = 144, farFoldSize = 432, farBehind = 4032, journalKeep = ToPruneHeight, kinds = addressKinds network, cores = 4, seenPolicy = defaultPolicy, partsAtOnce = 4, pileBound = 32}

-- | A chain that the caller follows: its label, which names it in the
-- file @window@ (no space, no line break), its keys, and the script of
-- each index, which a key that matches is checked against
-- ("Haskoin.Indexer.Wallet.Window", "The whole script").
data ChainSetting = ChainSetting
  { label :: !ByteString,
    source :: KeySource,
    scripts :: ScriptSource
  }

-- | The wallet index: see the head of the module.
data Wallet (n :: Net) = Wallet
  { settings :: !(WalletSettings n),
    labels :: ![ByteString],
    store :: !Store,
    -- | the watched keys
    watched :: !Window,
    unknown :: !(Map AddressKey Unknown),
    -- | the blocks above the folded height, oldest first
    tip :: !(Seq TipBlock),
    -- | where the key sets of the next blocks of the tip layer go
    keySetRoom :: !KeySetRoom,
    -- | the first 12 bytes of the ids of the wallet transactions of the
    -- tip layer
    tipIds :: !KeyTable,
    prunedBelow :: !Int,
    recent :: !(Set TxHash),
    left :: !(Set TxHash),
    -- | the ids of the generation before, during a new first sync
    carried :: !(Maybe Carried),
    -- | whether the first sync of the index runs ('firstSyncName')
    firstSync :: !Bool
  }

-- | The store of a wallet.
walletStore :: Wallet n -> Store
walletStore wallet = wallet.store

-- | The window of a wallet.
walletWindow :: Wallet n -> Window
walletWindow wallet = wallet.watched

-- | The tip layer of a wallet, oldest block first.
walletTip :: Wallet n -> [TipBlock]
walletTip wallet = toList wallet.tip

-- | The block of the tip layer of a wallet at a height, if the layer
-- holds it. The blocks of the layer follow the last folded block one by
-- one, so the block is found by its rank, with no walk of the layer:
-- the search of the switch to one-minute blocks reads the times of 11
-- blocks for each block of a first sync of Bitcoin Cash
-- ('Haskoin.Indexer.Wallet.View.walletSwitch'), and the layer then holds
-- up to 531.
walletTipAt :: Wallet n -> Int -> Maybe TipBlock
walletTipAt wallet height = Seq.lookup (height - storeHeight wallet.store - 1) wallet.tip

-- | The unknown addresses of a wallet.
walletUnknown :: Wallet n -> Map AddressKey Unknown
walletUnknown wallet = wallet.unknown

-- | The recent ids and the left ids of a wallet.
walletRecent, walletLeft :: Wallet n -> Set TxHash
walletRecent wallet = wallet.recent
walletLeft wallet = wallet.left

-- | The ids that a new first sync carries, until 'endCarry'.
walletCarried :: Wallet n -> Maybe Carried
walletCarried wallet = wallet.carried

-- | A sync of the index that has not ended: see the head of the module.
data WalletSync
  = -- | the first sync, until 'endFirstSync'
    FirstSyncRuns
  | -- | a new first sync, until 'endCarry'
    NewSyncRuns
  deriving (Eq, Show)

-- | The sync of a wallet that has not ended, if one has not.
walletSync :: Wallet n -> Maybe WalletSync
walletSync wallet
  | wallet.firstSync = Just FirstSyncRuns
  | otherwise = NewSyncRuns <$ wallet.carried

-- | The settings of a wallet.
walletSettingsOf :: Wallet n -> WalletSettings n
walletSettingsOf wallet = wallet.settings

-- | The height of the newest block of a wallet: -1 before the first.
newestHeight :: Wallet n -> Int
newestHeight wallet = case wallet.tip of
  _ :|> newest -> newest.height
  Empty -> storeHeight wallet.store

-- | The hash of the newest block of a wallet, if it has one.
newestHash :: Wallet n -> Maybe BlockHash
newestHash wallet = case wallet.tip of
  _ :|> newest -> Just newest.hash
  Empty -> headerHash . (\line -> line.header) <$> storeLastEntry wallet.store

-- | The line of the newest block.
newestEntry :: Wallet n -> Maybe BlockEntry
newestEntry wallet = case wallet.tip of
  _ :|> newest -> Just newest.entry
  Empty -> storeLastEntry wallet.store

-- | A block of the main chain by its hash, read and checked, as
-- "Haskoin.Indexer.Wallet.Rest.Block" gives it: the reads again of
-- 'enterKeys'.
type BlockSource = BlockHash -> IO (Either String CheckedBlock)

-- | The points of the writes of a wallet, which a test stops at to play
-- a crash there: those of the store, and each small file written.
data Point
  = StoreAt !StorePoint
  | WroteFile !FilePath
  deriving (Eq, Show)

-- | What the caller adds to the steps: the action at each point of a
-- write, and its pass over the mempool in 'enterKeys': given the window
-- and the keys that entered it, new or joined, and whether the tip layer
-- recorded something for them, the watched keys that wallet transactions
-- of the mempool pay (its uses).
data Hooks = Hooks
  { point :: Point -> IO (),
    mempoolUses :: Window -> [AddressKey] -> Bool -> IO [AddressKey]
  }

-- | No action at the points, and no mempool.
quietHooks :: Hooks
quietHooks = Hooks {point = \_ -> pure (), mempoolUses = \_ _ _ -> pure []}

-- | Opens the wallet index of the folder of a generation, or makes a new
-- one there, for chains given in their order, with a seen set of a
-- width, whose merges follow the policy of the settings. The window of each chain is read from its files, or derived on
-- several cores for a new index; the uses that the address records of
-- the store hold move each @u@ as far as they reach, and the keys that
-- enter go through 'enterKeys': the new ones are checked against the
-- seen set, and those that joined count their records. The tip layer is
-- empty: the caller reads the blocks above 'storeHeight' with
-- 'connectBlock'.
--
-- Chains after those that the files name are those of accounts that a
-- later start adds: their first window is derived. Their keys that the
-- window watched already enter as those of a growth do ('addChains');
-- the new ones are checked against the seen set as the bytes of their
-- chain ('seenAmongBytes'), and those that it holds are refused, as
-- 'enterKeys' refuses them. The files are written again with them, the
-- window last, so that an open stopped before it adds them again.
--
-- Refused, with the reason: a store that does not open, files of the
-- window of other chains than the first of these, a store that holds
-- blocks without the file @window@, and files that do not read. A wallet
-- that is refused, or whose opening throws, holds no file open.
openWallet ::
  (KnownChain n) =>
  WalletSettings n ->
  Width ->
  FilePath ->
  [ChainSetting] ->
  Hooks ->
  IO (Either String (Wallet n))
openWallet settings width folder chains hooks =
  openStore settings.seenPolicy width folder >>= \case
    Left why -> pure (Left why)
    Right store -> do
      opened <- runExceptT (startWallet settings folder chains hooks store) `onException` closeStore store
      either (\_ -> closeStore store) (\_ -> pure ()) opened
      pure opened

-- | The steps of 'openWallet' after its store opened.
startWallet ::
  (KnownChain n) =>
  WalletSettings n ->
  FilePath ->
  [ChainSetting] ->
  Hooks ->
  Store ->
  ExceptT String IO (Wallet n)
startWallet settings folder chains hooks store = do
  lines' <- ExceptT (readWindow folder)
  (starts, added) <- case lines' of
    Just saved -> do
      let (known, more) = splitAt (length saved) chains
      unless (map (\line -> line.label) saved == map (\chain -> chain.label) known) $
        throwE "the chains of the wallet are not those of its files"
      starts <- forM (zip3 [0 ..] known saved) $ \(n, chain, line) -> do
        keys <- ExceptT (readKeys folder n line.end)
        pure ChainStart {source = chain.source, scripts = chain.scripts, used = line.used, keys}
      -- The chains of accounts that a later start adds, after the others:
      -- 'saveSmall' writes their keys
      added <- lift . forM more $ \chain -> do
        keys <- deriveKeys settings.cores chain.source 0 settings.window.lookahead
        pure ChainStart {source = chain.source, scripts = chain.scripts, used = -1, keys}
      pure (starts, added)
    -- A first window derived now would not be checked against the seen
    -- set: a key that a folded block paid would pass for whole
    Nothing | storeHeight store >= 0 -> throwE "the wallet store holds blocks, but its file window is missing"
    Nothing -> lift $ do
      starts <- forM (zip [0 ..] chains) $ \(n, chain) -> do
        keys <- deriveKeys settings.cores chain.source 0 settings.window.lookahead
        appendKeys folder n 0 keys
        hooks.point (WroteFile (keysName n))
        pure ChainStart {source = chain.source, scripts = chain.scripts, used = -1, keys}
      let first = newWindow settings.window starts
          shared = withShared first [key | n <- [0 .. chainCount first - 1], (_, key) <- chainKeys first n] Map.empty
      -- Before the window, as 'saveSmall' writes them
      unless (Map.null shared) $ writeUnknown folder shared >> hooks.point (WroteFile "unknown")
      writeWindowOf folder (map (\chain -> chain.label) chains) first
      hooks.point (WroteFile "window")
      pure (starts, [])
  let window = newWindow settings.window starts
      (widened, joining) = addChains window added
  unknown <- ExceptT (readUnknown folder)
  -- The keys of the added chains that a folded block paid, but those
  -- that the window watched already, whose past the store holds
  seen <- if null added then pure [] else ExceptT (bracket (openSnapshot (storeSeen store)) closeSnapshot (`seenAmongBytes` BS.concat [start.keys | start <- added]))
  saved <- ExceptT (readIds folder recentName)
  savedLeft <- ExceptT (readIds folder "left-ids")
  carried <- ExceptT (readCarried folder)
  firstSync <- lift (doesFileExist (folder </> firstSyncName))
  -- A stop between a fold and 'forgetFolded' left ids of the store there
  held <- Map.keysSet <$> lift (lookupFundings store (Set.toList (Set.union saved savedLeft)))
  let left = Set.difference savedLeft held
  lift . when (left /= savedLeft) $ writeIds folder "left-ids" left >> hooks.point (WroteFile "left-ids")
  addresses <- ExceptT (allAddresses store)
  keySetRoom <- lift (newKeySetRoom folder)
  -- A stop inside 'endCarry' left the carried ids among the recent ones
  let recent = Set.difference saved (maybe held (\c -> Set.union held c.ids) carried)
  wallet <- lift (withRecent hooks recent Wallet {settings, labels = map (\chain -> chain.label) chains, store, watched = window, unknown, tip = Empty, keySetRoom, tipIds = emptyTable, prunedBelow = -1, recent = saved, left, carried, firstSync})
  let grown = noteUses widened [address.key | address <- addresses]
      marked = wallet {watched = grown.window, unknown = seenWhenEntered [key | key <- seen, not (isWatched window key)] unknown}
      entering = Entered {new = [], joined = joining} <> grown.entered
      noSource _ = pure (Left "no block is read again at a start")
  entered <- if noneEntered entering then pure marked else ExceptT (enterKeys hooks noSource marked Nothing entering)
  lift (saveSmall hooks wallet entered)

-- | Writes the file @window@ of a window.
writeWindowOf :: FilePath -> [ByteString] -> Window -> IO ()
writeWindowOf folder labels window = writeWindow folder [ChainLine {label, used = chainUsed window n, end = chainEnd window n} | (n, label) <- zip [0 ..] labels]

-- | Closes the files of a wallet, those that older wallets of its store
-- read too: after the last reader.
closeWallet :: Wallet n -> IO ()
closeWallet wallet = closeEach [closeKeySetRoom wallet.keySetRoom, closeStore wallet.store]

-- | What the readers are given: the caller's value of one moment, of
-- which a wallet is part, and the function that finds the wallet in it.
-- See the readers in the head of the module. Not a value of a wallet
-- alone: the answers read the mempool, or the state of the follower, of
-- the same moment, and one variable holds them all.
data Readers (n :: Net) a = Readers
  { current :: !(TVar a),
    walletOf :: a -> Wallet n
  }

-- | What the readers are given first, with the function that finds the
-- wallet in it.
newReaders :: (a -> Wallet n) -> a -> IO (Readers n a)
newReaders walletOf value = atomically $ do
  showStore (walletOf value).store
  current <- newTVar value
  pure Readers {current, walletOf}

-- | Gives new readers a value, of the newest wallet that the follower
-- has. The files of older wallets close when their last readers are
-- done. After an undo, waits until no reader holds a wallet from before
-- it: at most as long as the longest question, as a reader computes its
-- whole answer and lets go before the answer is sent ('withReader'). No
-- limit of time is set: the next fold writes over the lines that such a
-- reader reads, so the follower cannot go on before it ends. An undo of
-- a folded block comes from a reorganisation deeper than the tip layer.
giveReaders :: Readers n a -> a -> IO ()
giveReaders readers value = do
  let store = (readers.walletOf value).store
  atomically (showStore store >> writeTVar readers.current value)
  retireOlder store

-- | Runs a reader on the value given last, whose wallet answers as at
-- that moment until the reader ends. The action computes the whole
-- answer, and the caller sends it after: see the readers in the head of
-- the module.
withReader :: Readers n a -> (a -> IO b) -> IO b
withReader readers = bracket acquire (\value -> letGoStore (readers.walletOf value).store)
  where
    acquire = atomically $ do
      value <- readTVar readers.current
      holdStore (readers.walletOf value).store
      pure value

-- | The value given last, not held: for what reads no file of its
-- wallet's store.
peekReaders :: Readers n a -> IO a
peekReaders readers = readTVarIO readers.current

-- | The seen set of the commit of a wallet's store: for an address that
-- the wallet does not watch, whether a folded block paid it. Readable as
-- long as the wallet is.
walletSeen :: Wallet n -> Snapshot
walletSeen wallet = storeSnapshot wallet.store

-- | How deep the journal of the next folds reaches, which the kind of the
-- node decides at each start: it may differ from the start before, when
-- the user changed the node's setting.
setJournalKeep :: JournalKeep -> Wallet n -> Wallet n
setJournalKeep journalKeep wallet = wallet {settings = wallet.settings {journalKeep}}

-- | Uses that transactions of the mempool count, at watched keys: @u@
-- moves, and the keys that enter the window go through 'enterKeys' (the
-- caller's pass over the mempool included), which writes the ids of the
-- records that it adds; then the window and the unknown addresses are
-- written, before the caller gives the wallet to the readers.
useKeys :: (KnownChain n) => Hooks -> BlockSource -> Wallet n -> [AddressKey] -> IO (Either String (Wallet n))
useKeys hooks source wallet keys = runExceptT $ do
  let grown = noteUses wallet.watched keys
      moved = wallet {watched = grown.window}
  after <- if noneEntered grown.entered then pure moved else ExceptT (enterKeys hooks source moved Nothing grown.entered)
  lift (saveSmall hooks wallet after)

-- | Ids that an answer may show from now on, of transactions of the
-- mempool, among the recent ids (@withRecent@), before the caller gives
-- the wallet to the readers.
noteRecent :: Hooks -> Set TxHash -> Wallet n -> IO (Wallet n)
noteRecent hooks ids wallet
  | ids `Set.isSubsetOf` wallet.recent = pure wallet
  | otherwise = withRecent hooks (Set.union wallet.recent ids) wallet

-- | The wallet with other recent ids, on the drive when it returns, but
-- while a sync has not ended: every step changes the recent ids here, so
-- that this is the one place that decides whether they are saved. See
-- "A sync that has not ended" in the head of the module.
withRecent :: Hooks -> Set TxHash -> Wallet n -> IO (Wallet n)
withRecent hooks recent wallet = changed <$ when (recent /= wallet.recent && isNothing (walletSync wallet)) (saveRecent hooks changed)
  where
    changed = wallet {recent}

-- | Writes the recent ids of a wallet, whatever its sync: for
-- 'withRecent', and for the end of a sync.
saveRecent :: Hooks -> Wallet n -> IO ()
saveRecent hooks wallet = writeIds (storeFolder wallet.store) recentName wallet.recent >> hooks.point (WroteFile recentName)

-- | The file of the recent ids.
recentName :: FilePath
recentName = "recent-ids"

-- | Ids that an answer may have shown (recent ids) and that nothing
-- holds any more: of transactions that left the mempool with no block,
-- and, after a start, of blocks of the tip layer that left the chain
-- while the indexer was stopped (see the head of the module). To the left
-- ids, then out of the recent ids, but those that a block of the tip
-- layer records.
noteLeft :: Hooks -> Set TxHash -> Wallet n -> IO (Wallet n)
noteLeft hooks ids wallet = do
  let gone = Set.intersection ids wallet.recent
      recorded = Set.fromList [record.txid | block <- toList wallet.tip, record <- block.records]
      left = Set.union wallet.left gone
  when (left /= wallet.left) $ writeIds (storeFolder wallet.store) "left-ids" left >> hooks.point (WroteFile "left-ids")
  withRecent hooks (Set.difference wallet.recent (Set.difference gone recorded)) wallet {left}

-- | The end of the carried ids of a new first sync (see the head of the
-- module): they join the recent ids, then their file goes. The caller
-- calls it once the sync has read the chain again past their height, on a
-- node that holds every block that it knows, and then names left the
-- recent ids that nothing holds.
endCarry :: Hooks -> Wallet n -> IO (Wallet n)
endCarry hooks wallet = case wallet.carried of
  Nothing -> pure wallet
  Just carried -> do
    let joined = wallet {recent = Set.union wallet.recent carried.ids}
    -- Always, also when no id was carried: the sync wrote none of its own
    saveRecent hooks joined
    removeIfThere (storeFolder wallet.store </> carriedName) >> hooks.point (WroteFile carriedName)
    pure joined {carried = Nothing}

-- | The end of the first sync of an index: the recent ids are written,
-- which the sync kept in memory, then its mark goes ('firstSyncName').
-- The caller calls it once the sync has read the node's whole chain,
-- as the end of a new first sync ('endCarry').
endFirstSync :: Hooks -> Wallet n -> IO (Wallet n)
endFirstSync hooks wallet
  | not wallet.firstSync = pure wallet
  | otherwise = do
      saveRecent hooks wallet
      removeIfThere (storeFolder wallet.store </> firstSyncName) >> hooks.point (WroteFile firstSyncName)
      pure wallet {firstSync = False}

-- | The prune height that the node gave back after a prune: the journal
-- of a pruned node keeps the folds of the blocks from there on.
setPrunedBelow :: Int -> Wallet n -> Wallet n
setPrunedBelow height wallet = wallet {prunedBelow = max wallet.prunedBelow height}

-- | Writes the window and the unknown addresses of a wallet when they
-- differ from those of the wallet before, with each key added to the
-- window that addresses with different scripts share made unknown: the
-- wallet as written. The unknown addresses first: a start that finds a
-- key in the window must find it unknown when it is, or it would take
-- the key's record for whole.
saveSmall :: Hooks -> Wallet n -> Wallet n -> IO (Wallet n)
saveSmall hooks before grown = do
  let ends w = [(chainUsed w n, chainEnd w n) | n <- [0 .. chainCount w - 1]]
      folder = storeFolder grown.store
      -- The first index that a chain adds: past its end before, or 0 for
      -- a chain that a start added
      from n = if n < chainCount before.watched then chainEnd before.watched n + 1 else 0
      -- The keys that each chain that grew or was added brought, packed:
      -- an added chain brings 100,000
      added = [(n, packKeys (map snd (chainKeysFrom grown.watched n (from n)))) | n <- [0 .. chainCount grown.watched - 1], chainEnd grown.watched n >= from n]
      after = grown {unknown = withShared grown.watched (concatMap (unpackKeys . snd) added) grown.unknown}
  when (before.unknown /= after.unknown) $ writeUnknown folder after.unknown >> hooks.point (WroteFile "unknown")
  forM_ added $ \(n, keys) -> do
    appendKeys folder n (from n) keys
    hooks.point (WroteFile (keysName n))
  when (ends before.watched /= ends after.watched) $ writeWindowOf folder after.labels after.watched >> hooks.point (WroteFile "window")
  pure after

-- | Unknown addresses with the keys among these that addresses of a
-- window with different scripts share ('sharedAmong'), refused from now
-- on: no output is counted for such a key, and its record may hold the
-- payments of one of them from before.
withShared :: Window -> [AddressKey] -> Map AddressKey Unknown -> Map AddressKey Unknown
withShared window keys unknown = foldr (\key -> Map.insertWith (\_ old -> old) key SharedKey) unknown (sharedAmong window keys)

-- | Step C for keys that entered the window: see the head of the module.
-- The block at a height ('Just' during 'connectBlock') is not read
-- again: its passes go on after this. The ids of the records that the
-- reads again add are among the recent ids (@withRecent@) when it
-- returns; the window and the unknown addresses are the caller's to
-- write.
enterKeys ::
  (KnownChain n) =>
  Hooks ->
  BlockSource ->
  Wallet n ->
  Maybe Int ->
  Entered ->
  IO (Either String (Wallet n))
enterKeys hooks source wallet current keys = runExceptT $ do
  (entered, from) <- enterRounds hooks source wallet current keys
  -- The effects of the blocks read again, now that every round kept
  -- what it pays and the unknown keys are known
  refreshed <- ExceptT (refreshFrom entered (maybe (Seq.length entered.tip) id from) current)
  lift (noteTipRecords hooks refreshed)

-- | The rounds of 'enterKeys', without the effects: the wallet, and the
-- earliest block of the tip layer that a round read again.
enterRounds :: Hooks -> BlockSource -> Wallet n -> Maybe Int -> Entered -> ExceptT String IO (Wallet n, Maybe Int)
enterRounds hooks source wallet current entered = do
  let keys = entered.new <> entered.joined
      earliest = Seq.findIndexL (\block -> Just block.height /= current && holdsAny block keys) wallet.tip
  -- 1. The tip layer, again from the earliest block that holds a key
  (afterTip, moreTip, found) <- case earliest of
    Nothing -> pure (wallet, mempty, False)
    Just from -> foldM (rereadAt source current) (wallet, mempty, False) [from .. Seq.length wallet.tip - 1]
  -- 2. The store: a record of a key that joined is a use, as at a start
  stored <- forM entered.joined $ \key -> maybe [] (const [key]) <$> ExceptT (addressOf wallet.store key)
  -- 3. The mempool
  uses <- lift (hooks.mempoolUses afterTip.watched keys found)
  let grown = noteUses afterTip.watched (concat stored <> uses)
      afterPool = afterTip {watched = grown.window}
  -- 4. The seen set, for the new keys only
  seen <- if null entered.new then pure [] else ExceptT (bracket (openSnapshot (storeSeen wallet.store)) closeSnapshot (`seenAmong` entered.new))
  let marked = afterPool {unknown = seenWhenEntered seen afterPool.unknown}
      more = moreTip <> grown.entered
  if noneEntered more
    then pure (marked, earliest)
    else fmap (\later -> (min <$> earliest <*> later) <|> earliest <|> later) <$> enterRounds hooks source marked current more

-- | Unknown addresses with keys that the seen set held when they entered
-- the window: a folded block paid them, and their past is not in the
-- store. A key that is unknown already keeps its reason.
seenWhenEntered :: [AddressKey] -> Map AddressKey Unknown -> Map AddressKey Unknown
seenWhenEntered keys unknown = foldr (\key -> Map.insertWith (\_ old -> old) key SeenWhenEntered) unknown keys

-- | Reads a block of the tip layer again, in passes: the wallet, the
-- keys that entered meanwhile, and whether it keeps more than before: a
-- new record, or a spender record that became a wallet transaction.
rereadAt :: BlockSource -> Maybe Int -> (Wallet n, Entered, Bool) -> Int -> ExceptT String IO (Wallet n, Entered, Bool)
rereadAt source current (wallet, entered, found) at = do
  let block = Seq.index wallet.tip at
  if Just block.height == current
    then pure (wallet, entered, found)
    else do
      checked <- ExceptT (source block.hash)
      (wallet', kinds, more) <- pure (settle wallet checked block.kinds)
      let records = recordsOf block.entry checked kinds
          block' = block {kinds, records} :: TipBlock
          wallet'' = withTipIds wallet' {tip = Seq.update at block' wallet'.tip}
      pure (wallet'', entered <> more, found || kinds /= block.kinds)

-- | Passes over a block until one keeps nothing new and moves no @u@,
-- with no 'enterKeys' between them: the wallet with the window after its
-- uses, the kinds, and the keys that entered.
settle :: Wallet n -> CheckedBlock -> Kinds -> (Wallet n, Kinds, Entered)
settle wallet block = go wallet mempty
  where
    go w entered kinds =
      let kinds' = passBlock w.watched (walletIdTables w) block kinds
          grown = noteUses w.watched (usesOf w.watched block kinds')
          w' = w {watched = grown.window}
       in if kinds' == kinds && not grown.moved then (w', kinds', entered <> grown.entered) else go w' (entered <> grown.entered) kinds'

-- | The tables of the first 12 bytes of the ids of the wallet
-- transactions that a block may spend from: those of the store, and those
-- of the tip layer.
walletIdTables :: Wallet n -> [KeyTable]
walletIdTables wallet = [storeWalletIds wallet.store, wallet.tipIds]

-- | The wallet with the table of the ids of the wallet transactions of
-- its tip layer built again.
withTipIds :: Wallet n -> Wallet n
withTipIds wallet = wallet {tipIds = insertKeys emptyTable [bytesWords (encode record.txid) 0 | block <- toList wallet.tip, record <- block.records, record.kind == WalletTx]}

-- | The effects of the blocks of the tip layer from a position on, but
-- the block at a height, computed again.
refreshFrom :: (KnownChain n) => Wallet n -> Int -> Maybe Int -> IO (Either String (Wallet n))
refreshFrom wallet from current = runExceptT $ do
  blocks <- forM (zip [0 ..] (toList wallet.tip)) $ \(at, block) ->
    if at < from || Just block.height == current then pure block else ExceptT (withEffects wallet block)
  pure wallet {tip = Seq.fromList blocks}

-- | A block of the tip layer with its effects computed from its records.
withEffects :: (KnownChain n) => Wallet n -> TipBlock -> IO (Either String TipBlock)
withEffects wallet block = runExceptT $ do
  wanted <- either throwE pure (fundingsWanted wallet.settings.network block.records)
  let inTip = Map.fromList [(record.txid, Funding {number = record.number, firstOutput = record.firstOutput, kind = record.kind}) | other <- toList wallet.tip <> [block], record <- other.records]
  fromStore <- lift (lookupFundings wallet.store [txid | txid <- wanted, Map.notMember txid inTip])
  effects <- either throwE pure (effectsOf wallet.settings.network wallet.settings.kinds wallet.watched (Map.keysSet wallet.unknown) (Map.union inTip fromStore) block.records)
  pure block {effects} :: ExceptT String IO TipBlock

-- | A block that follows the newest one: the wallet with the
-- block at the top of its tip layer, after its passes and every 'enterKeys'
-- that they ran, with its window, unknown addresses and recent ids on
-- the drive, the recent ids but during a sync (@withRecent@). Refused: a
-- block that does not follow the newest, and a read, a lookup or a write
-- that fails. Throws before any write when the
-- key sets of the block cannot be written or mapped
-- ("Haskoin.Indexer.Wallet.Tip.KeySets"). It sorts the key sets of the
-- block itself: 'connectBlockWith' takes them sorted.
connectBlock :: (KnownChain n) => Hooks -> BlockSource -> Wallet n -> CheckedBlock -> IO (Either String (Wallet n))
connectBlock hooks source wallet block = connectBlockWith hooks source wallet (lend block) (sortedKeySets block)

-- | 'connectBlock' with the key sets of the block, sorted
-- ('sortedKeySets'): a reader thread of the follower sorts them, so that
-- the one thread that runs the steps of every block only writes them. Key
-- sets of another block would make the tip layer search the wrong keys.
--
-- The block is lent: nearly every block of a first sync holds nothing of
-- the wallet, which the match kernel says ('blockMatch'), and the wallet
-- then keeps no record of it, as 'passBlock' proves. The passes over any
-- other block run on a copy, since the records that they take out of it
-- may be evaluated after the memory of the block is used again.
connectBlockWith ::
  (KnownChain n) =>
  Hooks ->
  BlockSource ->
  Wallet n ->
  Lent ->
  KeySets ->
  IO (Either String (Wallet n))
connectBlockWith hooks source wallet lent sorted = runExceptT $ do
  (hash, prev) <- lift (look lent (\block -> (block.hash, block.header.prev)))
  unless (Just prev == newestHash wallet || (newestHash wallet == Nothing && newestHeight wallet == -1)) $
    throwE "the block does not follow the newest block of the wallet"
  (outputKeys, spentKeys) <- lift (mappedKeySets wallet.keySetRoom sorted)
  entry <- lift (look lent (blockEntryOf (newestEntry wallet)))
  match <- lift (look lent (blockMatch (windowTable wallet.watched) (walletIdTables wallet)))
  let height = newestHeight wallet + 1
      empty = TipBlock {hash, height, entry, outputKeys, spentKeys, kinds = IntMap.empty, records = [], effects = noEffects}
      start = wallet {tip = wallet.tip :|> empty}
      loop block w kinds = do
        let kinds' = passBlock w.watched (walletIdTables w) block kinds
            grown = noteUses w.watched (usesOf w.watched block kinds')
            w' = withKinds block (w {watched = grown.window}) kinds'
        if kinds' == kinds && not grown.moved
          then pure w'
          else do
            w'' <- if noneEntered grown.entered then pure w' else ExceptT (enterKeys hooks source w' (Just height) grown.entered)
            loop block w'' kinds'
      withKinds block w kinds = case w.tip of
        rest :|> top -> withTipIds w {tip = rest :|> (top {kinds, records = recordsOf entry block kinds} :: TipBlock)}
        Empty -> w
  passed <- case match of
    NoMatch -> pure start
    MayMatch -> lift (copied lent) >>= \block -> loop block start IntMap.empty
  withTop <- case passed.tip of
    rest :|> top -> (\top' -> passed {tip = rest :|> top'}) <$> ExceptT (withEffects passed top)
    Empty -> pure passed
  lift (saveSmall hooks wallet withTop >>= noteTipRecords hooks)

-- | The wallet with the id of each record of its tip layer among the
-- recent ids ('noteRecent'), before the wallet is given: an answer
-- may show any record of the tip layer, and after a stop the layer is
-- empty until the node gives its blocks again.
noteTipRecords :: Hooks -> Wallet n -> IO (Wallet n)
noteTipRecords hooks wallet = noteRecent hooks (Set.fromList [record.txid | block <- toList wallet.tip, record <- block.records]) wallet

-- | Whether the tip layer holds enough blocks for a fold, given the
-- height of the node's best block, as the read that runs names it: see
-- "Larger folds far behind the node" in the head of the module. A caller
-- with no node gives the height of the newest block.
foldDue :: Int -> Wallet n -> Bool
foldDue best wallet = Seq.length wallet.tip >= wallet.settings.keep + dueSize wallet.settings (best - newestHeight wallet)

-- | The blocks above 'keep' that make a fold due, given how many blocks
-- the newest block of the index is below the node's best block.
dueSize :: WalletSettings n -> Int -> Int
dueSize settings behind
  | behind > settings.farBehind = settings.farFoldSize
  | otherwise = settings.foldSize

-- | Step D: folds every block of the tip layer but the newest 'keep' into
-- the store, when a fold is due given the height of the node's best block
-- ('foldDue'): the wallet after the commit, and the ids of the folded
-- records, which the caller drops from the recent ids with
-- 'forgetFolded' once it published the wallet.
foldTip :: Hooks -> Int -> Wallet n -> IO (Either String (Wallet n, Set TxHash))
foldTip hooks best wallet
  | not (foldDue best wallet) = pure (Right (wallet, Set.empty))
  | otherwise = runExceptT $ do
      let (taken, kept) = Seq.splitAt (Seq.length wallet.tip - wallet.settings.keep) wallet.tip
          blocks = [FoldBlock {height = b.height, entry = b.entry, records = b.records, changes = b.effects.changes, spendings = b.effects.spendings, outputKeys = b.outputKeys} | b <- toList taken]
          above = case wallet.settings.journalKeep of
            Newest n -> newestHeight wallet - n
            ToPruneHeight -> wallet.prunedBelow - 1
      store <- ExceptT (foldBlocks wallet.store (Map.keysSet wallet.unknown) above blocks (hooks.point . StoreAt))
      pure (withTipIds wallet {store, tip = kept}, Set.fromList [record.txid | b <- toList taken, record <- b.records])

-- | Drops the ids of folded records from the recent ids and from the
-- left ids: after the wallet that 'foldTip' gave is published. The store
-- answers them from now on. An id is a left id and folded when its
-- transaction left the chain, then a block of another branch held it
-- again; an undo of that block puts the id back among the left ids
-- first ('disconnectBlock'). So the left ids hold only transactions that
-- the store does not hold, and do not grow with every reorganisation.
forgetFolded :: Hooks -> Set TxHash -> Wallet n -> IO (Wallet n)
forgetFolded hooks ids wallet = do
  let left = Set.difference wallet.left ids
  forgotten <- withRecent hooks (Set.difference wallet.recent ids) wallet
  when (left /= wallet.left) $ writeIds (storeFolder wallet.store) "left-ids" left >> hooks.point (WroteFile "left-ids")
  pure forgotten {left}

-- | Runs the next step of a merge of the seen set that is due, and
-- commits it, while the caller waits: the wallet of the commit,
-- 'Nothing' when no step is due, or why the step failed, before its
-- commit. That wallet reads a new snapshot of the seen set, and those
-- before stay readable for the readers that hold them. As the caller has
-- nothing else to do, several parts of a merge of several steps are
-- written at once, one a core ('partsAtOnce' of the settings), and
-- committed together.
mergeSeenStep :: Hooks -> Wallet n -> IO (Either String (Maybe (Wallet n)))
mergeSeenStep hooks wallet = do
  atOnce <- min wallet.settings.partsAtOnce <$> getNumCapabilities
  fmap (fmap (\store -> wallet {store})) <$> mergeSeen atOnce wallet.store (hooks.point . StoreAt)

-- | Runs the merges of the seen set that are due, each step committed
-- alone ('mergeSeenStep'): the wallet of the last commit, and why the
-- next step failed, if one did. A step that fails commits nothing, but
-- those before it in the call did: the caller goes on with the wallet
-- given back, whatever the reason, and the next call runs that step
-- again.
mergeSeenSteps :: Hooks -> Wallet n -> IO (Wallet n, Maybe String)
mergeSeenSteps hooks wallet =
  mergeSeenStep hooks wallet >>= \case
    Left why -> pure (wallet, Just why)
    Right Nothing -> pure (wallet, Nothing)
    Right (Just merged) -> mergeSeenSteps hooks merged

-- | The next step of a merge of the seen set of a wallet that is due, if
-- any, and the wallet whose store holds the names of the step reserved
-- ('Haskoin.Indexer.Wallet.Store.planSeenStep'): the caller goes on with
-- that wallet, and gives it to the readers before the step goes to
-- another thread, so that the folds after the plan take later names. It
-- writes one part: the caller goes on beside it, and more parts would
-- take cores and memory from it.
planMergeStep :: Wallet n -> Maybe (PlannedStep, Wallet n)
planMergeStep wallet = (\(planned, store) -> (planned, wallet {store})) <$> planSeenStep 1 wallet.store

-- | Commits a step of a merge of the seen set that was planned on a
-- wallet before this one ('planMergeStep'), and written in another
-- thread maybe ('Haskoin.Indexer.Wallet.Store.writeSeenStep'): the
-- wallet of the commit, built on this wallet, never on the one of the
-- plan. Throws, and commits nothing, when more than folds came since the
-- step was planned, or its file is not whole
-- ('Haskoin.Indexer.Wallet.Store.commitSeenStep').
commitWrittenStep :: Hooks -> Wallet n -> WrittenStep -> IO (Wallet n)
commitWrittenStep hooks wallet written = (\store -> wallet {store}) <$> commitSeenStep wallet.store written (hooks.point . StoreAt)

-- | Whether a step of a merge of the seen set of a wallet is due.
walletMergeDue :: Wallet n -> Bool
walletMergeDue wallet = seenMergeDue wallet.store

-- | The pile of the seen set of a wallet: its runs outside the merge of
-- several steps that runs ('Haskoin.Indexer.Wallet.Seen.State.pileOf').
walletPile :: Wallet n -> Int
walletPile wallet = seenPile wallet.store

-- | Step E: the newest block leaves the chain: its ids go to the left
-- ids, then it leaves the tip layer, or, when the layer is empty, the
-- store by its journal; then its ids leave the recent ids. Refused: a
-- wallet with no block, and a folded block that the journal does not
-- hold, which the caller must answer with a new first sync.
disconnectBlock :: Hooks -> Wallet n -> IO (Either String (Wallet n))
disconnectBlock hooks wallet = runExceptT $ do
  (ids, leave) <- case wallet.tip of
    rest :|> top -> pure ([record.txid | record <- top.records], pure (withTipIds wallet {tip = rest}))
    Empty -> do
      records <- ExceptT (lastFoldedRecords wallet.store)
      pure (map (\record -> record.txid) records, (\store -> wallet {store}) <$> ExceptT (undoLastBlock wallet.store (hooks.point . StoreAt)))
  let left = Set.union wallet.left (Set.fromList ids)
  when (left /= wallet.left) $ lift (writeIds (storeFolder wallet.store) "left-ids" left >> hooks.point (WroteFile "left-ids"))
  after <- leave
  lift (withRecent hooks (Set.difference wallet.recent (Set.fromList ids)) after {left})
