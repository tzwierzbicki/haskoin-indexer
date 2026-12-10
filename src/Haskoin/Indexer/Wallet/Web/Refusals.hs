{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Web.Refusals
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What wallet mode refuses to answer, and the sentence of each refusal.
--
-- == The problem
--
-- A wallet index holds the past of the addresses that it watches, and
-- nothing else. haskoin-wallet takes an empty answer for an address as
-- "never used": it then gives that address out again, and counts its
-- coins as none. An index that answered "empty" for an address that it
-- does not know would lose a user's coins from view, silently. So an
-- answer is given only when it is exact, and a question is refused
-- otherwise, with a reason ('Haskoin.Indexer.Settled.Index.Refusal',
-- which the routes answer with 400 and the reason,
-- "Haskoin.Indexer.Web.Application").
--
-- == The rule for an address
--
-- Each address of a question has a t'Standing'. An address is watched
-- when its script is the wallet's: its key is watched, and its script is
-- the script of the watched addresses of that key
-- ('Haskoin.Indexer.Wallet.Window.isWatchedScript'; "The whole script"
-- there). A key alone is not enough: a stranger's script with the key of
-- a watched address would get the past of that address under its own
-- name.
--
-- * Watched, with its whole past: answered, exactly.
-- * Watched, but the seen set held its key when it entered the window: a
--   folded block paid it, whose past the index does not have (an unknown
--   address, "Haskoin.Indexer.Wallet.Index"). Refused, with the way out.
-- * Its key is the key of watched addresses with different scripts: no
--   record can hold the past of each, and the index counts no output for
--   that key. Refused, whatever the script.
-- * Not watched, and its key is in none of the seen set, the key sets of
--   the blocks of the tip layer, and the key map of the mempool: no block
--   and no transaction of the mempool ever paid it. Answered as an
--   address that was never used, which is exact: the seen set may hold a
--   key that no block paid (a false alarm), never miss one that a block
--   did. These hold every key that a block or the mempool pays, the
--   wallet's included, so a key that they hold refuses a stranger's
--   script, never answers it.
-- * Not watched, otherwise: refused.
--
-- An address with no key, which no output script can pay, is never used
-- either, as in the whole index. A question about several addresses is
-- refused whole when one is, by the first in its order: a part of an
-- answer would look like the whole of it.
--
-- == Transactions and blocks
--
-- A transaction id is answered when the mempool holds it or the wallet
-- keeps its record; left out when it is a left id, as haskoin-store
-- leaves out what it does not hold, so that haskoin-wallet marks it
-- dead; refused otherwise: the index cannot tell an id of the chain that
-- it does not keep from one that the chain does not have. The same for
-- the start of a list at a hash, and for the transactions of a block
-- that is not in the tip layer.
--
-- == During a sync
--
-- Until the first sync of the index, or a new first sync, has ended
-- ('Haskoin.Indexer.Wallet.Index.walletSync'), the index has not read
-- every block of the node's chain: an address whose blocks it has not
-- read would be answered as never used, and a transaction that it has
-- not read as unknown. haskoin-wallet asks @\/health@ first and syncs
-- with no such index, but another client would be misled. So every
-- question about addresses and transactions is refused meanwhile, with
-- one sentence ('syncRefusal'): what runs, how far, in the words of the
-- program's progress lines ("Haskoin.Indexer.Wallet.Follow.Course"), and
-- when it answers. A stop does not end a sync: a later start refuses
-- until the sync has ended. A later start of an index whose sync has
-- ended reads the blocks that came meanwhile, and answers as an index
-- behind the node, which @\/health@ says.
--
-- == What a sentence names
--
-- A refusal names what the client asked, the address or the id, so that
-- a client that asked many knows which one. It goes to the client only:
-- the log names no address and no id.
module Haskoin.Indexer.Wallet.Web.Refusals
  ( -- * Addresses
    Standing (..),
    standingsOf,
    addressRefusal,

    -- * The sentences
    refusedTx,
    refusedStart,
    refusedBlock,
    prunedBlock,
    refusedBlockIds,
    noBlockYet,

    -- * During a sync
    syncRefusal,
  )
where

import Data.ByteString (ByteString)
import Data.Containers.ListUtils (nubOrd)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Set qualified as Set
import Data.Text qualified as T
import Haskoin.Address (Address, addrToText)
import Haskoin.Block.Common (BlockHash, blockHashToHex)
import Haskoin.Indexer.Layers.Mempool (Mempool, addressPool)
import Haskoin.Indexer.Scan.AddressKey (addressScript, scriptKey)
import Haskoin.Indexer.Node.Rpc (NodeFacts (..))
import Haskoin.Indexer.Wallet.Follow.Course (Stage (..), SyncWait (..), WaitReason (..), describeStage, describeSyncWait, nodeDownloads, readingLine)
import Haskoin.Indexer.Wallet.Index (Wallet, WalletSettings (..), WalletSync (..), walletSeen, walletSettingsOf, walletTip, walletUnknown, walletWindow)
import Haskoin.Indexer.Wallet.Node.Kind (newSyncAdvice)
import Haskoin.Indexer.Wallet.Seen.Snapshot (seenAmong)
import Haskoin.Indexer.Wallet.Tip (holdsAny)
import Haskoin.Indexer.Wallet.Web.Published (SyncRun (..))
import Haskoin.Indexer.Wallet.Window (isWatchedScript, sharedAmong)
import Haskoin.Network.Data (Network)
import Haskoin.Transaction.Common (TxHash, txHashToHex)

-- | Where an address stands in wallet mode: see the head of the module.
data Standing
  = -- | watched, with its whole past: answered
    Watched
  | -- | watched, but a block whose past the index does not have paid it:
    -- refused
    PastUnknown
  | -- | its key is the key of watched addresses with different scripts:
    -- refused
    KeyShared
  | -- | not watched, and never paid: answered as an address that was
    -- never used
    NeverUsed
  | -- | not watched, and paid, or not proven never paid: refused
    NotWatched
  deriving (Eq, Show)

-- | The standing of addresses, in their order, from the wallet and the
-- mempool of a moment and the seen set of the wallet's commit
-- ('walletSeen'): one check of the seen set for the keys that neither
-- tells.
standingsOf :: Wallet -> Mempool -> [Address] -> IO (Either String [Standing])
standingsOf wallet mempool addresses = do
  let scripts = map addressScript addresses
      keys = map (fmap scriptKey) scripts
      known = map (maybe (Just NeverUsed) (standingInMemory wallet mempool)) scripts
      asked = nubOrd [key | (Just key, Nothing) <- zip keys known]
  found <- if null asked then pure (Right []) else seenAmong (walletSeen wallet) asked
  pure ((\paid -> zipWith (decided (Set.fromList paid)) keys known) <$> found)
  where
    -- A key that only the seen set tells: paid in a folded block, or never
    decided paid key = fromMaybe (if any (`Set.member` paid) key then NotWatched else NeverUsed)

-- | The standing of the script of an address that the memory tells:
-- 'Nothing' for a script that is not the wallet's, whose key the tip
-- layer and the mempool do not pay or spend, which only the seen set
-- tells. Each derivation of a script that this costs is for a key that
-- the window watches.
standingInMemory :: Wallet -> Mempool -> ByteString -> Maybe Standing
standingInMemory wallet mempool script
  | isWatchedScript (walletSettingsOf wallet).kinds window script = Just (if Map.member key (walletUnknown wallet) then PastUnknown else Watched)
  | not (null (sharedAmong window [key])) = Just KeyShared
  | any (`holdsAny` [key]) (walletTip wallet) || isJust (addressPool mempool key) = Just NotWatched
  | otherwise = Nothing
  where
    window = walletWindow wallet
    key = scriptKey script

-- | The sentence that refuses the first address of a question that is
-- refused, given the standing of each, if one is.
addressRefusal :: Network -> [(Address, Standing)] -> Maybe String
addressRefusal network = \case
  [] -> Nothing
  (address, PastUnknown) : _ -> Just ("The address " <> textOf address <> " is refused: the index read a block that paid it before it watched the address. A new first sync makes it exact again: " <> newSyncAdvice Nothing <> ".")
  (address, KeyShared) : _ -> Just ("The address " <> textOf address <> " is refused: another address of the wallet has the same key in the index, so the indexer cannot tell their payments apart.")
  (address, NotWatched) : _ -> Just ("The address " <> textOf address <> " is refused: the indexer does not watch it, and cannot prove that it was never used. Add the account that holds it.")
  _ : more -> addressRefusal network more
  where
    textOf address = maybe "that the client gave" T.unpack (addrToText network address)

-- | The sentence that refuses a transaction id that the index neither
-- keeps nor left out.
refusedTx :: TxHash -> String
refusedTx txid = "The transaction " <> T.unpack (txHashToHex txid) <> " is refused: the indexer keeps only the transactions of the addresses that it watches, and those of the mempool."

-- | The sentence that refuses the start of a list at a hash that the
-- index cannot place.
refusedStart :: TxHash -> String
refusedStart hash = "The start " <> T.unpack (txHashToHex hash) <> " is refused: the indexer does not know where it is in the chain."

-- | The sentence that refuses the transactions of a block that is not in
-- the tip layer.
refusedBlock :: BlockHash -> String
refusedBlock hash = "The block " <> T.unpack (blockHashToHex hash) <> " is refused: the indexer gives the transactions of its newest blocks only."

-- | The sentence that refuses the transactions of a block that the node
-- no longer holds, with the node's words.
prunedBlock :: BlockHash -> String -> String
prunedBlock hash why = "The block " <> T.unpack (blockHashToHex hash) <> " is refused: the node no longer holds it (" <> why <> ")."

-- | The sentence that refuses the list of the transactions of a block.
refusedBlockIds :: String
refusedBlockIds = "The ids of the transactions of a block are refused: the indexer keeps only the header and the totals of a block. Ask with notx=true."

-- | The sentence that refuses a block when the index has none.
noBlockYet :: String
noBlockYet = "The indexer holds no block yet."

-- | The sentence that refuses a question about addresses or
-- transactions, given the network, the sync of the index that has not
-- ended if one has not, the height of the newest block of the index, -1
-- before the first, and what the node said of itself last, if it said
-- it: 'Nothing', the question is answered, when every sync has ended. The
-- one rule of every route (the head of the module). The sentence says
-- which sync runs; how far it is, as the program says it: how far the
-- index has read of the node's best header ('readingLine'), after the
-- node's download while the index stands at the node's best block and
-- the node downloads the chain ('nodeDownloads'), or else why the index
-- waits ('describeStage'); and when it answers. With nothing from the
-- node yet, it does not say how far. A proposal.
syncRefusal :: Network -> Maybe SyncRun -> Int -> Maybe NodeFacts -> Maybe String
syncRefusal network run newest node = sentence <$> run
  where
    sentence sync = unwords ((opening sync.kind : progress sync.stage) <> ["It answers questions about addresses and transactions once it has the node's chain: /health says when."])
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
