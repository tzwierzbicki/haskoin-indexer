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
-- The lists are whole here, with no page: the routes of the follower
-- cut them with the limits of a question. The mempool is not here: the
-- follower lays it over these as the whole index does.
module Haskoin.Indexer.Wallet.View
  ( addressRecord,
    addressBalance,
    addressTxRefs,
    addressUnspent,
    walletTransaction,
  )
where

import Control.Monad (forM)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, throwE)
import Data.IntMap.Strict qualified as IntMap
import Data.List (sortBy)
import Data.Map.Strict qualified as Map
import Data.Vector.Unboxed qualified as VU
import Data.Word (Word32)
import Haskoin.Address (Address, scriptToAddressBS)
import Haskoin.Indexer.Answers (unspentOrder)
import Haskoin.Indexer.Files.Address.Fold (Changes (..), changedData)
import Haskoin.Indexer.Files.Address.Record (AddressData (..), Output (..))
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Scan.AddressKey (AddressKey, addressScript, scriptKey)
import Haskoin.Indexer.Scan.Tokens (withoutMark)
import Haskoin.Indexer.Settled.Txs (SettledTx (..), settledTxData)
import Haskoin.Indexer.Wallet.Index
import Haskoin.Indexer.Wallet.Record (Record (..), recordTx)
import Haskoin.Indexer.Wallet.Store
import Haskoin.Indexer.Wallet.Tip (Effects (..), Funding (..), Spending (..), TipBlock (..))
import Haskoin.Network.Data (Network)
import Haskoin.Script.CashToken (splitTokenData)
import Haskoin.Store.Data (Balance (..), BlockRef (..), Spender (..), Transaction, TxRef (..), Unspent (..), toTransactionWithId)
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxHash, TxOut (..))

-- | The key of an address, if it has one.
keyOf :: Address -> Maybe AddressKey
keyOf address = scriptKey <$> addressScript address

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
  forM (maybe [] (\a -> VU.toList a.history) record) $ \number -> do
    (ref, found) <- placed wallet number
    pure TxRef {block = ref, txid = found.txid}

-- | The unspent outputs of an address, in the order of haskoin-store.
addressUnspent :: Network -> Wallet -> Address -> IO (Either String [Unspent])
addressUnspent network wallet address = runExceptT $ do
  record <- ExceptT (recordOf wallet address)
  unspents <- forM (maybe [] (\a -> VU.toList a.unspent) record) $ \output -> do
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
walletTransaction network wallet txid = runExceptT $ do
  let inTip = [record | block <- walletTip wallet, record <- block.records, record.txid == txid]
  number <- case inTip of
    record : _ -> pure (Just record.number)
    [] -> fmap (\f -> f.number) . Map.lookup txid <$> lift (lookupFundings (walletStore wallet) [txid])
  case number of
    Nothing -> pure Nothing
    Just n -> do
      (ref, record) <- placed wallet n
      tx <- either throwE pure (recordTx record)
      entry <- lineOf wallet (fromIntegral ref.height)
      stored <- lift (spendingsOf (walletStore wallet) n)
      let spendings = stored <> [s | block <- walletTip wallet, s <- block.effects.spendings, s.funding == n]
      spenders <- forM spendings $ \s -> do
        (_, spender) <- placed wallet s.spender
        pure (fromIntegral s.output, Spender {txid = spender.txid, index = s.input})
      let found = SettledTx {number = n, height = ref.height, block = entry, position = record.position, firstOutput = record.firstOutput, raw = record.raw, tx, txid}
          data' = settledTxData found (IntMap.fromList (zip [0 ..] record.prevs)) (IntMap.fromList spenders)
      pure (Just (toTransactionWithId network txid data'))

-- | The line of @blocks.dat@ of a height of the wallet.
lineOf :: Wallet -> Int -> ExceptT String IO BlockEntry
lineOf wallet height = case [block.entry | block <- walletTip wallet, block.height == height] of
  line : _ -> pure line
  [] -> ExceptT (entryAt (walletStore wallet) height)
