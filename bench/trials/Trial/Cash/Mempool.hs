{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- | The stages of the mempool of Bitcoin Cash: unconfirmed transactions
-- that move tokens, which the trial makes and the miner signs, in five
-- stages, each compared on both servers once they agree with the node.
--
-- The last two stages end with transactions that left the node's mempool
-- with no message, evicted from a full mempool or expired. haskoin-store
-- 3 reads the node's mempool again only after its next block, and keeps
-- such a transaction unconfirmed until then; the indexer removes it within
-- seconds. So the requests about those transactions are counted apart,
-- under their own cause ('silentKind'), and the indexer's unspent outputs
-- of their addresses are checked against the node's own
-- ('indexerAgreesWithNode').
module Trial.Cash.Mempool
  ( cashMempoolStages,
  )
where

import Control.Concurrent (threadDelay)
import Control.Monad (forM_, replicateM_, unless, when)
import Data.Bytewise.Json (Value (..), decodeStrict, object, (.=))
import Data.IORef (atomicModifyIORef', newIORef)
import Data.List (elemIndex, isInfixOf)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Haskoin.Block.Common (Block (..))
import Haskoin.Indexer.Node.Rpc (Rpc)
import Haskoin.Script.CashToken (TokenCapability (..))
import Haskoin.Util (encodeHex)
import Trial.Ask (Reply (..), Request, Source (..), ask, get, prefixKind)
import Trial.Cash.Build (indexerStart)
import Trial.Cash.Chain
import Trial.Cash.Kit
import Trial.Cash.Scenario (Output, categoryOf, fungible, plain, tokens, withNft)
import Trial.Cash.Tx
import Trial.Env
import Trial.Known (silentKind)
import Trial.Options (Ports (..))
import Trial.Requests (formRequests, publish)
import Trial.Rpc (attempt, field, firstOf, integer, items, quit, satoshisOf, shown, text)
import Trial.Stages

-- | The seconds that haskoin-store is given to drop a transaction that
-- left the node's mempool with no message.
silentWait :: Int
silentWait = 90

-- | The unconfirmed transactions of the stages, and the addresses of the
-- coins that each spends and makes.
data Pool = Pool
  { env :: !Env,
    touched :: !Touched
  }

-- | Notes the addresses of a transaction, from the coins that it spends
-- and makes, and gives its id.
note :: Pool -> CashTx -> [Coin] -> [Coin] -> IO Text
note pool tx spent made = do
  noteTouched pool.touched (txid tx) (Set.fromList (catMaybes [c.lock.address | c <- spent <> made]))
  pure (txid tx)

-- | Sends a transaction, waits 'spacing', and notes it.
send :: Pool -> CashTx -> [Coin] -> [Coin] -> IO Text
send pool tx spent made = do
  _ <- rpc pool.env "sendrawtransaction" [String (txHex tx)]
  pause
  note pool tx spent made

-- | The requests of a stage, of a kind prefixed, with the forms of each
-- address of its transactions.
requests :: Pool -> Set Text -> Text -> IO [Request]
requests pool watched prefix = do
  asked <- stageRequests pool.env pool.touched watched prefix
  names <- touchedAddresses pool.touched watched
  pure (asked <> map (prefixKind prefix) (formRequests names))

-- | The coinbases of the main chain from the start of the indexer on that
-- the node has unspent and that a key of the kit spends, oldest first.
matureCoinbases :: Env -> Chain -> Kit -> IO [Coin]
matureCoinbases env chain kit = do
  tip <- tipOf chain
  let locks = Map.fromList [(encodeHex l.script, l) | l <- kit.usualKinds]
  fmap catMaybes . mapM (coinbaseAt locks) $ [indexerStart .. toInteger (tip.height - coinbaseMaturity)]
  where
    coinbaseAt locks height = do
      block <- rpc env "getblockhash" [Number (fromInteger height)] >>= \hash -> rpc env "getblock" [hash, Number 2]
      tx <- firstOf "a block with no coinbase" (items (field "tx" block))
      output <- firstOf "a coinbase with no output" (items (field "vout" tx))
      let id' = text (field "txid" tx)
      unspent <- rpc env "gettxout" [String id', Number 0]
      pure $ case Map.lookup (text (field "hex" (field "scriptPubKey" output))) locks of
        Just lock | unspent /= Null -> Just Coin {txid = id', vout = 0, amount = satoshisOf (field "value" output), lock, token = Nothing}
        _ -> Nothing

-- | A transaction that spends coins, whose last output takes what a fee of
-- so many satoshis a byte leaves.
atRate :: Kit -> [Coin] -> [Output] -> Integer -> IO (CashTx, [Coin])
atRate kit spent outputs rate = case reverse outputs of
  [] -> quit "no output takes the rest"
  (_, lock, token) : before -> do
    let paid = reverse before
        rest = total spent - sum [a | (a, _, _) <- paid]
    (tx, _) <- pay kit spent (paid <> [(rest - 1000, lock, token)])
    -- A signature may come out one byte longer: two bytes of margin
    pay kit spent (paid <> [(rest - rate * (txSize tx + 2), lock, token)])

-- | The address of a lock that has one.
addressOf :: Lock -> Text
addressOf lock = fromMaybe (error ("a lock of no address: " <> T.unpack lock.kind)) lock.address

-- | Unconfirmed transactions of Bitcoin Cash, which move tokens, in five
-- stages, each compared on both servers once they agree with the node:
-- see the head of the module. The miner signs and builds the blocks.
cashMempoolStages :: Env -> Rpc -> [Text] -> IO ()
cashMempoolStages env miner stale = do
  _ <- rpc env "setmocktime" [Number 0]
  kit <- newKit miner
  chain <- resumedChain miner env.node kit
  lowerMinFee env chain -- after an earlier run, with --reuse
  queue <- matureCoinbases env chain kit >>= newIORef
  touched <- newTouched
  let pool = Pool {env, touched}
      nextCoin = atomicModifyIORef' queue (\case c : cs -> (cs, Just c); [] -> ([], Nothing)) >>= maybe (quit "no mature coinbase is left") pure
      newPkh :: Int -> IO Lock
      newPkh n = nextKey kit >>= pkh miner ("p2pkh of the mempool " <> shown n)
  a1 <- newPkh 1
  a2 <- newPkh 2
  s20 <- nextKey kit >>= \key -> shMultisig miner "p2sh of the mempool" 1 [key] False
  s32 <- nextKey kit >>= \key -> shMultisig miner "p2sh32 of the mempool" 1 [key] True
  -- The addresses of the stages that end with no message: haskoin-store
  -- differs on them alone
  evictedFrom <- newPkh 3
  evictedTo <- newPkh 4
  expiredFrom <- newPkh 5
  expiredTo <- newPkh 6
  filler <- newPkh 7
  -- A new category: fungible tokens on P2PKH, an immutable NFT with a
  -- commitment on P2SH, a minting NFT with none on P2SH32, and a mutable
  -- NFT with fungible tokens beside it
  funds <- nextCoin
  let cat = categoryOf funds.txid
  (g, gMade) <- pay kit [funds] [tokens 10000 a1 (fungible cat 1000), tokens 10000 s20 (withNft cat 0 NoCapability "\xaa"), tokens 10000 s32 (withNft cat 0 MintingCapability ""), tokens 10000 a2 (withNft cat 500 MutableCapability "\xcc"), plain (funds.amount - 40000 - fee) a1]
  _ <- send pool g [funds] gMade
  let (gFt, gNft, gBoth) = (gMade !! 0, gMade !! 1, gMade !! 3)
  -- Its fungible tokens move twice: the second spender's id is the lower,
  -- so it comes first in the block that holds both
  (c, cMade) <- pay kit [gFt] [tokens 4000 s32 (fungible cat 600), tokens 4000 a2 (fungible cat 400)]
  _ <- send pool c [gFt] cMade
  c32 <- firstOf "no output of tokens" cMade
  (d, dMade) <- ordered kit [c32] [tokens 2000 a1 (fungible cat 600)] (\tx -> txid tx < txid c)
  _ <- send pool d [c32] dMade
  -- One that the next block confirms, and a new category that a conflict
  -- in that block removes
  plainCoin <- nextCoin
  (p, pMade) <- pay kit [plainCoin] [plain (plainCoin.amount - fee) a2]
  _ <- send pool p [plainCoin] pMade
  lost <- nextCoin
  (x, xMade) <- pay kit [lost] [tokens 10000 a1 (withNft (categoryOf lost.txid) 50 MintingCapability "\x01"), plain (lost.amount - 10000 - fee) a2]
  _ <- send pool x [lost] xMade
  (conflicting, conflictingMade) <- pay kit [lost] [plain (lost.amount - 2 * fee) a1]
  -- The coins of the stages that end with no message, on addresses of
  -- their own, which the block confirms too: two new categories, and the
  -- coin that fills the mempool. Their block is not the best one of those
  -- stages, which each stage asks: haskoin-store would show there a coin
  -- spent by a transaction that left with no message
  ev <- nextCoin
  ex <- nextCoin
  fill <- nextCoin
  (fundEv, evMade) <- pay kit [ev] [tokens 10000 evictedFrom (fungible (categoryOf ev.txid) 300), plain (ev.amount - 10000 - fee) evictedFrom]
  (fundEx, exMade) <- pay kit [ex] [tokens 10000 expiredFrom (withNft (categoryOf ex.txid) 0 NoCapability "\xee"), plain (ex.amount - 10000 - fee) expiredFrom]
  (fundFill, fillMade) <- pay kit [fill] [plain (fill.amount - fee) filler]
  evCoin <- firstOf "no output of tokens" evMade
  exCoin <- firstOf "no output of tokens" exMade
  fillCoin <- firstOf "no output" fillMade
  -- Transactions to publish: an NFT that moves, one with no fee, one that
  -- spends an output that a block spent, one in conflict with the
  -- mempool, one that gives more tokens than it has, one in the mempool
  (taken, takenMade) <- pay kit [gNft] [tokens 9000 a1 (withNft cat 0 NoCapability "\xaa")]
  free <- nextCoin
  (noFee, _) <- pay kit [free] [plain free.amount a2]
  spent <- spentInBlock env
  double <- text <$> rpc env "createrawtransaction" [Array [spent], Array [object [addressOf a1 .= String "0.01"]]]
  (weak, _) <- pay kit [gFt] [tokens 9000 a2 (fungible cat 1000)]
  (unbacked, _) <- pay kit [gBoth] [tokens 9000 a1 (withNft cat 700 MutableCapability "\xcc")]
  let watched = Set.fromList (map txid [g, c, d, p, x])
  waitUntilAgreed env watched Set.empty
  asked <- requests pool watched ""
  compareStage env "unconfirmed" (asked <> [publish "publish" (txHex tx) | tx <- [taken, noFee, weak, unbacked, g]] <> [publish "publish" double]) stale False
  takenId <- note pool taken [gNft] takenMade
  -- A block that confirms four of the mempool, with the spender of tokens
  -- before what it spends, and removes the new category
  block <- land chain [p, g, c, d, conflicting, fundEv, fundEx, fundFill]
  conflictingId <- note pool conflicting [lost] conflictingMade
  let watched' = Set.union watched (Set.fromList [takenId, conflictingId])
      order = map txid (parseBlock block.raw).txs
      at t = maybe "?" shown (elemIndex t order)
  say ("block " <> block.hash <> " confirms 4 of the mempool, removes " <> txid x <> ", and holds " <> txid d <> " at " <> at (txid d) <> ", before " <> txid c <> " at " <> at (txid c) <> ", which it spends")
  waitUntilAgreed env watched' Set.empty
  requests pool watched' "" >>= \r -> compareStage env "after a block" r stale False
  -- A reorganisation that returns to the mempool a transaction that gives
  -- the mutable NFT a new commitment
  (r, rMade) <- pay kit [gBoth] [tokens 8000 s32 (withNft cat 500 MutableCapability "\xcd")]
  watched'' <- (`Set.insert` watched') <$> send pool r [gBoth] rMade
  waitUntilAgreed env watched'' Set.empty
  fork <- tipOf chain
  left <- land chain [r]
  waitUntilAgreed env watched'' Set.empty
  checkout chain fork
  replicateM_ 2 (land chain [])
  say ("block " <> left.hash <> " left the chain, and " <> txid r <> " is unconfirmed again")
  waitUntilAgreed env watched'' Set.empty
  let stale' = stale <> [left.hash]
  requests pool watched'' "" >>= \rs -> compareStage env "after a reorganisation" rs stale' False
  -- A block for the two left in the mempool, which the stages that end
  -- with no message empty
  _ <- land chain [taken, r]
  waitUntilAgreed env watched'' Set.empty
  -- A full mempool evicts tokens at the lowest fee, with no message
  (v, vMade) <- atRate kit [evCoin] [tokens 0 evictedTo (fungible (categoryOf ev.txid) 300)] 1
  evicted <- send pool v [evCoin] vMade
  waitUntilAgreed env (Set.insert evicted watched'') Set.empty
  (count, firstFiller) <- fillMempool pool kit fillCoin evicted
  say (shown count <> " transactions filled the mempool, and " <> evicted <> " left it")
  silentStage pool "after an eviction" watched'' (Set.singleton evicted) stale'
  -- Every transaction of the mempool expires: the first that filled it
  -- too, the one of them that touches an address. A transaction of tokens
  -- expires, with no message: the node's clock moves past the hour that
  -- it keeps a transaction
  (e, eMade) <- pay kit [exCoin] [tokens 5000 expiredTo (withNft (categoryOf ex.txid) 0 NoCapability "\xee")]
  expired <- send pool e [exCoin] eMade
  let silent = Set.fromList [evicted, firstFiller, expired]
  waitUntilAgreed env (Set.union watched'' silent) (Set.delete expired silent)
  now <- floor <$> getPOSIXTime :: IO Integer
  _ <- rpc env "setmocktime" [Number (fromInteger (now + 2 * 3600))]
  waitUntilLeft env expired
  say (expired <> " and every other transaction of the mempool expired")
  silentStage pool "after an expiry" watched'' silent stale'
  _ <- rpc env "setmocktime" [Number 0]
  lowerMinFee env chain

-- | Waits until a transaction has left the node's mempool.
waitUntilLeft :: Env -> Text -> IO ()
waitUntilLeft env tx = go (1200 :: Int)
  where
    go left = do
      pool <- items <$> rpc env "getrawmempool" []
      when (String tx `elem` pool) $
        if left == 0 then quit ("the transaction " <> T.unpack tx <> " did not expire in 10 minutes") else threadDelay 500000 >> go (left - 1)

-- | Brings the node's least fee of its mempool back to its floor, which a
-- full mempool raised. The node lowers it only after a block, by its
-- clock: it halves every 3 hours while the mempool is nearly empty. So a
-- block, and the node's clock two days ahead for one reading. A
-- transaction left in the mempool expires at that moment.
--
-- Bitcoin Cash Node 29.2.0 skips its work for a block while its mempool
-- is empty and holds no prioritisation (removeForBlock), and its least
-- fee then never falls: a prioritisation of an id of no transaction makes
-- it do that work.
lowerMinFee :: Env -> Chain -> IO ()
lowerMinFee env chain = do
  raised <- raisedFee
  when raised $ do
    let nothing = String (T.replicate 64 "0")
    _ <- rpc env "prioritisetransaction" [nothing, Number 0, Number 1]
    _ <- land chain []
    _ <- rpc env "prioritisetransaction" [nothing, Number 0, Number (-1)]
    now <- floor <$> getPOSIXTime :: IO Integer
    _ <- rpc env "setmocktime" [Number (fromInteger (now + 2 * 86400))]
    still <- raisedFee
    _ <- rpc env "setmocktime" [Number 0]
    when still $ quit "the node keeps a least fee in its mempool above its floor"
  where
    raisedFee = do
      info <- rpc env "getmempoolinfo" []
      pure (satoshisOf (field "mempoolminfee" info) > satoshisOf (field "minrelaytxfee" info))

-- | The end of a stage where transactions left the node's mempool with no
-- message: once the indexer agrees with the node, and haskoin-store had
-- its time, both servers are asked of the other transactions as usual,
-- and of these apart, under their own cause; and the indexer's unspent
-- outputs of their addresses are checked against the node's.
silentStage :: Pool -> Text -> Set Text -> Set Text -> [Text] -> IO ()
silentStage pool stage watched silent stale = do
  let env = pool.env
      storeFate = serverFate env env.ports.store
      dropped = all (== Gone) <$> mapM storeFate (Set.toList silent)
      wait :: Int -> IO ()
      wait left = dropped >>= \done -> unless (done || left == 0) (threadDelay 200000 >> wait (left - 1))
  waitUntilAgreed env (Set.union watched silent) silent
  names <- touchedAddresses pool.touched silent
  wait (silentWait * 5)
  fates <- mapM (\t -> (\f -> T.take 8 t <> " " <> shown f) <$> storeFate t) (Set.toAscList silent)
  say ("haskoin-store has " <> T.intercalate ", " fates)
  indexerAgreesWithNode env names
  asked <- requests pool watched ""
  askedSilent <- requests pool silent silentKind
  compareStage env stage (asked <> askedSilent) stale False

-- | Ends the run unless the unspent outputs of each address and its
-- balance at the indexer are those of the node, which has none of them
-- unconfirmed.
indexerAgreesWithNode :: Env -> [Text] -> IO ()
indexerAgreesWithNode env names = do
  forM_ names $ \name -> do
    scan <- rpc env "scantxoutset" [String "start", Array [String ("addr(" <> name <> ")")]]
    let node = Set.fromList [(text (field "txid" u), integer (field "vout" u), satoshisOf (field "amount" u)) | u <- items (field "unspents" scan)]
    unspent <- asked ("/address/unspent?addresses=" <> name <> "&limit=0")
    let index
          | unspent.status == 200 = Set.fromList . map (\u -> (text (field "txid" u), integer (field "index" u), integer (field "value" u))) . items <$> decodeStrict unspent.body
          | otherwise = Nothing
    balances <- asked ("/address/balances?addresses=" <> name)
    balance <- firstOf ("no balance of " <> T.unpack name) (maybe [] items (decodeStrict balances.body))
    let summary = (integer (field "confirmed" balance), integer (field "unconfirmed" balance), integer (field "utxo" balance))
        expected = (sum [s | (_, _, s) <- Set.toList node], 0, toInteger (Set.size node))
    unless (index == Just node && summary == expected) $
      quit ("the indexer differs from the node on " <> T.unpack name <> ": " <> show (maybe [] Set.toAscList index) <> " " <> show summary <> ", the node " <> show (Set.toAscList node))
  say ("the indexer agrees with the node on the unspent outputs and balances of " <> shown (length names) <> " addresses")
  where
    asked :: Text -> IO Reply
    asked target = ask env.asker FromLoopback env.ports.index (get "check" (T.encodeUtf8 target))

-- | Transactions of 100 outputs at 10 satoshis a byte, each spending the
-- one before, sent until the node evicts a transaction; their count, and
-- the id of the first, which spends a coin of an address: the others
-- touch no address.
fillMempool :: Pool -> Kit -> Coin -> Text -> IO (Int, Text)
fillMempool pool kit coin victim = do
  (tx, made) <- pay kit [coin] [plain (coin.amount - fee) kit.opTrueLock]
  first <- send pool tx [coin] made
  firstOf "no output" made >>= go first 1
  where
    outputs = replicate 100 (plain 1000 kit.opTrueLock) <> [plain 0 kit.opTrueLock]
    go first count spare
      | count >= 5000 = quit "the mempool did not evict the transaction"
      | otherwise = do
          (tx, made) <- atRate kit [spare] outputs 10
          attempt pool.env.node "sendrawtransaction" [String (txHex tx)] >>= \case
            Right _ -> pure ()
            -- the node took it, then evicted it at once
            Left reason -> unless ("mempool full" `isInfixOf` reason) (quit reason)
          next <- firstOf "no output" (reverse made)
          mempool <- items <$> rpc pool.env "getrawmempool" []
          if String victim `notElem` mempool then pure (count, first) else go first (count + 1) next
