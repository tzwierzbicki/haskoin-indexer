{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- | Wallet mode in the stage of @hw@ ("Trial.Hw"): the program of the
-- run, started with @--wallet@ on the accounts that @hw@ exports, on the
-- trial's node or on a pruned node that follows it; and the steps that
-- only wallet mode has: its answers against those of the whole index, a
-- new first sync, and a portfolio that a block paid before wallet mode
-- followed it.
--
-- Wallet mode serves on its port of the run ('Ports'), from the folder
-- @WORK\/wallet-index@, which each run of the stage makes anew; its
-- outputs go after those of earlier starts, to @WORK\/wallet-index.out@
-- and @.err@. Each step that reads that log reads what came after the
-- start it looks at: a later run of the stage on the same WORK must not
-- find the lines of an earlier one.
module Trial.Hw.WalletMode
  ( WalletServer,
    withWalletServer,
    startServer,
    stopServer,
    withPrunedNode,
    againstWhole,
    newSync,
    addAccount,
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (finally)
import Control.Monad (forM_, unless, void)
import Data.ByteString qualified as B
import Data.ByteString.Lazy qualified as L
import Data.Bytewise.Json (Value (..), decodeStrict, encode)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (delete, sort)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Haskoin.Indexer.Exceptions (trySync)
import Haskoin.Indexer.Node.Rpc (Rpc)
import Haskoin.Indexer.Started (Started, endStarted, startLogged, stopStarted)
import System.Directory (doesFileExist, removePathForcibly)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO (IOMode (..))
import Trial.Ask (Reply (..), Source (..), ask, get)
import Trial.Env (Env (..), rpc)
import Trial.Hw.Home
import Trial.Hw.Run
import Trial.Nodes (Bitcoind, withNode)
import Trial.Options (Ports (..), Settings (..))
import Trial.Rpc (callNode, field, integer, items, maybeField, nodeAt, text)
import Trial.Servers (Indexer (..))

-- | Wallet mode of a run of the stage, and the node that it follows.
data WalletServer = WalletServer
  { run :: !HwRun,
    -- | the folder and the RPC port of its node
    nodeFolder :: !FilePath,
    nodePort :: !Int,
    -- | the accounts that @hw@ exported last
    accounts :: !(IORef FilePath),
    started :: !(IORef (Maybe Started))
  }

-- | Runs an action beside wallet mode, started on the accounts of the
-- wallet of a home, and on the trial's node or on a pruned node (its
-- folder); wallet mode is stopped at the end, also after a failure.
withWalletServer :: HwRun -> Home -> Maybe FilePath -> (WalletServer -> IO a) -> IO a
withWalletServer run home pruned action = do
  let env = run.env
      (nodeFolder, nodePort) = maybe (env.nodeFolder, env.ports.rpc) (,env.ports.prunedRpc) pruned
  removePathForcibly (indexFolder run)
  accounts <- newIORef ""
  started <- newIORef Nothing
  let server = WalletServer {run, nodeFolder, nodePort, accounts, started}
  exportAccounts server home
  file <- readIORef accounts
  (startServer server ["--wallet", "--descriptors", file, "--yes"] >> action server)
    `finally` (readIORef started >>= mapM_ stopStarted)

-- | The folder of wallet mode, and the file of its messages.
indexFolder, messages :: HwRun -> FilePath
indexFolder run = run.env.settings.work </> "wallet-index"
messages run = run.env.settings.work </> "wallet-index.err"

-- | The accounts of the wallet of a home, which @hw@ writes in it.
exportAccounts :: WalletServer -> Home -> IO ()
exportAccounts server home = do
  let file = home.folder </> "export.jsonl"
  removePathForcibly file
  void (runHw home ["exportwallet", "/root/export.jsonl"] "")
  writeIORef server.accounts file

-- | Starts wallet mode with more options, and waits until every server,
-- it too, has the node's best block and mempool.
startServer :: WalletServer -> [String] -> IO ()
startServer server more = do
  let run = server.run
      env = run.env
      work = env.settings.work
      arguments =
        [ "--net",
          T.unpack env.net,
          "--node",
          server.nodeFolder,
          "--node-rpc",
          "http://127.0.0.1:" <> show server.nodePort,
          "--dir",
          indexFolder run,
          "--port",
          show (walletPort run)
        ]
  startLogged AppendMode env.indexer.program work work "wallet-index" (arguments <> more) >>= writeIORef server.started . Just
  modifyIORef' run.servers (walletPort run :)
  waitUntilServed run Nothing

-- | Stops wallet mode by SIGTERM, which must end it with the code 0.
stopServer :: WalletServer -> IO ()
stopServer server = do
  modifyIORef' server.run.servers (delete (walletPort server.run))
  readIORef server.started
    >>= mapM_
      ( \started -> do
          writeIORef server.started Nothing
          code <- endStarted started
          expect server.run "wallet mode stops with the code 0 on SIGTERM" code ExitSuccess
      )

-- | Starts wallet mode again with @--new-sync@, which reads the whole
-- chain again in its folder, and checks that it says so.
newFirstSync :: WalletServer -> IO ()
newFirstSync server = do
  offset <- logSize server.run
  startServer server ["--new-sync", "--yes"]
  let wait :: Int -> IO Bool
      wait left = do
        ended <- any ("The new first sync has read the node's whole chain" `T.isInfixOf`) <$> logSince server.run offset
        if ended || left == 0 then pure ended else threadDelay 200000 >> wait (left - 1)
  ended <- wait 300
  expect server.run "a new first sync ends at the node's best block" ended True

-- | The length of the messages of wallet mode, before a start.
logSize :: HwRun -> IO Integer
logSize run = doesFileExist (messages run) >>= \there -> if there then fromIntegral . B.length <$> B.readFile (messages run) else pure 0

-- | The lines of the messages of wallet mode after a length.
logSince :: HwRun -> Integer -> IO [Text]
logSince run offset = T.lines . T.decodeUtf8Lenient . B.drop (fromInteger offset) <$> B.readFile (messages run)

-- | Runs an action beside a node of Bitcoin Core in @WORK\/pruned@, with
-- @-prune=1@ and @-fastprune@ (small block files, which a regtest chain
-- fills), which takes its blocks and transactions from the trial's node:
-- once it has the node's best block. @-maxtipage@ keeps it out of its
-- first download, where it would ask for no transaction, since the
-- trial's blocks have old times. Its RPC and ZeroMQ are on the ports of
-- the run; it does not listen.
withPrunedNode :: HwRun -> Bitcoind -> (FilePath -> IO a) -> IO a
withPrunedNode run bitcoind action = do
  let ports = run.env.ports
      folder = run.env.settings.work </> "pruned"
      options =
        [ "-prune=1",
          "-fastprune",
          "-rest=1",
          "-listen=0",
          "-connect=127.0.0.1:" <> show ports.p2p,
          "-maxtipage=2000000000",
          "-zmqpubsequence=tcp://127.0.0.1:" <> show ports.prunedZmq
        ]
  removePathForcibly folder
  withNode bitcoind "pruned" folder ports.prunedRpc options $ do
    pruned <- nodeAt ports.prunedRpc folder
    caughtUp run pruned 600
    action folder

-- | Waits until a node has the best block of the trial's node.
caughtUp :: HwRun -> Rpc -> Int -> IO ()
caughtUp run node left = do
  best <- rpc run.env "getbestblockhash" []
  own <- trySync (callNode node "getbestblockhash" [])
  unless (either (const False) (== best) own) $
    if left == 0 then failStep run "the pruned node" "it does not have the best block of the trial's node" else threadDelay 200000 >> caughtUp run node (left - 1)

-- | The answers of wallet mode against those of the whole index, to the
-- questions on the addresses that @hw@ gave out and on its transactions:
-- the same status and bytes.
againstWhole :: HwRun -> Home -> IO ()
againstWhole run home = do
  waitUntilServed run Nothing
  listed <- addresses run home
  answer <- hwJson run home ["txs", "--verbose"] ""
  let given = T.intercalate "," listed
      txids = T.intercalate "," (sort [text (field "txid" tx) | group <- items (field "groups" answer), tx <- items (field "txs" group)])
      -- the transactions of an address are a route of one address
      questions =
        [("balances", "/address/balances?addresses=" <> given)]
          <> [("transactions of " <> a, "/address/" <> a <> "/transactions") | a <- listed]
          <> [("coins", "/address/unspent?addresses=" <> given), ("wallet transactions", "/transactions?txids=" <> txids)]
  forM_ questions $ \(name, target) -> do
    wallet <- asked (walletPort run) target
    whole <- asked run.env.ports.index target
    unless (wallet == whole) $
      say ("   " <> name <> ": wallet mode " <> excerpt wallet <> " against the whole index " <> excerpt whole)
    expect run ("wallet mode gives the " <> name <> " of the whole index") (if wallet == whole then fst <$> wallet else Nothing) (Just 200)
  where
    asked port target = either (const Nothing) (\r -> Just (r.status, r.body)) <$> trySync (ask run.env.asker FromLoopback port (get "hw" (T.encodeUtf8 target)))
    excerpt = maybe "nothing" (\(status, body) -> T.pack (show status) <> " " <> T.decodeUtf8Lenient (B.take 300 body))

-- | A new first sync: wallet mode reads the whole chain again, and @hw@
-- sees the wallet that it saw before; wallet mode gives the answers of
-- the whole index.
newSync :: WalletServer -> Home -> IO ()
newSync server home = do
  let run = server.run
  before <- views run home
  stopServer server
  newFirstSync server
  after <- views run home
  sameViews run (\name -> "hw sees the same " <> name <> " after a new first sync") "after the new first sync against before" after before
  againstWhole run home

-- | A second portfolio of the wallet, which a block paid before wallet
-- mode follows it, added at a later start: wallet mode refuses the
-- addresses of that block, and says so; @hw@ syncs the first portfolio
-- and says that the network of the second is not synced; a home of the
-- first alone syncs as before. After a new first sync, @hw@ sees the
-- payment, and wallet mode gives the answers of the whole index.
addAccount :: WalletServer -> Home -> IO ()
addAccount server index = do
  let run = server.run
  first <- balance run index
  existing run index
  -- a new portfolio of hw does not become the active one: receive gives
  -- an address of the active portfolio
  _ <- hwJson run index ["switch", "1"] ""
  portfolios <- hwJson run index ["portfolios"] ""
  hidden run (T.decodeUtf8Lenient (L.toStrict (encode portfolios))) >>= \listed -> say ("   portfolios: " <> T.take 600 listed)
  -- 0.7 coins
  paid <- receive run index >>= \address -> pay run address 70000000
  _ <- mine run 1
  -- a fold takes the oldest 144 blocks of the tip layer once it holds
  -- 244: after 250 more, the block of the payment is folded
  _ <- mine run 250
  stopServer server
  exportAccounts server index
  offset <- logSize run
  file <- readIORef server.accounts
  startServer server ["--descriptors", file, "--yes"]
  told <- logSince run offset
  say ("   " <> T.intercalate "\n   " [l | l <- told, "account" `T.isInfixOf` l || "  " `T.isPrefixOf` l])
  expect
    run
    "wallet mode adds the portfolio, and says that it refuses the addresses that a block it read paid"
    (any ("the index read blocks that paid this account before it followed it" `T.isInfixOf`) told)
    True
  runHw index ["sync"] "" >>= shown run "hw sync of both portfolios"
  synced <- runHw index ["--json", "sync"] ""
  let answer = fromMaybe Null (if "{" `T.isPrefixOf` T.stripStart synced.out then decodeStrict (T.encodeUtf8 synced.out) else Nothing)
      listed key = maybe [] items (maybeField key answer)
  expect
    run
    "hw syncs the first portfolio, and says that the network of the second is not synced, with the refusal"
    (exitNumber synced.code, [integer (field "portfolio" r) | r <- listed "syncres"], ["is refused" `T.isInfixOf` text (field "error" n) | n <- listed "notsynced"])
    (1, [0], [True])
  withHomeOn run (walletPort run) "hw-first" $ \alone -> do
    existing run alone
    runHw alone ["sync"] "" >>= shown run "hw sync of the first portfolio alone"
    b <- balance run alone
    let unspendable x = (x.confirmed, x.unconfirmed, x.coins)
    expect run "hw syncs a home of the first portfolio alone, as before" (unspendable b) (unspendable first)
  stopServer server
  newFirstSync server
  after <- runHw index ["--json", "sync"] ""
  shown run "hw sync of both portfolios after it" after
  let results = if after.code == ExitSuccess then maybe [] (items . field "syncres") (decodeStrict (T.encodeUtf8 after.out)) else []
  expect
    run
    "hw syncs both portfolios after it, and sees the payment to the second"
    (length results, 70000000 `elem` [integer (field "confirmed" (field "balance" r)) | r <- results])
    (2, True)
  txs <- hwJson run index ["txs", "--verbose"] ""
  expect run "hw lists the payment to the second portfolio" (paid `elem` [text (field "txid" tx) | group <- items (field "groups" txs), tx <- items (field "txs" group)]) True
  againstWhole run index

-- | An exit code as a number.
exitNumber :: ExitCode -> Int
exitNumber = \case
  ExitSuccess -> 0
  ExitFailure n -> n

-- | Prints what a command of @hw@ said, in its own words, without the
-- mnemonic.
shown :: HwRun -> Text -> Outcome -> IO ()
shown run what outcome = do
  said <- hidden run (outcome.out <> outcome.err)
  say ("   " <> what <> ": status " <> T.pack (show (exitNumber outcome.code)) <> "\n" <> T.take 3000 (T.strip said))
