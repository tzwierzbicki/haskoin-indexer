{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- | The steps of the stage of @hw@ ("Trial.Hw") that every server of
-- @hw@ goes through, each checked in @hw@'s own answers: a payment
-- received, a payment sent, a reorganisation, the tokens of Bitcoin Cash,
-- a payment replaced (wallet mode on Bitcoin), and the same wallet synced
-- against haskoin-store.
module Trial.Hw.Steps
  ( receivePayment,
    Sent (..),
    sendPayment,
    reorganise,
    tokens,
    replacePayment,
    againstStore,
  )
where

import Control.Concurrent (threadDelay)
import Data.Bytewise.Json (Value (..), decodeStrict, object, toJSON, (.=))
import Data.Bytewise.Json.KeyMap qualified as KeyMap
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Haskoin.Script.CashToken (TokenAmount (TokenAmount), TokenData (..))
import Haskoin.Transaction.Common (hexToTxHash)
import System.Exit (ExitCode (..))
import Trial.Cash.Tx (tokenJson)
import Trial.Env (Env (..), rpc)
import Trial.Hw.Home
import Trial.Hw.Run
import Trial.Hw.WalletMode (WalletServer, startServer, stopServer)
import Trial.Options (Ports (..))
import Trial.Rpc (callNode, coins, field, integer, items, quit, satoshisOf, text)
import Trial.Stages (Fate (..))

-- | 1. A payment of 1.5 coins, unconfirmed then confirmed; with wallet
-- mode, its block comes while wallet mode is stopped.
receivePayment :: HwRun -> Home -> Maybe WalletServer -> IO ()
receivePayment run index server = do
  balance run index >>= \b -> expect run "a new wallet syncs with nothing" b (Balance 0 0 0 0)
  _ <- receive run index >>= \address -> pay run address 150000000
  balance run index >>= \b -> expect run "a payment is unconfirmed" b (Balance 0 150000000 0 1)
  case server of
    Just s -> stopServer s >> mine run 1 >> startServer s []
    Nothing -> () <$ mine run 1
  balance run index >>= \b -> expect run "the payment is confirmed" b (Balance 150000000 0 150000000 1)

-- | The payment that @hw@ sent: its id, its block and the height of that
-- block, and the change left to the wallet.
data Sent = Sent
  { txid :: !Text,
    block :: !Text,
    height :: !Integer,
    left :: !Integer
  }

-- | 2. A payment of 0.4 coins to the node, which @hw@ publishes through
-- its server: unconfirmed, then confirmed.
sendPayment :: HwRun -> Home -> String -> IO Sent
sendPayment run index rate = do
  to <- text <$> newFundsAddress run
  answer <- field "tx" <$> signed run index ["send", T.unpack to <> ":0.4", "--fee-rate", rate, "--yes"]
  let txid = text (field "txid" answer)
      fee = integer (field "fee" answer)
      -- 1.5 coins, less 0.4 and the fee
      left = 150000000 - 40000000 - fee
  change <- case [v | Object o <- [field "myoutputs" answer], (_, v) <- KeyMap.toList o] of
    [one] -> pure one
    other -> failStep run "hw send" ("one output of the wallet, not " <> T.pack (show (length other)))
  reached run txid >>= \r -> expect run "the node has the payment that hw sent through the indexer" r True
  waitUntilServed run (Just (txid, InMempool))
  expect run "the change is what is left" (integer (field "value" change)) left
  balance run index >>= \b -> expect run "the change is unconfirmed" b (Balance 0 left left 1)
  block <-
    mine run 1 >>= \case
      [hash] -> pure hash
      _ -> quit "one block mined, not one hash"
  height <- integer . field "height" <$> rpc run.env "getblockheader" [String block]
  balance run index >>= \b -> expect run "the change is confirmed" b (Balance left 0 left 1)
  txOf run index txid >>= \tx -> expect run "the payment is in its block" (heightOf tx) (Just (AtHeight height))
  pure Sent {txid, block, height, left}

-- | Whether the trial's node has a transaction in its mempool, which may
-- come from the pruned node through the network.
reached :: HwRun -> Text -> IO Bool
reached run txid = go (300 :: Int)
  where
    go left = do
      there <- elem (String txid) . items <$> rpc run.env "getrawmempool" []
      if there || left == 0 then pure there else threadDelay 200000 >> go (left - 1)

-- | 3. Two blocks without the payment replace the one that held it: the
-- payment is unconfirmed again, then confirmed in the block after them.
-- The node keeps it out of those blocks by its priority: Bitcoin Cash
-- Node has no @generateblock@.
reorganise :: HwRun -> Home -> Sent -> IO ()
reorganise run index sent = do
  _ <- rpc run.env "invalidateblock" [String sent.block]
  _ <- rpc run.env "prioritisetransaction" [String sent.txid, Number 0, Number (-100000000)]
  _ <- mine run 2
  inMempool <- elem (String sent.txid) . items <$> rpc run.env "getrawmempool" []
  expect run "the node has the payment back in its mempool" inMempool True
  waitUntilServed run (Just (sent.txid, InMempool))
  txOf run index sent.txid >>= \tx -> expect run "after the reorganisation, the payment is unconfirmed" (heightOf tx) (Just InMempool)
  balance run index >>= \b -> expect run "after the reorganisation, the change is unconfirmed" b (Balance 0 sent.left sent.left 1)
  _ <- rpc run.env "prioritisetransaction" [String sent.txid, Number 0, Number 100000000]
  _ <- mine run 1
  waitUntilServed run (Just (sent.txid, AtHeight (sent.height + 2)))
  txOf run index sent.txid >>= \tx -> expect run "the payment is in the block that replaces its first" (heightOf tx) (Just (AtHeight (sent.height + 2)))
  balance run index >>= \b -> expect run "the change is confirmed again" b (Balance sent.left 0 sent.left 1)

-- | 4. On Bitcoin Cash, an output with tokens pays the wallet: @hw@ sees
-- that it holds tokens, from the byte 0xef that starts its pkscript in
-- the server's answer, locks it, refuses to spend it, and leaves it out of
-- a payment of all the coins.
tokens :: HwRun -> Home -> String -> Integer -> IO ()
tokens run index rate left = do
  address <- receive run index
  paid <- payTokens run address
  _ <- mine run 1
  unspent <- served run index.port (T.encodeUtf8 ("/address/unspent?addresses=" <> address))
  script <- case maybe [] items unspent of
    [one] -> pure (text (field "pkscript" one))
    other -> failStep run "the coin with tokens" ("one coin of the address, not " <> T.pack (show (length other)))
  expect run "the indexer gives the pkscript of the output with its prefix of tokens" (T.take 2 script) "ef"
  syncResult run index >>= \r -> expect run "hw counts the coin with tokens as new, at its 10,000 satoshis" (map integer (items (field "tokencoins" r))) [10000]
  held <- coinsOf run index
  coin <- case [c | c <- held, field "txid" (field "outpoint" c) == String paid] of
    c : _ -> pure c
    [] -> failStep run "the coin with tokens" "hw does not list it"
  expect run "hw locks the coin with tokens" (field "spendable" coin, field "lock" coin /= Null || field "lockedby" coin /= Null) (Bool False, True)
  -- 10,000 satoshis more, which hw cannot spend
  balance run index >>= \b -> expect run "the balance counts the coin with tokens, which is not spendable" b (Balance (left + 10000) 0 left 2)
  to <- text <$> newFundsAddress run
  refused <- mnemonicInput run >>= runHw index ["--json", "send", T.unpack to <> ":0.00005", "--coin", T.unpack paid <> ":0", "--fee-rate", rate, "--yes"]
  expect run "hw refuses to spend the coin with tokens" (refused.code /= ExitSuccess) True
  said <- hidden run (if "{" `T.isPrefixOf` refused.out then maybe refused.out (text . field "error") (decodeStrict (T.encodeUtf8 refused.out)) else T.strip refused.err)
  say ("   hw says: " <> said)
  everything <- text <$> newFundsAddress run
  answer <- field "tx" <$> signed run index ["sendall", T.unpack everything, "--fee-rate", rate, "--yes"]
  let spent = [(text (field "txid" o), integer (field "index" o)) | Object entries <- [field "myinputs" answer], (_, entry) <- KeyMap.toList entries, o <- items (field "outpoints" entry)]
  expect
    run
    "a payment of all the coins spends the one plain coin, and leaves the coin with tokens out"
    (length spent, (paid, 0) `elem` spent)
    (1, False)
  _ <- mine run 1
  kept <- rpc run.env "gettxout" [String paid, Number 0]
  expect run "the node still has the coin with tokens" (kept /= Null) True
  after <- coinsOf run index
  expect run "hw is left with the coin with tokens" [(text (field "txid" (field "outpoint" c)), integer (field "index" (field "outpoint" c))) | c <- after] [(paid, 0)]

-- | A new category of 1,000 fungible tokens, on an output of 10,000
-- satoshis to an address, from a mature coinbase of the node's wallet of
-- the trial, which is the category; once every server has it in its
-- mempool.
payTokens :: HwRun -> Text -> IO Text
payTokens run address = do
  unspent <- items <$> callNode run.funds "listunspent" [Number 100]
  coin <- case [c | c <- unspent, integer (field "vout" c) == 0] of
    c : _ -> pure c
    [] -> quit "the node's wallet of the trial has no mature coinbase"
  change <- callNode run.funds "getrawchangeaddress" []
  let category = text (field "txid" coin)
  token <- maybe (quit ("not a transaction id: " <> T.unpack category)) (\c -> pure TokenData {category = c, amount = TokenAmount 1000, nft = Nothing}) (hexToTxHash category)
  let outputs =
        [ object [address .= object ["amount" .= coins 10000, "tokenData" .= tokenJson token]],
          -- the fee: 1,000 satoshis
          object [text change .= coins (satoshisOf (field "amount" coin) - 11000)]
        ]
  raw <- rpc run.env "createrawtransaction" [toJSON [object ["txid" .= category, "vout" .= (0 :: Int)]], toJSON outputs]
  hex <- field "hex" <$> callNode run.funds "signrawtransactionwithwallet" [raw]
  txid <- text <$> rpc run.env "sendrawtransaction" [hex]
  waitUntilServed run (Just (txid, InMempool))
  pure txid

-- | On Bitcoin, in wallet mode: a payment of 0.3 coins that the node
-- replaces with a higher fee (Bitcoin Cash has no replacement); @hw@ has
-- the second and not the first, and counts the payment once.
replacePayment :: HwRun -> Home -> Integer -> IO ()
replacePayment run index left = do
  address <- receive run index
  firstId <- text <$> callNode run.funds "sendtoaddress" [String address, coins 30000000, String "", String "", Bool False, Bool True]
  waitUntilServed run (Just (firstId, InMempool))
  secondId <- text . field "txid" <$> callNode run.funds "bumpfee" [String firstId]
  waitUntilServed run (Just (secondId, InMempool))
  _ <- syncResult run index
  ids <- map (text . field "txid") <$> txsOf run index
  expect run "after a replacement, hw has the second payment and not the first" (secondId `elem` ids, firstId `elem` ids) (True, False)
  -- 30,000,000 satoshis unconfirmed beside the change
  balance run index >>= \b -> expect run "after a replacement, the payment counts once" b (Balance left 30000000 left 2)
  _ <- mine run 1
  balance run index >>= \b -> expect run "the replacement is confirmed" b (Balance (left + 30000000) 0 (left + 30000000) 2)

-- | 5. The same wallet in a second home, synced against haskoin-store:
-- the same balance, transactions and coins as the first.
againstStore :: HwRun -> Home -> IO ()
againstStore run index = do
  waitUntilServed run Nothing
  withHomeOn run run.env.ports.store "hw-store" $ \store -> do
    existing run store
    mine' <- views run index
    theirs <- views run store
    sameViews run (\name -> "hw sees the same " <> name <> " through haskoin-store") "the indexer against haskoin-store" mine' theirs
