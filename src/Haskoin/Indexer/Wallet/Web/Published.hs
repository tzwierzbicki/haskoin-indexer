{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Web.Published
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What the answers of wallet mode read at one moment, t'Published', which
-- the follower builds; what the program gives them once, t'Serving'; and
-- the report of @\/health@ that follows from both.
--
-- == The problem
--
-- The answers of the whole index read one value of its layers
-- ("Haskoin.Indexer.Web.Answers"). Wallet mode has its own parts: a
-- t'Wallet' (its store with the seen set of its commit, its tip layer,
-- its window), the mempool layer of the whole index, and what it says of
-- itself in @\/health@: the addresses that it refuses, and a first sync
-- that runs; and a sync that has not ended, during which the answers
-- refuse the questions about addresses and transactions
-- ("Haskoin.Indexer.Wallet.Web.Refusals"). A question must read all of them as they were at one
-- moment, or its answer could join two states of the chain. It also asks
-- the node: for @\/health@, to publish a transaction, and for the blocks
-- of its tip layer, through REST.
--
-- == The design
--
-- t'Published' holds the parts of one moment, each a value that its own
-- module gives, with strict fields. The follower does not keep it: it
-- keeps a value of its own in the readers of the wallet index, a
-- t'Haskoin.Indexer.Wallet.Index.Readers', and gives the function that
-- picks a t'Published' in that value
-- ('Haskoin.Indexer.Wallet.Web.Answers.walletSource'). Each question
-- picks one inside 'Haskoin.Indexer.Wallet.Index.withReader': the files
-- of its wallet's store, with the seen set of their commit
-- ('Haskoin.Indexer.Wallet.Index.walletSeen'), then stay open, with the
-- answers of their moment, until the question ends, whatever the
-- follower does meanwhile. That covers the whole answer: the routes
-- encode its bytes whole before the question ends
-- ("Haskoin.Indexer.Web.Application"), and no route streams.
--
-- What does not change while the program runs is apart, in t'Serving':
-- the network, and what the answers ask of the node. So the follower
-- builds only what it owns.
--
-- The report of @\/health@ ('walletHealth') reads no file of the store:
-- it takes its moment with 'Haskoin.Indexer.Wallet.Index.peekReaders',
-- and holds nothing.
--
-- == What @\/health@ says
--
-- The report is the one of Haskoin Store 3, as the whole index answers
-- it ("Haskoin.Indexer.Web.Health"), with what wallet mode has of its
-- own, each said with the check that Haskoin Store uses for the same
-- state ('walletReport'):
--
-- * __A first sync, or a new one, that has not ended.__ The answers
--   refuse every question about addresses and transactions until then
--   ("Haskoin.Indexer.Wallet.Web.Refusals"), and a client that waits for
--   a healthy report, as haskoin-wallet does, must not ask before. The
--   report is the one of a Haskoin Store that builds its database: the
--   check @service@, and a check @preparation@, which always fails, in
--   the place of the checks of the node, the blocks and the mempool. Its
--   phase is @bootstrap@ while the index reads the chain,
--   @waiting-for-download@ while the index is at the node's best block
--   and the node downloads the chain, and @waiting-for-node@ while the
--   node does not answer. Its @step@ and its text are the sentence of
--   the sync ('syncSentence'), which is also the start of the refusal:
--   one fact, 'syncing', decides both. A new first sync says why the
--   index is built again (@rebuild@). The checks of the blocks cannot say
--   this state: a sync that has read the node's best block and has not
--   ended is not behind.
-- * __The read of the blocks of a start__, before the index follows the
--   node's notifications: the field @checking@ of the check of the node,
--   which Haskoin Store has for the check of its chain at each start,
--   with the height read and the node's (@course@).
-- * __A follower that ended__: the field @stop@ of that check, with the
--   reason.
-- * __A node behind the index__: the answers leave the node's mempool
--   out, so the check of the mempool says that it is not synced and
--   @restoring@, and haskoin-wallet waits, where it would take its own
--   unconfirmed transactions for forgotten ones.
-- * __A node that disagrees with itself__: the index stays at its best
--   block, and the node's mempool may not fit it, so the check of the
--   mempool says @restoring@ too.
-- * __Pending entries__ of the mempool of wallet mode, which wait out of
--   the answers for an output that they spend: their count is @held@ of
--   the check of the mempool, which says @restoring@ while there is one.
-- * __What only wallet mode has__: a check of a type of the indexer's
--   own, @wallet@, the last of the list. Its data has the count of the
--   addresses that the index refuses, the height of the index in every
--   state, and how far a first sync reads. It
--   never fails. It is degraded, which leaves the report healthy, when
--   the index refuses addresses or its follower has a warning, and its
--   text has a sentence for each. A reader that does not know the type
--   passes over it, as the rules of the format ask, and haskoin-wallet
--   does: it goes on syncing, and stops only on a refusal of an address
--   that it asks.
module Haskoin.Indexer.Wallet.Web.Published
  ( Published (..),
    SyncRun (..),
    Serving (..),
    walletHealth,
    walletReport,
    syncSentence,
    refusedCounts,
    refusedKeys,
    newlyRefused,
    refusedLine,
    refusedWarning,
  )
where

import Data.Bytewise.Json (Value, object, (.=))
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Address (addrToText, scriptToAddressBS)
import Haskoin.Block.Common (BlockHash, BlockHeader (..), BlockHeight)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Follow.Node (NodeState (..), inFirstDownload)
import Haskoin.Indexer.Follow.Node qualified as Node (describeStage)
import Haskoin.Indexer.Layers.Mempool (Mempool, mempoolNetwork, newestTime)
import Haskoin.Indexer.Node.Rpc (NodeFacts (..))
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Wallet.Follow.Course (Stage (..), SyncWait (..), WaitReason (..), describeStage, describeSyncWait, nodeDownloads, readingLine)
import Haskoin.Indexer.Wallet.Index (Wallet, WalletSync (..), newestHeight, walletStore, walletTip, walletUnknown, walletWindow)
import Haskoin.Indexer.Wallet.Node.Kind (newSyncAdvice)
import Haskoin.Indexer.Wallet.Rest.Block (CheckedBlock)
import Haskoin.Indexer.Wallet.Rest.Range (ReadFailure)
import Haskoin.Indexer.Wallet.Store (storeLastEntry)
import Haskoin.Indexer.Wallet.Store.Small (Unknown (..))
import Haskoin.Indexer.Wallet.Tip (TipBlock (..))
import Haskoin.Indexer.Wallet.Window (ownersOf, scriptOfOwner)
import Haskoin.Indexer.Web.Answers (NodeAnswers (..))
import Haskoin.Indexer.Web.Health (Course (..), Moment (..), Tips (..), answers, followChecks, reportOf, serviceCheckOf)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (Net, Network)
import Haskoin.Store.Data (Check (..), CheckStatus (..), Detail (..), Health, PreparationHealth (..), PreparePhase (..))
import Haskoin.Transaction.Common (TxHash)

-- | What the answers of wallet mode read at one moment: see the head of
-- the module. The follower builds it from its own value.
data Published (n :: Net) = Published
  { -- | the wallet of the value given to the readers
    wallet :: !(Wallet n),
    -- | the mempool of the node, as the whole index keeps it
    mempool :: !(Mempool n),
    -- | Whether an id is one of the node's mempool that the answers leave
    -- out, while the node is behind the index; none otherwise. A list
    -- that starts at such an id has no start, and is not refused
    -- ("Haskoin.Indexer.Wallet.Follow.Web").
    heldBack :: !(TxHash -> Bool),
    -- | Where the follower stands, for the checks of the node and of the
    -- mempool of @\/health@: the read of the node's chain by height, at a
    -- first sync and at each start, with the height that it reached and
    -- the node's; the reason of a follower that ended; answers without
    -- the node's mempool.
    course :: !Course,
    -- | a first sync or a new first sync that has not ended, if one has
    -- not: the answers refuse the questions about addresses and
    -- transactions until it has
    syncing :: !(Maybe SyncRun),
    -- | the warnings of the follower, a sentence each: they degrade the
    -- check @wallet@ of @\/health@
    warnings :: ![Text],
    -- | The height of the block that switched the chain of the wallet to
    -- one-minute blocks, if it has, on Bitcoin Cash from May 2027, as
    -- the follower found it for this wallet
    -- ('Haskoin.Indexer.Wallet.View.walletSwitch'): the subsidy of a block
    -- answer and the age limit of @\/health@ follow from it, and no
    -- question searches it.
    switched :: !(Maybe BlockHeight)
  }

-- | A sync of the index that has not ended, at one moment: which one
-- ('Haskoin.Indexer.Wallet.Index.walletSync'), and the stage of the
-- follower, which says why it does not go on when it waits.
data SyncRun = SyncRun
  { kind :: !WalletSync,
    stage :: !Stage
  }
  deriving (Eq, Show)

-- | What the program gives the answers of wallet mode once, for as long
-- as it serves them: see the head of the module.
data Serving (n :: Net) = Serving
  { network :: !(Network n),
    -- | the report of @\/health@ and the hand-over of a transaction, as in
    -- the whole index
    node :: !(NodeAnswers n),
    -- | A block of the tip layer and the outputs that it spends, read and
    -- checked through the node's REST interface
    -- ('Haskoin.Indexer.Wallet.Rest.Range.readBlock'): for
    -- @\/transactions\/block@.
    readBlock :: !(BlockHash -> IO (Either ReadFailure CheckedBlock)),
    -- | what the node said of itself last, if it said it: for the
    -- sentence that refuses a question while a sync has not ended
    nodeFacts :: !(IO (Maybe NodeFacts)),
    -- | the words that tell the user how to start a new first sync, in
    -- the check of the wallet and the refusal of an address
    -- ('Haskoin.Indexer.Wallet.Node.Kind.newSyncAdvice')
    advice :: !String
  }

-- | The report of @\/health@ at one moment: see the head of the module.
walletHealth :: Serving n -> Published n -> IO Health
walletHealth serving published = (\moment -> walletReport serving.advice moment published) <$> serving.node.moment

-- | The report of a moment of the wallet, with what the indexer knows of
-- its node then: the check of the service, then the check of a sync that
-- has not ended, or else the checks of the node, the blocks and the
-- mempool, then the check of the wallet (the head of the module), whose
-- sentences take the words that start a new first sync.
walletReport :: String -> Moment n -> Published n -> Health
walletReport advice moment published =
  reportOf (serviceCheckOf moment : maybe following (pure . preparationCheck moment published) published.syncing <> [walletCheck advice published])
  where
    following = followChecks moment published.course (tipsOf published)

-- | The check @preparation@ of a sync that has not ended: it fails, and
-- says what the index is doing, in the sentence of the sync. The node's
-- best block is the one that the read of the chain last saw, when it
-- reads. The index of coin statistics that Haskoin Store waits for has no
-- like here.
preparationCheck :: Moment n -> Published n -> SyncRun -> Check
preparationCheck moment published run =
  Check
    { status = Failing,
      text = said,
      detail =
        PreparationDetail
          PreparationHealth
            { phase,
              rpc,
              synced = not downloading,
              headers = (.headers) <$> facts,
              blocks = fromIntegral . snd <$> published.course.reading,
              index = Nothing,
              step = Just said,
              problem = if rpc then Nothing else Just (T.pack (Node.describeStage moment.from moment.node.stage)),
              rebuild = case run.kind of
                FirstSyncRuns -> Nothing
                NewSyncRuns -> Just "A new first sync reads the whole chain again, from its first block."
            }
    }
  where
    facts = moment.node.facts
    newest = newestHeight published.wallet
    rpc = answers moment.node
    downloading = any (inFirstDownload moment.network) facts
    said = maybe "" T.pack (syncSentence moment.network (Just run) newest facts)
    phase
      | not rpc = PrepareWaitingForNode
      | run.stage == Following, any (\known -> nodeDownloads moment.network known newest) facts = PrepareWaitingForDownload
      | otherwise = PrepareBootstrap

-- | The check @wallet@, of the indexer's own: the count of the addresses
-- that the index refuses and how far a first sync reads, in its data. It
-- is degraded when the index refuses addresses or the follower has a
-- warning, with a sentence for each, and never fails.
walletCheck :: String -> Published n -> Check
walletCheck advice published =
  Check
    { status = if null warnings then Passing else Degraded,
      text = if null warnings then "The wallet index answers for every address that it watches." else T.unwords warnings,
      detail = OtherDetail "wallet" (walletData published)
    }
  where
    warnings = published.warnings <> walletWarnings advice published

-- | The sentence of a sync of the index that has not ended, given the
-- network, that sync if one has not, the height of the newest block of
-- the index, -1 before the first, and what the node said of itself last,
-- if it said it: 'Nothing' when every sync has ended. It says which sync
-- runs, and how far it is, as the program says it: how far the index has
-- read of the node's best header ('readingLine'), after the node's
-- download while the index stands at the node's best block and the node
-- downloads the chain ('nodeDownloads'), or else why the index waits
-- ('describeStage'). With nothing from the node yet, it does not say how
-- far. The step of the check @preparation@ of @\/health@ and the start
-- of the refusal of a question ('Haskoin.Indexer.Wallet.Web.Refusals.syncRefusal'): one
-- source, so that the two never disagree.
syncSentence :: Network n -> Maybe SyncRun -> Int -> Maybe NodeFacts -> Maybe String
syncSentence network run newest node = sentence <$> run
  where
    sentence sync = unwords (opening sync.kind : progress sync.stage)
    opening = \case
      FirstSyncRuns -> "The wallet index is in its first sync."
      NewSyncRuns -> "The wallet index is in a new first sync."
    progress = \case
      Syncing -> reading False
      Following -> reading True
      waiting -> [describeStage waiting]
    -- At the node's best block, the node's download says why the index
    -- does not have the chain yet
    reading atBest = case node of
      Nothing -> []
      Just facts ->
        let best = max newest (fromIntegral facts.headers)
         in [describeSyncWait SyncWait {why = NodeDownloads, newest, bestHeader = best} | atBest && nodeDownloads network facts newest] <> [readingLine newest best]

-- | The tips that the checks read: the newest block of the wallet, and
-- the newest transaction of the mempool. A wallet that has no block yet,
-- at a first sync or a new one, stands at the first block of the chain,
-- as haskoin-store does before it reads a block: height 0 and the time
-- of that block. The time 0 would make the report say that the last
-- block is some 20,000 days old.
tipsOf :: Published n -> Tips
tipsOf published =
  Tips
    { height = fromIntegral (max 0 (newestHeight published.wallet)),
      blockTime = case times of
        newest : _ -> newest
        [] -> network.genesisHeader.timestamp,
      faster = isJust published.switched,
      txTime = newestTime published.mempool
    }
  where
    network = mempoolNetwork published.mempool
    -- The time of the newest block: of the tip layer, or of the last
    -- block of the store when the layer has none
    times = case reverse (walletTip published.wallet) of
      [] -> [entry.header.timestamp | Just entry <- [storeLastEntry (walletStore published.wallet)]]
      newest : _ -> [newest.entry.header.timestamp]

-- | The warnings of wallet mode for the addresses that it refuses, by
-- their reason, a sentence each, given the words that start a new first
-- sync.
walletWarnings :: String -> Published n -> [Text]
walletWarnings advice published = [refusedWarning advice deleted <> "." | deleted > 0] <> [sharedWarning shared <> "." | shared > 0]
  where
    (deleted, shared) = refusedCounts published.wallet

-- | The counts of the watched addresses that the index refuses, by the
-- reason of their key, a t'Unknown': those of the keys that the seen set
-- held when they entered the window, and those of the keys that
-- addresses with different scripts have. Each watched address of an
-- unknown key counts: a shared key refuses two or more.
refusedCounts :: Wallet n -> (Int, Int)
refusedCounts wallet = (addressesOf SeenWhenEntered, addressesOf SharedKey)
  where
    addressesOf reason = sum [length (ownersOf (walletWindow wallet) key) | (key, why) <- Map.toList (walletUnknown wallet), why == reason]

-- | The warning of the addresses that the index refuses because blocks
-- that it did not keep paid them, with the way out, in the words that
-- start a new first sync, and its cost.
refusedWarning :: String -> Int -> Text
refusedWarning advice count = T.pack (refused <> " A new first sync makes the index exact again: " <> newSyncAdvice advice Nothing)
  where
    refused = case count of
      1 -> "1 address is refused: the index read a block that paid it before it watched the address."
      _ -> show count <> " addresses are refused: the index read blocks that paid them before it watched the addresses."

-- | The keys of the addresses that the index refuses because blocks that
-- it did not keep paid them.
refusedKeys :: Wallet n -> Set AddressKey
refusedKeys wallet = Map.keysSet (Map.filter (== SeenWhenEntered) (walletUnknown wallet))

-- | The addresses refused since a look that saw these keys
-- ('refusedKeys'): how many, and the first three as text, in the order
-- of their keys. Only the new keys are derived to their addresses, so
-- a look that finds none costs a comparison of sets.
newlyRefused :: forall n. (KnownNetwork n) => Network n -> Wallet n -> Set AddressKey -> (Int, [Text])
newlyRefused _ wallet before = (length owners, take 3 (mapMaybe textOf owners))
  where
    window = walletWindow wallet
    owners = concatMap (ownersOf window) (Set.toAscList (refusedKeys wallet `Set.difference` before))
    textOf owner = do
      plain <- scriptOfOwner window owner
      address <- either (const Nothing) Just (scriptToAddressBS @n plain)
      pure (addrToText address)

-- | The line of the log of addresses that the index refuses because
-- blocks that it did not keep paid them, given how many were refused
-- since the last look and the first ones as text ('newlyRefused'): the
-- address, or how many with the first three, why, and the way out with
-- its cost, as the check of the wallet of @\/health@ says. The follower
-- writes it once
-- at a start, then at each look that finds more, so that a user who
-- reads only the log learns which addresses, and what to do.
refusedLine :: String -> Int -> [Text] -> Maybe Text
refusedLine advice count named
  | count <= 0 = Nothing
  | otherwise = Just (subject <> why <> " A new first sync makes the index exact again: " <> T.pack (newSyncAdvice advice Nothing) <> ".")
  where
    subject = case (count, named) of
      (1, [address]) -> "The address " <> address <> " is refused"
      (1, _) -> "1 address is refused"
      (_, []) -> T.pack (show count) <> " addresses are refused"
      _
        | length named == count -> "The addresses " <> T.intercalate ", " named <> " are refused"
        | otherwise -> T.pack (show count) <> " addresses are refused, among them " <> T.intercalate ", " named
    why
      | count == 1 = ": the index read a block that paid it before it watched the address."
      | otherwise = ": the index read blocks that paid them before it watched the addresses."

-- | The warning of the addresses that the index refuses because another
-- address of the wallet has their key.
sharedWarning :: Int -> Text
sharedWarning = \case
  1 -> "1 address is refused: another address of the wallet has the same key in the index"
  count -> T.pack (show count) <> " addresses are refused: each has the same key in the index as another address of the wallet"

-- | The data of the check @wallet@: the count of the addresses that the
-- index refuses; the height of the newest block of the index, in every
-- stage, @null@ before its first block; and how far the read of the
-- node's chain by height is, at a first sync and at each start, @null@
-- when the index does not read it.
--
-- The height alone lets a client draw how far a first sync is whatever
-- the follower does: the read by height covers the stage
-- 'Haskoin.Indexer.Wallet.Follow.Course.Syncing' only, and the check of
-- the blocks is not in the report until the first sync ends. So a new
-- node's download, during which the index keeps up with the node and the
-- follower is in another stage, gives the height here only. @null@, and
-- not 0, says that no block was read: 0 is the height after block 0.
walletData :: Published n -> Value
walletData published =
  object
    [ "refused-addresses" .= uncurry (+) (refusedCounts published.wallet),
      "height" .= if newest < 0 then Nothing else Just newest,
      "first-sync" .= fmap (\(height, nodeHeight) -> object ["height" .= height, "node-height" .= nodeHeight]) published.course.reading
    ]
  where
    newest = newestHeight published.wallet
