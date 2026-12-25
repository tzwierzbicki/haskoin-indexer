{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Follow.Chain
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The blocks of the follower of wallet mode: from the newest block of
-- the index to the node's best, through REST, with the folds, the
-- reorganisations, a node that is behind, the prunes behind the folds
-- and the network of a node that downloads faster than the index reads
-- (@docs\/design\/wallet\/README.md@, "Wallet mode").
--
-- == The design
--
-- 'catchUp' asks the node for its chain (@getblockchaininfo@) and its
-- uptime, and then:
--
-- * stops, when the node restarted since the last look
--   ('Haskoin.Indexer.Wallet.Follow.Course.restarted'): the follower then
--   checks it again as a start does ('Restarted'), and looks again by
--   itself until two looks in a row end at the same best block
--   ('looksAgain');
-- * nothing, when the index ends at the node's best block;
-- * waits, when the node is behind ("Haskoin.Indexer.Wallet.Follow.Course"),
--   and prunes it at each new best block past the budget, to the block
--   below the bottom of the journal (or its own height, if lower);
-- * once the node that was behind is no longer, drops from the mempool
--   what the node's mempool no longer holds
--   ('Haskoin.Indexer.Wallet.Follow.Steps.sweepStep'): the blocks that
--   brought the node level are blocks that the index holds, which no
--   step follows;
-- * else finds the highest height where the node's chain and the index
--   hold the same block, undoes the index's blocks above it (the tip
--   layer, then the journal; below the journal, it stops for good: only a
--   new first sync can go on), and reads the node's blocks from there
--   with several connections ("Haskoin.Indexer.Wallet.Rest.Range"), until
--   the index ends at the node's best block.
--
-- The best block that the RPC names decides the step
-- ("Haskoin.Indexer.Wallet.Follow.Statement"): the fork is found on the
-- RPC's hashes, each block that REST gives must have the RPC's hash for
-- its height before it is connected, and no block above the best one is
-- read. A REST that departs from it, or an RPC that contradicts it, is
-- read again at once; the same under the same best block is a stage
-- ('NodeDisagrees'), and the index stays where it is.
--
-- Each block read is a step of "Haskoin.Indexer.Wallet.Follow.Steps",
-- given to the readers before the next; the folds that it makes due
-- follow it, with the merges of the seen set, which a worker writes
-- beside the steps while a range is read
-- ("Haskoin.Indexer.Wallet.Follow.SeenMerges"); and
-- after a fold, on a node that the indexer prunes, the prune behind it
-- ("Haskoin.Indexer.Wallet.Node.Prune"), whose answer sets the bottom of
-- the journal. While it reads, at most once a second, the ceiling of the
-- unread bytes may turn the node's network off, and on again once the
-- index has read every block that the node has
-- ("Haskoin.Indexer.Wallet.Node.Ceiling").
--
-- The node is a node of the network of the index at the start
-- ("Haskoin.Indexer.Wallet.Node.Network"). It is checked again before
-- each call that changes it, a prune or its network turned off or on,
-- in the request that decides the call; and a block read at height 0
-- must be the network's first block. Each is a failure that lasts:
-- another node took the place of the node of the start.
--
-- A block that the tip layer holds is read again from the node when
-- addresses enter the window: the node still has it, since the index
-- prunes only up to its folded height, and a node deletes a file of
-- blocks only when every block in it is at or below the height asked.
--
-- == Failures
--
-- A failure to ask or read the node may mend: the follower tries again
-- later ('Retry'). So may a step that commits the files of the wallet
-- index (a fold, the undo of a folded block) and is refused: the wallet
-- index refuses it only before its commit, so the state that the
-- follower holds still matches the files, and the step runs again from
-- it. A step of a merge of the seen set that is refused is no halt: the
-- follower goes on from the wallet of the last commit
-- ("Haskoin.Indexer.Wallet.Follow.SeenMerges"). An exception of such a
-- step lasts ('committing'), in the worker too: after a commit, it says
-- that the files do not read back, and no wallet in memory matches them;
-- before, a write to the drive failed. The next start opens what was
-- committed. So does the file of a step that never committed, when the
-- worker could not delete it safely ('keptFileLasts'), but never in the
-- place of a stop of the program. A file of the index that a step finds
-- damaged, before it writes anything, is no halt: its exception,
-- t'Haskoin.Indexer.Files.Damage.DamagedFile', goes through ('guarded'),
-- and ends the follower ("Haskoin.Indexer.Wallet.Follow").
module Haskoin.Indexer.Wallet.Follow.Chain
  ( -- * The chain of the node
    Env (..),
    NodeLink (..),
    newNodeLink,
    relinked,
    Halt (..),
    catchUp,
    looksAgain,
    nodeUptime,

    -- * The questions of a step, for the tests
    chainFacts,
    namedHashes,
    OffChain (..),

    -- * Re-reads
    restSource,

    -- * Failures
    committing,
    keptFileLasts,
    guarded,
  )
where

import Control.Exception (Exception, SomeAsyncException, SomeException, catch, displayException, fromException, throwIO, try)
import Control.Monad (unless, when)
import Data.Bifunctor (first)
import Data.ByteString qualified as BS
import Data.Bytewise.Json (Value (..), toJSON)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.Set qualified as Set
import Data.Word (Word64)
import GHC.Clock (getMonotonicTime)
import Haskoin.Block.Common (BlockHash, BlockHeight, hexToBlockHash)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Files.Damage (DamagedFile (..))
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds)
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.Node.Rest.Client (Connection)
import Haskoin.Indexer.Node.Rpc (Rpc, RpcFailure (..), call, callMany, describeRpcFailure, mempoolIds, rpcRunBy)
import Haskoin.Indexer.Wallet.Follow.Course
import Haskoin.Indexer.Wallet.Follow.SeenMerges (StepFileKept (..), Worker, afterBlock, rangeEnds, withWorker)
import Haskoin.Indexer.Wallet.Follow.Statement (Disagreement (..), Response (..), disagreementLine, forkIn, forkWindow, namedOf, namedWindow, respond)
import Haskoin.Indexer.Wallet.Follow.Steps
import Haskoin.Indexer.Wallet.Index (BlockSource, newestHash, newestHeight, setPrunedBelow, walletStore)
import Haskoin.Indexer.Wallet.Journal (JournalEntry (..))
import Haskoin.Indexer.Wallet.Mode.Folder (ModeWriter)
import Haskoin.Indexer.Wallet.Node.Calls (PruneAnswer, linkFacts, networkRefusal, nodeFacts, pruneDue, turnOff, turnOn)
import Haskoin.Indexer.Wallet.Node.Calls qualified as Calls (PruneAnswer (..))
import Haskoin.Indexer.Wallet.Node.Ceiling (Link (..), LinkStep (..), linkStep)
import Haskoin.Indexer.Wallet.Node.Claim (PruneRight (..))
import Haskoin.Indexer.Wallet.Node.Kind (NodeBlocks (..), NodeKind (..), Pruning (..), SyncNode (..))
import Haskoin.Indexer.Wallet.Node.Network (firstBlockRefusal)
import Haskoin.Indexer.Wallet.Node.Prune (Reach (..), describePruneFailure)
import Haskoin.Indexer.Wallet.Rest.Block (CheckedBlock (..))
import Haskoin.Indexer.Wallet.Rest.Lent (Lent, look)
import Haskoin.Indexer.Wallet.Rest.Range (End (..), Position (..), describeEnd, describeReadFailure, firstPosition, readBlock, readRange)
import Haskoin.Indexer.Wallet.Store (Store, entryAt, storeHeight, storeJournal, storeLastEntry)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (Net, Network)

-- | What the blocks of the follower need.
data Env (n :: Net) = Env
  { context :: !(Context n),
    -- | the network of the index, of which the node must be a node
    indexNetwork :: !(Network n),
    -- | the connections to the node's REST, with which blocks are read
    connections :: ![Connection],
    kinds :: !AddressKinds,
    rpc :: !Rpc,
    nodeKind :: !NodeKind,
    -- | who may prune the node: a node of the user's is claimed for the
    -- index first ("Haskoin.Indexer.Wallet.Node.Claim")
    pruneRight :: !PruneRight,
    -- | the budget and the ceiling of the node's blocks, in bytes
    budget :: !Word64,
    ceiling :: !Word64,
    -- | the mode file, whose flag says that the indexer turned the node's
    -- network off
    modeWriter :: !ModeWriter,
    -- | the stage when the node is not behind: syncing before the
    -- notifications are heard, following after
    stageOf :: !(IORef Stage),
    link :: !(IORef NodeLink),
    -- | the words that start a new first sync, in the sentences of the
    -- ends that need one ('Haskoin.Indexer.Wallet.Node.Kind.newSyncAdvice')
    advice :: !String,
    -- | Run when blocks leave the chain, before the first undo is given
    -- to the readers: the follower asks the node again for its best
    -- header, which @\/health@ compares with the newest block of the
    -- index (@renewFacts@ of "Haskoin.Indexer.Follow.Node").
    beforeLeave :: IO ()
  }

-- | What the follower knows of the node's network and blocks.
data NodeLink = NodeLink
  { -- | the network, as the indexer last set it
    network :: !Link,
    -- | The bytes of each block that the index has read, by height, from
    -- the node's lowest height up, for the ceiling: of the block and its
    -- spent outputs for a block read in this run, of the block alone for
    -- one folded before, whose line of @blocks.dat@ gives its size. Kept
    -- on a node that the indexer prunes only.
    sizes :: !(IntMap Word64),
    -- | whether 'sizes' holds the blocks folded before this run
    seeded :: !Bool,
    -- | when the ceiling was last looked at, in seconds of the monotonic
    -- clock
    checked :: !Double,
    -- | the node's height when the follower last pruned it while it was
    -- behind
    behindAt :: !(Maybe Int),
    -- | the node's uptime at the last look, to tell a restart
    uptime :: !Uptime,
    -- | the best block of the last step whose REST departed from the
    -- chain of the RPC, until a step ends at the node's best block
    disagreedAt :: !(Maybe BlockHash),
    -- | whether the follower looks at the node again by itself, after a
    -- restart of the node ('Haskoin.Indexer.Wallet.Follow.Course.afterLook')
    looks :: !Looks,
    -- | when the ids of the node's mempool were last listed while it was
    -- behind, in seconds of the monotonic clock
    listedAt :: !Double
  }

-- | What the follower knows of the node's network at a start: as the
-- indexer set it, on since the node's height when it turned it on
-- again; with the node's uptime at the start.
newNodeLink :: Link -> Uptime -> NodeLink
newNodeLink network uptime = NodeLink {network, sizes = IntMap.empty, seeded = False, checked = 0, behindAt = Nothing, uptime, disagreedAt = Nothing, looks = Heard, listedAt = 0}

-- | What the follower knows of the node after a restart: the network as
-- the indexer set it again, and the uptime of the new look. The bytes of
-- the blocks that the index read, the last look at the ceiling and the
-- last prune stay: the restart changed none of them. A disagreement of
-- the node before is forgotten: the node may answer otherwise now. The
-- follower looks at the node again by itself, until two looks agree.
relinked :: Link -> Uptime -> NodeLink -> NodeLink
relinked network uptime nodeLink = NodeLink {network, sizes = nodeLink.sizes, seeded = nodeLink.seeded, checked = nodeLink.checked, behindAt = nodeLink.behindAt, uptime, disagreedAt = Nothing, looks = LookAgain Nothing, listedAt = nodeLink.listedAt}

-- | Why the blocks of the follower stopped, with the sentence.
data Halt
  = -- | for good: only the user can go on
    Lasting !String
  | -- | for now: a later try may go on
    Retry !String
  | -- | The node restarted, or another node took its place: the
    -- follower checks it again as a start does, before it goes on.
    Restarted
  deriving (Eq, Show)

instance Exception Halt

-- | A height of the node, as the index counts heights.
indexHeight :: BlockHeight -> Int
indexHeight = fromIntegral

-- | A height of the index, at least 0, as the node counts heights.
nodeHeightOf :: Int -> BlockHeight
nodeHeightOf = fromIntegral . max 0

-- | What the node says of its chain now, with its uptime, in one
-- request.
chainFacts :: Rpc -> IO (Either String (ChainFacts, Uptime))
chainFacts rpc = do
  asked <- getMonotonicTime
  answers <- callMany rpc [("getblockchaininfo", []), ("uptime", [])]
  answered <- getMonotonicTime
  pure $ case first (describeRpcFailure rpc) answers of
    Right [info, seconds] -> do
      facts <- first (describeRpcFailure rpc) info >>= chainFactsOf
      uptime <- first (describeRpcFailure rpc) seconds >>= uptimeOf
      pure (facts, Uptime {seconds = uptime, asked, answered})
    Right _ -> Left "The node gave another count of answers than was asked."
    Left why -> Left why

-- | The node's uptime now: at a start of the follower, before anything
-- else is asked, so that a restart after it shows in the next look.
nodeUptime :: Rpc -> IO (Either String Uptime)
nodeUptime rpc = do
  asked <- getMonotonicTime
  answer <- call rpc "uptime" []
  answered <- getMonotonicTime
  pure ((\seconds -> Uptime {seconds, asked, answered}) <$> (first (describeRpcFailure rpc) answer >>= uptimeOf))

-- | Reads again a block of the tip layer, for
-- 'Haskoin.Indexer.Wallet.Index.enterKeys'.
restSource :: Connection -> AddressKinds -> BlockSource
restSource connection kinds hash = first describeReadFailure <$> readBlock connection kinds hash

-- | Brings the index to the node's best block: see the head of the
-- module. Ends when the index ends at the node's best block, or when the
-- node is behind (the stage of the follower says so), or with a halt.
catchUp :: (KnownNetwork n) => Env n -> IO (Either Halt ())
catchUp env =
  chainFacts env.rpc >>= \case
    Left why -> pure (Left (Retry why))
    Right (facts, uptime) -> do
      follower <- currentState env.context
      before <- readIORef env.link
      modifyIORef' env.link (\nodeLink -> nodeLink {uptime})
      let wallet = follower.wallet
      if
        | restarted before.uptime uptime -> pure (Left Restarted)
        | isBehind facts ((\line -> line.work) <$> storeLastEntry (walletStore wallet)) -> behind env facts
        | NodeBehind _ _ <- follower.stage -> caughtUp env facts follower >>= either (pure . Left) (const (catchUp env))
        | Just facts.best == newestHash wallet -> do
            agreed env facts
            try (checkCeiling env)
        | otherwise -> do
            -- The node's height before its blocks: @\/health@ says how far
            -- a first sync is from it
            settled env facts
            try (follow env facts) >>= \case
              Left halt -> pure (Left halt)
              Right Stepped -> catchUp env
              Right (Disagreed disagreement) -> departed env facts disagreement

-- | The stage of the follower when the node is not behind, and the
-- node's height, given when they change. A disagreement that persists
-- stays said until a step ends at the node's best block ('agreed').
settled :: Env n -> ChainFacts -> IO ()
settled env facts = do
  follower <- currentState env.context
  stage <- case follower.stage of
    NodeDisagrees _ -> pure follower.stage
    _ -> readIORef env.stageOf
  setStage env stage (Just (indexHeight facts.blocks.height))

-- | The index ends at the node's best block: the stage of a node that is
-- not behind, no disagreement stands, and the look counts ('looked').
agreed :: Env n -> ChainFacts -> IO ()
agreed env facts = do
  modifyIORef' env.link (\nodeLink -> nodeLink {disagreedAt = Nothing})
  looked env facts
  stage <- readIORef env.stageOf
  setStage env stage (Just (indexHeight facts.blocks.height))

-- | A look that ended where the follower stays, at the index's newest
-- block or behind it: it counts towards the two looks in a row that end
-- the looks after a restart of the node
-- ('Haskoin.Indexer.Wallet.Follow.Course.afterLook').
looked :: Env n -> ChainFacts -> IO ()
looked env facts = modifyIORef' env.link (\nodeLink -> nodeLink {looks = afterLook nodeLink.looks facts.best})

-- | A step that left the chain that the RPC names, by REST or by the RPC
-- itself: read again at once, or, when the same best block departed the
-- time before, said in the stage, and the index stays where it is
-- ("Haskoin.Indexer.Wallet.Follow.Statement").
departed :: (KnownNetwork n) => Env n -> ChainFacts -> Disagreement -> IO (Either Halt ())
departed env facts disagreement = do
  before <- readIORef env.link
  let height = indexHeight facts.blocks.height
  case respond before.disagreedAt facts.best of
    ReadAgain -> modifyIORef' env.link (\nodeLink -> nodeLink {disagreedAt = Just facts.best}) >> catchUp env
    Persists -> Right () <$ setStage env (NodeDisagrees (disagreementLine facts.best height disagreement)) (Just height)

-- | Whether the follower looks at the node again by itself, with no
-- notification: after a restart of the node, until two looks agree
-- ('Haskoin.Indexer.Wallet.Follow.Course.afterLook').
looksAgain :: Env n -> IO Bool
looksAgain env = (\nodeLink -> nodeLink.looks /= Heard) <$> readIORef env.link

-- | Sets the stage and the node's height of the follower, and gives
-- them when they change.
setStage :: Env n -> Stage -> Maybe Int -> IO ()
setStage env stage height = do
  follower <- currentState env.context
  when (follower.stage /= stage || follower.nodeHeight /= height) $
    give env.context follower {stage, nodeHeight = height}

-- | The node is behind: the stage says so, the look counts ('looked'),
-- the ids of the node's mempool are listed for the answers
-- ('listHeld'), and on a node that the
-- indexer prunes, at each new best block past the budget, the node is
-- pruned to the block below the bottom of the journal. The bottom of the
-- journal is the lowest height that the node held at the last prune,
-- since each prune cuts the journal there: the journal may need the
-- block there to undo its fold. With no journal, nothing is pruned.
behind :: Env n -> ChainFacts -> IO (Either Halt ())
behind env facts = do
  follower <- currentState env.context
  let store = walletStore follower.wallet
      height = indexHeight facts.blocks.height
  setStage env (behindStage height follower.wallet) (Just height)
  looked env facts
  listHeld env
  now <- readIORef env.link
  case journalBottom (journalHeights store) of
    Just bottom
      | env.nodeKind == PrunesByHand,
        now.behindAt /= Just height -> do
          modifyIORef' env.link (\nodeLink -> nodeLink {behindAt = Just height})
          pruned <$> pruneDue env.indexNetwork env.pruneRight env.rpc env.budget (Behind (nodeHeightOf bottom))
    _ -> pure (Right ())

-- | While the node is behind, the ids of its mempool, listed again at
-- most every 5 seconds, and given: the answers leave them out, never
-- refuse them ('Haskoin.Indexer.Wallet.Follow.Steps.heldIds'). The
-- layer holds those that the follower of the node made, but not one
-- that came while the node was behind (the follower of the node may wake
-- the loop for each block first, or compare the mempool only at the
-- index's best block), nor one that came before a start while the node
-- is behind (the notifications start once the index has the node's
-- chain). A list that failed is asked again at the next look.
listHeld :: Env n -> IO ()
listHeld env = do
  now <- getMonotonicTime
  before <- readIORef env.link
  when (now - before.listedAt >= 5) $
    mempoolIds env.rpc >>= \case
      Left _ -> pure ()
      Right txids -> do
        modifyIORef' env.link (\nodeLink -> nodeLink {listedAt = now})
        follower <- currentState env.context
        let held = Set.fromList txids
        when (held /= follower.heldIds) $ give env.context follower {heldIds = held}

-- | The node was behind, and is no longer: the mempool swept, the ids
-- that it listed while behind dropped, then the stage of a node that is
-- not behind.
caughtUp :: (KnownNetwork n) => Env n -> ChainFacts -> Follower n -> IO (Either Halt ())
caughtUp env facts follower =
  sweepStep env.context follower >>= \case
    Left why -> pure (Left (Retry why))
    Right swept -> Right () <$ (give env.context swept {heldIds = Set.empty} >> settled env facts)

-- | The heights of the entries of the journal of a store.
journalHeights :: Store -> [Int]
journalHeights store = [entry.height | entry <- storeJournal store]

-- | What a prune answered: a failure that lasts when the node holds less
-- than it was asked to keep, is not a node of the network, or is a node
-- of the user's that the index cannot claim; else nothing, and the next
-- prune tries again.
pruned :: Maybe PruneAnswer -> Either Halt ()
pruned = \case
  Just (Calls.Failed failure) -> Left (Lasting (describePruneFailure failure))
  Just (Calls.OtherNetwork why) -> Left (Lasting why)
  Just (Calls.NotClaimed why) -> Left (Lasting why)
  _ -> Right ()

-- | How a step that follows the node's chain ended, but for a halt.
data Stepped
  = -- | as it should: the next step reads the node's best block again
    Stepped
  | -- | the node departed from the chain that its RPC named for the
    -- step: by REST, or by the RPC itself, which may also have moved
    Disagreed !Disagreement

-- | Why a step leaves the chain that the RPC named for it, thrown from
-- within the reading.
newtype OffChain = OffChain Disagreement
  deriving (Show)

instance Exception OffChain

-- | Follows the node's chain, which is not behind: undoes the index's
-- blocks above the fork, after @beforeLeave@ of the t'Env', and reads the
-- node's from there, up to the best block that the RPC names. Throws a
-- halt.
follow :: (KnownNetwork n) => Env n -> ChainFacts -> IO Stepped
follow env facts = either (\(OffChain disagreement) -> Disagreed disagreement) id <$> try (followChain env facts)

-- | 'follow', which throws t'OffChain' when the step leaves the chain of
-- the RPC.
followChain :: (KnownNetwork n) => Env n -> ChainFacts -> IO Stepped
followChain env facts = do
  fork <- forkHeight env facts
  follower <- currentState env.context
  let store = walletStore follower.wallet
  unless (undoable fork (storeHeight store) (journalHeights store)) $
    throwIO (Lasting (deepForkLine env.advice (syncNodeOf env.pruneRight) fork))
  when (newestHeight follower.wallet > fork) env.beforeLeave
  undoTo env fork
  mapM_ env.context.logLine (leftLine fork (newestHeight follower.wallet) facts.best (indexHeight facts.blocks.height))
  undone <- currentState env.context
  previous <- if fork < 0 then pure (Right (Just firstPosition.previous)) else lineHash undone.wallet fork
  start <- case previous of
    Right (Just hash) -> pure Position {height = nodeHeightOf (fork + 1), previous = hash}
    Right Nothing -> throwIO (Retry ("The index has no block at height " <> show fork <> "."))
    Left why -> throwIO (Retry why)
  named <- newIORef IntMap.empty
  -- A worker writes steps of merges of the seen set while the range is
  -- read: nothing may open a store of this folder meanwhile, as an open
  -- deletes the file of the step in flight, which no state names yet
  (at, end) <- keptFileLasts . withWorker env.context $ \worker -> do
    (at, end) <- readRange env.connections env.kinds start facts.blocks.height blockSorts (deliver env facts named worker)
    committing (Right <$> rangeEnds env.context worker (end == AtBest))
    pure (at, end)
  case end of
    AtBest -> pure Stepped
    -- REST's chain ends or turns below the best block of the RPC
    AtTip -> pure (Disagreed (RestSays (describeEnd at end)))
    Reorganised -> pure (Disagreed (RestSays (describeEnd at end)))
    Pruned _ -> throwIO (Lasting (blocksGoneEnd env.advice (syncNodeOf env.pruneRight) (describeEnd at end)))
    _ -> throwIO (Retry (describeEnd at end))

-- | The node of the index, as the cost of a new first sync depends on it,
-- by the right to prune it: none for a node that the follower does not
-- prune, which keeps its blocks.
syncNodeOf :: PruneRight -> Maybe SyncNode
syncNodeOf = \case
  IndexersNode -> Just OwnNode
  UsersNode _ -> Just UsersPrunedNode
  NoPrune -> Just UsersKeptNode

-- | The highest height at which the chain that the RPC names and the
-- index hold the same block: -1 when they hold none. Asked in batches of
-- 32 heights, from the lower of the two newest heights down.
forkHeight :: Env n -> ChainFacts -> IO Int
forkHeight env facts = do
  follower <- currentState env.context
  let go from
        | from < 0 = pure (-1)
        | otherwise = do
            let heights = forkWindow 32 from
            named <- namedHashes env.rpc facts heights
            ours <- traverse (\height -> (height,) <$> (lineHash follower.wallet height >>= either (throwIO . Retry) pure)) heights
            maybe (go (from - 32)) pure (forkIn ours named)
  go (min (indexHeight facts.blocks.height) (newestHeight follower.wallet))

-- | The hashes that the node's RPC names at heights, in one request that
-- also asks the best height of the step. Throws t'OffChain' when the RPC
-- no longer names the best block there, or no block at a height (its
-- chain is shorter now): a node that moved, or that contradicts itself;
-- and a halt that may mend when the request fails.
namedHashes :: Rpc -> ChainFacts -> [Int] -> IO (IntMap BlockHash)
namedHashes rpc facts heights = do
  let top = indexHeight facts.blocks.height
      asked = heights <> [top]
  answers <- callMany rpc [("getblockhash", [toJSON height]) | height <- asked]
  named <- either (throwIO . Retry . describe) (traverse hashAt . zip asked) answers
  maybe (throwIO (OffChain (RpcNames top (lookup top named)))) pure (namedOf facts.best top named)
  where
    describe = describeRpcFailure rpc
    hashAt (height, answer) = case answer of
      Right (String text) | Just hash <- hexToBlockHash text -> pure (height, hash)
      -- The node refuses a height above its chain
      Left (NodeError _ _) -> throwIO (OffChain (RpcNames height Nothing))
      Left failure -> throwIO (Retry (describe failure))
      Right _ -> throwIO (Retry "The answer to getblockhash is not the hash of a block.")

-- | The hash that the node's RPC names at a height of the step, from
-- batches of 500 heights from there up, which replace one another.
namedHash :: Env n -> ChainFacts -> IORef (IntMap BlockHash) -> Int -> IO BlockHash
namedHash env facts named height =
  IntMap.lookup height <$> readIORef named >>= \case
    Just hash -> pure hash
    Nothing -> do
      window <- namedHashes env.rpc facts (namedWindow 500 (indexHeight facts.blocks.height) height)
      writeIORef named window
      -- Never above the best height, which the reading takes as its top
      maybe (throwIO (OffChain (RpcNames height Nothing))) pure (IntMap.lookup height window)

-- | Undoes the index's blocks above a height, newest first, each given
-- to the readers before the next.
undoTo :: Env n -> Int -> IO ()
undoTo env fork = do
  follower <- currentState env.context
  when (newestHeight follower.wallet > fork) $
    committing (disconnectStep env.context follower) >> undoTo env fork

-- | A block read, with its ids and key sets that the reader thread
-- sorted: its step, the folds that it made due and the merges of the
-- seen set ("Haskoin.Indexer.Wallet.Follow.SeenMerges"), the prune after
-- the folds, and a look at the ceiling at most once a second. The folds are
-- larger while the index is far below the best block that the RPC named
-- for the read, the top of the read: never the node's headers
-- ("Haskoin.Indexer.Wallet.Index", "Larger folds far behind the node").
-- A block that the RPC does not name at its height is not connected
-- ('OtherBlock'). A block 0 that is not the first block of the network is
-- refused, whatever the node said of its chain before. Throws a halt.
deliver :: (KnownNetwork n) => Env n -> ChainFacts -> IORef (IntMap BlockHash) -> Worker -> BlockHeight -> Lent -> BlockSorts -> IO ()
deliver env facts named worker height lent sorts = do
  (hash, size) <- look lent (\block -> (block.hash, BS.length block.bytes + BS.length block.spentBytes))
  stated <- namedHash env facts named (indexHeight height)
  when (hash /= stated) $ throwIO (OffChain (OtherBlock (indexHeight height) hash stated))
  when (height == 0) $ mapM_ (throwIO . Lasting) (firstBlockRefusal (rpcRunBy env.rpc) env.indexNetwork hash)
  follower <- currentState env.context
  () <$ (connectStepWith env.context follower lent sorts >>= either (throwIO . Retry) pure)
  when (env.nodeKind == PrunesByHand) $
    modifyIORef' env.link (\nodeLink -> nodeLink {sizes = IntMap.insert (indexHeight height) (fromIntegral size) nodeLink.sizes})
  ran <- committing (afterBlock env.context worker (indexHeight facts.blocks.height) (height == facts.blocks.height))
  when ran (pruneAfterFold env)
  now <- getMonotonicTime
  nodeLink <- readIORef env.link
  when (now - nodeLink.checked >= 1) (checkCeiling env)

-- | After a fold, on a node that the indexer prunes: the prune behind the
-- folds, past the budget, and the bottom of the journal that it sets. A
-- call that failed is logged, and the next fold tries again.
pruneAfterFold :: Env n -> IO ()
pruneAfterFold env = when (env.nodeKind == PrunesByHand) $ do
  follower <- currentState env.context
  answer <- pruneDue env.indexNetwork env.pruneRight env.rpc env.budget (Folded (nodeHeightOf (storeHeight (walletStore follower.wallet))))
  case answer of
    Just (Calls.Pruned bottom) -> currentState env.context >>= \now -> give env.context now {wallet = setPrunedBelow (indexHeight bottom) now.wallet}
    Just (Calls.CallFailed failure) -> env.context.logLine ("The indexer could not prune the node, and tries again after the next fold: " <> describeRpcFailure env.rpc failure)
    _ -> either throwIO pure (pruned answer)

-- | The ceiling, on a node that the indexer prunes: turns its network off
-- when the bytes that the index has not read pass it, and on once the
-- index has read every block that the node has
-- ("Haskoin.Indexer.Wallet.Node.Ceiling"). Throws a halt that lasts when
-- the node is not a node of the network.
checkCeiling :: Env n -> IO ()
checkCeiling env = when (env.nodeKind == PrunesByHand) $ do
  now <- getMonotonicTime
  modifyIORef' env.link (\nodeLink -> nodeLink {checked = now})
  nodeFacts env.rpc >>= \case
    Left _ -> pure ()
    Right (chain, _) | Just why <- networkRefusal env.indexNetwork env.rpc chain -> throwIO (Lasting why)
    Right (_, node) -> do
      follower <- currentState env.context
      let lowest = case node.pruning of
            ByHand height -> indexHeight height
            _ -> 0
      -- Below the ceiling, no count is needed to leave the network on
      when (node.size > env.ceiling) (seedSizes env lowest)
      modifyIORef' env.link (\nodeLink -> nodeLink {sizes = snd (IntMap.split (lowest - 1) nodeLink.sizes)})
      nodeLink <- readIORef env.link
      facts <- linkFacts (\from to -> pure (readBetween nodeLink.sizes from to)) (nodeHeightOf (newestHeight follower.wallet)) False node
      case linkStep env.ceiling nodeLink.network facts of
        TurnOff -> setLink env Off (turnOff env.modeWriter env.rpc) ("The node holds more than " <> show env.ceiling <> " bytes of blocks that the index has not read: the indexer turns the node's network off until it has read them.")
        TurnOn -> setLink env (On (Just node.height)) (turnOn env.modeWriter env.rpc) "The index has read every block that the node has: the indexer turns the node's network on again."
        Leave -> pure ()

-- | The bytes that the index has read between two heights, both
-- included.
readBetween :: IntMap Word64 -> BlockHeight -> BlockHeight -> Word64
readBetween sizes from to = sum (IntMap.elems (fst (IntMap.split (indexHeight to + 1) (snd (IntMap.split (indexHeight from - 1) sizes)))))

-- | Once a run, the sizes of the blocks folded before it, from the
-- node's lowest height up: without them, the blocks that the node keeps
-- from before a start would count as unread.
seedSizes :: Env n -> Int -> IO ()
seedSizes env lowest = do
  nodeLink <- readIORef env.link
  unless nodeLink.seeded $ do
    follower <- currentState env.context
    let store = walletStore follower.wallet
        missing = [height | height <- [lowest .. storeHeight store], IntMap.notMember height nodeLink.sizes]
    earlier <- mapM (\height -> fmap (\entry -> (height, fromIntegral entry.block.size)) <$> entryAt store height) missing
    modifyIORef' env.link (\now -> now {sizes = IntMap.union now.sizes (IntMap.fromList [found | Right found <- earlier]), seeded = True})

-- | Turns the node's network on or off, and logs it, or that it could
-- not: the next look tries again.
setLink :: Env n -> Link -> IO (Either e ()) -> String -> IO ()
setLink env network action done =
  action >>= \case
    Right () -> modifyIORef' env.link (\nodeLink -> nodeLink {network}) >> env.context.logLine done
    Left _ -> env.context.logLine "The indexer could not change the node's network, and tries again in a second."

-- | A step that commits the files of the wallet index: refused, a halt
-- that the follower tries again; an exception other than a stop, a halt
-- that lasts (@lastingWrite@). See the head of the module.
committing :: IO (Either String a) -> IO a
committing step =
  guarded step >>= \case
    Right (Right value) -> pure value
    Right (Left why) -> throwIO (Retry why)
    Left why -> lastingWrite why

-- | The read of a range with its worker, whose file of a step that never
-- commits was kept, as it could not be deleted safely: a halt that
-- lasts, with the sentence of the kept file; or the halt that lasts, or
-- the damaged file, that ended the range before, the first cause. A failure
-- that may mend does not stay one: the follower would go on beside a
-- file that the checks kept.
keptFileLasts :: IO a -> IO a
keptFileLasts action =
  action `catch` \(StepFileKept why ended) -> case ended >>= fromException of
    Just halt@(Lasting _) -> throwIO halt
    _ | Just damaged@(DamagedFile _) <- ended >>= fromException -> throwIO damaged
    _ -> throwIO (Lasting (keptFileLine why))

-- | The sentence of a halt that lasts for the file of a step of a merge
-- of the seen set that was kept, given why: a check of
-- 'Haskoin.Indexer.Wallet.Store.discardStep', or the failure of the
-- delete, as the system says it.
keptFileLine :: String -> String
keptFileLine why = "The wallet index kept the file of a step of a merge of the seen set that never committed, since it could not delete it safely: " <> why <> ". The index stops; its next start deletes the file if the manifest does not name it."

-- | A halt that lasts, for a write of the wallet index that failed: why.
lastingWrite :: String -> IO a
lastingWrite why = throwIO (Lasting ("A write of the wallet index failed: " <> why <> " The index stops; its next start goes on from its files."))

-- | An action, with an exception that is not asynchronous given as its
-- sentence; but for a t'Haskoin.Indexer.Files.Damage.DamagedFile', which
-- goes through as a stop does: no later try can pass.
guarded :: IO a -> IO (Either String a)
guarded action =
  try action >>= \case
    Right value -> pure (Right value)
    Left (problem :: SomeException)
      | Just (_ :: SomeAsyncException) <- fromException problem -> throwIO problem
      | Just (_ :: DamagedFile) <- fromException problem -> throwIO problem
      | otherwise -> pure (Left (displayException problem))
