{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The program in wallet mode, with the program of this build: its
-- question before the first sync, a refusal, the question of a node
-- folder that holds the blocks of a whole index, and a first sync on the
-- regtest node that it runs, with the @bitcoind@ of the specs
-- ('Haskoin.Indexer.Programs.withBitcoind'), answered through HTTP, with a transaction that it
-- publishes, then stopped by a signal; its @\/health@ when blocks leave
-- the chain of a node of the user's; a new first sync; an
-- account added at a later start, and one left out.
--
-- The wallet is the first wpkh account of the test networks of the wallet
-- of hw ("Haskoin.Indexer.Wallet.TestKeys"), whose first receiving
-- address is @bcrt1q7zp7skc27tyywn7g6w6z6tlsrg6chkcyt8s073@
-- ("Haskoin.Indexer.Wallet.DeriveSpec"). The account added is its first
-- pkh account, whose first receiving address is
-- @n2MzgYLaqbLDxZQsJpJHBJsn4mchseuwCa@.
module Haskoin.Indexer.WalletModeSpec (spec) where

import Control.Exception (finally, onException, try)
import Data.ByteString qualified as B
import Data.ByteString.Lazy.Char8 qualified as LC
import Data.Bytewise.Json (Value (..), decode, object, parseMaybe, toRealFloat, (.:), (.=))
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (isInfixOf, isPrefixOf)
import Data.Maybe (fromMaybe)
import Data.Text qualified as Text
import Haskoin.Indexer.Backoff (backstopSeconds, waitFor)
import Haskoin.Indexer.Managed.Command (Ports (..))
import Haskoin.Indexer.Managed.Node (NodeFile (..), parseOwnedNodeFile)
import Haskoin.Indexer.Managed.Nodes (LinkedNode (..))
import Haskoin.Indexer.Node.Rpc (Rpc, RpcAddress (..), call, newRpc)
import Haskoin.Indexer.Programs
import Haskoin.Indexer.Wallet.TestKeys (testPkhKey, testWpkhKey)
import Network.HTTP.Client (HttpException, RequestBody (..), defaultManagerSettings, httpLbs, method, newManager, parseRequest, requestBody, responseBody)
import System.Directory (canonicalizePath, createDirectoryIfMissing, doesPathExist, listDirectory)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO (hPutStr, readFile', stderr)
import System.Posix.Files (setFileMode)
import System.Posix.Signals (Signal, sigINT, sigTERM, signalProcess)
import System.Process (ProcessHandle, callProcess, getPid, getProcessExitCode, waitForProcess)
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec = describe "the program in wallet mode" $ do
  questionSpec
  othersFolderSpec
  refusalSpec
  claimSpec
  leftSpec
  runSpec
  addSpec

-- | The first receiving address of the wallet.
firstAddress :: String
firstAddress = "bcrt1q7zp7skc27tyywn7g6w6z6tlsrg6chkcyt8s073"

-- | The first receiving address of the pkh account that a later start
-- adds.
pkhAddress :: String
pkhAddress = "n2MzgYLaqbLDxZQsJpJHBJsn4mchseuwCa"

-- | Writes the file of the accounts, one descriptor, that only its owner
-- reads, in a folder, and gives its path.
accountsIn :: FilePath -> IO FilePath
accountsIn folder = do
  let path = folder </> "accounts.txt"
  writeFile path (Text.unpack wpkhLine)
  path <$ setFileMode path 0o600

-- | 'accountsIn', with the pkh account after the wpkh one.
bothAccountsIn :: FilePath -> IO FilePath
bothAccountsIn folder = do
  let path = folder </> "both.txt"
  writeFile path (Text.unpack (wpkhLine <> "pkh([0d434833/44h/1h/0h]" <> testPkhKey <> "/<0;1>/*)\n"))
  path <$ setFileMode path 0o600

-- | The line of the wpkh account in a file of accounts.
wpkhLine :: Text.Text
wpkhLine = "wpkh([0d434833/84h/1h/0h]" <> testWpkhKey <> "/<0;1>/*)\n"

-- | The lines of the question before the first sync for the wallet, on
-- regtest, with the node that the indexer runs: a chain of less than
-- 1 MB.
questionLines :: [String]
questionLines =
  [ "Wallet mode follows only this account, and keeps the whole history of it:",
    "  wpkh [0d434833/84h/1h/0h]",
    "The node deletes each block once the indexer has read it.",
    "An account with transactions that you add after this first sync needs the whole chain downloaded again: less than 1 MB, and as long as this first sync. An account never used can be added at any time."
  ]

questionSpec :: Spec
questionSpec = describe "before its first sync" $ do
  it "stops without a terminal, after the question in its log and a line that names --yes, with the code 1" $
    withProgram $ \program scratch -> do
      accounts <- accountsIn scratch
      fake <- canonicalizePath fakeNode
      started <- startIndexer program (scratch </> "home") scratch "start" ["--net", "btcreg", "--dir", scratch </> "index", "--bitcoind", fake, "--wallet", "--descriptors", accounts]
      code <- waitForProcess started.process
      errors <- lines <$> readFile' started.errors
      (code, errors)
        `shouldBe` (ExitFailure 1, questionLines <> ["The indexer cannot ask whether to start the first sync of wallet mode: its standard input is not a terminal. Start it once in a terminal to answer, or give --yes to say yes in advance."])
  it "starts no node and makes no wallet index when it stops without a terminal" $
    withProgram $ \program scratch -> do
      accounts <- accountsIn scratch
      fake <- canonicalizePath fakeNode
      started <- startIndexer program (scratch </> "home") scratch "start" ["--net", "btcreg", "--dir", scratch </> "index", "--bitcoind", fake, "--wallet", "--descriptors", accounts]
      _ <- waitForProcess started.process
      mapM (doesPathExist . ((scratch </> "index") </>)) ["node", "wallet", "wallet-1", "index-id"] `shouldReturn` [False, False, False, False]
  it "starts nothing after a no on its terminal, and says so" $
    withProgram $ \program scratch -> do
      accounts <- accountsIn scratch
      fake <- canonicalizePath fakeNode
      (started, close) <- startAnswering program (scratch </> "home") scratch "start" ["--net", "btcreg", "--dir", scratch </> "index", "--bitcoind", fake, "--wallet", "--descriptors", accounts] "n"
      code <- waitForProcess started.process `finally` close
      errors <- readFile' started.errors
      exists <- mapM (doesPathExist . ((scratch </> "index") </>)) ["node", "wallet"]
      (code, errors, exists) `shouldBe` (ExitFailure 1, "Nothing was started. The indexer starts the first sync after a yes.\n", [False, False])
  it "asks the question on its terminal, on the line that waits for the answer" $
    withProgram $ \program scratch -> do
      accounts <- accountsIn scratch
      fake <- canonicalizePath fakeNode
      (started, close) <- startAnswering program (scratch </> "home") scratch "start" ["--net", "btcreg", "--dir", scratch </> "index", "--bitcoind", fake, "--wallet", "--descriptors", accounts] "n"
      _ <- waitForProcess started.process `finally` close
      readFile' started.output `shouldReturn` unlines questionLines <> "Start the first sync with this account? [y/N] "

othersFolderSpec :: Spec
othersFolderSpec = describe "on the folder of the node of a whole index, whose blocks its node would delete" $ do
  it "stops at its first start without a terminal, also with --yes, after the question in its log and a line that says what to do, with the code 1" $
    withProgram $ \program scratch -> do
      (node, started) <- startOnWholeNode program scratch ["--yes"]
      code <- waitForProcess started.process
      errors <- lines <$> readFile' started.errors
      (code, errors) `shouldBe` (ExitFailure 1, wholeQuestionLines node <> [cannotAskWhole node])
  it "leaves the blocks and the node file of that folder, and makes no wallet index, when it stops without a terminal" $
    withProgram $ \program scratch -> do
      (node, started) <- startOnWholeNode program scratch ["--yes"]
      _ <- waitForProcess started.process
      left <- (,) <$> B.length <$> B.readFile (node </> "regtest" </> "blocks" </> "blk00000.dat") <*> readFile' (node </> "indexer-node")
      made <- mapM (doesPathExist . ((scratch </> "index") </>)) ["wallet", "wallet-1", "index-id"]
      (left, made) `shouldBe` ((3000000, "pid 4242\nrpc 4001\nsequence 4002\n"), [False, False, False])
  it "asks on its terminal, also with --yes" $
    withProgram $ \program scratch -> do
      accounts <- accountsIn scratch
      node <- wholeIndexNodeIn scratch
      fake <- canonicalizePath fakeNode
      (started, close) <- startAnswering program (scratch </> "home") scratch "start" ["--net", "btcreg", "--dir", scratch </> "index", "--bitcoind", fake, "--node-data", node, "--wallet", "--descriptors", accounts, "--yes"] "n"
      code <- waitForProcess started.process `finally` close
      output <- readFile' started.output
      (code, output) `shouldBe` (ExitFailure 1, unlines (wholeQuestionLines node) <> "Start the first sync with this account? [y/N] ")
  it "stops at a later start with --new-sync and --yes, without a terminal, with the code 1, and starts no new first sync" $
    withProgram $ \program scratch -> withBitcoind $ \bitcoind -> do
      accounts <- accountsIn scratch
      first <- startWallet program scratch bitcoind "first" ["--wallet", "--descriptors", accounts, "--yes"]
      _ <- stopBy sigTERM first.process
      node <- wholeIndexNodeIn scratch
      port <- freePort
      later <- startIndexer program (scratch </> "home") scratch "later" (arguments scratch bitcoind port <> ["--node-data", node, "--new-sync", "--yes"])
      code <- waitForProcess later.process
      errors <- lines <$> readFile' later.errors
      next <- doesPathExist (scratch </> "index" </> "wallet-2")
      (code, errors, next) `shouldBe` (ExitFailure 1, wholeFolderLines node <> [cannotAskWhole node], False)

-- | Makes, in the scratch folder, the data folder of the stopped node of a
-- whole index of regtest: its node file, which names no wallet index, and
-- a block file of 3,000,000 bytes. Gives the folder.
wholeIndexNodeIn :: FilePath -> IO FilePath
wholeIndexNodeIn scratch = do
  let node = scratch </> "whole"
  createDirectoryIfMissing True (node </> "regtest" </> "blocks")
  writeFile (node </> "indexer-node") "pid 4242\nrpc 4001\nsequence 4002\n"
  B.writeFile (node </> "regtest" </> "blocks" </> "blk00000.dat") (B.replicate 3000000 0)
  pure node

-- | Starts the first start of wallet mode with no terminal, the node of
-- the indexer in the folder of 'wholeIndexNodeIn', with more arguments:
-- the folder, and the program.
startOnWholeNode :: FilePath -> FilePath -> [String] -> IO (FilePath, Started)
startOnWholeNode program scratch more = do
  accounts <- accountsIn scratch
  node <- wholeIndexNodeIn scratch
  fake <- canonicalizePath fakeNode
  started <- startIndexer program (scratch </> "home") scratch "start" (["--net", "btcreg", "--dir", scratch </> "index", "--bitcoind", fake, "--node-data", node, "--wallet", "--descriptors", accounts] <> more)
  pure (node, started)

-- | The lines of the question before the first sync for the wallet, on
-- regtest, with the node of the indexer in the folder of the node of a
-- whole index, given the folder: 'wholeFolderLines' inside the question.
wholeQuestionLines :: FilePath -> [String]
wholeQuestionLines node =
  ["Wallet mode follows only this account, and keeps the whole history of it:", "  wpkh [0d434833/84h/1h/0h]"]
    <> wholeFolderLines node
    <> ["An account with transactions that you add after this first sync needs the whole chain downloaded again: less than 1 MB, and as long as this first sync. An account never used can be added at any time."]

-- | The lines of the folder of the node of a whole index, given the
-- folder, which a later start asks about on their own: 3,000,000 bytes of
-- blocks are about 3 MB.
wholeFolderLines :: FilePath -> [String]
wholeFolderLines node =
  [ "The folder " <> node <> " holds the node of a whole index of haskoin-indexer.",
    "The node in " <> node <> " keeps about 3 MB of blocks. Wallet mode deletes each block once it has read it; only a new download of the whole chain brings them back, and any other program that reads old blocks of this node stops working."
  ]

-- | The line of a start that cannot ask whether to run its node in the
-- folder of the node of a whole index, given the folder.
cannotAskWhole :: FilePath -> String
cannotAskWhole node = "The indexer cannot ask whether to run its node in " <> node <> ", which holds the node of a whole index of haskoin-indexer: its standard input is not a terminal. The node would delete the blocks of that folder (about 3 MB). Only an answer at a terminal says yes to that; --yes does not. Start the indexer once in a terminal to answer, or give another folder for the node with --node-data, or none for the folder of the index."

refusalSpec :: Spec
refusalSpec = describe "a start refused" $ do
  -- The node answers REST, so that only its network can refuse it
  it "refuses a node of another network than --net, a regtest node of the user's for btctest4, with the code 1" $
    withProgram $ \program scratch -> do
      createDirectoryIfMissing True (scratch </> "node")
      writeFile (scratch </> "node" </> "bitcoin.conf") "rest=1\n"
      withUserNode (scratch </> "node") $ \node -> do
        accounts <- accountsIn scratch
        cookie <- takeWhile (/= '\n') <$> readFile' (node.folder </> "regtest" </> ".cookie")
        port <- freePort
        started <- startIndexer program (scratch </> "home") scratch "start" ["--net", "btctest4", "--dir", scratch </> "index", "--node", node.folder, "--node-rpc", "http://" <> cookie <> "@127.0.0.1:" <> show node.ports.rpc, "--port", show port, "--wallet", "--descriptors", accounts, "--yes"]
        timeout (backstopSeconds * 1000000) (waitForProcess started.process) `finally` stopStarted started `shouldReturn` Just (ExitFailure 1)
  it "refuses, before its question and with the code 1, a node of the user's with prune=1 that another wallet index serves, and writes nothing in the folder of the index" $
    withPrunedNode $ \program scratch node -> do
      writeFile (node.folder </> "indexer-wallet") "index 0a1b2c3d4e5f60718293a4b5c6d7e8f9\n"
      started <- startBeside program scratch node
      code <- timeout (backstopSeconds * 1000000) (waitForProcess started.process) `finally` stopStarted started
      errors <- readFile' started.errors
      exists <- mapM (doesPathExist . ((scratch </> "index") </>)) ["index-id", "wallet"]
      (code, errors, exists) `shouldBe` (Just (ExitFailure 1), servesOther node.folder, [False, False])
  it "refuses an option of wallet mode without --wallet, in a folder of no index, with the code 1" $
    withProgram $ \program scratch -> do
      accounts <- accountsIn scratch
      started <- startIndexer program (scratch </> "home") scratch "start" ["--net", "btcreg", "--dir", scratch </> "index", "--descriptors", accounts]
      code <- waitForProcess started.process
      errors <- readFile' started.errors
      (code, errors) `shouldBe` (ExitFailure 1, "--descriptors is an option of wallet mode, which the first start of an index asks for with --wallet. Give --wallet with it, in a folder of its own, or start without it.\n")
  it "refuses, before its question, a folder of --node-data that holds the blocks of another network and none of its own, and writes nothing there" $
    withProgram $ \program scratch -> do
      accounts <- accountsIn scratch
      let node = scratch </> "mainnet"
      createDirectoryIfMissing True (node </> "blocks")
      writeFile (node </> "blocks" </> "blk00000.dat") ""
      fake <- canonicalizePath fakeNode
      started <- startIndexer program (scratch </> "home") scratch "start" ["--net", "btcreg", "--dir", scratch </> "index", "--bitcoind", fake, "--node-data", node, "--wallet", "--descriptors", accounts]
      code <- waitForProcess started.process
      (,,) code <$> readFile' started.errors <*> listDirectory node
        `shouldReturn` (ExitFailure 1, "The folder " <> node <> " holds the blocks of a node of another network, in " <> node <> "/blocks, and none of btcreg. The indexer runs its node of btcreg in a folder of that network only: give it another folder with --node-data.\n", ["blocks"])

claimSpec :: Spec
claimSpec = describe "beside a node of the user's that deletes its blocks on request" $ do
  it "claims a free node for its index: the file indexer-wallet of the node's folder names the id of the index" $
    withPrunedNode $ \program scratch node -> do
      started <- startBeside program scratch node
      let file = node.folder </> "indexer-wallet"
      eventually (doesPathExist file) `finally` stopStarted started
      identity <- readFile' (scratch </> "index" </> "index-id")
      readFile' file `shouldReturn` ("index " <> identity)
  -- A copy has the same id as the index, which the claim cannot tell
  -- apart: two copies would each prune the node behind their own reads
  it "ends with the code 1 a copy of its folder started on the same node while it runs there, and goes on" $
    withPrunedNode $ \program scratch node -> do
      first <- startBeside program scratch node
      eventually (doesPathExist (node.folder </> "indexer-wallet")) `finally` stopStarted first
      callProcess "cp" ["-a", scratch </> "index", scratch </> "copy"]
      running <- startBesideWith program scratch node "running" []
      flip finally (stopStarted running) $ do
        caughtUp running
        copy <- startBesideIn program scratch (scratch </> "copy") node "copy" []
        code <- timeout (backstopSeconds * 1000000) (waitForProcess copy.process) `finally` stopStarted copy
        said <- lines <$> readFile' copy.errors
        alive <- getProcessExitCode running.process
        (code, drop (length said - 1) said, alive) `shouldBe` (Just (ExitFailure 1), [copyRuns node.folder], Nothing)
  -- A yes to either question would write before the follower refused
  it "refuses, before the question of an added account and with the code 1, a node that another wallet index claimed since, and adds no account" $
    withClaimedSince $ \program scratch node -> do
      both <- bothAccountsIn scratch
      later <- startBesideWith program scratch node "later" ["--descriptors", both, "--yes"]
      code <- timeout (backstopSeconds * 1000000) (waitForProcess later.process) `finally` stopStarted later
      errors <- readFile' later.errors
      kept <- filter (not . ("#" `isPrefixOf`)) . lines <$> readFile' (scratch </> "index" </> "wallet-1" </> "descriptors")
      (code, errors, length kept) `shouldBe` (Just (ExitFailure 1), servesOther node.folder, 1)
  it "refuses, before the question of a new first sync with an added account and with the code 1, a node that another wallet index claimed since, and keeps the index as it was" $
    withClaimedSince $ \program scratch node -> do
      both <- bothAccountsIn scratch
      later <- startBesideWith program scratch node "later" ["--descriptors", both, "--new-sync", "--yes"]
      code <- timeout (backstopSeconds * 1000000) (waitForProcess later.process) `finally` stopStarted later
      errors <- readFile' later.errors
      next <- doesPathExist (scratch </> "index" </> "wallet-2")
      kept <- filter (not . ("#" `isPrefixOf`)) . lines <$> readFile' (scratch </> "index" </> "wallet-1" </> "descriptors")
      (code, errors, next, length kept) `shouldBe` (Just (ExitFailure 1), servesOther node.folder, False, 1)

-- | The line that ends a copy of the index started on a node of the
-- user's, given the node's folder, while the index runs there.
copyRuns :: FilePath -> String
copyRuns folder =
  "The wallet index stopped. A copy of this wallet index runs on the node in " <> folder <> ": the copy has the same id, which " <> folder <> "/indexer-wallet names. The node deletes its blocks on request (prune=1), and two copies would each delete the blocks that they have read, which the other may not have read yet. Stop the other copy first, or give this one a node that keeps its blocks (no prune setting)."

-- | The refusal of a node of the user's whose file indexer-wallet names
-- the index 0a1b2c3d4e5f60718293a4b5c6d7e8f9, given the node's folder.
servesOther :: FilePath -> String
servesOther folder =
  "The node in " <> folder <> " deletes its blocks on request (prune=1), and serves the wallet index 0a1b2c3d4e5f60718293a4b5c6d7e8f9: its file " <> file <> " says so. Such a node serves one wallet index only: each index deletes the blocks that it has read, which another may not have read yet. Give this index a node that keeps its blocks (no prune setting), which serves any number of indexes, or another node. If the index 0a1b2c3d4e5f60718293a4b5c6d7e8f9 is deleted, or follows another node now, delete " <> file <> " to free this node: the file index-id in the folder of an index holds its id.\n"
  where
    file = folder </> "indexer-wallet"

-- | 'withPrunedNode', after a first start of an index of the wpkh account
-- that claimed the node, stopped; then the user freed the node, and the
-- index 0a1b2c3d4e5f60718293a4b5c6d7e8f9 claimed it.
withClaimedSince :: (FilePath -> FilePath -> LinkedNode -> IO ()) -> IO ()
withClaimedSince action = withPrunedNode $ \program scratch node -> do
  first <- startBeside program scratch node
  let file = node.folder </> "indexer-wallet"
  eventually (doesPathExist file) `finally` stopStarted first
  writeFile file "index 0a1b2c3d4e5f60718293a4b5c6d7e8f9\n"
  action program scratch node

-- | Runs a case with the built program, a scratch folder, and a regtest
-- node of the user's that deletes its blocks on request and answers REST.
withPrunedNode :: (FilePath -> FilePath -> LinkedNode -> IO ()) -> IO ()
withPrunedNode action = withProgram $ \program scratch -> withPruningUserNode (scratch </> "node") (action program scratch)

-- | Starts the first sync of a new index of btcreg beside a node of the
-- user's, with the answer yes.
startBeside :: FilePath -> FilePath -> LinkedNode -> IO Started
startBeside program scratch node = do
  accounts <- accountsIn scratch
  startBesideWith program scratch node "start" ["--wallet", "--descriptors", accounts, "--yes"]

-- | Starts the program on the index of btcreg of the scratch folder,
-- beside a node of the user's, with more arguments, its outputs named
-- after a word.
startBesideWith :: FilePath -> FilePath -> LinkedNode -> String -> [String] -> IO Started
startBesideWith program scratch = startBesideIn program scratch (scratch </> "index")

-- | 'startBesideWith', on the index of a folder.
startBesideIn :: FilePath -> FilePath -> FilePath -> LinkedNode -> String -> [String] -> IO Started
startBesideIn program scratch index node word more = freePort >>= \port -> startBesideOn program scratch index node port word more

-- | 'startBesideIn', with the port where the program answers.
startBesideOn :: FilePath -> FilePath -> FilePath -> LinkedNode -> Int -> String -> [String] -> IO Started
startBesideOn program scratch index node port word more = do
  cookie <- takeWhile (/= '\n') <$> readFile' (node.folder </> "regtest" </> ".cookie")
  startIndexer program (scratch </> "home") scratch word (["--net", "btcreg", "--dir", index, "--node", node.folder, "--node-rpc", "http://" <> cookie <> "@127.0.0.1:" <> show node.ports.rpc, "--port", show port] <> more)

leftSpec :: Spec
leftSpec = describe "beside a node of the user's whose chain loses blocks" $ do
  it "answers /health healthy with the node's new best header as soon as it serves the lower newest block" $
    withPrunedNode $ \program scratch node -> do
      -- Mined before the start: the indexer asks the node's best header,
      -- block 40, at once, where the clock of 10 s would ask later
      mine node.rpc 40
      accounts <- accountsIn scratch
      port <- freePort
      started <- startBesideOn program scratch (scratch </> "index") node port "start" ["--wallet", "--descriptors", accounts, "--yes"]
      flip finally (stopStarted started) $ do
        _ <- eventuallyGives (== Just (200, Just 40, 40)) (blocksHealthServed port)
        Right six <- call node.rpc "getblockhash" [Number 6]
        mustCall node.rpc "invalidateblock" [six]
        -- Blocks 6 to 40 leave: the newest block and the best header are 5
        eventuallyGives (\report -> fmap (\(_, _, blocks) -> blocks) report == Just 5) (blocksHealthServed port)
          `shouldReturn` Just (200, Just 5, 5)

runSpec :: Spec
runSpec = describe "on the regtest node that it runs" $ do
  it "answers the balance of an address of the wallet that a block paid" $
    withWallet "y" [] $ \wallet -> do
      payFirstAddress wallet
      -- The coinbase of block 1 of regtest: 50 BTC, 5,000,000,000 sat
      eventually ((== Just (5000000000, 1)) <$> received wallet.port)
      received wallet.port `shouldReturn` Just (5000000000, 1)
  it "leaves out a transaction that it published, from the moment after the publication until it lists it, and then lists it" $
    withWallet "y" [] $ \wallet -> do
      rpc <- nodeRpcOf wallet
      Right _ <- call rpc "createwallet" [String "w"]
      Right funds <- call rpc "getnewaddress" []
      -- A coinbase can be spent 100 blocks after its own
      Right _ <- call rpc "generatetoaddress" [Number 101, funds]
      -- 1 BTC to the first address of the wallet, at 2 sat/vB
      Right created <- call rpc "createrawtransaction" [Array mempty, object [Text.pack firstAddress .= (1 :: Int)]]
      Right (Object funded) <- call rpc "fundrawtransaction" [created, object ["fee_rate" .= (2 :: Int)]]
      Right (Object signed) <- call rpc "signrawtransactionwithwallet" [fromMaybe Null (parseMaybe (.: "hex") funded)]
      let raw = case parseMaybe (.: "hex") signed of
            Just (String hex) -> Text.unpack hex
            _ -> ""
      Just txid <- publish wallet.port raw
      -- Every answer before the listing is a list without it: no refusal
      filter (/= Just []) <$> answersUntilListed wallet.port txid `shouldReturn` [Just [txid]]
  it "stops on SIGTERM with the code 0, and leaves no node" $
    withWallet "y" [] $ \wallet -> do
      code <- stopBy sigTERM wallet.process
      left <- nodesOn wallet.node
      (code, left) `shouldBe` (Just ExitSuccess, [])
  it "answers the same balance after a later start, which needs no option of wallet mode" $
    withProgram $ \program scratch -> withBitcoind $ \bitcoind -> do
      accounts <- accountsIn scratch
      first <- startWallet program scratch bitcoind "first" ["--wallet", "--descriptors", accounts, "--yes"]
      payFirstAddress first
      eventually ((== Just (5000000000, 1)) <$> received first.port)
      _ <- stopBy sigTERM first.process
      later <- startWallet program scratch bitcoind "later" []
      -- 50 BTC: 5,000,000,000 sat
      (received later.port <* stopBy sigTERM later.process) `shouldReturn` Just (5000000000, 1)
  -- A copy of the whole folder, as a restore from a backup or a move to
  -- another drive makes: the same index, with the same node
  it "answers the same balance from a copy of its folder, started with no terminal and no option of wallet mode" $
    withProgram $ \program scratch -> withBitcoind $ \bitcoind -> do
      accounts <- accountsIn scratch
      first <- startWallet program scratch bitcoind "first" ["--wallet", "--descriptors", accounts, "--yes"]
      payFirstAddress first
      eventually ((== Just (5000000000, 1)) <$> received first.port)
      _ <- stopBy sigTERM first.process
      callProcess "cp" ["-a", scratch </> "index", scratch </> "copy"]
      port <- freePort
      copy <- startIndexer program (scratch </> "home") scratch "copy" ["--net", "btcreg", "--dir", scratch </> "copy", "--bitcoind", bitcoind, "--port", show port]
      caughtUp copy
      -- 50 BTC: 5,000,000,000 sat
      (received port `finally` stopStarted copy) `shouldReturn` Just (5000000000, 1)
  it "reads the chain again with --new-sync, from a node started once with -reindex, and answers the same balance" $
    withProgram $ \program scratch -> withBitcoind $ \bitcoind -> do
      accounts <- accountsIn scratch
      let index = scratch </> "index"
      first <- startWallet program scratch bitcoind "first" ["--wallet", "--descriptors", accounts, "--yes"]
      payFirstAddress first
      eventually ((== Just (5000000000, 1)) <$> received first.port)
      _ <- stopBy sigTERM first.process
      kept <- readFile' (index </> "index-id")
      again <- startWallet program scratch bitcoind "again" ["--new-sync", "--yes"]
      reindexed <- elem "-reindex" <$> nodeArguments again
      -- The end of the sync clears the field reindex of the mode file
      eventually (notElem "reindex started" . lines <$> readFile' (index </> "wallet"))
      -- 50 BTC: 5,000,000,000 sat
      balance <- received again.port <* stopBy sigTERM again.process
      -- With no terminal and no --yes: a node taken for another index's
      -- would end this start at its question
      later <- startWallet program scratch bitcoind "later" []
      reindexedLater <- elem "-reindex" <$> nodeArguments later
      _ <- stopBy sigTERM later.process
      generations <- mapM (doesPathExist . (index </>)) ["wallet-1", "wallet-2", "wallet-2" </> "descriptors"]
      (reindexed, balance, reindexedLater, generations) `shouldBe` (True, Just (5000000000, 1), False, [False, True, True])
      -- The node is still the index's own: the same id, which its node file names
      idAfter <- readFile' (index </> "index-id")
      named <- filter (== "index " <> takeWhile (/= '\n') kept) . lines <$> readFile' (index </> "node" </> "indexer-node")
      (idAfter == kept, length named) `shouldBe` (True, 1)
  it "stops on SIGINT right after the start of its node, with the code 0, and leaves no node" $
    withProgram $ \program scratch -> withBitcoind $ \bitcoind -> do
      accounts <- accountsIn scratch
      port <- freePort
      let node = scratch </> "index" </> "node"
      withPiped program (scratch </> "home") scratch "start" (arguments scratch bitcoind port <> ["--wallet", "--descriptors", accounts, "--yes"]) ErrorsToFile $ \process output -> do
        readUntil "Starting the node of the indexer" output
        code <- stopBy sigINT process
        left <- nodesOn node
        (code, left) `shouldBe` (Just ExitSuccess, [])

addSpec :: Spec
addSpec = describe "with an account added at a later start" $ do
  it "adds an account never used with --yes, after its question in its log, and answers a block that pays it after" $
    withProgram $ \program scratch -> withBitcoind $ \bitcoind -> do
      accounts <- accountsIn scratch
      first <- startWallet program scratch bitcoind "first" ["--wallet", "--descriptors", accounts, "--yes"]
      _ <- stopBy sigTERM first.process
      both <- bothAccountsIn scratch
      later <- startWallet program scratch bitcoind "later" ["--descriptors", both, "--yes"]
      payAddress later pkhAddress
      -- The coinbase of block 1 of regtest: 50 BTC, 5,000,000,000 sat
      eventually ((== Just (5000000000, 1)) <$> receivedBy later.port pkhAddress)
      balance <- receivedBy later.port pkhAddress <* stopBy sigTERM later.process
      asked <- filter (`elem` addLines) . lines <$> readFile' later.errors
      (asked, balance) `shouldBe` (addLines, Just (5000000000, 1))
  it "adds an account that a block that it has folded paid, refuses that address, and answers it with its past after a new first sync" $
    withProgram $ \program scratch -> withBitcoind $ \bitcoind -> do
      accounts <- accountsIn scratch
      first <- startWallet program scratch bitcoind "first" ["--wallet", "--descriptors", accounts, "--yes"]
      payAddress first pkhAddress
      -- A fold takes the oldest 144 blocks once the index holds 244 that
      -- it has not folded: block 1 is folded at height 250
      rpc <- nodeRpcOf first
      mine rpc 249
      eventually ((== Just 250) <$> bestServed first.port)
      _ <- stopBy sigTERM first.process
      both <- bothAccountsIn scratch
      later <- startWallet program scratch bitcoind "later" ["--descriptors", both, "--yes"]
      refused <- balanceAnswer later.port pkhAddress <* stopBy sigTERM later.process
      asked <- any (== pastLine) . lines <$> readFile' later.errors
      again <- startWallet program scratch bitcoind "again" ["--new-sync", "--yes"]
      -- The end of the sync clears the field reindex of the mode file
      eventually (notElem "reindex started" . lines <$> readFile' (scratch </> "index" </> "wallet"))
      -- 50 BTC: 5,000,000,000 sat
      balance <- receivedBy again.port pkhAddress <* stopBy sigTERM again.process
      (asked, refusal `isInfixOf` refused, balance) `shouldBe` (True, True, Just (5000000000, 1))
  it "goes on with the accounts that it follows without a terminal and without --yes, after the question in its log, and keeps them alone" $
    withProgram $ \program scratch -> withBitcoind $ \bitcoind -> do
      accounts <- accountsIn scratch
      first <- startWallet program scratch bitcoind "first" ["--wallet", "--descriptors", accounts, "--yes"]
      _ <- stopBy sigTERM first.process
      both <- bothAccountsIn scratch
      later <- startWallet program scratch bitcoind "later" ["--descriptors", both]
      _ <- stopBy sigTERM later.process
      asked <- filter (`elem` cannotLines) . lines <$> readFile' later.errors
      kept <- filter (not . ("#" `isPrefixOf`)) . lines <$> readFile' (scratch </> "index" </> "wallet-1" </> "descriptors")
      (asked, length kept) `shouldBe` (cannotLines, 1)
  it "goes on following an account that a later --descriptors leaves out, and says so before its node" $
    withProgram $ \program scratch -> withBitcoind $ \bitcoind -> do
      both <- bothAccountsIn scratch
      first <- startWallet program scratch bitcoind "first" ["--wallet", "--descriptors", both, "--yes"]
      _ <- stopBy sigTERM first.process
      accounts <- accountsIn scratch
      later <- startWallet program scratch bitcoind "later" ["--descriptors", accounts]
      _ <- stopBy sigTERM later.process
      said <- lines <$> readFile' later.output
      kept <- filter (not . ("#" `isPrefixOf`)) . lines <$> readFile' (scratch </> "index" </> "wallet-1" </> "descriptors")
      let beforeNode = takeWhile (not . ("The node of the indexer is" `isPrefixOf`)) said
          opened = "Opening the wallet index of 2 accounts in " <> (scratch </> "index") <> "."
      (beforeNode, opened `elem` said, length kept) `shouldBe` (leftLines, True, 2)
  where
    -- The question of the pkh account, never used, and the yes of --yes
    addLines =
      [ "The index follows this account:",
        "  wpkh [0d434833/84h/1h/0h]",
        "--descriptors adds this account:",
        "  pkh [0d434833/44h/1h/0h]: the index lacks none of its history, and answers it whole at once.",
        "The option --yes says yes: the accounts are added."
      ]
    -- The same question, and the line of a start that cannot ask
    cannotLines = take 4 addLines <> ["The indexer cannot ask whether to add these accounts: its standard input is not a terminal. It goes on with the accounts that it follows. Start it once in a terminal to answer, or give --yes to say yes in advance."]
    -- The pkh account, left out of the file of the wpkh account alone
    leftLines =
      [ "--descriptors leaves out this account, which the index follows:",
        "  pkh [0d434833/44h/1h/0h]",
        "The index goes on following it: an account cannot be removed from a wallet index. A new index of the other accounts, in another folder, leaves it out, and reads the whole chain."
      ]
    pastLine = "  pkh [0d434833/44h/1h/0h]: the index read blocks that paid this account before it followed it, and refuses the addresses that they paid until a new first sync."
    refusal = "The address n2MzgYLaqbLDxZQsJpJHBJsn4mchseuwCa is refused: the index read a block that paid it before it watched the address. A new first sync makes it exact again: start the indexer again with --new-sync. On the node that the indexer runs, the node of the indexer downloads the whole chain again; on a node of yours that keeps its blocks, the index reads the whole chain again from your node; on a node of yours with prune=1, start that node again with -reindex, which downloads the whole chain again, and the index waits for it."

-- | The program in wallet mode, once it has the node's chain.
data Wallet = Wallet
  { process :: ProcessHandle,
    -- | the port where it answers
    port :: Int,
    -- | the data folder of its node
    node :: FilePath,
    -- | the file of its log
    errors :: FilePath,
    -- | the file of its standard output
    output :: FilePath
  }

-- | Runs a case beside the program at the first start of wallet mode, once
-- it has the node's chain, the question answered on its terminal with a
-- line, with more arguments.
withWallet :: String -> [String] -> (Wallet -> IO ()) -> IO ()
withWallet answer more check = withProgram $ \program scratch -> withBitcoind $ \bitcoind -> do
  accounts <- accountsIn scratch
  port <- freePort
  (started, close) <- startAnswering program (scratch </> "home") scratch "start" (arguments scratch bitcoind port <> ["--wallet", "--descriptors", accounts] <> more) answer
  let wallet = Wallet {process = started.process, port, node = scratch </> "index" </> "node", errors = started.errors, output = started.output}
  flip finally (stopStarted started >> close) $ do
    caughtUp started
    check wallet

-- | Starts the program, with more arguments, and waits until it has the
-- node's chain.
startWallet :: (HasCallStack) => FilePath -> FilePath -> FilePath -> String -> [String] -> IO Wallet
startWallet program scratch bitcoind word more = do
  port <- freePort
  started <- startIndexer program (scratch </> "home") scratch word (arguments scratch bitcoind port <> more)
  caughtUp started
  pure Wallet {process = started.process, port, node = scratch </> "index" </> "node", errors = started.errors, output = started.output}

-- | The arguments of every start of the cases: regtest, the folders of
-- the scratch folder, the bitcoind of the specs, and the port.
arguments :: FilePath -> FilePath -> Int -> [String]
arguments scratch bitcoind port = ["--net", "btcreg", "--dir", scratch </> "index", "--bitcoind", bitcoind, "--port", show port]

-- | Waits until the standard output of a program says that the wallet
-- index has the node's chain, up to the backstop. A case that waits in
-- vain fails there, and shows the end of the program's log, which says
-- why.
caughtUp :: (HasCallStack) => Started -> IO ()
caughtUp started =
  eventually (any ("The wallet index has the node's chain" `isPrefixOf`) . lines <$> readFile' started.output)
    `onException` (readFile' started.errors >>= \logged -> hPutStr stderr ("The end of the log of the program, " <> started.errors <> ":\n" <> unlines (lastLines (lines logged))))
  where
    lastLines logged = drop (length logged - 20) logged

-- | The RPC of the node of the program, by the ports that its file of
-- the node notes.
nodeRpcOf :: Wallet -> IO Rpc
nodeRpcOf wallet = do
  Just (_, noted) <- parseOwnedNodeFile <$> readFile' (wallet.node </> "indexer-node")
  newRpc RpcAddress {host = "127.0.0.1", port = noted.ports.rpc, user = Nothing} (wallet.node </> "regtest" </> ".cookie")

-- | The arguments of the node of the program, as the system gives them.
nodeArguments :: Wallet -> IO [String]
nodeArguments wallet = do
  Just (_, noted) <- parseOwnedNodeFile <$> readFile' (wallet.node </> "indexer-node")
  argumentsOf noted.pid

-- | Mines one block on the node of the program to the first address of
-- the wallet, through the node's RPC.
payFirstAddress :: (HasCallStack) => Wallet -> IO ()
payFirstAddress wallet = payAddress wallet firstAddress

-- | Mines one block on the node of the program to an address, through
-- the node's RPC. A refusal fails the case ('mustCall').
payAddress :: (HasCallStack) => Wallet -> String -> IO ()
payAddress wallet address = do
  rpc <- nodeRpcOf wallet
  mustCall rpc "generatetoaddress" [Number 1, String (Text.pack address)]

-- | Publishes a transaction in hex through the program: the id that its
-- answer gives, if it gives one.
publish :: Int -> String -> IO (Maybe String)
publish port raw = do
  manager <- newManager defaultManagerSettings
  request <- parseRequest ("http://127.0.0.1:" <> show port <> "/transactions")
  answer <- httpLbs request {method = "POST", requestBody = RequestBodyLBS (LC.pack raw)} manager
  pure $ case decode (responseBody answer) of
    Just (Object published) | Just (String txid) <- parseMaybe (.: "txid") published -> Just (Text.unpack txid)
    _ -> Nothing

-- | The ids of the transactions that the program answers for an id, if
-- it answers with a list.
transactionIds :: Int -> String -> IO (Maybe [String])
transactionIds port txid = do
  manager <- newManager defaultManagerSettings
  request <- parseRequest ("http://127.0.0.1:" <> show port <> "/transactions?txids=" <> txid)
  answer <- httpLbs request manager
  pure $ case decode (responseBody answer) of
    Just (Array txs) -> traverse idOf (foldr (:) [] txs)
    _ -> Nothing
  where
    idOf = \case
      Object tx | Just (String found) <- parseMaybe (.: "txid") tx -> Just (Text.unpack found)
      _ -> Nothing

-- | The answers of the program for an id, asked with a pause that grows
-- from 20 ms to 250 ms until it lists that transaction alone; fails at
-- the backstop.
answersUntilListed :: Int -> String -> IO [Maybe [String]]
answersUntilListed port txid = do
  answers <- newIORef []
  let ask = transactionIds port txid >>= \answer -> modifyIORef' answers (answer :) >> pure answer
  _ <- waitFor ("the program to list " <> txid) (== Just [txid]) ask
  reverse <$> readIORef answers

-- | What the program answers of the first address of the wallet: its
-- satoshis received and its count of transactions, if it answers.
received :: Int -> IO (Maybe (Integer, Integer))
received port = receivedBy port firstAddress

-- | 'received', of an address.
receivedBy :: Int -> String -> IO (Maybe (Integer, Integer))
receivedBy port address = do
  answer <- try @HttpException (balanceAnswer port address)
  pure $ case decode . LC.pack =<< either (const Nothing) Just answer of
    Just [Object balance]
      | Just (Number satoshis) <- parseMaybe (.: "received") balance,
        Just (Number count) <- parseMaybe (.: "txs") balance ->
          Just (truncate (toRealFloat satoshis :: Double), truncate (toRealFloat count :: Double))
    _ -> Nothing

-- | The body of the answer of the program for the balance of an address.
balanceAnswer :: Int -> String -> IO String
balanceAnswer port address = do
  manager <- newManager defaultManagerSettings
  request <- parseRequest ("http://127.0.0.1:" <> show port <> "/address/balances?addresses=" <> address)
  LC.unpack . responseBody <$> httpLbs request manager

-- | Sends a signal to a program, and waits for its end, up to the
-- backstop: its exit code.
stopBy :: Signal -> ProcessHandle -> IO (Maybe ExitCode)
stopBy signal process = do
  Just pid <- getPid process
  signalProcess signal pid
  timeout (backstopSeconds * 1000000) (waitForProcess process)
