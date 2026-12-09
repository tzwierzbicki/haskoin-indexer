{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Follow.Course
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What the follower of wallet mode does with the node's chain: follow
-- it, undo blocks back to where the two chains part, or wait for a node
-- that is behind (@architecture.md@, "Wallet mode").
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
-- grew otherwise between two looks, less after a restart, more on a node
-- that ran before, the follower takes the node for restarted
-- ('restarted'). It then checks the node again as a start does: its
-- chain ("Haskoin.Indexer.Wallet.Node.Network") and its kind
-- ("Haskoin.Indexer.Wallet.Node.Kind"). A node that the start would
-- refuse ends the follower, with the sentence of the start. The node
-- counts its uptime on the clock of the system, and the indexer the time
-- between two looks on a clock that stops while the computer sleeps:
-- after a sleep, the follower checks a node that did not restart, which
-- costs a few calls.
--
-- Pure: "Haskoin.Indexer.Wallet.Follow.Chain" asks the node.
module Haskoin.Indexer.Wallet.Follow.Course
  ( -- * The node's chain
    ChainFacts (..),
    chainFactsOf,

    -- * The rule
    isBehind,
    journalBottom,
    undoable,

    -- * Where the follower stands
    Stage (..),
    behindStage,
    describeStage,
    readingLine,
    caughtUpLine,

    -- * A node of the user's that prunes on request
    pruneNotice,

    -- * A restart of the node
    Uptime (..),
    uptimeOf,
    restarted,
    restartLine,
    nodeAtStart,
  )
where

import Data.Aeson (Value (..), withObject, (.:))
import Data.Aeson.Types (parseEither)
import Data.IntSet qualified as IntSet
import Data.Text (Text)
import Data.Text qualified as T
import Data.Bifunctor (first)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Follow.Node (RunBy (..))
import Haskoin.Indexer.Wallet.Index (Wallet, newestHeight)
import Haskoin.Indexer.Wallet.Node.Kind (NodeBlocks, NodeKind (..), blocksOf, describeKindRefusal, kindOf)
import Haskoin.Indexer.Wallet.Node.Network (NodeChain, chainRefusal)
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
  | -- | The follower ended for good, for this reason: the answers stay
    -- those of its last state.
    Ended !String
  deriving (Eq, Show)

-- | The stage of a node behind the index, given the node's height and
-- the wallet of the index: with the height of the newest block that the
-- index holds, which the user compares with the node's height. The last
-- fold decides that the node is behind ('isBehind'), but the blocks of
-- the tip layer above it are the index's too: its answers hold them.
behindStage :: Int -> Wallet -> Stage
behindStage node wallet = NodeBehind node (newestHeight wallet)

-- | A sentence that says where the follower stands. A proposal.
describeStage :: Stage -> String
describeStage = \case
  Syncing -> "The wallet index reads the node's chain."
  Following -> "The wallet index follows the node."
  NodeBehind node folded -> "The node is behind the index (its height " <> show node <> ", the index's " <> show folded <> "). The index waits for it."
  Ended why -> "The wallet index stopped. " <> why

-- | The line of the program that says how far the wallet index has read
-- the node's chain, given the height of its newest block, -1 before the
-- first, and the height of the node's best block. A proposal.
readingLine :: Int -> Int -> String
readingLine newest node
  | newest < 0 = "The wallet index reads the node's chain: blocks 0 to " <> show node <> "."
  | otherwise = "The wallet index has read blocks 0 to " <> show newest <> " of 0 to " <> show node <> "."

-- | The line of the program once the wallet index has read the node's
-- chain, given the height of its newest block. A proposal.
caughtUpLine :: Int -> String
caughtUpLine newest = "The wallet index has the node's chain: blocks 0 to " <> show newest <> ". It follows the node."

-- | The node's uptime at a look: its seconds since it started, and the
-- second of the look on the monotonic clock of the indexer.
data Uptime = Uptime
  { seconds :: !Double,
    at :: !Double
  }
  deriving (Eq, Show)

-- | The node's seconds since it started, from its answer to @uptime@.
uptimeOf :: Value -> Either String Double
uptimeOf = \case
  Number seconds -> Right (realToFrac seconds)
  _ -> Left "the answer to uptime is not a number"

-- | Whether the node restarted between two looks, or another node took
-- its place: its uptime grew more or less than the time between them,
-- by more than 5 seconds. The node counts whole seconds, so 1 second
-- apart is rounding; the rest leaves room for a slow answer, or a pause
-- of the indexer between the answer and its clock. A smaller margin
-- would take a slow answer for a restart, and run the start again; this
-- one misses only the restart of a node that had run less than 5
-- seconds at the earlier look. See the head of the module.
restarted :: Uptime -> Uptime -> Bool
restarted before now = abs ((now.seconds - before.seconds) - (now.at - before.at)) > 5

-- | The line of the log when the follower takes the node for restarted.
-- A proposal.
restartLine :: String
restartLine = "The node restarted, or another node answers in its place: the indexer checks its network and its kind again, as at a start."

-- | What the follower does with the node at its start, and again after
-- a restart of the node, given the network of the index, how the node is
-- named, the folded height, whether the node's REST answers, and what
-- the node says of its chain and of its blocks: the node's kind, or the
-- sentence that refuses it, the one of the start of the program. A node
-- of another network is refused whatever its kind.
nodeAtStart :: Network -> String -> Maybe BlockHeight -> Bool -> NodeChain -> NodeBlocks -> Either String NodeKind
nodeAtStart network node folded rest chain blocks =
  maybe (first describeKindRefusal (kindOf folded rest blocks)) Left (chainRefusal network node chain)

-- | The line that a start logs when it may prune a node that the indexer
-- did not start itself, given who runs the node and its kind: a node of
-- the user's that prunes on request. None for the node that the indexer
-- runs, nor for a node that keeps its blocks. See the head of the
-- module.
pruneNotice :: RunBy -> NodeKind -> Maybe String
pruneNotice runBy kind = case (runBy, kind) of
  (RunByUser, PrunesByHand) -> Just "The node of --node prunes on request (prune=1): the indexer deletes the node's blocks that the index has read and folded."
  _ -> Nothing
