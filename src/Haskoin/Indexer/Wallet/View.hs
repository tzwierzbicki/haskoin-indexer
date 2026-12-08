{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.View
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What a wallet index says of a watched address and of a transaction it
-- keeps, from its store and its tip layer, with the values of
-- haskoin-store: the balance, the transactions newest first, the
-- unspent outputs, and a transaction whole.
--
-- == The problem
--
-- For a watched address that is not unknown, every answer of wallet mode
-- must be the answer of the whole index, byte for byte. The whole index
-- reads the node's files; wallet mode reads its own records.
--
-- == The design
--
-- The store gives an address its record, in the format of the whole
-- index, and the blocks of the tip layer give what each changed of it
-- (their effects, "Haskoin.Indexer.Wallet.Tip"). 'addressRecord' joins
-- them as a fold would ('Haskoin.Indexer.Files.Address.Fold.changedData'):
-- one record, the one that the whole index has for the address at the
-- same block, from which each answer follows. A join costs a copy of the
-- record of the address; the records of a wallet are small, and one path
-- for the store and the tip layer is one thing to get right, not two. A
-- number gives its block and its place in the block from @blocks.dat@
-- or the tip layer, and its id, its bytes and the outputs that it spends
-- from its record.
--
-- The lists are whole here, with no page: the answers of wallet mode
-- ("Haskoin.Indexer.Wallet.Web.Answers") cut them with the limits of a
-- question, and lay the mempool over them as the whole index does.
module Haskoin.Indexer.Wallet.View
  ( -- * Addresses
    addressRecord,
    addressBalance,
    addressTxRefs,
    txRefsOf,
    addressUnspent,
    unspentFrom,

    -- * Transactions
    walletTransaction,
    walletTxData,
    recordOfId,

    -- * Blocks
    blockLine,
    tipBlockOf,
    blockTxData,
  )
where

import Control.Monad (forM, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, throwE)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.List (sortBy)
import Data.Map.Strict qualified as Map
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32)
import Haskoin.Address (Address, scriptToAddressBS)
import Haskoin.Indexer.Answers (keyOf, unspentOrder)
import Haskoin.Indexer.Files.Address.Fold (Changes (..), changedData)
import Haskoin.Indexer.Files.Address.Record (AddressData (..), Output (..))
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Scan.Tokens (withoutMark)
import Haskoin.Indexer.Settled.Txs (SettledTx (..), settledTxData)
import Haskoin.Indexer.Wallet.Index
import Haskoin.Indexer.Wallet.Record (Record (..), RecordKind (..), recordTx)
import Haskoin.Indexer.Wallet.Store
import Haskoin.Indexer.Wallet.Rest.Block (CheckedBlock (..), txCount)
import Haskoin.Indexer.Wallet.Tip (Effects (..), Funding (..), Spending (..), TipBlock (..), recordsOf)
import Haskoin.Network.Data (Network)
import Haskoin.Script.CashToken (splitTokenData)
import Haskoin.Block.Common (BlockHash)
import Haskoin.Store.Data (Balance (..), BlockRef (..), Spender (..), Transaction, TxData, TxRef (..), Unspent (..), toTransactionWithId)
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxHash, TxOut (..))

-- | The record of an address key as the whole index would have it at the
-- newest block of the wallet: its record in the store with the changes
-- of the blocks of the tip layer, applied as a fold applies them
-- ('changedData'). 'Nothing' for a key that no block paid.
addressRecord :: Wallet -> AddressKey -> IO (Either String (Maybe AddressData))
addressRecord wallet key = do
  stored <- addressOf (walletStore wallet) key
  let tip = walletTip wallet
      changes = [c | block <- tip, c <- block.effects.changes, c.key == key]
      joined = Changes {key, funded = concatMap (\c -> c.funded) changes, spent = concatMap (\c -> c.spent) changes}
  pure $ case tip of
    oldest : _ | not (null changes) -> Just . (\before -> changedData oldest.entry.firstTx before joined) <$> stored
    _ -> stored

-- | The balance of an address, as haskoin-store gives it with no
-- mempool.
addressBalance :: Wallet -> Address -> IO (Either String Balance)
addressBalance wallet address = fmap (balanceOf address) <$> recordOf wallet address

-- | The balance of an address from its record.
balanceOf :: Address -> Maybe AddressData -> Balance
balanceOf address record =
  Balance
    { address,
      confirmed = maybe 0 (\a -> VU.sum (VU.map (\o -> withoutMark o.amount) a.unspent)) record,
      unconfirmed = 0,
      utxo = maybe 0 (\a -> fromIntegral (VU.length a.unspent)) record,
      txs = maybe 0 (\a -> fromIntegral (VU.length a.history)) record,
      received = maybe 0 (\a -> a.received) record
    }

-- | The record of an address: none for an address with no key.
recordOf :: Wallet -> Address -> IO (Either String (Maybe AddressData))
recordOf wallet address = maybe (pure (Right Nothing)) (addressRecord wallet) (keyOf address)

-- | The transactions of an address, newest first, as haskoin-store
-- lists those of the chain: by block, then by place in the block.
addressTxRefs :: Wallet -> Address -> IO (Either String [TxRef])
addressTxRefs wallet address = runExceptT $ do
  record <- ExceptT (recordOf wallet address)
  ExceptT (txRefsOf wallet (maybe [] (\a -> VU.toList a.history) record))

-- | The transactions of numbers of the wallet, in their order, as
-- haskoin-store names them in a list: by their block and place, and id.
txRefsOf :: Wallet -> [Word32] -> IO (Either String [TxRef])
txRefsOf wallet numbers = runExceptT $ forM numbers $ \number -> do
  (ref, found) <- placed wallet number
  pure TxRef {block = ref, txid = found.txid}

-- | The unspent outputs of an address, in the order of haskoin-store.
addressUnspent :: Network -> Wallet -> Address -> IO (Either String [Unspent])
addressUnspent network wallet address = unspentFrom network wallet address Nothing

-- | 'addressUnspent', but only the outputs of the transactions at or
-- below a number, when one is given: those of a list that starts there.
unspentFrom :: Network -> Wallet -> Address -> Maybe Word32 -> IO (Either String [Unspent])
unspentFrom network wallet address from = runExceptT $ do
  record <- ExceptT (recordOf wallet address)
  let below output = maybe True (output.tx <=) from
  unspents <- forM (maybe [] (\a -> filter below (VU.toList a.unspent)) record) $ \output -> do
    (ref, found) <- placed wallet output.tx
    tx <- either throwE pure (recordTx found)
    let index = output.position - found.firstOutput
    out <- case drop (fromIntegral index) tx.outputs of
      out : _ -> pure out
      [] -> throwE "an unspent output past the outputs of its transaction"
    let plain = either (const out.script) snd (splitTokenData out.script)
    pure
      Unspent
        { block = ref,
          outpoint = OutPoint {hash = found.txid, index},
          value = withoutMark output.amount,
          script = out.script,
          address = either (const Nothing) Just (scriptToAddressBS network plain)
        }
  pure (sortBy unspentOrder unspents)

-- | The place in the chain and the record of a transaction number of the
-- wallet: from the tip layer, or from the store.
placed :: Wallet -> Word32 -> ExceptT String IO (BlockRef, Record)
placed wallet number = case [(block, record) | block <- walletTip wallet, record <- block.records, record.number == number] of
  (block, record) : _ -> pure (BlockRef {height = fromIntegral block.height, position = record.position}, record)
  [] -> do
    let store = walletStore wallet
    height <- maybe (throwE ("no block holds transaction " <> show number)) pure (heightOfNumber store number)
    found <- ExceptT (recordAt store number)
    record <- maybe (throwE ("the wallet keeps no record of transaction " <> show number)) pure found
    pure (BlockRef {height = fromIntegral height, position = record.position}, record)

-- | A transaction that the wallet keeps, whole, as haskoin-store gives
-- it: with the outputs that it spends, and the spender of each of its
-- outputs when it is a wallet transaction (a spender record has none:
-- the wallet does not follow its outputs). 'Nothing' for an id that the
-- wallet does not keep.
walletTransaction :: Network -> Wallet -> TxHash -> IO (Either String (Maybe Transaction))
walletTransaction network wallet txid = fmap (fmap (toTransactionWithId network txid . snd)) <$> walletTxData wallet txid

-- | 'walletTransaction' before it is given its addresses, as
-- haskoin-store keeps it, with the kind of its record: the mempool goes
-- over it as over a transaction of the whole index.
walletTxData :: Wallet -> TxHash -> IO (Either String (Maybe (RecordKind, TxData)))
walletTxData wallet txid = runExceptT $ do
  found <- placedId wallet txid
  case found of
    Nothing -> pure Nothing
    Just (ref, record) -> do
      let height = fromIntegral ref.height
      entry <- lineOf wallet height
      spenders <- case record.kind of
        WalletTx -> spendersOf wallet record.number
        SpenderRecord -> pure IntMap.empty
      Just . (record.kind,) <$> either throwE pure (recordData height entry record spenders)

-- | A record of a block at a height, with the line of the block, as
-- haskoin-store keeps it, with the spenders of its outputs.
recordData :: Int -> BlockEntry -> Record -> IntMap Spender -> Either String TxData
recordData height entry record spenders = do
  tx <- recordTx record
  let settled = SettledTx {number = record.number, height = fromIntegral height, block = entry, position = record.position, firstOutput = record.firstOutput, raw = record.raw, tx, txid = record.txid}
  pure (settledTxData settled (IntMap.fromList (zip [0 ..] record.prevs)) spenders)

-- | The transactions of a block of the tip layer, in their order in it,
-- as haskoin-store keeps them, from the block that the node gave again
-- (it must be the same block): each with its id and the kind of its
-- record, if the wallet keeps one, and the spenders of its outputs when it is a wallet
-- transaction. The outputs of the other transactions have no spender:
-- the wallet does not follow them.
blockTxData :: Wallet -> TipBlock -> CheckedBlock -> IO (Either String [(TxHash, Maybe RecordKind, TxData)])
blockTxData wallet tip block = runExceptT $ do
  when (block.hash /= tip.hash || txCount block /= fromIntegral tip.entry.txCount) $
    throwE "the node gave another block than the one of the tip layer"
  -- Every transaction as a record; the kind of those that the wallet
  -- does not keep is not read
  let every = IntMap.fromList [(at, SpenderRecord) | at <- [0 .. txCount block - 1]]
  forM (recordsOf tip.entry block every) $ \record -> do
    let kind = IntMap.lookup (fromIntegral record.position) tip.kinds
    spenders <- if kind == Just WalletTx then spendersOf wallet record.number else pure IntMap.empty
    (record.txid,kind,) <$> either throwE pure (recordData tip.height tip.entry record spenders)

-- | The record of an id that the wallet keeps, from the tip layer or from
-- the store: 'Nothing' for an id that it does not keep.
recordOfId :: Wallet -> TxHash -> IO (Either String (Maybe Record))
recordOfId wallet = runExceptT . fmap (fmap snd) . placedId wallet

-- | The place and the record of an id that the wallet keeps.
placedId :: Wallet -> TxHash -> ExceptT String IO (Maybe (BlockRef, Record))
placedId wallet txid = case [record.number | block <- walletTip wallet, record <- block.records, record.txid == txid] of
  number : _ -> Just <$> placed wallet number
  [] -> lift (Map.lookup txid <$> lookupFundings (walletStore wallet) [txid]) >>= traverse (\funding -> placed wallet funding.number)

-- | The spender of each output of a wallet transaction of a number, by
-- the index of the output: from the store, and from the blocks of the
-- tip layer.
spendersOf :: Wallet -> Word32 -> ExceptT String IO (IntMap Spender)
spendersOf wallet number = do
  stored <- lift (spendingsOf (walletStore wallet) number)
  let spendings = stored <> [s | block <- walletTip wallet, s <- block.effects.spendings, s.funding == number]
  IntMap.fromList <$> forM spendings (\s -> do
    (_, spender) <- placed wallet s.spender
    pure (fromIntegral s.output, Spender {txid = spender.txid, index = s.input}))

-- | The line of @blocks.dat@ of a height of the wallet.
lineOf :: Wallet -> Int -> ExceptT String IO BlockEntry
lineOf wallet height = case [block.entry | block <- walletTip wallet, block.height == height] of
  line : _ -> pure line
  [] -> ExceptT (entryAt (walletStore wallet) height)

-- | The line of @blocks.dat@ of a height of the wallet's chain, from the
-- tip layer or from the store: 'Nothing' above its newest block and
-- below its first.
blockLine :: Wallet -> Int -> IO (Either String (Maybe BlockEntry))
blockLine wallet height
  | height < 0 || height > newestHeight wallet = pure (Right Nothing)
  | otherwise = runExceptT (Just <$> lineOf wallet height)

-- | The block of the tip layer of a hash, if the layer holds it.
tipBlockOf :: Wallet -> BlockHash -> Maybe TipBlock
tipBlockOf wallet hash = case [block | block <- walletTip wallet, block.hash == hash] of
  block : _ -> Just block
  [] -> Nothing
