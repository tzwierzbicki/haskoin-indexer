{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- | What the steps of the stage of @hw@ share ("Trial.Hw"): its state, its
-- checks, the waits until the servers have what the node has, the
-- payments of the node, and what @hw@ shows, read from its answers in
-- JSON (@--json@).
--
-- __The mnemonic__ of the trial's wallet stays in memory: @hw@ gets it on
-- its standard input, the sheets that @hw@ writes of it are deleted at
-- once, and every text of @hw@ that the run prints has its words taken
-- out ('hidden').
module Trial.Hw.Run
  ( -- * A run of the stage
    Mode (..),
    HwRun (..),
    newHwRun,
    walletPort,
    withHomeOn,

    -- * Checks
    expect,
    failStep,
    hidden,
    say,

    -- * The servers and the node
    waitUntilServed,
    served,
    mine,
    pay,
    newFundsAddress,
    feeRate,
    prepareFunds,

    -- * hw
    hwJson,
    signed,
    mnemonicInput,
    newMnemonic,
    existing,
    Balance (..),
    syncResult,
    balance,
    receive,
    coinsOf,
    txsOf,
    txOf,
    heightOf,
    addresses,

    -- * Views of hw that two homes compare
    views,
    sameViews,
  )
where

import Control.Concurrent (threadDelay)
import Control.Monad (unless, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Lazy qualified as L
import Data.Bytewise.Json (Value (..), decodeStrict, encode, object, parseMaybe, toJSON, (.:), (.=))
import Data.Bytewise.Json.KeyMap qualified as KeyMap
import Data.Char (isAlpha, isAlphaNum, isLower)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.List (sort)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Text.IO qualified as T
import Haskoin.Indexer.Exceptions (trySync)
import Haskoin.Indexer.Node.Rpc (Rpc, walletRpc)
import System.Directory (removePathForcibly)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import Trial.Ask (Reply (..), Source (..), ask, get)
import Trial.Env (Env (..), rpc)
import Trial.Hw.Home
import Trial.Options (Ports (..), Settings (..))
import Trial.Rpc (callNode, coins, field, integer, items, maybeField, quit, satoshisOf, text)
import Trial.Servers (bestHash)
import Trial.Stages (Fate (..), serverFate)

-- | The server of @hw@ in a run of the stage.
data Mode
  = -- | the whole index of @store-compare@
    WholeIndex
  | -- | the program in wallet mode, on the trial's node
    WalletMode
  | -- | the program in wallet mode, on a pruned node that follows the
    -- trial's node (Bitcoin only)
    PrunedWalletMode
  deriving (Eq)

-- | A run of the stage: the run of @store-compare@ around it, @hw@, the
-- mode, and what the run gathers.
data HwRun = HwRun
  { env :: !Env,
    hw :: !Hw,
    mode :: !Mode,
    -- | the node's wallet that pays @hw@ and mines
    funds :: !Rpc,
    -- | the words of the mnemonic, kept out of everything printed
    secret :: !(IORef [Text]),
    -- | the checks that passed
    checked :: !(IORef Int),
    -- | the ports of the servers that run, which every wait asks
    servers :: !(IORef [Int])
  }

-- | A new run of the stage in a mode, with the whole index and
-- haskoin-store as its servers.
newHwRun :: Env -> Hw -> Mode -> IO HwRun
newHwRun env hw mode = do
  secret <- newIORef []
  checked <- newIORef 0
  servers <- newIORef [env.ports.index, env.ports.store]
  pure HwRun {env, hw, mode, funds = walletRpc "hw-trial-funds" env.node, secret, checked, servers}

-- | The port of the program in wallet mode.
walletPort :: HwRun -> Int
walletPort run = run.env.ports.wallet

-- | Runs an action with a new home of a name, whose settings name the
-- server on a port ('withHome').
withHomeOn :: HwRun -> Int -> String -> (Home -> IO a) -> IO a
withHomeOn run = withHome run.hw run.env.settings.work run.env.net

-- | Prints a line of the run.
say :: Text -> IO ()
say = T.putStrLn

-- | A text of @hw@ without the words of the mnemonic: each word of the
-- text that is one of them becomes @*@.
hidden :: HwRun -> Text -> IO Text
hidden run said = do
  words' <- readIORef run.secret
  let wordChar c = isAlphaNum c || c == '_'
      hide piece = if piece `elem` words' then "*" else piece
  pure (T.concat (map hide (T.groupBy (\a b -> wordChar a == wordChar b) said)))

-- | Ends the run of the stage with the step that failed and why.
failStep :: HwRun -> Text -> Text -> IO a
failStep run step why = hidden run why >>= \shown -> quit (T.unpack ("failed: " <> step <> ": " <> shown))

-- | A check of a step: what @hw@ shows against what it should show.
expect :: (Eq a, Show a) => HwRun -> Text -> a -> a -> IO ()
expect run step seen wanted = do
  when (seen /= wanted) $ failStep run step ("hw shows " <> T.pack (show seen) <> ", and should show " <> T.pack (show wanted))
  modifyIORef' run.checked (+ 1)
  say ("ok: " <> step)

-- ------------------------------------------------------------- the servers

-- | The JSON answer of a server to a GET, or none: an error, or no server.
served :: HwRun -> Int -> ByteString -> IO (Maybe Value)
served run port target =
  trySync (ask run.env.asker FromLoopback port (get "hw" target)) >>= \case
    Right reply | reply.status == 200 -> pure (decodeStrict reply.body)
    _ -> pure Nothing

-- | Waits until each server has the node's best block, and has the
-- node's mempool, which @hw@ asks in @\/health@ before a sync; and, if one
-- is asked, a transaction where it should be. Wallet mode, just started,
-- may have the node's best block before it has read the node's mempool,
-- which @hw@ refuses; until its first sync, or a new one, has ended, it
-- refuses every question about transactions, and says so: a moment after
-- @\/health@ is well, at the end of a sync.
waitUntilServed :: HwRun -> Maybe (Text, Fate) -> IO ()
waitUntilServed run wanted = readIORef run.servers >>= mapM_ (wait (900 :: Int))
  where
    wait left port = do
      ready <- servesNow port
      unless ready $
        if left == 0
          then failStep run "wait" ("the server on port " <> T.pack (show port) <> " does not have the node's best block" <> maybe "" (\(t, f) -> ", nor " <> t <> " at " <> T.pack (show f)) wanted)
          else threadDelay 200000 >> wait (left - 1) port
    servesNow port = do
      best <- text <$> rpc run.env "getbestblockhash" []
      block <- bestHash run.env.asker port
      synced <- mempoolSynced <$> served run port "/health"
      loading <-
        if port == walletPort run
          then if synced == Just True then syncing port else pure True
          else pure (synced == Just False)
      if block /= Just best || loading
        then pure False
        else case wanted of
          Nothing -> pure True
          Just (txid, f) -> either (const False) (== f) <$> trySync (serverFate run.env port txid)
    -- wallet mode refuses questions for a sync that has not ended: asked
    -- for an id that no chain holds, it says so
    syncing port =
      trySync (ask run.env.asker FromLoopback port (get "hw" ("/transactions?txids=" <> B.replicate 64 48))) >>= \case
        Right reply -> pure ("first sync" `B.isInfixOf` reply.body)
        Left _ -> pure False

-- | Whether a report of @\/health@ says that the server has its node's
-- mempool: the field @synced@ of its check @mempool@, in the format of
-- Haskoin Store 3; none for no report, or a report without that check, as
-- the one of wallet mode during a first sync.
mempoolSynced :: Maybe Value -> Maybe Bool
mempoolSynced health =
  case [c | Just checks <- [health >>= maybeField "checks"], c <- items checks, maybeField "type" c == Just (String "mempool")] of
    check : _ | Just (Bool synced) <- maybeField "data" check >>= maybeField "synced" -> Just synced
    _ -> Nothing

-- ------------------------------------------------------------- the node

-- | Mines blocks to the node's wallet of the trial, and waits until every
-- server has them; their hashes.
mine :: HwRun -> Integer -> IO [Text]
mine run count = do
  address <- newFundsAddress run
  hashes <- map text . items <$> rpc run.env "generatetoaddress" [Number (fromInteger count), address]
  waitUntilServed run Nothing
  pure hashes

-- | A new address of the node's wallet of the trial.
newFundsAddress :: HwRun -> IO Value
newFundsAddress run = callNode run.funds "getnewaddress" []

-- | Pays satoshis to an address from the node's wallet of the trial, and
-- waits until every server has the payment in its mempool.
pay :: HwRun -> Text -> Integer -> IO Text
pay run address satoshis = do
  txid <- text <$> callNode run.funds "sendtoaddress" [String address, coins satoshis]
  waitUntilServed run (Just (txid, InMempool))
  pure txid

-- | The satoshis a byte that @hw@ pays, as its option takes them: one
-- above the least of the node.
feeRate :: HwRun -> IO String
feeRate run = do
  perKb <- satoshisOf . field "mempoolminfee" <$> rpc run.env "getmempoolinfo" []
  pure (show ((perKb + 999) `div` 1000 + 1))

-- | The node's wallet of the trial, loaded or made, with mature coins.
prepareFunds :: HwRun -> IO ()
prepareFunds run = do
  loaded <- map text . items <$> rpc run.env "listwallets" []
  unless ("hw-trial-funds" `elem` loaded) $
    callNode run.env.node "loadwallet" [String "hw-trial-funds"] `orElse` callNode run.env.node "createwallet" [String "hw-trial-funds"]
  void (mine run 101)
  where
    orElse first second = trySync first >>= either (const (void second)) (const (pure ()))

-- ------------------------------------------------------------- hw

-- | The answer of a command of @hw@ in JSON, or the end of the run.
hwJson :: HwRun -> Home -> [String] -> Text -> IO Value
hwJson run home command input = do
  outcome <- runHw home ("--json" : command) input
  let step = "hw " <> T.pack (concat (take 1 command)) <> " in " <> T.pack home.name
  when (outcome.code /= ExitSuccess) $ failStep run step (outcome.out <> outcome.err)
  maybe (failStep run step ("no JSON: " <> outcome.out)) pure (decodeStrict (T.encodeUtf8 outcome.out))

-- | A command of @hw@ that signs, given the mnemonic and no passphrase.
signed :: HwRun -> Home -> [String] -> IO Value
signed run home command = mnemonicInput run >>= hwJson run home command

-- | What @hw@ reads before it signs: the mnemonic, and no passphrase.
mnemonicInput :: HwRun -> IO Text
mnemonicInput run = (<> "\n\n") . T.unwords <$> readIORef run.secret

-- | A new mnemonic and its wallet in a home, with no passphrase: the
-- mnemonic of the run.
newMnemonic :: HwRun -> Home -> IO ()
newMnemonic run home = do
  outcome <- runHw home ["newportfolio", "--one-line"] "\n\n"
  removePathForcibly (home.folder </> ".hw" </> "mnemonic-sheets")
  case filter isMnemonic (map T.words (T.lines outcome.out)) of
    words' : _ | outcome.code == ExitSuccess -> modifyIORef' run.secret (<> words')
    _ -> failStep run "hw newportfolio" "no mnemonic"
  where
    isMnemonic ws = length ws == 12 && all (T.all (\c -> isAlpha c && isLower c)) ws

-- | The wallet of the mnemonic of the run in another home, or as another
-- portfolio of a home: @hw@ asks the words twice.
existing :: HwRun -> Home -> IO ()
existing run home = do
  words' <- (<> "\n") . T.unwords <$> readIORef run.secret
  outcome <- runHw home ["newportfolio", "--existing"] (words' <> words' <> "\n\n")
  removePathForcibly (home.folder </> ".hw" </> "mnemonic-sheets")
  when (outcome.code /= ExitSuccess) $ failStep run ("hw newportfolio --existing in " <> T.pack home.name) (outcome.out <> outcome.err)

-- | The confirmed, unconfirmed and spendable satoshis of a wallet, and
-- its coins.
data Balance = Balance
  { confirmed :: !Integer,
    unconfirmed :: !Integer,
    spendable :: !Integer,
    coins :: !Integer
  }
  deriving (Eq, Show)

-- | The result of a sync of a home of one portfolio: its balance, the
-- best height, the values of the new coins with tokens.
syncResult :: HwRun -> Home -> IO Value
syncResult run home = hwJson run home ["sync"] "" >>= \answer -> single run "hw sync" (items (field "syncres" answer))

-- | The balance after a sync.
balance :: HwRun -> Home -> IO Balance
balance run home = do
  b <- field "balance" <$> syncResult run home
  let n key = integer (field key b)
  pure Balance {confirmed = n "confirmed", unconfirmed = n "unconfirmed", spendable = n "spendable", coins = n "coins"}

-- | A new address to receive.
receive :: HwRun -> Home -> IO Text
receive run home = text . field "address" . field "address" <$> hwJson run home ["receive"] ""

-- | The coins that the last sync stored.
coinsOf :: HwRun -> Home -> IO [Value]
coinsOf run home = hwJson run home ["coins", "--verbose"] "" >>= \answer -> items . field "coins" <$> single run "hw coins" (items (field "groups" answer))

-- | The transactions that the last sync stored.
txsOf :: HwRun -> Home -> IO [Value]
txsOf run home = hwJson run home ["txs", "--verbose"] "" >>= \answer -> items . field "txs" <$> single run "hw txs" (items (field "groups" answer))

-- | A transaction of the wallet, after a sync.
txOf :: HwRun -> Home -> Text -> IO (Maybe Value)
txOf run home txid = do
  _ <- syncResult run home
  txs <- txsOf run home
  pure $ case [tx | tx <- txs, field "txid" tx == String txid] of
    tx : _ -> Just tx
    [] -> Nothing

-- | Where a transaction of @hw@ is: in a block at a height, or in the
-- mempool; none for a transaction that @hw@ does not have.
heightOf :: Maybe Value -> Maybe Fate
heightOf = fmap $ \tx -> maybe InMempool AtHeight (integer <$> (maybeField "block" tx >>= maybeField "height"))

-- | The receiving and the change addresses that @hw@ gave out, from the
-- groups of its answers, one for each portfolio and network; sorted.
addresses :: HwRun -> Home -> IO [Text]
addresses run home = do
  answers <- mapM (\change -> hwJson run home ("addresses" : change) "") [[], ["--change"]]
  pure (sort [text (field "address" a) | answer <- answers, group <- items (field "groups" answer), a <- items (field "addresses" group)])

-- | The one item of a list, or the end of the run.
single :: HwRun -> Text -> [a] -> IO a
single run what = \case
  [x] -> pure x
  xs -> failStep run what ("one group or result, not " <> T.pack (show (length xs)))

-- ------------------------------------------------------------- views

-- | A view of @hw@ without what @hw@ keeps of its own, which a second home
-- has not: its pending transactions, the times it made them, its labels.
plain :: Value -> Value
plain = \case
  Object o -> Object (KeyMap.map plain (KeyMap.filterWithKey (\k _ -> k `notElem` local) o))
  Array a -> Array (fmap plain a)
  other -> other
  where
    local = ["pending", "created", "label", "txlabel", "addresslabel"]

-- | Where two views differ, each with its path and both values: the keys
-- of two objects in order, the items of two lists of one length in turn.
differences :: Value -> Value -> [Text]
differences = go "$"
  where
    go path a b = case (a, b) of
      (Object x, Object y) ->
        concat [go (path <> "." <> k) (at k x) (at k y) | k <- sort (KeyMap.keys (KeyMap.union x y))]
      (Array x, Array y) | length x == length y -> concat (zipWith3 go [path <> "[" <> T.pack (show i) <> "]" | i <- [0 :: Int ..]] (foldr (:) [] x) (foldr (:) [] y))
      _ | a == b -> []
      _ -> [path <> ": " <> dumped a <> " against " <> dumped b]
    at k o = fromMaybe Null (parseMaybe (.: k) o)
    dumped = T.take 160 . T.decodeUtf8 . L.toStrict . encode

-- | The balance, the transactions and the coins of a home, after a sync,
-- by their names: what two homes, or one home at two times, compare.
views :: HwRun -> Home -> IO [(Text, Value)]
views run home = do
  b <- balance run home
  txs <- txsOf run home
  held <- coinsOf run home
  let shown = object ["confirmed" .= b.confirmed, "unconfirmed" .= b.unconfirmed, "spendable" .= b.spendable, "coins" .= b.coins]
  pure [("balance", shown), ("transactions", toJSON txs), ("coins", toJSON held)]

-- | Checks that two lists of 'views' are the same but for what @hw@ keeps
-- of its own ('plain'), each view a check of a step named after it, and
-- prints the first differences.
sameViews :: HwRun -> (Text -> Text) -> Text -> [(Text, Value)] -> [(Text, Value)] -> IO ()
sameViews run step against seen wanted =
  sequence_
    [ do
        let found = differences (plain a) (plain b)
        mapM_ (\line -> hidden run line >>= \l -> say ("   " <> name <> ", " <> against <> ": " <> l)) (take 20 found)
        expect run (step name) (length found) 0
    | ((name, a), (_, b)) <- zip seen wanted
    ]
