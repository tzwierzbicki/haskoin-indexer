{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Web.Health
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The answer of @GET \/health@: whether haskoin-wallet can rely on the
-- indexer now.
--
-- == The problem
--
-- haskoin-wallet asks @\/health@ before it syncs, sweeps or sends, and
-- goes on only when the answer says that the server is healthy and has the
-- unconfirmed transactions of its node. It must be able to ask the
-- indexer or Haskoin Store with the same code. Haskoin Store 3 answers a
-- list of checks, each with a type, a state (passing, degraded, failing),
-- a text for people and data for programs: t'Haskoin.Store.Data.Health'
-- of haskoin-core. haskoin-wallet reads the data of the checks that it
-- knows, and puts its own words on them.
--
-- == The answer
--
-- The answer is that type, in the bytes of the encoder of haskoin-core,
-- which is the one of Haskoin Store ("The bytes of the answer" below).
-- Each state of the indexer is said with the check and the data that Haskoin Store uses for the same
-- state, and the indexer leaves out the checks of what it does not have:
-- it has no database, no fleet and no price service, and a reader must
-- not need a check to be there (the rules of the format, in haskoin-core).
-- The whole index answers four checks ('healthOf'):
--
-- * @service@: the version of the indexer, its network and the time.
--   haskoin-wallet reads the network there.
-- * @node@: the node answered its RPC the last time that the indexer
--   asked for its peers and its best header (@rpc@), the indexer hears its
--   notifications (@zmq@), and the node is past its first download
--   (@synced@). Each fails the check when it is false. A regtest node
--   counts as past its download ('inFirstDownload'), as in Haskoin Store:
--   its flag of the first download says only that its best block is more
--   than a day old, and it has no network to be behind.
-- * @blocks@: the best header that the node gave by RPC, and the best
--   block of the layers. The check fails when the index is more than 3
--   blocks behind, when the best block is older than the limit, and while
--   the node's best header is not known, as Haskoin Store does: the index
--   is not measured against its own best block, which would pass whatever
--   the node has. The node's header is asked every 10 s, so a block may
--   come after it: the best header is then that block.
-- * @mempool@: whether the indexer has the node's whole mempool
--   (@synced@), had it once since its start (@primed@), whether the
--   answers may lack transactions that the node's mempool holds
--   (@restoring@, below), and the transactions of a whole read that are
--   still to read (@pending@). It never fails, as in Haskoin Store: an
--   indexer that has every block answers rightly about blocks. The check
--   is degraded, which does not fail the report, when no transaction or
--   block came for longer than a limit, or more than 10,000 transactions
--   are still to read.
--
-- The state of each check is the one that haskoin-core judges from its
-- data ('nodeCheck', 'blocksCheck', 'mempoolCheck'), so that a check
-- never says one thing and holds another. The text of each check is the
-- indexer's own: the texts of haskoin-core name Haskoin Store, its
-- database and its fleet. The text of the report is the one of
-- haskoin-core, except when every check passes ('reportOf'). The text of the check of the node is the
-- sentence of the log for the stage of the node
-- ('Haskoin.Indexer.Follow.Node.describeStage'), which says what to
-- change in the node's settings when the indexer cannot hear it.
--
-- == When the answers may lack unconfirmed transactions
--
-- haskoin-wallet syncs from a store whose checks pass and whose mempool
-- is not @restoring@, even when it is not @synced@. A wallet that syncs
-- while the answers lack one of its unconfirmed transactions takes it for
-- one that the network forgot. So every state in which the indexer
-- answers and its answers may lack a transaction of the node's mempool
-- either fails a check or says @restoring@ (the check @mempool@):
--
-- * The indexer does not hear the node's notifications (@dirty@): the
--   check of the node fails (@zmq@).
-- * It reads the node's whole mempool ('Loading'): at a start, where the
--   answers have no mempool yet, and after a lost message or a new
--   connection, where they keep the mempool before the read, which may
--   lack what the lost messages named: @restoring@ until the read ends.
--   The same stage while the indexer waits for a node that still loads
--   the mempool of its drive, before it reads.
-- * Transactions of the node's mempool wait out of the answers, because
--   an output that they spend was found nowhere (@held@): @restoring@
--   until they join, which the follower of the node brings about at the
--   next block.
-- * Wallet mode leaves the node's mempool out while the node is behind
--   the index, or stands on a chain that the node may have left while
--   the node disagrees with itself, as the t'Course' of the mode says:
--   @restoring@ until it follows the node again.
--
-- Haskoin Store 3 says @restoring@ only from a reorganisation to the end
-- of the next whole read of the node's mempool. The indexer needs no such
-- read: Bitcoin Core names the transactions that come back in its
-- notifications, after the blocks that left, and Bitcoin Cash Node is
-- compared with the indexer after each new best block. Between the step
-- that takes a block off the chain and the next change of the mempool,
-- the answers lack those transactions for a moment, and nothing says it.
-- @synced@ keeps its meaning of Haskoin Store: the indexer has the
-- node's whole mempool and hears its notifications.
--
-- == The bytes of the answer
--
-- 'Haskoin.Indexer.Web.Json.healthJson' writes the report, as the other
-- answers of the routes: the bytes of @toEncoding@ of haskoin-core, in
-- 1.04 µs in place of 2.68 on a healthy report of 1,052 bytes (the head
-- of that module has the measure, and why the texts and the time are
-- written as they are). The indexer once wrote the object of the report
-- and the check @service@ with the 'Data.Bytewise.Json.Encoding' of
-- bytewise, and left the other checks to haskoin-core, because its encoder
-- wrote the time with @formatTime@ (2.9 µs of the 7.7 µs of a report,
-- 2026-12-13); haskoin-core 4.0.0 writes it from the calendar
-- (@isoTime@), and that copy was then slower than haskoin-core: 2.73 µs.
-- The specs compare 'Haskoin.Indexer.Web.Json.healthJson' with
-- haskoin-core on the reports of every stage of the node, with and
-- without what wallet mode adds, at 2,011 times that cross leap days,
-- ends of years, centuries that are no leap years and the year 10000,
-- and on generated reports of every type of check; and they pin whole
-- answers of the route as literals.
--
-- == The limit of the age of the best block
--
-- It is the one of the option @--block-timeout@ when the user gives one,
-- and none for @-1@: t'BlockLimit' holds the three cases. Else it follows
-- the network, with the figures of Haskoin Store ('blockTimeoutOf'): 4
-- hours on Bitcoin, 8 hours on Bitcoin Cash, whose difficulty rule lets
-- miners leave for hours, and 90 minutes on Bitcoin Cash once its blocks
-- are one minute apart, from May 2027: the follower of each mode knows whether its chain
-- has switched ("Haskoin.Indexer.FasterBlocks"), and says so in the
-- t'Tips'. On regtest there is no limit, as in Haskoin Store: its blocks
-- come only when someone asks for them. With no limit, @max-age@ is @-1@.
--
-- The age is never negative: a block dated ahead of the clock is new.
-- Haskoin Store also counts the age of such a block from when it first
-- heard of it. The indexer does not keep that time, so a node that stops
-- getting blocks after one dated ahead fails the check up to 2 hours
-- later than it would there.
--
-- == What a mode adds
--
-- Wallet mode reads the node's blocks at each start before it hears the
-- node's notifications, may stop for good, and leaves the node's mempool
-- out of its answers while the node is behind the index. It says so with
-- a t'Course', which the checks of the node and of the mempool take: the
-- fields @checking@ and @stop@ of the check of the node, which Haskoin
-- Store has for its own start and for a follower that stopped, and a
-- mempool that is not synced or @restoring@. The rest of what wallet mode says is in
-- "Haskoin.Indexer.Wallet.Web.Published".
module Haskoin.Indexer.Web.Health
  ( HealthLimits (..),
    BlockLimit (..),
    readBlockLimit,
    defaultHealthLimits,
    blockTimeoutOf,
    Tips (..),
    Moment (..),
    Course (..),
    onCourse,
    healthOf,
    reportOf,
    serviceCheckOf,
    followChecks,
    answers,
  )
where

import Data.Int (Int64)
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32, Word64)
import Haskoin.Block.Common (BlockHeight)
import Haskoin.Indexer.Follow.Node (BlocksFrom (..), NodeState (..), Stage (..), describeStage, inFirstDownload, pendingTxs)
import Haskoin.Indexer.Networks (NetworkFacts (..), factsOf)
import Haskoin.Indexer.Node.Rpc (NodeFacts (..))
import Haskoin.Network.Data (ChainFamily (..), Net, Network)
import Haskoin.Store.Data (BlocksHealth (..), Check (..), CheckStatus (..), Detail (..), Health (..), MempoolHealth (..), NodeHealth (..), ServiceHealth (..), blocksCheck, blocksLag, mempoolCheck, nodeCheck)
import Haskoin.Store.Data qualified as Store (healthOf)
import Text.Read (readMaybe)

-- | The bounds of the checks that the options of the program set.
data HealthLimits = HealthLimits
  { -- | the most seconds since the best block (@--block-timeout@)
    blockTimeout :: !BlockLimit,
    -- | the most seconds since the last transaction or block before the
    -- check of the mempool is degraded (@--tx-timeout@)
    txTimeout :: !Word64
  }
  deriving (Eq, Show)

-- | The limit of the age of the best block, as the user gave it with
-- @--block-timeout@: the same three cases as @BlockLimit@ of the
-- @Web.State@ of Haskoin Store, which reads its option alike.
data BlockLimit
  = -- | none given: the limit of the network ('blockTimeoutOf'), none on
    -- regtest
    ChainLimit
  | -- | no limit, whatever the network: @-1@
    NoLimit
  | -- | most seconds, whatever the network
    LimitSeconds !Word64
  deriving (Eq, Show)

-- | Reads the value of @--block-timeout@: a whole number of seconds above
-- 0, or @-1@ for no limit. Haskoin Store also takes 0, a limit that every
-- block older than the clock fails; the indexer refuses it, as it refused
-- it before @-1@ existed.
readBlockLimit :: String -> Either String BlockLimit
readBlockLimit text = case readMaybe text :: Maybe Integer of
  Just (-1) -> Right NoLimit
  Just n | n > 0, n <= toInteger (maxBound :: Word64) -> Right (LimitSeconds (fromInteger n))
  _ -> Left "The count of seconds must be a whole number above 0, or -1 for no limit."

-- | The bounds of Haskoin Store: the limit of the network for a block,
-- 30 minutes for a transaction.
defaultHealthLimits :: HealthLimits
defaultHealthLimits = HealthLimits {blockTimeout = ChainLimit, txTimeout = 30 * 60}

-- | The seconds that the best block may be old before the check of the
-- blocks fails, or 'Nothing' for no limit, given whether the next block of
-- the chain is a one-minute block (@faster@ of t'Tips'): the user's limit
-- when there is one, else the one of the network, with the figures of
-- Haskoin Store (@blockTimeoutBy@ and @blockTimeoutAt@ of its
-- @Web.State@, which say where they come from). The age of the best
-- block grows until the next one is found, so the limit is above the
-- longest gap that a working chain shows: 4 hours on Bitcoin, 8 hours on
-- Bitcoin Cash with ten-minute blocks, 90 minutes with one-minute blocks.
-- A regtest chain has no gap to judge: its blocks come when asked for.
blockTimeoutOf :: HealthLimits -> Network n -> Bool -> Maybe Word64
blockTimeoutOf limits network faster = case (limits.blockTimeout, network.chain, faster) of
  (NoLimit, _, _) -> Nothing
  (LimitSeconds limit, _, _) -> Just limit
  (ChainLimit, _, _) | (factsOf network).regtest -> Nothing
  (ChainLimit, BitcoinCash, True) -> Just (90 * 60)
  (ChainLimit, BitcoinCash, False) -> Just (8 * 3600)
  (ChainLimit, Bitcoin, _) -> Just (4 * 3600)

-- | What the layers of a question say of the newest block and
-- transaction.
data Tips = Tips
  { -- | the height of the best block
    height :: !BlockHeight,
    -- | its time, in seconds since 1970
    blockTime :: !Word32,
    -- | Whether the block after the best one is a one-minute block of
    -- Bitcoin Cash: the chain has switched at or below its best block
    -- ("Haskoin.Indexer.FasterBlocks").
    faster :: !Bool,
    -- | the second that the newest transaction of the mempool came, if
    -- the mempool has one
    txTime :: !(Maybe Word64)
  }
  deriving (Eq, Show)

-- | What a report is made from, beside the layers: what the program sets
-- once, and what the indexer knows of its node at one moment.
data Moment (n :: Net) = Moment
  { -- | where the indexer reads the node's new blocks, for the sentence of
    -- the stage
    from :: !BlocksFrom,
    limits :: !HealthLimits,
    network :: !(Network n),
    -- | the version of the indexer
    version :: !Text,
    -- | the moment, in seconds since 1970
    now :: !Word64,
    -- | what the indexer knows of its node then
    node :: !NodeState
  }

-- | Where the follower of a mode stands, for the checks of the node and
-- of the mempool: see the head of the module.
data Course = Course
  { -- | The follower reads the blocks that the node got before the start
    -- of the indexer, and does not follow the node yet: the height that it
    -- has read, of the node's height. The field @checking@ of the check,
    -- which fails it for as long.
    reading :: !(Maybe (Int, Int)),
    -- | why the follower stopped for good, in its own words: the field
    -- @stop@ of the check, which fails it
    stopped :: !(Maybe Text),
    -- | the answers leave the node's mempool out: the mempool is not
    -- synced, whatever the indexer holds of it, and @restoring@
    poolLeftOut :: !Bool,
    -- | The answers stand on a chain that the node may have left: the
    -- follower stays at its best block while the node disagrees with
    -- itself, and the node's mempool, which the answers still read, may
    -- not fit that chain. The mempool is @restoring@.
    chainApart :: !Bool,
    -- | The transactions of the node's mempool that the answers lack
    -- while they wait for an output that they spend, when the mode
    -- counts them itself; 'Nothing' for the count of the follower of the
    -- node (@held@ of t'NodeState'). Wallet mode tries them again at each
    -- change of the mempool, and its count changes then.
    poolHeld :: !(Maybe Int)
  }
  deriving (Eq, Show)

-- | A follower that follows its node, with the node's mempool in its
-- answers, and the count of held transactions of the follower of the
-- node: the whole index, always.
onCourse :: Course
onCourse = Course {reading = Nothing, stopped = Nothing, poolLeftOut = False, chainApart = False, poolHeld = Nothing}

-- | The report of the whole index at a moment, with the tips of its
-- layers: see the head of the module.
healthOf :: Moment n -> Tips -> Health
healthOf moment tips = reportOf (serviceCheckOf moment : followChecks moment onCourse tips)

-- | The report of a list of checks, with its text for people. A report
-- with a check that fails or is degraded has the text of haskoin-core:
-- the state, the types of those checks, and the text of the first. A
-- report whose checks all pass says how far the index is, in the text of
-- the check of the blocks, and that the mempool is not synced when it is
-- not or may lack transactions. The sentences of haskoin-core for that
-- case are not used: they speak of a store, and say that the mempool may
-- lack transactions only after a reorganisation, where the indexer has
-- other reasons (the head of the module).
reportOf :: [Check] -> Health
reportOf checks
  | all passes checks = Health {text = T.unwords ("Healthy." : said), checks}
  | otherwise = Store.healthOf checks
  where
    passes check = check.status == Passing
    said = [check.text | check <- checks, told check.detail]
    told = \case
      BlocksDetail _ -> True
      MempoolDetail mempool -> not mempool.synced || mempool.restoring
      _ -> False

-- | The check @service@: it passes, and says which program answers, for
-- which network, and when. The time is in the data only: the text would
-- format it a second time on every request.
serviceCheckOf :: Moment n -> Check
serviceCheckOf moment =
  Check
    { status = Passing,
      text = "haskoin-indexer " <> moment.version <> " on " <> net <> ".",
      detail = ServiceDetail ServiceHealth {version = moment.version, net, time = moment.now}
    }
  where
    net = T.pack moment.network.name

-- | The checks @node@, @blocks@ and @mempool@ at a moment, given where
-- the follower of the mode stands and the tips of its layers: see the
-- head of the module.
followChecks :: Moment n -> Course -> Tips -> [Check]
followChecks moment course tips =
  [ worded (nodeText moment course) (nodeCheck (nodeHealth moment course)),
    worded (blocksText blocks) (blocksCheck blocks),
    worded (mempoolText moment course mempool) (mempoolCheck mempool)
  ]
  where
    blocks = blocksHealth moment tips
    mempool = mempoolHealth moment course tips

-- | A check that haskoin-core judged, with a text of the indexer in the
-- place of the one of haskoin-core.
worded :: Text -> Check -> Check
worded text check = Check {status = check.status, text, detail = check.detail}

-- | How the indexer stands with its node: the data of the check @node@.
-- A node that gave no answer the last time is not said to download the
-- chain: nothing says so.
nodeHealth :: Moment n -> Course -> NodeHealth
nodeHealth moment course =
  NodeHealth
    { rpc = answers moment.node,
      zmq = hears moment.node.stage course,
      synced = not (any (inFirstDownload moment.network) moment.node.facts),
      stop = course.stopped,
      -- The blocks read, of the node's: those of heights 0 to each height
      checking = (\(height, top) -> (height + 1, top + 1)) <$> course.reading,
      reorganising = False
    }

-- | Whether the node answered its RPC the last time that the indexer
-- asked: it gave its peers and its best header, and its stage is not one
-- of a node that refuses the calls.
answers :: NodeState -> Bool
answers node =
  isJust node.facts && case node.stage of
    NoRpc _ -> False
    Expired _ -> False
    _ -> True

-- | Whether the indexer hears the notifications of its node: it reads
-- the node's whole mempool, which it does once it hears them, or follows
-- them; and its follower has not ended, after which the stage of the node
-- stays the last one, and nothing listens.
hears :: Stage -> Course -> Bool
hears stage course =
  isNothing course.stopped && case stage of
    Loading _ _ -> True
    Following -> True
    _ -> False

-- | The text of the check @node@: why the follower does not follow, when
-- its mode says so, else the sentence of the stage of the node; then what
-- else fails the check.
nodeText :: Moment n -> Course -> Text
nodeText moment course =
  T.unwords $
    [ case (course.stopped, course.reading, moment.node.stage) of
        (Just why, _, _) -> "The indexer no longer follows its node. " <> why
        (_, Just (done, total), _) -> "The indexer does not follow its node yet: it reads the blocks that the node got while the indexer was stopped, at height " <> shown done <> " of " <> shown total <> "."
        (_, _, Following) -> "The indexer follows the node's mempool and blocks."
        -- The node answered, so the sentence of the stage, that the indexer
        -- has not reached it, would be false
        (_, _, Starting) | isJust moment.node.facts -> "The indexer does not hear the notifications of its node yet."
        (_, _, stage) -> T.pack (describeStage moment.from stage)
    ]
      <> ["The RPC of the node did not answer the last time that the indexer asked for its peers and its best header." | hears moment.node.stage course, Nothing <- [moment.node.facts]]
      <> ["The node downloads the chain: its chain is behind the network's, and so is the index." | any (inFirstDownload moment.network) moment.node.facts]

-- | Whether the index has the blocks of its node, and whether its best
-- block is recent: the data of the check @blocks@.
blocksHealth :: Moment n -> Tips -> BlocksHealth
blocksHealth moment tips =
  BlocksHealth
    { headers = max tips.height . (.headers) <$> moment.node.facts,
      blocks = tips.height,
      maxLag = 3,
      age = ageAt moment (fromIntegral tips.blockTime),
      maxAge = blockTimeoutOf moment.limits moment.network tips.faster
    }

-- | The seconds since a time, at a moment: never negative, since a time
-- ahead of the clock is of something that has just happened.
ageAt :: Moment n -> Word64 -> Int64
ageAt moment time = max 0 (fromIntegral moment.now - fromIntegral time)

-- | The text of the check @blocks@: how far the index is, then how old
-- its best block is, each with its limit.
blocksText :: BlocksHealth -> Text
blocksText blocks = T.unwords [lag, "Its best block is " <> seconds blocks.age <> " old, " <> limit <> "."]
  where
    limit = maybe "with no limit" (\most -> "and may be " <> seconds most <> " old") blocks.maxAge
    lag = case (blocks.headers, blocksLag blocks) of
      (Just top, Just behind)
        | behind == 0 -> "The index has every block up to the best header of the node, at height " <> shown top <> "."
        | otherwise -> "The index is at height " <> shown blocks.blocks <> ", " <> shown behind <> " below the best header of the node, and may be " <> shown blocks.maxLag <> " below."
      _ -> "The index is at height " <> shown blocks.blocks <> ", and the indexer does not know the best header of its node."

-- | How the indexer stands with the mempool of its node: the data of the
-- check @mempool@. The mempool is dirty when the indexer neither follows
-- the node's notifications nor reads its whole mempool: it may have
-- missed transactions, and has not read the mempool since. The ids on
-- their way (@known@) are those of a whole read that are not read yet,
-- and those that are held, as Haskoin Store counts them. The answers may
-- lack transactions of the node's mempool (@restoring@) while the whole
-- mempool is read, while transactions are held, and while the course of
-- the mode says so: the head of the module.
mempoolHealth :: Moment n -> Course -> Tips -> MempoolHealth
mempoolHealth moment course tips =
  MempoolHealth
    { synced = heard && node.stage == Following && not course.poolLeftOut,
      primed = node.primed,
      restoring = reading || held > 0 || course.poolLeftOut || course.chainApart,
      dirty = not heard,
      known = pending + held,
      held,
      pending,
      maxPending = 10000,
      age = ageAt moment (maybe blockTime (max blockTime) tips.txTime),
      maxAge = fromIntegral moment.limits.txTimeout
    }
  where
    node = moment.node
    heard = hears node.stage course
    pending = fromIntegral (pendingTxs node)
    held = fromIntegral (fromMaybe node.held course.poolHeld)
    reading = case node.stage of
      Loading _ _ -> True
      _ -> False
    blockTime = fromIntegral tips.blockTime

-- | The text of the check @mempool@: whether the indexer has the node's
-- mempool, then what degrades the check, then the transactions that it
-- could not take.
mempoolText :: Moment n -> Course -> MempoolHealth -> Text
mempoolText moment course mempool =
  T.unwords $
    [ case moment.node.stage of
        _ | mempool.dirty -> "The indexer does not hear the node's new transactions: see the check of the node."
        Following | course.poolLeftOut -> "The answers leave the node's mempool out: the node is behind the index."
        Following | course.chainApart -> "The index stays at its best block while the node disagrees with itself, and the node's mempool may not fit it: see the check of the wallet."
        stage@(Loading _ _) -> T.pack (describeStage moment.from stage) <> " Until it has read them all, the answers may lack transactions of the node's mempool."
        _ -> "The indexer has the node's mempool."
    ]
      <> ["No transaction or block came for " <> seconds mempool.age <> ", more than the " <> seconds mempool.maxAge <> " allowed." | mempool.age > mempool.maxAge]
      <> [shown mempool.pending <> " transactions are still to read, more than the " <> shown mempool.maxPending <> " allowed." | mempool.pending > mempool.maxPending]
      <> [shown mempool.held <> " of its transactions spend outputs that the indexer does not have, and are left out." | mempool.held > 0]

-- | A number in a text.
shown :: (Show a) => a -> Text
shown = T.pack . show

-- | A count of seconds in a text, as a program reads it in the data: not
-- rounded to minutes or hours.
seconds :: (Eq a, Num a, Show a) => a -> Text
seconds 1 = "1 second"
seconds count = shown count <> " seconds"
