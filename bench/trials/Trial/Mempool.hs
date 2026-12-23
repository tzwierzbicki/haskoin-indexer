{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- | The stages of the mempool of Bitcoin: unconfirmed transactions of
-- every kind, made with the wallets of the node, in three stages, each
-- compared on both servers once they agree with the node.
module Trial.Mempool
  ( mempoolStages,
  )
where

import Data.Bytewise.Json (Value (..), object, (.=))
import Data.Set qualified as Set
import Data.Text (Text)
import Trial.Env (Env (..), compareStage, inWallet, rpc, say)
import Trial.Requests (publish)
import Trial.Rpc (coins, field, firstOf, items, maybeField, satoshisOf, text)
import Trial.Stages

-- | The unconfirmed transactions of the stages, with the addresses that
-- each touches, and the miner's address of their blocks.
data Pool = Pool
  { env :: !Env,
    touched :: !Touched,
    miner :: !Text
  }

-- | A new address of the users, of a type.
address :: Pool -> Text -> IO Text
address pool kind = text <$> inWallet pool.env "users" "getnewaddress" ["", String kind]

-- | Notes the addresses that a transaction touches, from its outputs and
-- the outputs that it spends, waits 'spacing', and gives its id.
touch :: Pool -> Text -> IO Text
touch pool txid = do
  tx <- rpc pool.env "getrawtransaction" [String txid, Number 2]
  let addressOf script = [text a | Just a <- [maybeField "address" script]]
      outputs = concat [addressOf (field "scriptPubKey" o) | o <- items (field "vout" tx)]
      inputs = concat [addressOf script | i <- items (field "vin" tx), Just prevout <- [maybeField "prevout" i], Just script <- [maybeField "scriptPubKey" prevout]]
  noteTouched pool.touched txid (Set.fromList (outputs <> inputs))
  pause
  pure txid

-- | A payment of the miner to an address.
pay :: Pool -> Text -> Integer -> IO Text
pay pool to satoshis = inWallet pool.env "miner" "sendtoaddress" [String to, coins satoshis] >>= touch pool . text

-- | A transaction of the users, signed, of inputs and outputs.
signed :: Pool -> [Value] -> [(Text, Integer)] -> IO Text
signed pool inputs outputs = do
  raw <- rpc pool.env "createrawtransaction" [Array inputs, Array [object [a .= coins s] | (a, s) <- outputs]]
  text . field "hex" <$> inWallet pool.env "users" "signrawtransactionwithwallet" [raw]

-- | A transaction of the users that spends the output of a transaction to
-- an address, and pays so much to another.
spend :: Pool -> Text -> Text -> Text -> Integer -> IO Text
spend pool txid from to satoshis = do
  outputs <- items . field "vout" <$> rpc pool.env "getrawtransaction" [String txid, Number 1]
  vout <- firstOf "no output pays the address" [field "n" o | o <- outputs, maybeField "address" (field "scriptPubKey" o) == Just (String from)]
  signed pool [object ["txid" .= txid, "vout" .= vout]] [(to, satoshis)]

-- | Sends a transaction in hex.
send :: Pool -> Text -> IO Text
send pool hex = rpc pool.env "sendrawtransaction" [String hex] >>= touch pool . text

-- | A confirmed output of the users of 0.01 coin or more, as an input, and
-- its amount.
coin :: Pool -> IO (Value, Integer)
coin pool = do
  unspent <- items <$> inWallet pool.env "users" "listunspent" [Number 1, Number 9999999]
  c <- firstOf "the users have no confirmed output of 0.01 coin" [u | u <- unspent, satoshisOf (field "amount" u) >= 1000000, field "spendable" u == Bool True]
  pure (object ["txid" .= field "txid" c, "vout" .= field "vout" c], satoshisOf (field "amount" c))

-- | The id of a transaction in hex.
idOf :: Env -> Text -> IO Text
idOf env hex = text . field "txid" <$> rpc env "decoderawtransaction" [String hex]

-- | Unconfirmed transactions of every kind, in three stages, each
-- compared on both servers once they agree with the node: a chain of
-- three, a replacement by fee, one that a block confirms, one that a
-- block's conflict removes, one that a reorganisation returns, and
-- transactions to publish.
mempoolStages :: Env -> [Text] -> IO ()
mempoolStages env stale = do
  _ <- rpc env "setmocktime" [Number 0]
  touched <- newTouched
  miner <- text <$> inWallet env "miner" "getnewaddress" ["", "bech32"]
  let pool = Pool {env, touched, miner}
      ask' stage watched = stageRequests env touched watched "" >>= \asked -> compareStage env stage asked stale False
  -- A chain of three, each spending the output of the one before
  a1 <- address pool "legacy"
  a2 <- address pool "bech32"
  a3 <- address pool "p2sh-segwit"
  parent <- pay pool a1 100000000
  child <- spend pool parent a1 a2 (100000000 - 10000) >>= send pool
  grandchild <- spend pool child a2 a3 (100000000 - 20000) >>= send pool
  -- A replacement by fee
  replaced <- address pool "bech32m" >>= \a -> pay pool a 50000000
  replacing <- inWallet env "miner" "bumpfee" [String replaced] >>= touch pool . text . field "txid"
  -- One that the next block confirms
  confirmed <- address pool "legacy" >>= \a -> pay pool a 30000000
  -- One that a conflict in the next block removes
  (lost, lostAmount) <- coin pool
  conflicted <- address pool "bech32" >>= \a -> signed pool [lost] [(a, lostAmount - 10000)] >>= send pool
  conflicting <- address pool "bech32" >>= \a -> signed pool [lost] [(a, lostAmount - 20000)]
  -- Transactions to publish: one that the node takes, one with no fee,
  -- one that spends a spent output, one that conflicts with a smaller fee
  (fresh, freshAmount) <- coin pool
  taken <- address pool "bech32" >>= \a -> signed pool [fresh] [(a, freshAmount - 10000)]
  noFee <- address pool "bech32" >>= \a -> signed pool [fresh] [(a, freshAmount)]
  spent <- spentInBlock env
  double <- text <$> rpc env "createrawtransaction" [Array [spent], Array [object [miner .= coins 1000000]]]
  weak <- address pool "bech32" >>= \a -> spend pool child a2 a (100000000 - 20000)
  parentRaw <- text <$> rpc env "getrawtransaction" [String parent]
  let watched = Set.fromList [parent, child, grandchild, replaced, replacing, confirmed, conflicted]
  waitUntilAgreed env watched Set.empty
  asked <- stageRequests env touched watched ""
  compareStage env "unconfirmed" (asked <> map (publish "publish") [taken, noFee, double, weak, parentRaw]) stale False
  watched' <- (`Set.insert` watched) <$> (idOf env taken >>= touch pool)
  -- A block that confirms one and holds a conflict of another
  block <- text . field "hash" <$> rpc env "generateblock" [String miner, Array [String confirmed, String conflicting]]
  watched'' <- (`Set.insert` watched') <$> (idOf env conflicting >>= touch pool)
  say ("block " <> block <> " confirms " <> confirmed <> " and removes " <> conflicted)
  waitUntilAgreed env watched'' Set.empty
  ask' "after a block" watched''
  -- A reorganisation that returns a transaction to the mempool
  returned <- address pool "p2sh-segwit" >>= \a -> pay pool a 20000000
  let watched3 = Set.insert returned watched''
  waitUntilAgreed env watched3 Set.empty
  left <- text . field "hash" <$> rpc env "generateblock" [String miner, Array [String returned]]
  waitUntilAgreed env watched3 Set.empty
  -- haskoin-store hears of a reorganisation only from a longer chain: two
  -- blocks without the transaction replace the one that held it
  _ <- rpc env "invalidateblock" [String left]
  _ <- rpc env "generateblock" [String miner, Array []]
  _ <- rpc env "generateblock" [String miner, Array []]
  say ("block " <> left <> " left the chain, and " <> returned <> " is unconfirmed again")
  waitUntilAgreed env watched3 Set.empty
  asked' <- stageRequests env touched watched3 ""
  compareStage env "after a reorganisation" asked' (stale <> [left]) False
