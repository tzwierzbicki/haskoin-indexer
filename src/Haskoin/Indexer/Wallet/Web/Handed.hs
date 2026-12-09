-- |
-- Module      : Haskoin.Indexer.Wallet.Web.Handed
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The transactions that the routes of wallet mode handed to the node
-- lately, which the answers leave out until the follower holds them.
--
-- == The problem
--
-- @POST \/transactions@ hands a transaction to the node, which announces
-- it to the follower a moment later. haskoin-wallet asks for it at once,
-- and then once a second for 10 s, until the server lists it: for the
-- client, the sign that the network took it. haskoin-store and the whole
-- index answer the publication without a wait too, and leave an id that
-- they do not hold out of their answer: the client asks again. Wallet
-- mode refuses an id that it does not hold
-- ("Haskoin.Indexer.Wallet.Web.Refusals"): it keeps only the
-- transactions of the addresses that it watches, and cannot tell an id
-- that nobody knows from one that it does not keep. haskoin-wallet took
-- that refusal for a failure of the sending, although the node had the
-- transaction, and said to send it again.
--
-- == The design
--
-- The routes keep each id that the node took from them, with the time,
-- for 'handedSeconds'. The answers leave such an id out until the
-- follower holds it, as the whole index leaves out an id that it does not
-- hold, and give it after. Nothing waits: the publication is answered at
-- once, as haskoin-store answers it, and a question holds the readers of
-- the wallet index no longer than before.
--
-- An answer to the publication that waits until the follower holds the
-- transaction was rejected. It held the readers while it waited, which
-- the follower waits for after an undo, so a reorganisation held back
-- the follower that the answer waited for. And past the bound of the
-- wait, the next question was refused again.
module Haskoin.Indexer.Wallet.Web.Handed
  ( Handed,
    newHanded,
    handOver,
    handedNow,
    handedSeconds,
    keptAt,
  )
where

import Control.Concurrent.STM (TVar, atomically, modifyTVar', newTVarIO, readTVarIO)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import GHC.Clock (getMonotonicTime)
import Haskoin.Transaction.Common (TxHash)

-- | The ids that the node took from the routes, each with the second
-- that it took it, on the monotonic clock.
newtype Handed = Handed (TVar (Map TxHash Double))

-- | No id handed over yet.
newHanded :: IO Handed
newHanded = Handed <$> newTVarIO Map.empty

-- | Keeps an id that the node took now, and forgets those older than
-- 'handedSeconds'.
handOver :: Handed -> TxHash -> IO ()
handOver (Handed handed) txid = do
  now <- getMonotonicTime
  atomically (modifyTVar' handed (Map.insert txid now . keptAt now))

-- | The ids that the node took in the last 'handedSeconds'.
handedNow :: Handed -> IO (Set TxHash)
handedNow (Handed handed) = do
  now <- getMonotonicTime
  Map.keysSet . keptAt now <$> readTVarIO handed

-- | How long an id stays left out: 60 s, six times the 10 s that
-- haskoin-wallet asks for a transaction that it sent. A follower that
-- has not heard of a transaction by then does not hear the node: the id
-- is refused again, as any other that the wallet index does not hold.
handedSeconds :: Double
handedSeconds = 60

-- | The ids handed over less than 'handedSeconds' before a time.
keptAt :: Double -> Map TxHash Double -> Map TxHash Double
keptAt now = Map.filter (\at -> now - at < handedSeconds)
