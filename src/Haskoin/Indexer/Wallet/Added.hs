{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Added
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Whether an account that a later start adds to a wallet index has a
-- past that the index cannot answer.
--
-- == The problem
--
-- A wallet index keeps the history of its accounts only, read block by
-- block, and its node deletes each block once the index has read it. An
-- account added later is answered from the blocks that the index reads
-- from then on: the blocks of its tip layer, which a start reads again,
-- and the new ones. A block that the index folded before paid none of
-- its addresses, or the index cannot answer them: their history is in
-- blocks that the index no longer reads. The user must know which before
-- the account is added, since @hw@ then cannot sync a portfolio that
-- holds such an account until a new first sync.
--
-- == The design
--
-- The seen set of the index holds the key of every address that a folded
-- block paid. 'addedPast' derives the keys of the first window of each
-- chain of an added account, the addresses that the index then watches,
-- and looks for them in the seen set: none there proves that no folded
-- block paid them, and the account is answered whole at once. The open of
-- the index ('Haskoin.Indexer.Wallet.Index.openWallet') makes the same
-- check of each key and refuses the addresses whose key the seen set
-- holds; this check only tells the question beforehand. A key that the
-- account shares with an account that the index follows is counted as
-- paid too, though the index answers it: two accounts with one address
-- are not made by any wallet, and the question then says too much, never
-- too little.
module Haskoin.Indexer.Wallet.Added
  ( addedPast,
  )
where

import Control.Exception (bracket)
import Control.Monad (forM)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT)
import Data.ByteString qualified as BS
import Haskoin.Indexer.Wallet.Index (ChainSetting (..), WalletSettings (..))
import Haskoin.Indexer.Wallet.Seen.Coder (Width)
import Haskoin.Indexer.Wallet.Seen.Snapshot (closeSnapshot, openSnapshot, seenAmongBytes)
import Haskoin.Indexer.Wallet.Store (closeStore, openStore, storeSeen)
import Haskoin.Indexer.Wallet.Window (WindowSettings (..), deriveKeys)

-- | For accounts that a start adds to the index of a generation folder,
-- each given as its chains, whether a block that the index folded paid
-- an address of its first window: see the head of the module. Refused,
-- with the reason, when the store does not open or its seen set does not
-- read.
addedPast :: WalletSettings -> Width -> FilePath -> [[ChainSetting]] -> IO (Either String [Bool])
addedPast settings width folder accounts =
  bracket (openStore settings.seenPolicy width folder) (either (const (pure ())) closeStore) $ \case
    Left why -> pure (Left why)
    Right store -> runExceptT . forM accounts $ \chains -> do
      keys <- lift (BS.concat <$> mapM (\chain -> deriveKeys settings.cores chain.source 0 settings.window.lookahead) chains)
      seen <- ExceptT (bracket (openSnapshot (storeSeen store)) closeSnapshot (`seenAmongBytes` keys))
      pure (not (null seen))
