{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- | The chain of Bitcoin of the trial, made on the node with its wallets
-- ('makeChain'), and what the node says of a chain ('chainFacts'), on
-- either chain.
module Trial.Chain
  ( makeChain,
    chainFacts,
    staleBlocks,
  )
where

import Control.Monad (forM, forM_, replicateM, when)
import Data.Bytewise.Json (Value (..), object, (.=))
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Haskoin.Indexer.Node.Rpc (call)
import Trial.Addresses (addressesOf)
import Trial.Env (Env (..), inWallet, rpc, say, startIndexerOnce)
import Trial.Options (Ports (..))
import Trial.Requests (Facts (..))
import Trial.Rpc (coins, field, firstOf, integer, items, maybeField, text)
import Trial.Servers (waitForBest)

-- | The clock of the blocks: each block 10 minutes after the last, so that
-- the times of the blocks are far apart and the search of a block by its
-- time has blocks to choose from.
data Clock = Clock
  { time :: !(IORef Integer),
    miner :: !Text
  }

-- | Mines blocks one at a time, each 10 minutes after the last, the node's
-- clock set so many seconds back, to an address or a descriptor.
mine :: Env -> Clock -> Int -> Either Text Text -> Integer -> IO [Text]
mine env clock count to back = fmap concat . replicateM count $ do
  modifyIORef' clock.time (+ 600)
  now <- readIORef clock.time
  _ <- rpc env "setmocktime" [Number (fromInteger (now - back))]
  map text . items <$> case to of
    Left described -> rpc env "generatetodescriptor" [Number 1, String described]
    Right address -> rpc env "generatetoaddress" [Number 1, String address]

-- | A block to the miner's address.
mineBlocks :: Env -> Clock -> Int -> IO ()
mineBlocks env clock count = () <$ mine env clock count (Right clock.miner) 0

-- | A descriptor with its checksum.
descriptor :: Env -> Text -> IO Text
descriptor env body = (\info -> body <> "#" <> text (field "checksum" info)) <$> rpc env "getdescriptorinfo" [String body]

-- | An object of the RPC of addresses and amounts.
amounts :: [(Text, Integer)] -> Value
amounts pairs = object [address .= coins satoshis | (address, satoshis) <- pairs]

-- | A chain with every case of the routes: addresses of each type, paid
-- and spent; coinbases to an address, to a public key, to a bare multisig
-- and to OP_RETURN alone; a transaction of 300 outputs and one of 300
-- inputs; an address of more than 1,000 transactions; a spend in the
-- block of its output; OP_RETURN in a transaction; multisig addresses;
-- times that go back; and a reorganisation that replaces a transaction.
-- The indexer starts after block 123: it settles blocks 0 to 23 and
-- follows from there, and blocks 121 to 123 reach its files at its fold.
makeChain :: Env -> IO ()
makeChain env = do
  now <- floor <$> getPOSIXTime
  time <- newIORef (now - 600 * (420 + 20))
  -- before the wallets, which skip the blocks older than themselves
  start <- readIORef time
  _ <- rpc env "setmocktime" [Number (fromInteger start)]
  _ <- rpc env "createwallet" ["miner"]
  _ <- rpc env "createwallet" ["users"]
  let types = ["legacy", "p2sh-segwit", "bech32", "bech32m"] :: [Text]
      newAddress name kind = text <$> inWallet env name "getnewaddress" ["", String kind]
      miner = inWallet env "miner"
      users = inWallet env "users"
  minerAddress <- newAddress "miner" "bech32"
  let clock = Clock {time, miner = minerAddress}
      block = mineBlocks env clock
  coinbaseTo <- mapM (newAddress "miner") types
  forM_ [0 .. 119 :: Int] $ \i -> mine env clock 1 (Right (coinbaseTo !! (i `mod` 4))) 0
  keys <- replicateM 3 $ do
    address <- newAddress "miner" "legacy"
    text . field "pubkey" <$> miner "getaddressinfo" [String address]
  forM_ ["pk(" <> keys !! 0 <> ")", "multi(1," <> keys !! 1 <> "," <> keys !! 2 <> ")", "raw(6a0568656c6c6f)"] $ \body ->
    descriptor env body >>= \d -> mine env clock 1 (Left d) 0
  startIndexerOnce env
  block 100
  -- Addresses of each type, paid in several blocks
  userAddresses <- concat <$> forM types (\kind -> replicateM 25 (newAddress "users" kind))
  forM_ [0 .. 3] $ \round' -> do
    let paidNow = [(a, (toInteger round' + 1) * 100000000 + i * 100000) | (i, a) <- zip [0 ..] (every4 round' userAddresses)]
    _ <- miner "sendmany" ["", amounts paidNow]
    block 1
  -- Multisig addresses: P2SH, P2SH-P2WSH and P2WSH
  forM_ ["legacy", "p2sh-segwit", "bech32" :: Text] $ \kind -> do
    multisig <- text . field "address" <$> rpc env "createmultisig" [Number 2, Array (map String keys), String kind]
    miner "sendtoaddress" [String multisig, coins 50000000]
  -- Spends between the users, of several inputs each
  forM_ [0 .. 39 :: Int] $ \i -> do
    _ <- users "sendtoaddress" [String (userAddresses !! ((7 * i) `mod` length userAddresses)), coins (150000000 + toInteger i * 1000000)]
    when (i `mod` 10 == 9) (block 1)
  -- A transaction of 300 outputs, and the other outputs of an address in
  -- it, which then has outputs 1 and 256 of one transaction
  many <- forM [0 .. 299 :: Int] $ \i -> newAddress "users" (types !! (i `mod` 4))
  _ <- miner "sendmany" ["", amounts [(a, 1000000) | a <- many]]
  block 1
  -- An address with a long history: 1,100 payments, 25 to a block
  busy <- newAddress "users" "legacy"
  forM_ [0 .. 1099 :: Integer] $ \i -> do
    _ <- miner "sendtoaddress" [String busy, coins (100000 + i)]
    when (i `mod` 25 == 24) (block 1)
  block 1
  -- Spends of the busy address, and a transaction of 300 inputs
  forM_ (take 30 userAddresses) $ \a -> users "sendtoaddress" [String a, coins 1000000]
  block 1
  spendable <- take 300 . items <$> users "listunspent" [Number 1, Number 9999999, Array [String busy]]
  let inputs = Array [object ["txid" .= field "txid" c, "vout" .= field "vout" c] | c <- spendable]
  _ <- users "sendall" [Array [String (userAddresses !! 0)], Null, Null, Null, object ["inputs" .= inputs]]
  block 1
  -- A spend in the block of its output, and OP_RETURN in a transaction
  first <- text <$> users "sendtoaddress" [String (userAddresses !! 5), coins 200000000]
  outputs <- items . field "vout" <$> rpc env "getrawtransaction" [String first, Bool True]
  vout <- firstOf "no output pays the address" [field "n" o | o <- outputs, maybeField "address" (field "scriptPubKey" o) == Just (String (userAddresses !! 5))]
  raw <- rpc env "createrawtransaction" [Array [object ["txid" .= first, "vout" .= vout]], Array [amounts [(userAddresses !! 6, 200000000 - 10000)]]]
  signedSend env raw
  dataRaw <- rpc env "createrawtransaction" [Array [], Array [object ["data" .= ("6f6e65" :: Text)], amounts [(userAddresses !! 7, 25000000)]]]
  funded <- field "hex" <$> users "fundrawtransaction" [dataRaw]
  signedSend env funded
  block 1
  -- Times that go back: a block before the one before it
  _ <- mine env clock 3 (Right minerAddress) 1700
  -- A reorganisation that replaces a transaction: both servers saw the
  -- stale block, and the transaction that it held leaves the chain
  replaced <- text <$> users "sendtoaddress" [String (userAddresses !! 9), coins 30000000]
  [stale] <- mine env clock 1 (Right minerAddress) 0
  waitForBest env.asker env.ports.store stale
  waitForBest env.asker env.ports.index stale
  _ <- rpc env "invalidateblock" [String stale]
  _ <- users "bumpfee" [String replaced]
  block 3
  count <- integer <$> rpc env "getblockcount" []
  say ("chain: " <> T.pack (show (count + 1)) <> " blocks; stale block " <> stale <> "; replaced transaction " <> replaced)
  where
    every4 start list = [x | (i, x) <- zip [0 :: Int ..] list, i `mod` 4 == start]
    signedSend e raw = do
      signed <- inWallet e "users" "signrawtransactionwithwallet" [raw]
      () <$ rpc e "sendrawtransaction" [field "hex" signed]

-- | The blocks, the transactions and the addresses of the main chain, and
-- the blocks of the other branches that the node has, as it gives them.
chainFacts :: Env -> IO Facts
chainFacts env = do
  top <- integer <$> rpc env "getblockcount" []
  blocks <- forM [0 .. top] $ \h -> rpc env "getblockhash" [Number (fromInteger h)] >>= \hash -> rpc env "getblock" [hash, Number 2]
  let txs = concatMap (items . field "tx") blocks
      paid = Map.fromListWith (flip (<>)) [(address, [text (field "txid" tx)]) | tx <- txs, output <- items (field "vout" tx), address <- addressesOf (field "scriptPubKey" output)]
  stale <- staleBlocks env
  pure
    Facts
      { blocks = [(text (field "hash" b), integer (field "time" b)) | b <- blocks],
        txids = [text (field "txid" tx) | tx <- txs],
        paid,
        stale = [text (field "hash" b) | b <- stale],
        staleTxs = [text (field "txid" tx) | b <- stale, tx <- items (field "tx" b)]
      }

-- | The blocks of the branches beside the main chain that the node has: a
-- header whose block it never got ends its branch.
staleBlocks :: Env -> IO [Value]
staleBlocks env = do
  tips <- items <$> rpc env "getchaintips" []
  concat <$> forM tips (\tip -> walk (integer (field "branchlen" tip)) (text (field "hash" tip)))
  where
    walk :: Integer -> Text -> IO [Value]
    walk 0 _ = pure []
    walk left cursor =
      call env.node "getblock" [String cursor, Number 2] >>= \case
        Right block -> (block :) <$> walk (left - 1) (text (field "previousblockhash" block))
        Left _ -> pure []
