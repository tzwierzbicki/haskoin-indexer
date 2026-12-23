{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Follow.Course
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What the follower of wallet mode does with the node's chain: follow
-- it, undo blocks back to where the two chains part, or wait for a node
-- that is behind (@docs\/design\/wallet\/README.md@, "Wallet mode").
--
-- == The problem
--
-- The node's best block may be the index's newest, above it on the same
-- chain, on another branch, or below it. A node below the index is not
-- always on another branch: a node started with @-reindex@ downloads the
-- chain again from its first block, and one started from an older copy
-- of its folder is days behind. Both programs then give a best block of
-- the index's own chain, far below its folded height, and the journal
-- cannot undo that far: taking such a node for a branch would stop the
-- index for good, for nothing.
--
-- == The rule
--
-- The node's chain work (@chainwork@ of @getblockchaininfo@) decides:
--
-- * less than the work of the last folded block: the node is __behind__.
--   The index waits for it, reads no block, and keeps answering from its
--   blocks, without the node's mempool, which belongs to an older chain
--   ("Haskoin.Indexer.Wallet.Follow.Web"); it prunes the node meanwhile,
--   so that what the node downloads again does not fill the drive
--   ("Haskoin.Indexer.Wallet.Node.Prune",
--   'Haskoin.Indexer.Wallet.Node.Prune.Behind' with 'journalBottom');
-- * else, the two chains part at the highest height where they hold the
--   same block, and the index undoes its blocks above it, through its
--   tip layer and then its journal, and reads the node's from there.
--
-- Above the folded height the node's chain is followed down: when the
-- node takes a block of the tip layer off its chain, its transactions
-- come back to its mempool, and the tip layer must not hold them then.
-- A node that is only behind within the tip layer costs the blocks that
-- it gives again; their ids go to the left ids, and are answered again
-- once the blocks come back.
--
-- Where the follower stands, as the rule puts it, is its t'Stage', which
-- the answers read.
--
-- == A node of the user's that prunes on request
--
-- Each start decides the kind of the node from the node's own setting
-- ("Haskoin.Indexer.Wallet.Node.Kind"), so a node of the user's set to
-- @prune=1@ between two starts is pruned from the next one, with no
-- question: that setting exists only so that a program prunes the node,
-- and setting it is the consent. The start says it once in the log
-- ('pruneNotice'); the node that the indexer runs is pruned with no word,
-- as always.
--
-- == A restart of the node
--
-- A node of the user's may restart under a running program with other
-- settings, or another node may take its place on the same port. The
-- follower takes the node's uptime (@uptime@) with its chain at each
-- look. The uptime of a node that runs grows as the clock does: when it
-- grew otherwise between two looks, by more than the node's whole seconds
-- and the time of the answers explain, less after a restart, more on a
-- node that ran before, the follower takes the node for restarted
-- ('restarted'). It then checks the node again as a start does: its
-- chain ("Haskoin.Indexer.Wallet.Node.Network") and its kind
-- ("Haskoin.Indexer.Wallet.Node.Kind"). A node that the start would
-- refuse ends the follower, with the sentence of the start. The node
-- counts its uptime on the clock of the system, and the indexer the time
-- between two looks on a clock that stops while the computer sleeps:
-- after a sleep, the follower checks a node that did not restart, which
-- costs a few calls.
--
-- == The end of a new first sync
--
-- A new first sync ("Haskoin.Indexer.Wallet.NewSync") carries the ids
-- that the clients may hold from the index before it, apart from the
-- recent ids, so that no read of the mempool names them gone while the
-- chain is read again: a transaction that a block confirmed, named gone
-- because the sync has not read that block yet, would hide a payment.
-- The sync ends ('newSyncEnd') at the first wake, or read of the node's
-- whole mempool, that finds the index at the node's best block, past the
-- height that the index before had read, once the node has every block
-- of its headers and is past its first download, and once the indexer
-- has read the node's whole mempool: no
-- block that it knows is left to read, and a carried id that its mempool
-- holds is not taken for gone. Then the carried ids that nothing holds
-- are named gone, as the recent ids are. Until then, the log says why
-- the sync waits when the reason changes, and how far the index has read
-- every 30 seconds, as during the first sync ('syncWaitLine'): on the
-- node that the indexer runs, which downloads the chain again, every
-- block wakes the follower, and a line at each would make some 900,000
-- on mainnet. The wait for the mempool, which each start has for a
-- moment, goes to no line.
--
-- A node whose chain does not come back to that height, after a
-- reorganisation, or because it stays behind, keeps the sync waiting:
-- the transactions of the index before that it has not read again stay
-- refused, and @\/health@ says so ("Haskoin.Indexer.Wallet.Follow.Web").
--
-- Pure: "Haskoin.Indexer.Wallet.Follow.Chain" and
-- "Haskoin.Indexer.Wallet.Follow" ask the node.
module Haskoin.Indexer.Wallet.Follow.Course
  ( -- * The node's chain
    ChainFacts (..),
    chainFactsOf,

    -- * The rule
    isBehind,
    journalBottom,
    undoable,
    deepForkLine,

    -- * Where the follower stands
    Stage (..),
    behindStage,
    describeStage,
    readingLine,
    caughtUpLine,
    leftLine,
    blocksGoneEnd,

    -- * A node of the user's that prunes on request
    pruneNotice,

    -- * A restart of the node
    Uptime (..),
    uptimeOf,
    restarted,
    restartLine,
    Looks (..),
    afterLook,
    nodeAtStart,
    blocksGoneAt,

    -- * The end of a new first sync
    SyncEnd (..),
    SyncWait (..),
    WaitReason (..),
    newSyncEnd,
    nodeDownloads,
    describeSyncWait,
    syncWaitLine,
    progressSeconds,
    syncEndedLine,
  )
where

import Data.Bifunctor (first)
import Data.Bytewise.Json (Value (..), parseEither, toRealFloat, withObject, (.:))
import Data.IntSet qualified as IntSet
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Block.Common (BlockHash, BlockHeight, blockHashToHex)
import Haskoin.Indexer.Follow.Node (RunBy (..), inFirstDownload)
import Haskoin.Indexer.Managed.Sync (ChainState (..), downloaded)
import Haskoin.Indexer.Node.Rpc (NodeFacts (..))
import Haskoin.Indexer.Wallet.Index (Wallet, newestHeight)
import Haskoin.Indexer.Wallet.Node.Kind (KindRefusal (..), NodeBlocks, NodeKind (..), SyncNode, blocksOf, describeKindRefusal, kindOf, newSyncAdvice)
import Haskoin.Indexer.Wallet.Node.Network (NodeChain, chainRefusal, isChainOf)
import Haskoin.Indexer.Wallet.Store.Small (Carried (..))
import Haskoin.Network.Data (Network)
import Numeric (readHex)

-- | What the node says of its chain in @getblockchaininfo@.
data ChainFacts = ChainFacts
  { -- | its height, its size and how it prunes
    blocks :: !NodeBlocks,
    best :: !BlockHash,
    -- | the work of its chain up to its best block
    work :: !Integer
  }
  deriving (Eq, Show)

-- | The facts of the node's chain from its answer to
-- @getblockchaininfo@, the same fields on both programs.
chainFactsOf :: Value -> Either String ChainFacts
chainFactsOf value = do
  blocks <- blocksOf value
  (best, workText) <- parseEither (withObject "getblockchaininfo" (\info -> (,) <$> info .: "bestblockhash" <*> info .: "chainwork")) value
  work <- hexNumber workText
  pure ChainFacts {blocks, best, work}

-- | A number from its hex, as the node writes the chain work.
hexNumber :: Text -> Either String Integer
hexNumber text = case readHex (T.unpack text) of
  [(number, "")] -> Right number
  _ -> Left ("a chain work that is not hex: " <> T.unpack text)

-- | Whether the node is behind the index, given the chain work up to the
-- last folded block: its chain has less. Never before the first fold.
isBehind :: ChainFacts -> Maybe Integer -> Bool
isBehind facts = maybe False (facts.work <)

-- | The lowest height that the journal can undo, @J@, given the heights
-- of its entries: the bottom of the journal, which is the height from
-- which the node held its blocks at the last prune, since each prune
-- cuts the journal there. 'Nothing' for an empty journal.
journalBottom :: [Int] -> Maybe Int
journalBottom = \case
  [] -> Nothing
  heights -> Just (minimum heights)

-- | Whether the blocks above a height can be undone, given the folded
-- height and the heights of the entries of the journal: those of the tip
-- layer always, the folded ones when the journal holds each.
undoable :: Int -> Int -> [Int] -> Bool
undoable fork folded journal = all (`IntSet.member` IntSet.fromList journal) [fork + 1 .. folded]

-- | Where the follower stands.
data Stage
  = -- | It reads the chain by height from where the index ends to the
    -- node's best block, before it follows the node's notifications: the
    -- first sync, and each start.
    Syncing
  | -- | it follows the node's notifications
    Following
  | -- | The node is behind the index: at this height, with less chain
    -- work than the last folded block. The second height is that of the
    -- newest block that the index holds ('behindStage'). The index waits,
    -- reads no block, answers without the mempool, and prunes the node to
    -- the bottom of its journal as it climbs.
    NodeBehind !Int !Int
  | -- | A pruned node lacks its blocks below this height, which a new
    -- first sync reads from the first block: the index waits for the
    -- node to download them again, started with @-reindex@ by the user,
    -- and prunes nothing.
    BlocksGone !Int
  | -- | The node's REST and its RPC name different chains, or its RPC
    -- contradicts itself, under the same best block, twice in a row: the
    -- sentence ("Haskoin.Indexer.Wallet.Follow.Statement.disagreementLine").
    -- The index stays where it is, answers as it stands, and asks again
    -- after a pause.
    NodeDisagrees !String
  | -- | The follower ended for good, for this reason: the answers stay
    -- those of its last state.
    Ended !String
  deriving (Eq, Show)

-- | The stage of a node behind the index, given the node's height and
-- the wallet of the index: with the height of the newest block that the
-- index holds, which the user compares with the node's height. The last
-- fold decides that the node is behind ('isBehind'), but the blocks of
-- the tip layer above it are the index's too: its answers hold them.
behindStage :: Int -> Wallet n -> Stage
behindStage node wallet = NodeBehind node (newestHeight wallet)

-- | A sentence that says where the follower stands.
describeStage :: Stage -> String
describeStage = \case
  Syncing -> "The wallet index reads the node's chain."
  Following -> "The wallet index follows the node."
  NodeBehind node folded -> "The node is behind the index (its height " <> show node <> ", the index's " <> show folded <> "). The index waits for it."
  BlocksGone lowest -> "The node has deleted its blocks below height " <> show lowest <> ", and the new first sync reads every block: start the node again with -reindex, which downloads them again. The index waits for it."
  NodeDisagrees why -> why <> " The index stays where it is, and asks the node again after a pause."
  Ended why -> "The wallet index stopped. " <> why

-- | The line of the program that says how far the wallet index has read
-- the node's chain, given the height of its newest block, -1 before the
-- first, and the height of the node's best block.
readingLine :: Int -> Int -> String
readingLine newest node
  | newest < 0 = "The wallet index reads the node's chain, up to block " <> show node <> "."
  | otherwise = "The wallet index has read up to block " <> show newest <> " of " <> show node <> "."

-- | The line of the program once the wallet index has read the node's
-- chain, given the height of its newest block.
caughtUpLine :: Int -> String
caughtUpLine newest = "The wallet index has the node's chain, up to block " <> show newest <> ", and follows the node."

-- | The line of a step that undid blocks of the index, given the fork
-- (the highest height that the index and the node's chain share), the
-- index's newest height before the step, and the node's best block and
-- its height: how many blocks left the index's chain, at which heights,
-- and the node's best block now. 'Nothing' when no block left. Also for
-- one block that the node replaced at its height, the ordinary race of
-- two miners, as the whole index writes a line for each block that leaves
-- its chain ("Haskoin.Indexer.Follow.Loop"): the answers took back a
-- confirmation that they gave, and the line says why.
leftLine :: Int -> Int -> BlockHash -> Int -> Maybe String
leftLine fork newest best height
  | count <= 0 = Nothing
  | otherwise = Just (blocks <> " left the index's chain, " <> heights <> ": the node's best block is now " <> T.unpack (blockHashToHex best) <> ", at height " <> show height <> ".")
  where
    count = newest - fork
    blocks = if count == 1 then "1 block" else show count <> " blocks"
    heights = if count == 1 then "at height " <> show newest else "at heights " <> show (fork + 1) <> " to " <> show newest

-- | The end of the follower when the node deleted a block that the index
-- has not read, given the words that start a new first sync
-- ('newSyncAdvice'), the node, when the follower knows it, and the
-- sentence of the reading on it.
blocksGoneEnd :: String -> Maybe SyncNode -> String -> String
blocksGoneEnd advice node deleted = deleted <> " The index has not read it, and needs a new first sync: " <> newSyncAdvice advice node <> "."

-- | The node's uptime at a look: its whole seconds since it started,
-- and when the indexer asked and when the answer came, on its monotonic
-- clock. The node counted its seconds at a moment between the two.
data Uptime = Uptime
  { seconds :: !Double,
    asked :: !Double,
    answered :: !Double
  }
  deriving (Eq, Show)

-- | The node's seconds since it started, from its answer to @uptime@.
uptimeOf :: Value -> Either String Double
uptimeOf = \case
  Number seconds -> Right (toRealFloat seconds)
  _ -> Left "the answer to uptime is not a number"

-- | Whether the node restarted between two looks, or another node took
-- its place: its start moved on the indexer's clock by more than one
-- node of the same start can explain. The node counts whole seconds
-- from a start that stays where it is, so its uptime grows as the clock
-- between the moments it counted them, within less than a second; each
-- of those moments lies between the ask and the answer of its look.
-- The start moves, by the asks, less than 1 second plus the time that
-- the earlier answer took, forward, and plus the time that the later one
-- took, backward. A move of that or more is another start. A node
-- replaced 3 seconds after the old one started, plus the time of the two
-- answers, always shows; one replaced 2 seconds after shows but for a
-- chance about the time of the answers in a second. A slow answer, whose
-- time counts, is no restart. The rule of a fixed margin that this one
-- replaces, 5 seconds, missed a node replaced up to 6 seconds after the
-- old one started. A failure to reach the node between the looks changes
-- nothing: the same node, back, has the same start. See the head of the
-- module.
restarted :: Uptime -> Uptime -> Bool
restarted before now = moved >= 1 + took before || moved <= -(1 + took now)
  where
    moved = (now.asked - before.asked) - (now.seconds - before.seconds)
    took uptime = uptime.answered - uptime.asked

-- | The line of the log when the follower takes the node for restarted.
restartLine :: String
restartLine = "The node restarted, or another node answers in its place: the indexer checks its network and its kind again, as at a start."

-- | Whether the follower looks at the node by itself, with no
-- notification. After a restart of the node, or another node in its
-- place, the notifications may come from another node than the RPC
-- that answers: a proxy or a balancer in front of two nodes, or a port
-- that another node took during a restart. A look then left the index on
-- the chain of the node that answered, until the next notification: on
-- mainnet, up to a block interval. So the follower looks again after a
-- pause, until two looks in a row end at the same best block, and then
-- waits for the notifications again: a quiet node costs nothing more
-- once it answers the same twice.
data Looks
  = -- | the follower waits for the notifications
    Heard
  | -- | it looks again after a pause: the best block where the last look
    -- ended, none before the first look
    LookAgain !(Maybe BlockHash)
  deriving (Eq, Show)

-- | The looks after a look that ended at the node's best block, given
-- that block: two looks in a row that end at the same block end the
-- looks.
afterLook :: Looks -> BlockHash -> Looks
afterLook looks best = case looks of
  LookAgain (Just before) | before == best -> Heard
  LookAgain _ -> LookAgain (Just best)
  Heard -> Heard

-- | What the follower does with the node at its start, and again after
-- a restart of the node, given the words that start a new first sync
-- ('newSyncAdvice'), the network of the index, how the node is named, the
-- folded height, whether the node's REST answers, and what
-- the node says of its chain and of its blocks: the node's kind, or the
-- sentence that refuses it, the one of the start of the program. A node
-- of another network is refused whatever its kind, with the remedy of
-- who runs it ('chainRefusal').
nodeAtStart :: RunBy -> String -> Network n -> String -> Maybe BlockHeight -> Bool -> NodeChain -> NodeBlocks -> Either String NodeKind
nodeAtStart runBy advice network node folded rest chain blocks =
  maybe (first (describeKindRefusal advice) (kindOf folded rest blocks)) Left (chainRefusal runBy network node chain)

-- | The lowest height of the blocks of a pruned node of the user's that
-- lacks the first blocks of a new first sync, which the follower waits
-- for at its start ('BlocksGone'), given what 'nodeAtStart' is given and
-- who runs the node: 'Nothing' for any other node. A node of another
-- network is never waited for: 'nodeAtStart' refuses it. The node that
-- the indexer runs gets @-reindex@ from the indexer, and a start refuses
-- it if it lacks them.
blocksGoneAt :: RunBy -> Network n -> String -> Maybe BlockHeight -> Bool -> NodeChain -> NodeBlocks -> Maybe Int
blocksGoneAt runBy network _ folded rest chain blocks = case (runBy, isChainOf network chain, kindOf folded rest blocks) of
  (RunByUser, True, Left (FirstBlocksGone lowest)) -> Just (fromIntegral lowest)
  _ -> Nothing

-- | The line that a start logs when it may prune a node that the indexer
-- did not start itself, given who runs the node and its kind: a node of
-- the user's that prunes on request. None for the node that the indexer
-- runs, nor for a node that keeps its blocks. See the head of the
-- module.
pruneNotice :: RunBy -> NodeKind -> Maybe String
pruneNotice runBy kind = case (runBy, kind) of
  (RunByUser, PrunesByHand) -> Just "The node of --node prunes on request (prune=1): the indexer deletes the node's blocks that the index has read and folded."
  _ -> Nothing

-- | What the follower does about a new first sync after a wake that left
-- the index at the node's best block.
data SyncEnd
  = -- | none runs
    NoNewSync
  | -- | it ends now
    SyncEnds
  | -- | it waits, for this reason
    SyncWaits !SyncWait
  | -- | it waits for the whole mempool of the node, which every start
    -- reads a moment after its first blocks: nothing to tell
    SyncWaitsForMempool
  deriving (Eq, Show)

-- | Whether a new first sync ends ('SyncEnd'), given the network of the
-- node, the height of the newest block of the index, the ids that the
-- sync carries, whether another mark says that a sync runs (the field
-- @reindex@ of the mode file, or the mark of the first sync of the
-- index), whether the indexer has the node's whole mempool, and how far
-- the node is. A sync that carries no id more ends at the node's best
-- block: the ids went to the recent ids before a stop that left the
-- mark. The first sync of an index ends by the same rule, with no id.
newSyncEnd :: Network n -> Int -> Maybe Carried -> Bool -> Bool -> ChainState -> SyncEnd
newSyncEnd network newest carried marked whole node = case carried of
  Nothing | not marked -> NoNewSync
  Just c
    | newest < c.reach -> SyncWaits (waiting (BelowBefore c.reach))
  _
    | node.blocks /= newest || node.headers /= node.blocks || not (downloaded network node) -> SyncWaits (waiting NodeNotWhole)
    | not whole -> SyncWaitsForMempool
    | otherwise -> SyncEnds
  where
    waiting why = SyncWait {why, newest, bestHeader = node.headers}

-- | Why a new first sync has not ended, and how far it stands.
data SyncWait = SyncWait
  { why :: !WaitReason,
    -- | the height of the newest block of the index
    newest :: !Int,
    -- | the height of the node's best header
    bestHeader :: !Int
  }
  deriving (Eq, Show)

-- | Why a new first sync waits: what changes the line of the log.
data WaitReason
  = -- | the index has not read the chain to this height, which the index
    -- before it had read: the ids that it carries wait
    BelowBefore !Int
  | -- | the index is below the node's best block, or the node lacks
    -- blocks of its headers, or is in its first download
    NodeNotWhole
  | -- | the node downloads the chain ('nodeDownloads'), at any start
    NodeDownloads
  deriving (Eq, Show)

-- | Whether the node downloads the chain, so that the index, at the
-- node's best block, does not have the chain yet, given what the node
-- says of itself and the height of the newest block of the index: the
-- node is in its first download ('inFirstDownload'), or has headers more
-- than 3 blocks above the index, the most that @\/health@ allows. Until it
-- is false, the log of a start says why it waits instead of that the
-- index has the node's chain: on the node of the indexer, at a first
-- start, for as long as the first download takes.
nodeDownloads :: Network n -> NodeFacts -> Int -> Bool
nodeDownloads network facts newest =
  inFirstDownload network facts || fromIntegral facts.headers > newest + 3

-- | The sentence of the reason of a wait.
describeSyncWait :: SyncWait -> String
describeSyncWait wait = case wait.why of
  BelowBefore reach -> "The new first sync has read the node's chain to height " <> show wait.newest <> ", below the height " <> show reach <> " that the index before it had read: the transactions of the index before it that no block read since holds are refused until the node's chain reaches that height."
  NodeNotWhole -> "The new first sync has read the node's chain to height " <> show wait.newest <> ", and ends once it has read the node's best block, from a node that has every block of its headers, past its first download."
  NodeDownloads -> "The node downloads the chain: the wallet index reads each block that the node gets, and has the node's chain once the download ends."

-- | The seconds between two lines that say how far a sync has read: the
-- first sync of wallet mode, a new first sync that waits, and the node's
-- download ('NodeDownloads').
progressSeconds :: Double
progressSeconds = 30

-- | What the log says of a new first sync that waits, given the reason
-- that it told last with the second when it told a line (of a monotonic
-- clock), and the second now: the sentence of the reason when it differs
-- from the last ('describeSyncWait'); else, 'progressSeconds' after the
-- last line, how far the index has read, in the line of the first sync
-- ('readingLine'); else nothing. With what to remember for the next.
syncWaitLine :: Maybe (WaitReason, Double) -> Double -> SyncWait -> (Maybe (WaitReason, Double), Maybe String)
syncWaitLine told now wait = case told of
  Just (why, at)
    | why == wait.why ->
        if now - at >= progressSeconds
          then (Just (why, now), Just (readingLine wait.newest wait.bestHeader))
          else (told, Nothing)
  _ -> (Just (wait.why, now), Just (describeSyncWait wait))

-- | Why the follower ends when the node's chain parts from the index's
-- below what it can undo ('undoable'), given the words that start a new
-- first sync ('newSyncAdvice'), the node, when the follower knows it, and
-- the height of the last block of both. A new first sync reads the
-- node's chain again.
deepForkLine :: String -> Maybe SyncNode -> Int -> String
deepForkLine advice node fork = "The node's chain parts from the index's above height " <> show fork <> ", below the folds that the index can undo. The index needs a new first sync: " <> newSyncAdvice advice node <> "."

-- | The line of the log at the end of a new first sync, given the height
-- of the newest block of the index.
syncEndedLine :: Int -> String
syncEndedLine newest = "The new first sync has read the node's whole chain, to height " <> show newest <> ": it has ended."
