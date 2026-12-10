{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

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
-- == What @\/health@ adds
--
-- The checks are those of the whole index ("Haskoin.Indexer.Web.Health"),
-- on the newest block of the wallet. Until the first sync of the index,
-- or a new first sync, has ended, the report is not well, whatever the
-- height: the answers refuse every question about addresses and
-- transactions until then ("Haskoin.Indexer.Wallet.Web.Refusals"), and a
-- client that waits for @ok@, as haskoin-wallet does, must not ask
-- before. Without this, the report was well up to 3 blocks below the
-- node's headers, and while the node's mempool was read, at the end of
-- a sync that the answers still refused. So the check of the blocks
-- allows no block behind then, and fails even at none (@max@ -1), and
-- the warning is the sentence of the sync ('syncSentence'), which is
-- also the start of the refusal: one fact, 'syncing', decides both.
-- haskoin-wallet then says that the index is so many blocks behind the
-- chain, from that check, and shows no warning.
--
-- The addresses that the index refuses change neither @ok@ nor the
-- status: each reason is a sentence in the warnings, and they are also
-- in a field of the indexer's own, @wallet@, for programs, with how far
-- a first sync reads. haskoin-wallet reads neither (@storeIsWell@ reads
-- @ok@ and @redis@), so it goes on syncing, and stops only on a refusal
-- of an address that it asks.
module Haskoin.Indexer.Wallet.Web.Published
  ( Published (..),
    FirstSync (..),
    SyncRun (..),
    Serving (..),
    walletHealth,
    syncSentence,
    refusedCounts,
    refusedKeys,
    newlyRefused,
    refusedLine,
  )
where

import Data.Aeson (Value, object, (.=))
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe, maybeToList)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Address (addrToText, scriptToAddressBS)
import Haskoin.Block.Common (BlockHash, BlockHeader (..))
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Layers.Mempool (Mempool, mempoolNetwork, newestTime)
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Node.Rpc (NodeFacts (..))
import Haskoin.Indexer.Wallet.Follow.Course (Stage (..), SyncWait (..), WaitReason (..), describeStage, describeSyncWait, nodeDownloads, readingLine)
import Haskoin.Indexer.Wallet.Index (Wallet, WalletSync (..), newestHeight, walletStore, walletTip, walletUnknown, walletWindow)
import Haskoin.Indexer.Wallet.Node.Kind (newSyncAdvice)
import Haskoin.Indexer.Wallet.Rest.Block (CheckedBlock)
import Haskoin.Indexer.Wallet.Rest.Range (ReadFailure)
import Haskoin.Indexer.Wallet.Store (storeLastEntry)
import Haskoin.Indexer.Wallet.Store.Small (Unknown (..))
import Haskoin.Indexer.Wallet.Tip (TipBlock (..))
import Haskoin.Indexer.Wallet.Window (ownersOf, scriptOfOwner)
import Haskoin.Indexer.Web.Answers (HealthReport (..), NodeAnswers (..))
import Haskoin.Indexer.Web.Health (Tips (..), warningOf)
import Haskoin.Network.Data (Network (..))
import Haskoin.Store.Data (HealthCheck (..))
import Haskoin.Store.Data qualified as Store
import Haskoin.Transaction.Common (TxHash)

-- | What the answers of wallet mode read at one moment: see the head of
-- the module. The follower builds it from its own value.
data Published = Published
  { -- | the wallet of the value given to the readers
    wallet :: !Wallet,
    -- | the mempool of the node, as the whole index keeps it
    mempool :: !Mempool,
    -- | Whether an id is one of the node's mempool that the answers leave
    -- out, while the node is behind the index; none otherwise. Such an id
    -- is left out of an answer, never refused
    -- ("Haskoin.Indexer.Wallet.Follow.Web").
    heldBack :: !(TxHash -> Bool),
    -- | a first sync that reads the node's chain by height, if one does,
    -- for @\/health@
    firstSync :: !(Maybe FirstSync),
    -- | a first sync or a new first sync that has not ended, if one has
    -- not: the answers refuse the questions about addresses and
    -- transactions until it has
    syncing :: !(Maybe SyncRun),
    -- | the warnings of the follower, a sentence each without its last
    -- period, as "Haskoin.Indexer.Web.Health" writes them
    warnings :: ![Text]
  }

-- | How far a first sync is: the height that it reached, and the height
-- of the node's best block.
data FirstSync = FirstSync
  { height :: !Int,
    nodeHeight :: !Int
  }
  deriving (Eq, Show)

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
data Serving = Serving
  { network :: !Network,
    -- | the report of @\/health@ and the hand-over of a transaction, as in
    -- the whole index
    node :: !NodeAnswers,
    -- | A block of the tip layer and the outputs that it spends, read and
    -- checked through the node's REST interface
    -- ('Haskoin.Indexer.Wallet.Rest.Range.readBlock'): for
    -- @\/transactions\/block@.
    readBlock :: !(BlockHash -> IO (Either ReadFailure CheckedBlock)),
    -- | what the node said of itself last, if it said it: for the
    -- sentence that refuses a question while a sync has not ended
    nodeFacts :: !(IO (Maybe NodeFacts))
  }

-- | The report of @\/health@ at one moment, with the node's report and
-- what the node said of itself last: see the head of the module.
walletHealth :: Serving -> Published -> IO HealthReport
walletHealth serving published = do
  check <- serving.node.report (tipsOf published)
  facts <- serving.nodeFacts
  let sync = syncSentence serving.network published.syncing (newestHeight published.wallet) facts
  pure HealthReport {check = walletCheck published sync check, fields = [("wallet", walletField published)]}

-- | The node's checks with what wallet mode adds, given the sentence of a
-- sync that has not ended, if one has not: the warnings of the wallet,
-- and that sentence, with a check of the blocks that then fails at any
-- height (the head of the module).
walletCheck :: Published -> Maybe String -> HealthCheck -> HealthCheck
walletCheck published sync check =
  HealthCheck
    { blocks = maybe check.blocks (const Store.BlockHealth {headers = check.blocks.headers, blocks = check.blocks.blocks, max = -1}) sync,
      lastBlock = check.lastBlock,
      lastTx = check.lastTx,
      pendingTxs = check.pendingTxs,
      peers = check.peers,
      network = check.network,
      version = check.version,
      time = check.time,
      redis = check.redis,
      database = check.database,
      mempool = check.mempool,
      warnings = check.warnings <> published.warnings <> walletWarnings published <> map warningOf (maybeToList sync)
    }

-- | The sentence of a sync of the index that has not ended, given the
-- network, that sync if one has not, the height of the newest block of
-- the index, -1 before the first, and what the node said of itself last,
-- if it said it: 'Nothing' when every sync has ended. It says which sync
-- runs, and how far it is, as the program says it: how far the index has
-- read of the node's best header ('readingLine'), after the node's
-- download while the index stands at the node's best block and the node
-- downloads the chain ('nodeDownloads'), or else why the index waits
-- ('describeStage'). With nothing from the node yet, it does not say how
-- far. The warning of @\/health@ and the start of the refusal of a
-- question ('Haskoin.Indexer.Wallet.Web.Refusals.syncRefusal'): one
-- source, so that the two never disagree. A proposal.
syncSentence :: Network -> Maybe SyncRun -> Int -> Maybe NodeFacts -> Maybe String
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
tipsOf :: Published -> Tips
tipsOf published =
  Tips
    { height = fromIntegral (max 0 (newestHeight published.wallet)),
      blockTime = maybe (mempoolNetwork published.mempool).genesisHeader.timestamp (\entry -> entry.header.timestamp) newest,
      txTime = newestTime published.mempool
    }
  where
    newest = case reverse (walletTip published.wallet) of
      block : _ -> Just block.entry
      [] -> storeLastEntry (walletStore published.wallet)

-- | The warnings of wallet mode for the addresses that it refuses, by
-- their reason.
walletWarnings :: Published -> [Text]
walletWarnings published = [refusedWarning deleted | deleted > 0] <> [sharedWarning shared | shared > 0]
  where
    (deleted, shared) = refusedCounts published.wallet

-- | The counts of the watched addresses that the index refuses, by the
-- reason of their key, a t'Unknown': those of the keys that the seen set
-- held when they entered the window, and those of the keys that
-- addresses with different scripts have. Each watched address of an
-- unknown key counts: a shared key refuses two or more.
refusedCounts :: Wallet -> (Int, Int)
refusedCounts wallet = (addressesOf SeenWhenEntered, addressesOf SharedKey)
  where
    addressesOf reason = sum [length (ownersOf (walletWindow wallet) key) | (key, why) <- Map.toList (walletUnknown wallet), why == reason]

-- | The warning of the addresses that the index refuses because blocks
-- that it did not keep paid them, with the way out and its cost.
refusedWarning :: Int -> Text
refusedWarning count = T.pack (refused <> " A new first sync makes the index exact again: " <> newSyncAdvice Nothing)
  where
    refused = case count of
      1 -> "1 address is refused: the index read a block that paid it before it watched the address."
      _ -> show count <> " addresses are refused: the index read blocks that paid them before it watched the addresses."

-- | The keys of the addresses that the index refuses because blocks that
-- it did not keep paid them.
refusedKeys :: Wallet -> Set AddressKey
refusedKeys wallet = Map.keysSet (Map.filter (== SeenWhenEntered) (walletUnknown wallet))

-- | The addresses refused since a look that saw these keys
-- ('refusedKeys'): how many, and the first three as text, in the order
-- of their keys. Only the new keys are derived to their addresses, so
-- a look that finds none costs a comparison of sets.
newlyRefused :: Network -> Wallet -> Set AddressKey -> (Int, [Text])
newlyRefused network wallet before = (length owners, take 3 (mapMaybe textOf owners))
  where
    window = walletWindow wallet
    owners = concatMap (ownersOf window) (Set.toAscList (refusedKeys wallet `Set.difference` before))
    textOf owner = do
      plain <- scriptOfOwner window owner
      address <- either (const Nothing) Just (scriptToAddressBS network plain)
      addrToText network address

-- | The line of the log of addresses that the index refuses because
-- blocks that it did not keep paid them, given how many were refused
-- since the last look and the first ones as text ('newlyRefused'): the
-- address, or how many with the first three, why, and the way out with
-- its cost, as the warning of @\/health@ says. The follower writes it once
-- at a start, then at each look that finds more, so that a user who
-- reads only the log learns which addresses, and what to do.
refusedLine :: Int -> [Text] -> Maybe Text
refusedLine count named
  | count <= 0 = Nothing
  | otherwise = Just (subject <> why <> " A new first sync makes the index exact again: " <> T.pack (newSyncAdvice Nothing) <> ".")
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

-- | The field @wallet@ of the report: the count of the addresses that the
-- index refuses, and a first sync that runs.
walletField :: Published -> Value
walletField published =
  object
    [ "refused-addresses" .= uncurry (+) (refusedCounts published.wallet),
      "first-sync" .= fmap (\sync -> object ["height" .= sync.height, "node-height" .= sync.nodeHeight]) published.firstSync
    ]
