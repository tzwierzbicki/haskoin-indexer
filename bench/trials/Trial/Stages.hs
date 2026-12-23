{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- | What the stages of the mempool share on both chains: where the node and
-- each server have a transaction ('Fate'), the wait until they agree, the
-- addresses that each transaction touches ('Touched'), and the requests of
-- a stage.
--
-- The transactions of a stage are made one at a time some seconds apart
-- ('spacing'), so that no two share the second at which the node took
-- them, which both servers give: the order of a list then follows from the
-- times alone.
module Trial.Stages
  ( Fate (..),
    fate,
    serverFate,
    waitUntilAgreed,
    Touched,
    newTouched,
    noteTouched,
    touchedAddresses,
    stageRequests,
    spacing,
    pause,
    spentInBlock,
  )
where

import Control.Concurrent (threadDelay)
import Control.Monad (forM, forM_, unless)
import Data.Bytewise.Json (Value (..), decodeStrict, object, (.=))
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Haskoin.Indexer.Node.Rpc (call)
import Trial.Ask (Reply (..), Request, Source (..), ask, get)
import Trial.Env (Env (..), rpc, say)
import Trial.Options (Ports (..))
import Trial.Requests (gridQuery)
import Trial.Rpc (field, integer, items, maybeField, quit, shown, text)
import Trial.Servers (bestHash)

-- | Where a transaction is: in the mempool, in a block of the main chain
-- at a height, or gone.
data Fate = InMempool | AtHeight Integer | Gone
  deriving (Eq)

instance Show Fate where
  show = \case
    InMempool -> "mempool"
    AtHeight h -> show h
    Gone -> "gone"

-- | Where the node has a transaction.
fate :: Env -> Text -> IO Fate
fate env txid =
  call env.node "getmempoolentry" [String txid] >>= \case
    Right _ -> pure InMempool
    Left _ ->
      call env.node "getrawtransaction" [String txid, Number 1] >>= \case
        Left _ -> pure Gone
        Right info
          | maybe 0 integer (maybeField "confirmations" info) > 0 -> AtHeight . integer . field "height" <$> rpc env "getblock" [field "blockhash" info]
          | otherwise -> pure Gone

-- | Where a server on a port has a transaction. One marked deleted
-- (haskoin-store before 3) is gone.
serverFate :: Env -> Int -> Text -> IO Fate
serverFate env port txid = do
  reply <- ask env.asker FromLoopback port (get "fate" ("/transactions?txids=" <> T.encodeUtf8 txid))
  pure $ case (reply.status, decodeStrict reply.body) of
    (200, Just (Array (tx : _)))
      | maybeField "deleted" tx /= Just (Bool True) ->
          if isJust (maybeField "block" tx >>= maybeField "mempool") then InMempool else AtHeight (integer (field "height" (field "block" tx)))
    _ -> Gone

-- | Waits until both servers have the best block of the node, and each
-- transaction where the node has it; for the transactions of the second
-- set, only the indexer. Ends the run after two minutes, with where each
-- has each transaction.
waitUntilAgreed :: Env -> Set Text -> Set Text -> IO ()
waitUntilAgreed env watched silent = do
  best <- text <$> rpc env "getbestblockhash" []
  let ports = [env.ports.store, env.ports.index]
      agreeing = do
        fates <- forM (Set.toList watched) (\t -> (t,) <$> fate env t)
        and
          <$> forM
            ports
            ( \port -> do
                served <- bestHash env.asker port
                same <- and <$> forM [(t, f) | (t, f) <- fates, port == env.ports.index || not (Set.member t silent)] (\(t, f) -> (== f) <$> serverFate env port t)
                pure (served == Just best && same)
            )
      wait :: Int -> IO ()
      wait left = agreeing >>= \done -> unless done $ if left == 0 then failed ports else threadDelay 200000 >> wait (left - 1)
  wait 600
  where
    failed ports = do
      forM_ ports $ \port -> do
        best <- bestHash env.asker port
        parts <- forM (Set.toList watched) $ \t -> do
          s <- serverFate env port t
          n <- fate env t
          pure (T.take 8 t <> " " <> T.pack (show s) <> " (node " <> T.pack (show n) <> ")")
        say ("server " <> T.pack (show port) <> ": best " <> maybe "None" id best <> ", " <> T.intercalate ", " parts)
      quit "the servers do not agree with the node on the unconfirmed transactions"

-- | The addresses that each transaction of the stages touches.
type Touched = IORef (Map Text (Set Text))

-- | No transaction yet.
newTouched :: IO Touched
newTouched = newIORef Map.empty

-- | Notes the addresses of a transaction.
noteTouched :: Touched -> Text -> Set Text -> IO ()
noteTouched touched txid addresses = modifyIORef' touched (Map.insert txid addresses)

-- | The addresses of some transactions, sorted.
touchedAddresses :: Touched -> Set Text -> IO [Text]
touchedAddresses touched txids = (\m -> Set.toAscList (Set.unions [Map.findWithDefault Set.empty t m | t <- Set.toList txids])) <$> readIORef touched

-- | The seconds between two unconfirmed transactions: more than a server
-- takes to hear of one, so that each is in the mempool of both before the
-- next.
spacing :: Int
spacing = 8

-- | Waits 'spacing' seconds.
pause :: IO ()
pause = threadDelay (spacing * 1000000)

-- | The requests of a stage, of a kind prefixed: the transactions, their
-- addresses, the lists of each with limits, offsets and starts, /health.
stageRequests :: Env -> Touched -> Set Text -> Text -> IO [Request]
stageRequests env touched watched prefix = do
  names <- touchedAddresses touched watched
  known <- readIORef touched
  best <- integer <$> rpc env "getblockcount" []
  bestBlock <- rpc env "getbestblockhash" []
  bestTime <- integer . field "time" <$> rpc env "getblock" [bestBlock]
  let txids = Set.toAscList watched
      g kind target = get (prefix <> kind) (T.encodeUtf8 target)
      joined = T.intercalate ","
      perAddress address =
        let own = [t | t <- txids, Set.member address (Map.findWithDefault Set.empty t known)]
            starts = Nothing : map Just ([shown best, shown (best - 1), shown bestTime, shown (bestTime + 1)] <> own)
         in concat
              [ [ g "address transactions" ("/address/" <> address <> "/transactions" <> (if T.null q then "" else "?" <> q)),
                  g "unspent" ("/address/unspent?addresses=" <> address <> (if T.null q then "" else "&" <> q))
                ]
              | limit <- Nothing : map Just ["1", "2", "5"],
                offset <- Nothing : map Just ["1", "2"],
                start <- starts,
                let q = gridQuery limit offset start
              ]
  pure $
    concat [[g "best" ("/block/best" <> notx), g "latest" ("/block/latest" <> notx)] | notx <- ["", "?notx=true"]]
      <> [g "block transactions" ("/transactions/block/" <> text bestBlock)]
      <> concat [[g "transactions" ("/transactions?txids=" <> t), g "raw transactions" ("/transactions/raw?txids=" <> t)] | t <- txids]
      <> [ g "transactions" ("/transactions?txids=" <> joined txids),
           g "raw transactions" ("/transactions/raw?txids=" <> joined txids),
           g "balances" ("/address/balances?addresses=" <> joined names),
           g "unspent of several" ("/address/unspent?addresses=" <> joined names),
           g "unspent of several" ("/address/unspent?limit=3&offset=1&addresses=" <> joined (reverse names))
         ]
      <> concatMap perAddress names
      <> [g "health" "/health"]

-- | An output that a transaction of the main chain spends: the first input
-- of the first block that has a transaction beside its coinbase.
spentInBlock :: Env -> IO Value
spentInBlock env = do
  top <- integer <$> rpc env "getblockcount" []
  let look h
        | h > top = quit "no block spends an output"
        | otherwise = do
            block <- rpc env "getblockhash" [Number (fromInteger h)] >>= \hash -> rpc env "getblock" [hash, Number 2]
            case items (field "tx" block) of
              _ : tx : _ | spent : _ <- items (field "vin" tx) -> pure (object ["txid" .= field "txid" spent, "vout" .= field "vout" spent])
              _ -> look (h + 1)
  look 0
