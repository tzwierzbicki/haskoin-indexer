{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Web.Answers
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The answers of wallet mode to the routes of haskoin-store that
-- haskoin-wallet asks: the t'Answers' of the whole index, given by a
-- wallet index and its mempool, for the routes, the gate, the limits and
-- the JSON of the whole index ("Haskoin.Indexer.Web.Application").
--
-- == The problem
--
-- For a watched address that is not unknown, each answer must be the
-- answer of the whole index, byte for byte, from a store that keeps the
-- transactions of the wallet only ("Haskoin.Indexer.Wallet.View"). For
-- anything else, an answer must be exact or refused
-- ("Haskoin.Indexer.Wallet.Web.Refusals"), but for the id of a
-- transaction that the index does not hold, which is left out as
-- haskoin-store leaves it out.
--
-- == The design
--
-- Everything that is not the reads of a wallet is the whole index's: the
-- routes and their limits, the order of haskoin-store, the start of a
-- list, with the types t'Limits' and t'From', and the mempool over the
-- chain, with the functions of "Haskoin.Indexer.Answers" ('withMempool',
-- 'pooledTxRefs', 'pooledUnspents', 'withMempoolSpenders' ...). The
-- lists of a wallet are whole, so a page is cut from the whole list:
-- the whole index reads only the page, for addresses of millions of
-- outputs.
--
-- Each route:
--
-- * __Blocks__ (@\/block\/best@, @\/block\/heights@, @\/block\/latest@):
--   from the lines of @blocks.dat@, at every height. The store keeps no
--   coinbase, so a block lists no transaction (@tx@ is empty) and the sum
--   of its outputs but the coinbase's (@outputs@) is 0; haskoin-wallet
--   reads neither. A question for the ids of all the transactions
--   (without @notx@) is refused. The subsidy is the one of the whole
--   index, from where the follower found that the wallet's chain
--   switched to one-minute blocks ("Haskoin.Indexer.FasterBlocks").
-- * __The transactions of a block__: a block of the tip layer only, read
--   again through the node's REST interface; each transaction whole, with
--   the spenders of the outputs of the wallet transactions, from the
--   blocks and the mempool, and no spender for the other outputs, which
--   the wallet does not follow. haskoin-wallet asks blocks among the 100
--   newest for their fees, which a tip layer of 100 blocks or more holds.
-- * __Transactions__ and __raw transactions__: from the mempool, else
--   from the records; an id that neither holds is left out, as
--   haskoin-store and the whole index leave out an id that they do not
--   hold ("Haskoin.Indexer.Wallet.Web.Refusals", \"Transactions and
--   blocks\"). A spender record has no spender on its outputs.
-- * __Addresses__: the balance, the transactions and the unspent outputs
--   of the records of the wallet, with the mempool over them, for the
--   addresses that are answered. The mempool layer is the whole index's,
--   which keys what it holds for an address by the address key alone;
--   of that, an answer takes only what pays or spends the wallet's
--   script ('walletPool').
-- * __A start at a hash__: a transaction of the mempool or of the
--   records, a block of the tip layer, or no start for a left id and for
--   an id of the node's mempool while the node is behind, as the whole
--   index has none for a hash that it does not know; any other hash is
--   refused. A start at a time is the
--   search of haskoin-store over the lines of the wallet.
-- * __Publishing__: a transaction that the records hold is in a block, as
--   the whole index answers; any other goes to the node, which answers at
--   once. Until the follower holds a transaction that the node took, its
--   id is left out, as any id that the index does not hold:
--   haskoin-wallet asks for it again until it is listed.
-- * @\/health@: "Haskoin.Indexer.Wallet.Web.Published".
--
-- Until the first sync of the index, or a new first sync, has ended, the
-- routes of addresses, of transactions, of the transactions of a block,
-- a start at a hash, and publishing are refused, with the sentence of
-- 'syncRefusal' ("During a sync" in
-- "Haskoin.Indexer.Wallet.Web.Refusals"): each could answer from blocks
-- not read yet. The blocks and @\/health@ are answered: a block is
-- answered only once the index has read it, and @\/health@ says how far
-- the sync is.
--
-- == One state for each question
--
-- A question reads one t'Published' from its start to its end: the one
-- that it picks in the follower's value inside
-- 'Haskoin.Indexer.Wallet.Index.withReader' ('walletSource';
-- "Haskoin.Indexer.Wallet.Web.Published"). A slow question holds alive:
-- the follower's value, whose tip layer shares most of its blocks with
-- the newer ones; the files of that wallet's store and of the seen set
-- of its commit, which a later fold or merge deletes from the folder but
-- the system keeps while they are open; and its mempool. It also holds
-- back the first fold after an undo, which waits for the questions on a
-- wallet from before the undo.
module Haskoin.Indexer.Wallet.Web.Answers
  ( walletAnswers,
    walletSource,
    fixedWalletSource,

    -- * The mempool of an address
    walletPool,
  )
where

import Control.Monad (forM, guard, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), throwE)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short qualified as SBS
import Data.Containers.ListUtils (nubOrd, nubOrdOn)
import Data.List (sortBy)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, listToMaybe)
import Data.Ord (Down (..))
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Vector.Unboxed qualified as VU
import Haskoin.Address (Address)
import Haskoin.Block.Common (BlockHash (..), BlockHeader (..), BlockHeight, blockHashToHex, headerHash)
import Haskoin.Indexer.Answers (AnswerTxs (..), From (..), Limits (..), Start (..), TxList (..), chainSpentByMempool, keyOf, limitOf, pooledRaw, pooledTransaction, pooledTxRefs, pooledUnspents, unspentOrder, withMempool, withMempoolSpenders)
import Haskoin.Indexer.Files.Address.Join (newestOfBoth)
import Haskoin.Indexer.Files.Address.Lookup (Page (..), pageOf)
import Haskoin.Indexer.Files.Address.Record (AddressData (..))
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Layers.Mempool (AddressPool (..), Coin (..), Member (..), Mempool, addressPool, hasTx, memberOf, outputOf, spenderOf)
import Haskoin.Indexer.Node.Rest.Client qualified as Rest
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Settled.Blocks (ChainBlock (..))
import Haskoin.Indexer.Settled.FullTxs (FoundTxs (..))
import Haskoin.Indexer.Settled.Index (Failure (..), Lookup, runLookup)
import Haskoin.Indexer.Wallet.Index (Readers, Wallet, WalletSettings (..), newReaders, newestHeight, peekReaders, walletLeft, walletSettingsOf, walletWindow, withReader)
import Haskoin.Indexer.Wallet.Record (Record (..), RecordKind (..))
import Haskoin.Indexer.Wallet.Rest.Range (ReadFailure (..), describeReadFailure)
import Haskoin.Indexer.Wallet.Tip (TipBlock (..))
import Haskoin.Indexer.Wallet.View
import Haskoin.Indexer.Wallet.Web.Published (Published (..), Serving (..), walletHealth)
import Haskoin.Indexer.Wallet.Web.Refusals
import Haskoin.Indexer.Wallet.Window (isWatchedScript)
import Haskoin.Indexer.Web.Answers (Answers (..), NodeAnswers (..), Publication (..), Source (..), reported, searchLastAtOrBefore)
import Haskoin.Indexer.Web.Json (txRefsJson, unspentsJson)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (Network)
import Haskoin.Network.Ticks (blockSubsidy)
import Haskoin.Store.Data (Balance, Spender (..), Transaction, TxRef, Unspent (..), toTransactionWithId)
import Haskoin.Store.WebCommon (StartParam (..))
import Haskoin.Transaction.Common (OutPoint (..), Tx, TxHash (..), txHash)

-- | The answers of one moment: see the head of the module.
walletAnswers :: (KnownNetwork n) => Serving n -> Published n -> Answers n
walletAnswers serving published =
  Answers
    { bestBlock = runLookup . bestOf network published,
      blocksAtHeights = \list -> runLookup . blocksAt network published list,
      latestBlocks = \list -> runLookup (blocksAt network published list (takeWhile (> 0) (take 100 [top, top - 1 ..]))),
      blockTransactions = fmap (fmap (fmap (map Decoded))) . runLookup . synced . blockTransactionsOf serving published,
      transactions = fmap (fmap (map (Found . Decoded))) . runLookup . synced . transactionsOf network published,
      rawTransactions = runLookup . synced . rawOf published,
      balances = runLookup . synced . balancesOf serving published,
      addressTxs = \address -> runLookup . synced . fmap txRefsJson . addressTxsOf serving published address,
      unspents = \addresses -> runLookup . synced . fmap (unspentsJson network) . unspentsOf serving published addresses,
      startOf = runLookup . synced . startOf published,
      health = walletHealth serving published,
      publish = publishOf serving published
    }
  where
    network = serving.network
    synced :: Lookup a -> Lookup a
    synced answer = checkSync serving published >> answer
    top = fromIntegral (max 0 (newestHeight published.wallet)) :: BlockHeight

-- | The answers of the follower's value of now, given the readers that
-- hold it and the function that picks what a question reads in it
-- ("Haskoin.Indexer.Wallet.Web.Published"). A question holds the value
-- until it ends ('withReader'); @\/health@ reads no file of the store,
-- and holds nothing ('peekReaders'). The function must pick the wallet
-- that the readers find in the value: the hold covers that wallet's
-- files, and no other.
walletSource :: (KnownNetwork n) => Serving n -> Readers n a -> (a -> Published n) -> IO (Source n)
walletSource serving readers publishedOf =
  pure
    Source
      { network = serving.network,
        answering = \question -> withReader readers (question . walletAnswers serving . publishedOf),
        healthNow = fmap reported . walletHealth serving . publishedOf =<< peekReaders readers
      }

-- | The same moment for every question, through readers of its own: for
-- a test, or a wallet that does not change.
fixedWalletSource :: (KnownNetwork n) => Serving n -> Published n -> IO (Source n)
fixedWalletSource serving published = newReaders (\p -> p.wallet) published >>= \readers -> walletSource serving readers id

-- | A read of the wallet store or of the seen set, in a lookup: what it
-- cannot read is a file that cannot be read.
fromStore :: IO (Either String a) -> Lookup a
fromStore = ExceptT . fmap (first (Unreadable . ("the wallet index: " <>)))

-- | Refuses the question, with the sentence for the client.
refuse :: String -> Lookup a
refuse = throwE . Refusal

-- | Refuses a question while a sync of the index has not ended
-- ('syncRefusal').
checkSync :: Serving n -> Published n -> Lookup ()
checkSync serving published = do
  facts <- lift serving.nodeFacts
  mapM_ refuse (syncRefusal serving.network published.syncing (newestHeight published.wallet) facts)

-- | The newest block.
bestOf :: (KnownNetwork n) => Network n -> Published n -> TxList -> Lookup ChainBlock
bestOf network published list = do
  let height = newestHeight published.wallet
  when (height < 0) (refuse noBlockYet)
  maybe (refuse noBlockYet) pure . listToMaybe =<< blocksAt network published list [fromIntegral height]

-- | The blocks at heights, in their order, each once, from their lines:
-- see the head of the module.
blocksAt :: (KnownNetwork n) => Network n -> Published n -> TxList -> [BlockHeight] -> Lookup [ChainBlock]
blocksAt network published list heights = do
  when (list == EveryTx) (refuse refusedBlockIds)
  catMaybes <$> forM (nubOrd heights) (\height -> fmap (blockOf height) <$> fromStore (blockLine published.wallet (fromIntegral height)))
  where
    blockOf height entry =
      ChainBlock {height, hash = headerHash entry.header, entry, ids = BS.empty, outputs = 0, subsidy = blockSubsidy network published.switched height}

-- | The transactions of a block of the tip layer: see the head of the
-- module.
blockTransactionsOf :: (KnownNetwork n) => Serving n -> Published n -> BlockHash -> Lookup (Maybe [Transaction n])
blockTransactionsOf serving published hash = case tipBlockOf published.wallet hash of
  Nothing -> refuse (refusedBlock hash)
  Just tip -> do
    block <-
      lift (serving.readBlock hash) >>= \case
        Right block -> pure block
        Left (Failed (Rest.NotFound why)) -> refuse (prunedBlock hash (T.unpack why))
        Left failure -> throwE (Unreadable ("the node did not give block " <> T.unpack (blockHashToHex hash) <> ": " <> describeReadFailure failure))
    txs <- fromStore (blockTxData published.wallet tip block)
    pure (Just [toTransactionWithId txid (overlaid kind txid data') | (txid, kind, data') <- txs])
  where
    overlaid kind txid data' = if kind == Just WalletTx then withMempoolSpenders published.mempool txid data' else data'

-- | The transactions of ids, in their order, each once, without those
-- that neither the mempool nor the records hold: see the head of the
-- module.
transactionsOf :: (KnownNetwork n) => Network n -> Published n -> [TxHash] -> Lookup [Transaction n]
transactionsOf _ published txids = catMaybes <$> forM (nubOrd txids) whole
  where
    whole txid = case pooledTransaction published.mempool txid of
      Just pooled -> pure (Just pooled)
      Nothing ->
        fromStore (walletTxData published.wallet txid) >>= \case
          Just (WalletTx, data') -> pure (Just (toTransactionWithId txid (withMempoolSpenders published.mempool txid data')))
          Just (SpenderRecord, data') -> pure (Just (toTransactionWithId txid data'))
          Nothing -> pure Nothing

-- | The raw transactions of ids, in their order, each once, without
-- those that neither the mempool nor the records hold.
rawOf :: Published n -> [TxHash] -> Lookup [ByteString]
rawOf published txids = catMaybes <$> forM (nubOrd txids) raw
  where
    raw txid = case pooledRaw published.mempool txid of
      Just bytes -> pure (Just bytes)
      Nothing -> fmap (.raw) <$> fromStore (recordOfId published.wallet txid)

-- | Whether a list that starts at an id has no start, and is not
-- refused, as the whole index has no start at a hash that it does not
-- know: a left id, or an id of the node's mempool that the answers leave
-- out while the node is behind the index.
unanswered :: Published n -> TxHash -> Bool
unanswered published txid = Set.member txid (walletLeft published.wallet) || published.heldBack txid

-- | Refuses a question when one of its addresses is refused.
checkAddresses :: (KnownNetwork n) => Serving n -> Published n -> [Address n] -> Lookup ()
checkAddresses serving published addresses = do
  standings <- fromStore (standingsOf published.wallet published.mempool addresses)
  mapM_ refuse (addressRefusal serving.advice serving.network (zip addresses standings))

-- | The balance of each address, in their order, with the mempool over
-- it.
balancesOf :: (KnownNetwork n) => Serving n -> Published n -> [Address n] -> Lookup [Balance n]
balancesOf serving published addresses = do
  checkAddresses serving published addresses
  forM addresses $ \address ->
    withMempool (keyOf address >>= poolOf published) <$> fromStore (addressBalance published.wallet address)

-- | What the mempool of a moment holds for an address of its wallet, by
-- its key.
poolOf :: Published n -> AddressKey -> Maybe AddressPool
poolOf published = walletPool published.wallet published.mempool

-- | What the mempool holds for an address of the wallet, by its key:
-- what the mempool layer holds for the key ('addressPool'), less what
-- pays or spends another script with that key. It keeps the outputs whose
-- script is the wallet's ('isWatchedScript', as the follower counts
-- them), the spends of such outputs, and the transactions that hold one
-- of them; 'Nothing' when none is left. A stranger's script with the key
-- of a watched address then adds nothing to an answer. Each entry costs
-- the derivation of the script of its key's addresses.
walletPool :: Wallet n -> Mempool n -> AddressKey -> Maybe AddressPool
walletPool wallet mempool key = do
  pool <- addressPool mempool key
  let paid = Map.filterWithKey (\outpoint _ -> wallets (outputOf mempool outpoint)) pool.paid
      spent = Map.filterWithKey (\outpoint _ -> wallets (spentCoin outpoint)) pool.spent
      txids = Set.fromList (map (\outpoint -> outpoint.hash) (Map.keys paid) <> [spender.txid | outpoint <- Map.keys spent, Just spender <- [spenderOf mempool outpoint]])
  guard (not (Map.null paid && Map.null spent))
  pure AddressPool {txs = Set.filter (\(_, txid) -> Set.member txid txids) pool.txs, paid, spent}
  where
    wallets = maybe False (\coin -> isWatchedScript (walletSettingsOf wallet).kinds (walletWindow wallet) (SBS.fromShort coin.script))
    -- The output that an input of the mempool spends, as the node gave it
    spentCoin outpoint = do
      spender <- spenderOf mempool outpoint
      member <- memberOf mempool spender.txid
      listToMaybe (drop (fromIntegral spender.index) member.coins)

-- | Where a list that limits want starts, as the whole index places it,
-- or 'Nothing' when the start is a transaction that neither the mempool
-- nor the records hold.
fromOf :: Published n -> Limits -> Lookup (Maybe From)
fromOf published limits = case limits.start of
  Nothing -> pure (Just (From (Just Nothing) (page Nothing)))
  Just (AtBlock height) -> Just . From Nothing . page . fmap lastTx <$> fromStore (blockLine published.wallet (fromIntegral height))
  Just (AtTx txid) -> case memberOf published.mempool txid of
    Just member -> pure (Just (From (Just (Just (Down member.time, txid))) (page Nothing)))
    Nothing -> fmap (\record -> From Nothing (page (Just record.number))) <$> fromStore (recordOfId published.wallet txid)
  where
    page from = Page {from, skip = fromIntegral limits.offset, limit = limitOf limits}
    lastTx entry = entry.firstTx + entry.txCount - 1

-- | The transactions of an address, newest first, as the whole index
-- lists them: those of the mempool, then those of the records.
addressTxsOf :: (KnownNetwork n) => Serving n -> Published n -> Address n -> Limits -> Lookup [TxRef]
addressTxsOf serving published address limits = do
  checkAddresses serving published [address]
  start <- fromOf published limits
  case (,) <$> keyOf address <*> start of
    Nothing -> pure []
    Just (key, From mempoolStart chainPage) -> do
      let pooled = pooledTxRefs mempoolStart (poolOf published key)
          ofChain part = do
            record <- fromStore (addressRecord published.wallet key)
            fromStore (txRefsOf published.wallet (pageOf part id (maybe [] (\found -> VU.toList found.history) record)))
      newestOfBoth (\part -> pure (take part.limit (drop part.skip pooled))) ofChain chainPage

-- | The unspent outputs of addresses, each once, in the order of
-- haskoin-store, then cut by the offset and the limit: those that the
-- mempool pays, then those of the records that the mempool does not
-- spend.
unspentsOf :: (KnownNetwork n) => Serving n -> Published n -> [Address n] -> Limits -> Lookup [Unspent n]
unspentsOf serving published addresses limits = do
  checkAddresses serving published addresses
  start <- fromOf published limits
  case start of
    Nothing -> pure []
    Just (From mempoolStart chainPage) -> do
      let keyed = nubOrdOn fst [(key, address) | address <- addresses, Just key <- [keyOf address]]
          pools = catMaybes [poolOf published key | (key, _) <- keyed]
          pooled = sortBy unspentOrder (concatMap (pooledUnspents published.mempool mempoolStart) pools)
          spentHere = Set.fromList (concatMap chainSpentByMempool pools)
      ofChain <- concat <$> forM keyed (\(_, address) -> fromStore (unspentFrom serving.network published.wallet address chainPage.from))
      let chain = sortBy unspentOrder [output | output <- ofChain, Set.notMember output.outpoint spentHere]
          offset = fromIntegral limits.offset
          shown = take (limitOf limits) (drop offset pooled)
          -- What the outputs of the mempool leave of the offset and of the
          -- limit to the outputs of the chain
          chainOffset = offset - min offset (length pooled)
          chainLimit = limitOf limits - length shown
      pure (shown <> take chainLimit (drop chainOffset chain))

-- | Where a list starts, from the parameter @height@: see the head of the
-- module.
startOf :: Published n -> StartParam -> Lookup (Maybe Start)
startOf published = \case
  StartParamHash {hash}
    | hasTx published.mempool (TxHash hash) -> pure (Just (AtTx (TxHash hash)))
    | otherwise ->
        fromStore (recordOfId published.wallet (TxHash hash)) >>= \case
          Just _ -> pure (Just (AtTx (TxHash hash)))
          Nothing -> case tipBlockOf published.wallet (BlockHash hash) of
            Just tip -> pure (Just (AtBlock (fromIntegral tip.height)))
            Nothing
              | unanswered published (TxHash hash) -> pure Nothing
              | otherwise -> refuse (refusedStart (TxHash hash))
  StartParamHeight {height} -> pure (Just (AtBlock (fromIntegral height)))
  StartParamTime {time}
    | newest < 0 -> pure Nothing
    | otherwise -> fmap AtBlock <$> searchLastAtOrBefore timeAt (fromIntegral newest) time
  where
    newest = newestHeight published.wallet
    timeAt height = fmap (\entry -> entry.header.timestamp) <$> fromStore (blockLine published.wallet (fromIntegral height))

-- | What becomes of a transaction to publish: see the head of the
-- module. Refused while a sync of the index has not ended: a wallet that
-- cannot be synced has nothing sound to send.
--
-- The node may have the transaction in a block that the follower has
-- not read yet, or the transaction may be one that the wallet does not
-- keep, such as any confirmed transaction of another wallet: either way
-- the question that haskoin-wallet asks next about the id leaves it out.
publishOf :: Serving n -> Published n -> Tx n -> IO (Either Failure Publication)
publishOf serving published tx =
  runLookup (checkSync serving published >> fromStore (recordOfId published.wallet (txHash tx))) >>= \case
    Left failure -> pure (Left failure)
    Right (Just _) -> pure (Right InBlock)
    Right Nothing -> Right <$> serving.node.send tx
