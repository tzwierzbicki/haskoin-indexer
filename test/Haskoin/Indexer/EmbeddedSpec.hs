{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The interface of a program that embeds the indexer
-- ("Haskoin.Indexer.Embedded"), as hw calls it: sections 6 and 10.1 of
-- the requests of hw. The calls that set up and run an index run fake-node.sh in the
-- place of @bitcoind@ (@test\/data\/managed@), which never answers its
-- RPC: a run waits for its node until a signal stops it.
module Haskoin.Indexer.EmbeddedSpec (spec) where

import Control.Concurrent (newEmptyMVar, readMVar, takeMVar, tryPutMVar)
import Control.Concurrent.Async (AsyncCancelled (..), cancel, poll, wait, waitCatch, withAsync)
import Control.Exception (IOException, bracket, finally, fromException, try)
import Control.Monad (forM_, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Dynamic (toDyn)
import Data.Either (isRight)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.List (isInfixOf, isPrefixOf, nub, sort)
import Data.Maybe (isNothing)
import Data.Text (Text)
import Data.Text qualified as Text
import Foreign.C.Error (eACCES, errnoToIOError)
import Foreign.C.Types (CInt (..))
import Foreign.Ptr (Ptr, nullPtr)
import GHC.Conc.Signal (setHandler)
import Haskoin.Address (addrToText, scriptToAddressBS)
import Haskoin.Indexer.Audience (Audience (..))
import Haskoin.Indexer.Backoff (backstop, backstopSeconds, newChildOf)
import Haskoin.Indexer.Embedded
import Haskoin.Indexer.FolderLock (lockFolder, releaseFolder)
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.Managed.Command (Ports (..))
import Haskoin.Indexer.Managed.IndexId (newIndexId)
import Haskoin.Indexer.Managed.Node qualified as Node
import Haskoin.Indexer.Managed.Nodes (SystemAction (..), systemAction)
import Haskoin.Indexer.Managed.Release (downloadOf)
import Haskoin.Indexer.Managed.Spawn (Child (..), Program (..), startChild)
import Haskoin.Indexer.ModeFiles (firstWalletFile)
import Haskoin.Indexer.Networks (bitcoinCore)
import Haskoin.Indexer.Programs (eventually, fakeNode, freePort, nodesOn, runsNode, stopNodeIn, tellInto)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Run.Caller (Tell (..))
import Haskoin.Indexer.Run.Delete (Emptied (..), Removal, deletionPlan, removeEntry)
import Haskoin.Indexer.Run.Delete qualified as Delete
import Haskoin.Indexer.Run.Failure (RunFailed (..))
import Haskoin.Indexer.Run.Settings qualified as Run
import Haskoin.Indexer.Wallet.Derive (chainScript)
import Haskoin.Indexer.Wallet.Descriptor (Branch (..), Chain (..), Descriptor (..), accountLabel)
import Haskoin.Indexer.Wallet.Follow.Course (blocksGoneEnd, deepForkLine)
import Haskoin.Indexer.Wallet.Kept (readKept)
import Haskoin.Indexer.Wallet.Mode.Question (AddFacts (..), Node (..), QuestionFacts (..), addText)
import Haskoin.Indexer.Wallet.Node.Kind (KindRefusal (..), describeKindRefusal)
import Haskoin.Indexer.Wallet.TestKeys (chainOf, testPkhKey)
import Haskoin.Indexer.Wallet.Web.Published (refusedLine, refusedWarning)
import Haskoin.Indexer.Wallet.Web.Refusals (Standing (..), addressRefusal)
import Haskoin.Network.Constants
  ( KnownNetwork,
    SomeNetwork (..),
    bch,
    bchRegTest,
    bchTest3,
    bchTest4,
    btc,
    btcRegTest,
    btcTest4,
  )
import Haskoin.Network.Data (Net (..), Network)
import Network.Socket qualified as Socket
import System.Directory (canonicalizePath, copyFile, createDirectory, createDirectoryIfMissing, createDirectoryLink, createFileLink, doesFileExist, doesPathExist, findExecutable, listDirectory, removeDirectory, removeFile)
import System.Environment (lookupEnv, setEnv, unsetEnv)
import System.FilePath ((</>))
import System.IO (readFile')
import System.IO.Error (catchIOError)
import System.Posix.Files (setFileCreationMask)
import System.Posix.IO (closeFd, createPipe, dup, dupTo, stdInput)
import System.Posix.IO.ByteString (fdRead, fdWrite)
import System.Posix.Signals (Handler (..), installHandler, raiseSignal, sigINT, sigKILL, sigTERM, signalProcess)
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec = do
  networkSpec
  roomSpec
  nodeSpec
  descriptorSpec
  stateSpec
  adviceSpec
  optionsSpec
  setUpSpec
  runSpec
  deleteSpec
  deletionOrderSpec
  requestSpec

networkSpec :: Spec
networkSpec = describe "supportedNetwork" $ do
  it "takes the six networks of hw" $
    [ supportedNetwork btc,
      supportedNetwork bch,
      supportedNetwork btcTest4,
      supportedNetwork bchTest4,
      supportedNetwork btcRegTest,
      supportedNetwork bchRegTest
    ]
      `shouldBe` replicate 6 True
  it "refuses testnet3 of Bitcoin Cash, which the indexer does not know" $
    supportedNetwork bchTest3 `shouldBe` False

roomSpec :: Spec
roomSpec = describe "the room of a first sync" $ do
  it "is 22 GB for the node and 9 GB for the wallet index on Bitcoin" $
    -- 22 and 9 GB of 1,000,000,000 bytes
    roomNeeded btc `shouldBe` Room {node = 22000000000, index = 9000000000}
  it "is 10 GB for the node and 6 GB for the wallet index on Bitcoin Cash" $
    roomNeeded bch `shouldBe` Room {node = 10000000000, index = 6000000000}
  -- The rule of the drives, a pure function of their free bytes, is in
  -- the cases "wallet" of Haskoin.Indexer.Managed.RoomSpec
  it "is there for regtest, which needs none" $
    withCase $
      \c -> checkRoom btcRegTest c.settings.folders `shouldReturn` Right ()

nodeSpec :: Spec
nodeSpec = describe "findNode" $ do
  it "finds the bitcoind kept in the programs folder, with its version, when the PATH has none" $
    withCase $ \c -> withPathOfTools $ do
      let kept = c.settings.folders.programs </> "bitcoin-core-32.1"
      createDirectoryIfMissing True kept
      copyFile "test/data/managed/fake-version.sh" (kept </> "bitcoind")
      writeFile (kept </> "version") "Bitcoin Core daemon version v32.1.0\n"
      findNode c.settings.folders btcRegTest
        `shouldReturn` Just NodeProgram {path = kept </> "bitcoind", place = Downloaded, version = Just "32.1.0"}
  it "finds nothing when neither the PATH nor the programs folder has a bitcoind" $
    withCase $
      \c -> withPathOfTools (findNode c.settings.folders btcRegTest `shouldReturn` Nothing)

descriptorSpec :: Spec
descriptorSpec = describe "parseDescriptor" $ do
  it "reads the three accounts of a portfolio of hw on Bitcoin, each with its two chains" $ do
    accounts <- take 3 <$> hwLines
    map (fmap (\d -> (accountLabel d, length d.chains)) . parseDescriptor btc) accounts
      `shouldBe` [ Right ("pkh [bc560f95/44h/0h/0h]", 2),
                   Right ("sh(wpkh) [bc560f95/49h/0h/0h]", 2),
                   Right ("wpkh [bc560f95/84h/0h/0h]", 2)
                 ]
  it "derives the first receiving address of each account that hw's data names" $ do
    accounts <- take 3 <$> hwLines
    map (\line -> either (const Nothing) (firstAddress btc) (parseDescriptor btc line)) accounts
      `shouldBe` map Just ["1KEn7jEXa7KCLeZy59dka5qRJBLnPMmrLj", "3F2meb7rc8H1iij4Z4h7ZW4skSxFvyX6Ks", "bc1qynnywxcvs9dwuqk8h53xzn9kpeyprgqeacxwtc"]
  it "reads each chain of an account of the test networks that Bitcoin Core writes apart" $ do
    chains <- drop 3 <$> hwLines
    map (fmap (map (.branch) . (.chains)) . parseDescriptor btcRegTest) chains `shouldBe` [Right [Receiving], Right [Change]]
  it "refuses a descriptor whose checksum is another, in a sentence" $ do
    line <- take 1 <$> hwLines
    map (\pkh -> parseDescriptor btc (Text.dropEnd 1 pkh <> "9")) line
      `shouldBe` [Left "The checksum after # does not match the descriptor: a character of the descriptor or of its checksum is wrong."]
  where
    hwLines = Text.lines . Text.pack <$> readFile "test/data/wallet/hw-descriptors.txt"

stateSpec :: Spec
stateSpec = describe "indexState" $ do
  it "says NotSetUp for a folder that is not there" $
    withCase $
      \c -> indexState c.settings.folders.index `shouldReturn` NotSetUp
  it "says WholeIndex for a folder with the manifest of a whole index" $
    withCase $ \c -> do
      createDirectoryIfMissing True c.settings.folders.index
      writeFile (c.settings.folders.index </> "manifest") ""
      indexState c.settings.folders.index `shouldReturn` WholeIndex
  it "says OtherFormat, with its version, for a wallet index of another version of its format" $
    withCase $ \c -> do
      createDirectoryIfMissing True c.settings.folders.index
      writeFile (c.settings.folders.index </> "wallet") "haskoin-indexer-wallet 2\nnetwork btcreg\nend\n"
      indexState c.settings.folders.index `shouldReturn` OtherFormat "2"
  it "says WalletIndex, with its network, once the folder is set up" $
    withCase $ \c -> do
      setUp c
      indexState c.settings.folders.index `shouldReturn` WalletIndex (SomeNetwork btcRegTest)

-- | The words of hw that start a new first sync.
hwAdvice :: String
hwAdvice = "run hw resyncindexer --network btcreg"

adviceSpec :: Spec
adviceSpec = describe "the sentences that name the remedy of a new first sync" $ do
  it "name the caller's words in a failure of a node that deleted blocks that the index had not read" $
    namesAdvice (describeKindRefusal hwAdvice (UnreadBlocksGone 2002 2000))
  it "name the caller's words in the line of the log of a block that the node deleted before the index read it" $
    namesAdvice (blocksGoneEnd hwAdvice Nothing "The node deleted the block at height 392.")
  it "name the caller's words in the line of the log of a fork below the folds" $
    namesAdvice (deepForkLine hwAdvice Nothing 1037)
  it "name the caller's words in the line of the log of a refused address" $
    namesAdvice (maybe "" Text.unpack (refusedLine hwAdvice 1 ["mzaddress"]))
  it "name the caller's words in the warning of the check wallet of /health" $
    namesAdvice (Text.unpack (refusedWarning hwAdvice 2))
  it "name the caller's words in the lines of the log of an added account that blocks paid before the index followed it" $
    namesAdvice (addText EmbeddingUser hwAdvice AddFacts {followed = ["pkh 0d434833/44'/1'/0'"], added = [("wpkh 0d434833/84'/1'/0'", True)], sync = Just QuestionFacts {accounts = ["pkh 0d434833/44'/1'/0'", "wpkh 0d434833/84'/1'/0'"], node = IndexersNode, chain = 1000}, running = False})
  it "name the caller's words in the answer of a route that refuses an address" $ do
    -- The first receiving address of the account of 'account'
    let address = either error id (scriptToAddressBS (hex "76a914e4a8e4161606ee0ad6ac5cf3a7490d4bc4e733ba88ac"))
    namesAdvice (maybe "" id (addressRefusal hwAdvice btcRegTest [(address, PastUnknown)]))
  where
    namesAdvice sentence = (hwAdvice `isInfixOf` sentence, "--new-sync" `isInfixOf` sentence) `shouldBe` (True, False)

optionsSpec :: Spec
optionsSpec = describe "the sentences of the indexer, which name no option of the program, as the caller's user cannot give one" $ do
  it "name none in the log of a set-up" $
    withCase $ \c -> do
      setUp c
      filter namesOption <$> c.logged `shouldReturn` []
  it "name none in the log of a run that a request begins a new first sync" $
    withCase $ \c -> withOwnHandler $ \_ -> do
      setUp c
      _ <- requestNewSync c.settings.folders
      _ <- startAndStop c
      filter namesOption <$> c.logged `shouldReturn` []
  it "name none in the log of a run that adds an account" $
    withCase $ \c -> withOwnHandler $ \_ -> do
      setUp c
      _ <- whileRunningWith c [account, otherAccount] (\ended -> raiseSignal sigTERM >> ended)
      filter namesOption <$> c.logged `shouldReturn` []
  it "name none in the failure of a program of the node that this user cannot run" $
    describeFailure (CannotRunProgram "/opt/no-bitcoind")
      `shouldBe` "The program given for the node is no program that this user can run: /opt/no-bitcoind."
  it "name none in the failure of a node folder where another indexer runs a node" $
    describeFailure (FolderLocked NodeFolder "/data/node" HeldElsewhere)
      `shouldBe` "Another indexer runs the node in /data/node: two indexers cannot share one node. Stop the other first."
  it "name none in the failure of a folder of a whole index" $
    describeFailure (ModeRefused "/data/index" WholeIndexThere)
      `shouldBe` "The folder /data/index holds a whole index: wallet mode needs a folder of its own."
  it "name none in the failure of a node folder that holds the blocks of another" $
    -- 9,876,543,210 bytes: about 10 GB
    describeFailure (NodeFolderOfAnother "/data/node" "the node of a whole index of haskoin-indexer" 9876543210)
      `shouldBe` "The indexer does not run its node in /data/node, which holds the node of a whole index of haskoin-indexer: the node would delete the blocks of that folder (about 10 GB). Give the indexer another folder for its node."
  it "name none in the failure of a machine for which the release has no archive" $
    describeFailure (NoNodeProgram (downloadOf bitcoinCore) (NoArchiveFor "s390x"))
      `shouldBe` "The indexer knows no archive of Bitcoin Core 32.1 for this machine (s390x). Install Bitcoin Core 32.1 yourself, with its bitcoind on the PATH."
  it "name none in the failure of a node left running that the deletion of the index cannot stop" $
    describeFailure (NodeNotStopped "/data/index/node" 4242 "Operation not permitted")
      `shouldBe` "The indexer cannot stop the node that an earlier run started with its files in /data/index/node, the process 4242: Operation not permitted. The index is not deleted: stop that process first."
  it "name none in the failure of a deletion that stopped half way" $
    describeFailure (DeletionFailed "/data/index/wallet-1" "Permission denied")
      `shouldBe` "The deletion of the index stopped at /data/index/wallet-1: Permission denied. Delete the index again once the cause is gone."
  it "name none in the failure of a start on a folder whose deletion stopped before its end" $
    describeFailure (DeletionUnfinished "/data/index")
      `shouldBe` "A deletion of the index in /data/index stopped before its end: the folder holds a part of the index only, which no start uses. Delete the index again to finish it."
  it "name none in the log of a deletion that stops a node left running" $
    withHwCase $ \c -> do
      setUp c
      told <- newIORef []
      result <- withLeftNode c (timeout (backstopSeconds * 1000000) (deleteWalletIndex c.settings.folders (tellInto told)))
      lines' <- readIORef told
      (result, filter namesOption lines') `shouldBe` (Just (Right ()), [])
  it "name none in the failure of a download" $
    describeFailure (DownloadFailed (downloadOf bitcoinCore) (NoArchive "https://example.org/a.tar.gz" "the server answered with the status 404"))
      `shouldBe` "The archive of Bitcoin Core cannot be downloaded from https://example.org/a.tar.gz: the server answered with the status 404. Install Bitcoin Core yourself, with its bitcoind on the PATH, or try again."

-- | Whether a line names a long option of the program @haskoin-indexer@,
-- as a whole word: @--network@ of hw is not @--net@, and @--version@ of
-- @bitcoind@ is no option of the indexer.
namesOption :: Text -> Bool
namesOption line = any ((`elem` options) . optionAt) (Text.words line)
  where
    optionAt = Text.takeWhile (\ch -> ch == '-' || ch `elem` ['a' .. 'z']) . Text.dropWhile (/= '-')
    options = ["--bitcoind", "--block-timeout", "--build-cores", "--build-memory", "--cores", "--descriptors", "--dir", "--fingerprint-bits", "--host", "--net", "--new-sync", "--node", "--node-data", "--node-rpc", "--port", "--temp", "--tx-timeout", "--wallet", "--yes"]

setUpSpec :: Spec
setUpSpec = describe "setUpWalletIndex" $ do
  it "leaves no process running on the node folder, and both folders unlocked" $
    withCase $ \c -> do
      setUp c
      nodesOn c.settings.folders.node `shouldReturn` []
      (,) <$> canLock c IndexFolder c.settings.folders.index <*> canLock c NodeFolder c.settings.folders.node `shouldReturn` (True, True)
  it "starts no node: the node folder has no file of a node" $
    withCase $ \c -> do
      setUp c
      doesFileExist (c.settings.folders.node </> "indexer-node") `shouldReturn` False
  it "reads nothing of a standard input that holds a line and has ended" $
    withCase $ \c -> do
      (result, left) <- withLineOnInput (setUpWalletIndex c.settings [account])
      (isRight result, left) `shouldBe` (True, "y\n")
  it "writes nothing in the home folder" $
    withCase $ \c -> do
      let home = c.scratch </> "home"
      createDirectoryIfMissing True home
      result <- withEnv "HOME" (Just home) (setUpWalletIndex c.settings [account])
      (isRight result,) <$> listDirectory home `shouldReturn` (True, [])
  it "puts the caller's mask of files back" $
    withCase $ \c -> bracket (setFileCreationMask 0o022) setFileCreationMask $ \_ -> do
      setUp c
      setFileCreationMask 0o022 `shouldReturn` 0o022
  it "refuses a folder that holds a wallet index already" $
    withCase $ \c -> do
      setUp c
      setUpWalletIndex c.settings [account] `shouldReturn` Left (WalletIndexThere c.settings.folders.index)
  it "finishes a set-up that stopped before its mode file" $
    withCase $ \c -> do
      setUp c
      removeFile (c.settings.folders.index </> "wallet")
      setUpWalletIndex c.settings [account] `shouldReturn` Right ()
  it "refuses a set-up without an account" $
    withCase $ \c ->
      setUpWalletIndex c.settings [] `shouldReturn` Left (AccountsRefused ["The input holds no account of btcreg, the network of the index."])
  it "refuses a program of the node that this user cannot run" $
    withCase $ \c -> do
      let missing = c.scratch </> "no-bitcoind"
      setUpWalletIndex (withProgram missing c.settings) [account] `shouldReturn` Left (CannotRunProgram missing)

runSpec :: Spec
runSpec = describe "runWalletIndex" $ do
  it "refuses a folder that holds no wallet index" $
    withCase $
      \c -> runWalletIndex c.settings defaultRunOptions [] `shouldReturn` Left (NoWalletIndex c.settings.folders.index)
  it "refuses an index from before the checksums of its files, before its node starts, and says to keep the file of its accounts, which it leaves" $
    withCase $ \c -> do
      setUp c
      let generation = indexOf c </> "wallet-1"
      BS.writeFile (generation </> "manifest") "haskoin-indexer-wallet-store 1\ncommit 0\nblocks 0\nrecords 0 0 0\ntxids 0 0\nspenders 0 0\naddresses 0 0\njournal 0 0\nseen\n"
      result <- runWalletIndex c.settings defaultRunOptions []
      result
        `shouldBe` Left (IndexDamaged ("The wallet index in " <> generation <> " is of an earlier version of the indexer, which kept no checksums of its files, and this version cannot use it. The index must be deleted and built again. The file " <> generation <> "/descriptors holds its accounts: keep a copy of it first."))
      started <- doesFileExist (c.settings.folders.node </> "indexer-node")
      kept <- readKept btcRegTest generation
      (started, map accountLabel <$> kept) `shouldBe` (False, Right ["pkh [0d434833/44h/1h/0h]"])
  it "fails with the port when a server listens on it, before its node starts" $
    withCase $ \c -> do
      setUp c
      withListener c.settings.port $ do
        result <- runWalletIndex c.settings defaultRunOptions []
        started <- doesFileExist (c.settings.folders.node </> "indexer-node")
        (result, started) `shouldBe` (Left (CannotServe "127.0.0.1" c.settings.port True "Address already in use"), False)
  it "returns Right on SIGTERM, once its node has stopped" $
    withCase $ \c -> withOwnHandler $ \_ -> do
      setUp c
      result <- whileRunning c (\ended -> raiseSignal sigTERM >> ended)
      (result,) <$> nodesOn c.settings.folders.node `shouldReturn` (Right (), [])
  it "refuses at once a second run on the folder of a running one" $
    withCase $ \c -> withOwnHandler $ \_ -> do
      setUp c
      whileRunning c $ \_ ->
        runWalletIndex c.settings defaultRunOptions [] `shouldReturn` Left (FolderLocked IndexFolder c.settings.folders.index HeldElsewhere)
  it "releases the locks of the index and of the node folder before it returns" $
    withCase $ \c -> withOwnHandler $ \_ -> do
      setUp c
      _ <- whileRunning c (\ended -> raiseSignal sigTERM >> ended)
      (,) <$> canLock c IndexFolder c.settings.folders.index <*> canLock c NodeFolder c.settings.folders.node `shouldReturn` (True, True)
  it "puts the caller's handler of SIGTERM back before it returns" $
    withCase $ \c -> withOwnHandler $ \caught -> do
      setUp c
      _ <- whileRunning c (\ended -> raiseSignal sigTERM >> ended)
      -- The first signal went to the run, this one to the caller's handler
      raiseSignal sigTERM
      eventually ((== 1) <$> readIORef caught)
  it "puts GHC's own handler of SIGINT back before it returns: one that the system resets as it runs it, so that a second Ctrl-C ends the process" $
    withCase $ \c -> withOwnHandler $ \_ -> withRuntimeInterrupt $ do
      setUp c
      atStart <- systemAction sigINT
      _ <- whileRunning c (\ended -> raiseSignal sigTERM >> ended)
      (atStart,) <$> systemAction sigINT `shouldReturn` (Just HandlerOnce, Just HandlerOnce)
  it "adds an account that the index does not follow to the accounts of the index" $
    withCase $ \c -> withOwnHandler $ \_ -> do
      setUp c
      _ <- whileRunningWith c [account, otherAccount] (\ended -> raiseSignal sigTERM >> ended)
      -- The accounts of the first generation of the index
      kept <- readKept btcRegTest (c.settings.folders.index </> "wallet-1")
      map accountLabel <$> kept `shouldBe` Right ["pkh [0d434833/44h/1h/0h]", "wpkh [0d434833/84h/1h/0h]"]
  it "says in the log that it adds an account that the index does not follow" $
    withCase $ \c -> withOwnHandler $ \_ -> do
      setUp c
      _ <- whileRunningWith c [account, otherAccount] (\ended -> raiseSignal sigTERM >> ended)
      lines' <- c.logged
      -- The line of an add, and of nothing else
      "The accounts are added." `elem` lines' `shouldBe` True
  it "refuses a count of cores below 1 at once, before its node starts" $
    withCase $ \c -> do
      setUp c
      -- A run that went on would wait for the fake node until the timeout
      result <- timeout (backstopSeconds * 1000000) (runWalletIndex c.settings RunOptions {cores = 0} [])
      started <- doesFileExist (c.settings.folders.node </> "indexer-node")
      (result, started) `shouldBe` (Just (Left (TooFewCores 0)), False)

deleteSpec :: Spec
deleteSpec = describe "deleteWalletIndex" $ do
  it "deletes a wallet index and the node folder inside it, as hw lays them out, and leaves the programs folder" $
    withHwCase $ \c -> do
      setUp c
      result <- deleteWalletIndex c.settings.folders ignoreLine
      (result,) <$> listDirectory c.scratch `shouldReturn` (Right (), ["programs"])
  it "deletes a node folder beside the folder of the index too" $
    withCase $ \c -> do
      setUp c
      result <- deleteWalletIndex c.settings.folders ignoreLine
      (result,) <$> listDirectory c.scratch `shouldReturn` (Right (), ["programs"])
  it "deletes a folder whose mode file is of another version of its format" $
    withHwCase $ \c -> do
      withModeFile c "haskoin-indexer-wallet 2\nnetwork btcreg\nend\n"
      result <- deleteWalletIndex c.settings.folders ignoreLine
      (result,) <$> doesPathExist c.settings.folders.index `shouldReturn` (Right (), False)
  it "deletes a folder whose mode file is damaged" $
    withHwCase $ \c -> do
      withModeFile c "not a mode file\n"
      result <- deleteWalletIndex c.settings.folders ignoreLine
      (result,) <$> doesPathExist c.settings.folders.index `shouldReturn` (Right (), False)
  it "deletes a set-up that stopped before its mode file" $
    withHwCase $ \c -> do
      setUp c
      removeFile (c.settings.folders.index </> "wallet")
      result <- deleteWalletIndex c.settings.folders ignoreLine
      (result,) <$> doesPathExist c.settings.folders.index `shouldReturn` (Right (), False)
  it "deletes a node folder alone, when the folder of the index is not there" $
    withCase $ \c -> do
      withBlockFile c
      result <- deleteWalletIndex c.settings.folders ignoreLine
      (result,) <$> doesPathExist c.settings.folders.node `shouldReturn` (Right (), False)
  it "makes nothing when neither folder is there, not even the programs folder" $
    withHwCase $ \c -> do
      result <- deleteWalletIndex c.settings.folders ignoreLine
      (result,) <$> listDirectory c.scratch `shouldReturn` (Right (), [])
  it "refuses a folder of a whole index, and deletes nothing" $
    withHwCase $ \c -> do
      createDirectoryIfMissing True c.settings.folders.index
      writeFile (c.settings.folders.index </> "manifest") ""
      result <- deleteWalletIndex c.settings.folders ignoreLine
      (result,) <$> doesFileExist (c.settings.folders.index </> "manifest") `shouldReturn` (Left (ModeRefused c.settings.folders.index WholeIndexThere), True)
  it "removes a link in the folder, and not the folder that it names" $
    withHwCase $ \c -> do
      setUp c
      let outside = c.scratch </> "outside"
      createDirectoryIfMissing True outside
      writeFile (outside </> "kept") ""
      createDirectoryLink outside (c.settings.folders.index </> "link")
      result <- deleteWalletIndex c.settings.folders ignoreLine
      (result,) <$> listDirectory outside `shouldReturn` (Right (), ["kept"])
  it "deletes the folder that a path given as a link names, then the link" $
    withHwCase $ \c -> do
      let elsewhere = c.scratch </> "elsewhere"
      createDirectoryIfMissing True elsewhere
      createDirectoryLink elsewhere c.settings.folders.index
      setUp c
      result <- deleteWalletIndex c.settings.folders ignoreLine
      (result,) <$> listDirectory c.scratch `shouldReturn` (Right (), ["programs"])
  it "deletes the files of the locks of the folders that it deleted from the programs folder" $
    withHwCase $ \c -> do
      setUp c
      result <- deleteWalletIndex c.settings.folders ignoreLine
      (result,) <$> listDirectory (c.settings.folders.programs </> "locks") `shouldReturn` (Right (), [])
  it "is refused while another process holds the lock of the folder of the index, and deletes nothing" $
    withHwCase $ \c -> do
      setUp c
      result <- whileLocked c IndexFolder c.settings.folders.index (deleteWalletIndex c.settings.folders ignoreLine)
      (result,) <$> doesFileExist (c.settings.folders.index </> "wallet") `shouldReturn` (Left (FolderLocked IndexFolder c.settings.folders.index HeldElsewhere), True)
  it "is refused while another process holds the lock of the node folder, and deletes nothing" $
    withHwCase $ \c -> do
      setUp c
      result <- whileLocked c NodeFolder c.settings.folders.node (deleteWalletIndex c.settings.folders ignoreLine)
      (result,) <$> doesFileExist (c.settings.folders.index </> "wallet") `shouldReturn` (Left (FolderLocked NodeFolder c.settings.folders.node HeldElsewhere), True)
  it "leaves both folders unlocked when the lock of the node folder refuses it" $
    withHwCase $ \c -> do
      setUp c
      _ <- whileLocked c NodeFolder c.settings.folders.node (deleteWalletIndex c.settings.folders ignoreLine)
      (,) <$> canLock c IndexFolder c.settings.folders.index <*> canLock c NodeFolder c.settings.folders.node `shouldReturn` (True, True)
  it "is refused while a run holds the index, and deletes nothing" $
    withHwCase $ \c -> withOwnHandler $ \_ -> do
      setUp c
      result <- whileRunning c $ \ended -> do
        refused <- deleteWalletIndex c.settings.folders ignoreLine
        refused <$ (raiseSignal sigTERM >> ended)
      (result,) <$> doesFileExist (c.settings.folders.index </> "wallet") `shouldReturn` (Left (FolderLocked IndexFolder c.settings.folders.index HeldElsewhere), True)
  it "stops a node that a killed run left running on the node folder, then deletes both folders" $
    withHwCase $ \c -> do
      setUp c
      (result, running) <- withLeft c c.settings.nodeProgram ["-datadir=" <> c.settings.folders.node] $ \left -> do
        result <- timeout (backstopSeconds * 1000000) (deleteWalletIndex c.settings.folders ignoreLine)
        (result,) <$> runsNode c.settings.folders.node left.pid
      (result, running) `shouldBe` (Just (Right ()), False)
      doesPathExist c.settings.folders.index `shouldReturn` False
  it "says in the log that it stops a node left running, and when it has stopped" $
    withHwCase $ \c -> do
      setUp c
      told <- newIORef []
      _ <- withLeftNode c (timeout (backstopSeconds * 1000000) (deleteWalletIndex c.settings.folders (tellInto told)))
      readIORef told
        `shouldReturn` [ "A node that an earlier run of the indexer started still runs, with its files in " <> Text.pack c.settings.folders.node <> ": the indexer stops it before it deletes the index.",
                         "Stopping the node, which writes its data to the drive first: this can take minutes.",
                         "The node has stopped."
                       ]
  it "deletes nothing, and leaves both folders unlocked, when the caller interrupts its wait for a node left running" $
    withHwCase $ \c -> do
      setUp c
      held <- sort <$> listDirectory c.settings.folders.index
      Just shell <- findExecutable "sh"
      -- A node that ignores SIGTERM: the wait for its end has no end
      stopping <- newEmptyMVar
      let told line = when ("Stopping the node" `Text.isPrefixOf` line) (void (tryPutMVar stopping ()))
      result <- withLeft c shell ["-c", "trap '' TERM; while :; do sleep 0.1; done", "-datadir=" <> c.settings.folders.node] $ \shellNode -> do
        -- The shell has set its trap once it runs its first child: a
        -- SIGTERM before would end it
        _ <- newChildOf shellNode.pid Nothing
        withAsync (deleteWalletIndex c.settings.folders told) $ \deleting -> do
          -- The caller interrupts the deletion once it stops the node
          backstop "the deletion to stop the node left running" (takeMVar stopping)
          cancel deleting
          waitCatch deleting
      left <- sort <$> listDirectory c.settings.folders.index
      unlocked <- (,) <$> canLock c IndexFolder c.settings.folders.index <*> canLock c NodeFolder c.settings.folders.node
      (either (\e -> fromException e == Just AsyncCancelled) (const False) result, left == held, unlocked) `shouldBe` (True, True, (True, True))
  it "is refused to a start at its first removal, and just before each lock file goes" $
    withHwCase $ \c -> do
      setUp c
      -- A file of the node, so that the first removal is not that of a
      -- lock file
      withBlockFile c
      tried <- newIORef []
      first <- newIORef True
      let index = c.settings.folders.index
          node = c.settings.folders.node
          try' moment (guarded, folder) = tryLock c guarded folder >>= \locked -> tellInto tried (moment, guarded, locked)
          check path = do
            isFirst <- atomicModifyIORef' first (False,)
            when isFirst (mapM_ (try' "first removal") [(IndexFolder, index), (NodeFolder, node)])
            -- Only the folder that holds the lock file: the other may be gone
            when (path == node </> "indexer-lock") (try' "indexer-lock" (NodeFolder, node))
            when (path == index </> "lock") (try' "lock" (IndexFolder, index))
      result <- deleteWith c (\path -> check path >> removeEntry path)
      (result,) <$> readIORef tried
        `shouldReturn` ( Right (),
                         [ ("first removal" :: String, IndexFolder, Left HeldElsewhere),
                           ("first removal", NodeFolder, Left HeldElsewhere),
                           ("indexer-lock", NodeFolder, Left HeldElsewhere),
                           ("lock", IndexFolder, Left HeldElsewhere)
                         ]
                       )
  it "is refused to a start at each removal in a folder but that of the folder itself, when the programs folder cannot lock" $
    withHwCase $ \c -> do
      -- A file where the folder of the locks should be: no lock there
      createDirectoryIfMissing True c.settings.folders.programs
      writeFile (c.settings.folders.programs </> "locks") ""
      setUp c
      tried <- newIORef []
      let check path = forM_ [(IndexFolder, c.settings.folders.index), (NodeFolder, c.settings.folders.node)] $ \(guarded, folder) -> do
            there <- doesPathExist folder
            -- The removal of the folder itself is the one window left
            when (there && path /= folder) (tryLock c guarded folder >>= tellInto tried)
      result <- deleteWith c (\path -> check path >> removeEntry path)
      (result,) . nub <$> readIORef tried `shouldReturn` (Right (), [Left HeldElsewhere])
  describe "after a failure half way" $ do
    it "names the path that could not be removed, and the reason of the system" $
      withFailedDeletion $ \c failed ->
        failed `shouldBe` Left (DeletionFailed (c.settings.folders.index </> "index-id") "Permission denied")
    it "leaves a folder that indexState calls damaged" $
      withFailedDeletion $ \c _ ->
        indexState c.settings.folders.index `shouldReturn` Damaged "a deletion of the index stopped before its end: delete the index again to finish it"
    it "leaves a folder that a run refuses" $
      withFailedDeletion $ \c _ ->
        runWalletIndex c.settings defaultRunOptions [] `shouldReturn` Left (DeletionUnfinished c.settings.folders.index)
    it "leaves a folder that a set-up refuses" $
      withFailedDeletion $ \c _ ->
        setUpWalletIndex c.settings [account] `shouldReturn` Left (DeletionUnfinished c.settings.folders.index)
    it "leaves a folder where a request of a new first sync is refused, as a start is, and writes no request" $
      withFailedDeletion $ \c _ -> do
        result <- requestNewSync c.settings.folders
        (result,) <$> doesPathExist (c.settings.folders.index </> "new-sync-request") `shouldReturn` (Left (DeletionUnfinished c.settings.folders.index), False)
    it "is finished by a second call" $
      withFailedDeletion $ \c _ -> do
        result <- deleteWalletIndex c.settings.folders ignoreLine
        (result,) <$> listDirectory c.scratch `shouldReturn` (Right (), ["programs"])
  describe "indexInUse" $ do
    it "gives the failure of a start while a run holds the index, and nothing once the run has ended" $
      withHwCase $ \c -> withOwnHandler $ \_ -> do
        setUp c
        during <- whileRunning c $ \ended -> do
          inUse <- indexInUse c.settings.folders
          inUse <$ (raiseSignal sigTERM >> ended)
        ended <- indexInUse c.settings.folders
        (during, ended) `shouldBe` (Just (FolderLocked IndexFolder c.settings.folders.index HeldElsewhere), Nothing)
    it "makes nothing when neither folder is there" $
      withHwCase $ \c -> do
        inUse <- indexInUse c.settings.folders
        (inUse,) <$> listDirectory c.scratch `shouldReturn` (Nothing, [])

deletionOrderSpec :: Spec
deletionOrderSpec = describe "the order of the folders of a deletion" $ do
  it "empties the node folder inside the folder of the index first, each with its marker and lock files last" $
    deletionPlan (Just "/home/u/.hw/indexer/btc") (Just "/home/u/.hw/indexer/btc/node")
      `shouldBe` [Emptied "/home/u/.hw/indexer/btc/node" ["indexer-lock"], Emptied "/home/u/.hw/indexer/btc" ["deleting", "lock"]]
  it "empties the folder of the index first when it is inside the node folder" $
    deletionPlan (Just "/data/node/index") (Just "/data/node")
      `shouldBe` [Emptied "/data/node/index" ["deleting", "lock"], Emptied "/data/node" ["indexer-lock"]]
  it "empties the node folder first when neither folder is inside the other" $
    deletionPlan (Just "/data/index") (Just "/data/node")
      `shouldBe` [Emptied "/data/node" ["indexer-lock"], Emptied "/data/index" ["deleting", "lock"]]
  it "does not take a folder whose name starts with the name of the other for a folder inside it" $
    deletionPlan (Just "/data/node2") (Just "/data/node")
      `shouldBe` [Emptied "/data/node" ["indexer-lock"], Emptied "/data/node2" ["deleting", "lock"]]
  it "empties a folder that is both the folder of the index and the node folder once, with every marker and lock file last" $
    deletionPlan (Just "/data/both") (Just "/data/both") `shouldBe` [Emptied "/data/both" ["deleting", "lock", "indexer-lock"]]
  it "empties only the folders that are there" $
    deletionPlan Nothing (Just "/data/node") `shouldBe` [Emptied "/data/node" ["indexer-lock"]]

-- | A log that takes no line.
ignoreLine :: Text -> IO ()
ignoreLine _ = pure ()

-- | Makes the folder of the index of a case with a mode file of these
-- bytes, and nothing else.
withModeFile :: Case -> String -> IO ()
withModeFile c bytes = do
  createDirectoryIfMissing True c.settings.folders.index
  writeFile (c.settings.folders.index </> "wallet") bytes

-- | Puts an empty block file of regtest in the node folder of a case, as
-- a node writes its files.
withBlockFile :: Case -> IO ()
withBlockFile c = do
  let blocks = c.settings.folders.node </> "regtest" </> "blocks"
  createDirectoryIfMissing True blocks
  writeFile (blocks </> "blk00000.dat") ""

-- | Runs an action while this process holds the lock of a folder of a
-- case, as another run would; the lock is released after it.
whileLocked :: Case -> Guarded -> FilePath -> IO a -> IO a
whileLocked c guarded folder action = do
  Right held <- lockFolder (c.settings.folders.programs </> "locks") guarded folder
  action `finally` releaseFolder held

-- | Runs an action beside a process that a killed run left running on
-- the node folder of a case, as its node: started apart with the
-- program and the arguments given, and noted in the file @indexer-node@
-- of the folder. The process is killed after the action if it still
-- runs, and waited for.
withLeft :: Case -> FilePath -> [String] -> (Child -> IO a) -> IO a
withLeft c program arguments action = do
  let node = c.settings.folders.node
  createDirectoryIfMissing True node
  index <- newIndexId
  left <- startChild Program {path = program, arguments, errors = c.scratch </> "left.err", deathSignal = Nothing, confinement = Nothing}
  writeFile (node </> "indexer-node") (Node.renderOwnedNodeFile (Node.WalletIndex index) (Node.NodeFile left.pid (Ports 44218 44219)))
  action left `finally` do
    -- A child that has ended may be reaped already
    _ <- try @IOException (signalProcess sigKILL left.pid)
    readMVar left.ended

-- | 'withLeft' of fake-node.sh, which stops on SIGTERM, as a node does.
withLeftNode :: Case -> IO a -> IO a
withLeftNode c action = withLeft c c.settings.nodeProgram ["-datadir=" <> c.settings.folders.node] (const action)

-- | The deletion of the folders of a case with a removal of the test in
-- the place of 'removeEntry', and its failure, if any.
deleteWith :: Case -> Removal -> IO (Either Failure ())
deleteWith c removal = either (\(RunFailed failure) -> Left failure) Right <$> try (Delete.deleteWalletIndex removal folders quiet)
  where
    folders = Run.Folders {index = c.settings.folders.index, node = Just c.settings.folders.node, programs = c.settings.folders.programs, usersNode = Nothing}
    quiet = Tell {said = \_ -> pure (), warned = \_ -> pure (), logged = \_ -> pure (), audience = EmbeddingUser}

-- | Runs a case on the folders of hw, set up, whose deletion failed half
-- way: the removal of the file @index-id@ refused, as the system refuses
-- a file of a folder that this user cannot write; with that failure.
withFailedDeletion :: (Case -> Either Failure () -> IO a) -> IO a
withFailedDeletion action =
  withHwCase $ \c -> do
    setUp c
    let refused = c.settings.folders.index </> "index-id"
        removal path
          | path == refused = ioError (errnoToIOError "removeLink" eACCES Nothing (Just path))
          | otherwise = removeEntry path
    failed <- deleteWith c removal
    action c failed

requestSpec :: Spec
requestSpec = describe "requestNewSync" $ do
  it "refuses a folder that holds no wallet index, and writes nothing" $
    withCase $ \c -> do
      result <- requestNewSync c.settings.folders
      (result,) <$> doesPathExist (indexOf c) `shouldReturn` (Left (NoWalletIndex (indexOf c)), False)
  it "refuses a folder of a whole index, as a start does" $
    withCase $ \c -> do
      createDirectoryIfMissing True (indexOf c)
      writeFile (indexOf c </> "manifest") ""
      requestNewSync c.settings.folders `shouldReturn` Left (ModeRefused (indexOf c) WholeIndexThere)
  it "refuses a folder whose mode file is damaged, as a start does" $
    withCase $ \c -> do
      setUp c
      writeFile (indexOf c </> "wallet") ""
      requestNewSync c.settings.folders `shouldReturn` Left (ModeRefused (indexOf c) (DamagedModeFile EmptyFile))
  it "refuses a folder whose mode file is of another version of its format, as a start does" $
    withCase $ \c -> do
      createDirectoryIfMissing True (indexOf c)
      writeFile (indexOf c </> "wallet") "haskoin-indexer-wallet 2\nnetwork btcreg\nend\n"
      requestNewSync c.settings.folders `shouldReturn` Left (ModeRefused (indexOf c) (DamagedModeFile (OtherFormatVersion "2")))
  it "records a request while a run holds the folder, and leaves the mode file of that run as it is" $
    withCase $ \c -> withOwnHandler $ \_ -> do
      setUp c
      (result, mode) <- whileRunning c $ \ended -> do
        result <- requestNewSync c.settings.folders
        mode <- readFile' (indexOf c </> "wallet")
        (result, mode) <$ (raiseSignal sigTERM >> ended)
      (result, mode) `shouldBe` (Right (), firstWalletFile)
  it "begins no new first sync in the run during which the request is made, and one at the next start" $
    withCase $ \c -> withOwnHandler $ \_ -> do
      setUp c
      _ <- whileRunning c (\ended -> requestNewSync c.settings.folders >> raiseSignal sigTERM >> ended)
      during <- generations c
      _ <- startAndStop c
      (during,) <$> generations c `shouldReturn` (["wallet-1"], ["wallet-2"])
  it "begins a new first sync at the next start, whose mode file makes the next generation live with the id of the request" $
    withCase $ \c -> withOwnHandler $ \_ -> do
      setUp c
      _ <- requestNewSync c.settings.folders
      -- Random by design: the id that the call wrote
      request <- readFile' (indexOf c </> "new-sync-request")
      _ <- startAndStop c
      -- The node of the indexer has not answered yet: reindex wanted
      readFile' (indexOf c </> "wallet")
        `shouldReturn` ("haskoin-indexer-wallet 1\nnetwork btcreg\nwidth 64\nlive wallet-2\nreindex wanted\nrequest " <> request <> "end\n")
  it "says in the log that a new first sync was requested" $
    withCase $ \c -> withOwnHandler $ \_ -> do
      setUp c
      _ <- requestNewSync c.settings.folders
      _ <- startAndStop c
      lines' <- c.logged
      "A new first sync of the wallet index was requested, and this start begins it." `elem` lines' `shouldBe` True
  it "begins no new first sync again at the start after the one that took the request" $
    withCase $ \c -> withOwnHandler $ \_ -> do
      setUp c
      _ <- requestNewSync c.settings.folders
      _ <- startAndStop c
      _ <- startAndStop c
      generations c `shouldReturn` ["wallet-2"]
  it "begins one new first sync for two requests before a start" $
    withCase $ \c -> withOwnHandler $ \_ -> do
      setUp c
      _ <- requestNewSync c.settings.folders
      _ <- requestNewSync c.settings.folders
      _ <- startAndStop c
      _ <- startAndStop c
      generations c `shouldReturn` ["wallet-2"]
  it "keeps the request for the next start when a start is refused for a folder that another holds" $
    withCase $ \c -> withOwnHandler $ \_ -> do
      setUp c
      _ <- requestNewSync c.settings.folders
      locked <- either (error . show) id <$> lockFolder (c.settings.folders.programs </> "locks") IndexFolder (indexOf c)
      refused <- runWalletIndex c.settings defaultRunOptions [] `finally` releaseFolder locked
      _ <- startAndStop c
      (refused,) <$> generations c `shouldReturn` (Left (FolderLocked IndexFolder (indexOf c) HeldElsewhere), ["wallet-2"])
  it "keeps the request for the next start when the write of the mode file that would take it fails" $
    withCase $ \c -> withOwnHandler $ \_ -> do
      setUp c
      _ <- requestNewSync c.settings.folders
      -- The mode file is written under this name first: a folder there
      -- fails the write, after the next generation is written
      createDirectory (indexOf c </> "wallet.new")
      -- No signal for this start: it ends by itself, before it has a node.
      -- A signal raised after its end is delivered late, under load, to
      -- the handlers of the next start, and stops that one before it
      -- writes the generation
      failed <- whileRunning c id
      removeDirectory (indexOf c </> "wallet.new")
      _ <- startAndStop c
      let sentence = either (Text.takeWhile (/= ':') . describeFailure) (const "no failure") failed
      (sentence,) <$> generations c `shouldReturn` (Text.pack ("Cannot start a new first sync in " <> indexOf c), ["wallet-2"])
  it "begins no new first sync when the mode file holds the id of the request already, as after a crash once the request was taken" $
    withCase $ \c -> withOwnHandler $ \_ -> do
      setUp c
      writeFile (indexOf c </> "new-sync-request") "5f0c2e9a41d3b8c76e1f0a9d2b4c6e83\n"
      writeFile (indexOf c </> "wallet") "haskoin-indexer-wallet 1\nnetwork btcreg\nwidth 64\nlive wallet-1\nrequest 5f0c2e9a41d3b8c76e1f0a9d2b4c6e83\nend\n"
      _ <- startAndStop c
      generations c `shouldReturn` ["wallet-1"]
  it "begins another new first sync, with every account, for a request made while a new first sync runs" $
    withCase $ \c -> withOwnHandler $ \_ -> do
      setUp c
      _ <- requestNewSync c.settings.folders
      -- This start adds the second account to the new first sync
      _ <- whileRunningWith c [account, otherAccount] (\ended -> raiseSignal sigTERM >> ended)
      _ <- requestNewSync c.settings.folders
      _ <- startAndStop c
      kept <- readKept btcRegTest (indexOf c </> "wallet-3")
      (,map accountLabel <$> kept) <$> generations c `shouldReturn` (["wallet-3"], Right ["pkh [0d434833/44h/1h/0h]", "wpkh [0d434833/84h/1h/0h]"])
  it "records a request that the folder holds before its set-up as taken, in the first mode file" $
    withCase $ \c -> do
      createDirectoryIfMissing True (indexOf c)
      writeFile (indexOf c </> "new-sync-request") "5f0c2e9a41d3b8c76e1f0a9d2b4c6e83\n"
      setUp c
      readFile' (indexOf c </> "wallet") `shouldReturn` "haskoin-indexer-wallet 1\nnetwork btcreg\nwidth 64\nlive wallet-1\nrequest 5f0c2e9a41d3b8c76e1f0a9d2b4c6e83\nend\n"
  it "fails a start whose file of the request holds no id, with a sentence that names the file" $
    withCase $ \c -> do
      setUp c
      writeFile (indexOf c </> "new-sync-request") "yes\n"
      runWalletIndex c.settings defaultRunOptions []
        `shouldReturn` Left (Other ("The file " <> indexOf c </> "new-sync-request, which asks for a new first sync of the wallet index, does not hold the id of a request, 32 hex digits on one line. Delete it; then, if a new first sync is still wanted: run hw resyncindexer --network btcreg."))

-- | The folder of the index of a case.
indexOf :: Case -> FilePath
indexOf c = c.settings.folders.index

-- | The generation folders of the index of a case, in the order of their
-- names.
generations :: Case -> IO [FilePath]
generations c = sort . filter ("wallet-" `isPrefixOf`) <$> listDirectory (indexOf c)

-- | One start of the index of a case, with no account given, until it
-- has started its node, then a stop by SIGTERM: what the run returns.
-- Inside 'withOwnHandler': a run that ended before takes no signal.
startAndStop :: Case -> IO (Either Failure ())
startAndStop c = whileRunning c (\ended -> raiseSignal sigTERM >> ended)

-- | What a case gets: the settings of a wallet index of regtest in a
-- new scratch folder, with fake-node.sh as the program of its node and
-- a free port, the lines of its log so far, and the scratch folder.
data Case = Case
  { settings :: Settings 'BtcRegTest,
    logged :: IO [Text],
    scratch :: FilePath
  }

-- | Runs a case on a new scratch folder, with the folder of the index,
-- the node folder and the programs folder side by side in it, and stops
-- a node that the case left on its node folder after it.
withCase :: (Case -> IO a) -> IO a
withCase = withCaseOf (\scratch -> Folders {index = scratch </> "index", node = scratch </> "node", programs = scratch </> "programs"})

-- | 'withCase' with the folders of hw: the node folder inside the folder
-- of the index, @~\/.hw\/indexer\/NET\/node@.
withHwCase :: (Case -> IO a) -> IO a
withHwCase = withCaseOf (\scratch -> Folders {index = scratch </> "index", node = scratch </> "index" </> "node", programs = scratch </> "programs"})

-- | 'withCase', given the folders in the scratch folder, from the root.
withCaseOf :: (FilePath -> Folders) -> (Case -> IO a) -> IO a
withCaseOf foldersIn action =
  withFolderOf [] $ \raw -> do
    scratch <- canonicalizePath raw
    fake <- canonicalizePath fakeNode
    port <- freePort
    told <- newIORef []
    let folders = foldersIn scratch
        settings = Settings {network = btcRegTest, folders, port, nodeProgram = fake, log = tellInto told, newSyncAdvice = Text.pack hwAdvice}
    action Case {settings, logged = readIORef told, scratch} `finally` stopNodeIn folders.node

-- | The settings with another program of the node.
withProgram :: FilePath -> Settings n -> Settings n
withProgram program settings =
  Settings
    { network = settings.network,
      folders = settings.folders,
      port = settings.port,
      nodeProgram = program,
      log = settings.log,
      newSyncAdvice = settings.newSyncAdvice
    }

-- | The account of the wallet of hw on the test networks, @m/44'/1'/0'@.
account :: Descriptor
account = parsedLine btcRegTest ("pkh([0d434833/44h/1h/0h]" <> testPkhKey <> "/<0;1>/*)")

-- | A second account of the same wallet, @m/84'/1'/0'@.
otherAccount :: Descriptor
otherAccount = parsedLine btcRegTest "wpkh([0d434833/84h/1h/0h]tpubDD7F3M2NNQsKm86zYcfCD8QeTCkYdn92knMsh6AVmro1qkSxbUwrK2QU3p2yysteUPBvFFfxZQQ3zZ8QgkxNC5pntKHL88RW9T8PdVbz53E/<0;1>/*)"

-- | A descriptor of the test, read by the call under test.
parsedLine :: Network n -> Text -> Descriptor
parsedLine network line = either (error . ("a line of the test is refused: " <>) . Text.unpack) id (parseDescriptor network line)

-- | Sets the folder of a case up with 'account'.
setUp :: Case -> IO ()
setUp c = setUpWalletIndex c.settings [account] `shouldReturn` Right ()

-- | The first address of the receiving chain of an account.
firstAddress :: forall n. (KnownNetwork n) => Network n -> Descriptor -> Maybe Text
firstAddress _ descriptor = do
  script <- chainScript (chainOf Receiving descriptor) 0
  either (const Nothing) (Just . addrToText @n) (scriptToAddressBS script)

-- | Whether this process can lock a folder now, as a run does: the lock
-- is released at once.
canLock :: Case -> Guarded -> FilePath -> IO Bool
canLock c guarded folder = isRight <$> tryLock c guarded folder

-- | The lock of a folder as a start takes it now, or why it is refused:
-- the lock is released at once.
tryLock :: Case -> Guarded -> FilePath -> IO (Either LockRefusal ())
tryLock c guarded folder = lockFolder (c.settings.folders.programs </> "locks") guarded folder >>= traverse releaseFolder

-- | Runs a case beside a run of the index with no account given, once
-- the run has started its node; the case gets the wait for the end of
-- the run. A run that still runs after the case is cancelled.
whileRunning :: Case -> (IO (Either Failure ()) -> IO a) -> IO a
whileRunning c = whileRunningWith c []

-- | 'whileRunning', with the accounts given to the run.
whileRunningWith :: Case -> [Descriptor] -> (IO (Either Failure ()) -> IO a) -> IO a
whileRunningWith c accounts action = do
  -- A run before in the case left its node noted
  earlier <- noted
  withAsync (runWalletIndex c.settings defaultRunOptions accounts) $ \run -> do
    -- Once this run's node is noted: the run has caught the signals before
    eventually ((||) <$> ((/= earlier) <$> noted) <*> (not . isNothing <$> poll run))
    action (wait run)
  where
    file = c.settings.folders.node </> "indexer-node"
    noted = doesFileExist file >>= \there -> if there then Just <$> readFile' file else pure Nothing

-- | Runs a case with a handler of SIGTERM of its own, which counts the
-- signals that reach it, and puts the handler before back after it: a
-- signal that no run catches reaches it, and does not end the specs.
withOwnHandler :: (IORef Int -> IO a) -> IO a
withOwnHandler action = do
  caught <- newIORef 0
  let count = atomicModifyIORef' caught (\n -> (n + 1, ()))
  bracket (installHandler sigTERM (Catch count) Nothing) (\previous -> installHandler sigTERM previous Nothing) (\_ -> action caught)

-- | Runs an action with SIGINT caught as GHC's runtime catches it at the
-- start of a program (@install_interrupt_handler@ of ghc-internal): a
-- handler of type @IO ()@, which the system resets to the default action
-- as it runs it (@STG_SIG_RST@). The specs may have changed the handler
-- of this process before; the one before is put back after.
withRuntimeInterrupt :: IO a -> IO a
withRuntimeInterrupt action =
  bracket (installHandler sigINT Default Nothing) (\previous -> installHandler sigINT previous Nothing) $ \_ -> do
    let ignored = pure () :: IO ()
    _ <- setHandler sigINT (Just (const ignored, toDyn ignored))
    -- STG_SIG_RST of rts/Signals.h
    _ <- stgSigInstall sigINT (-5) nullPtr
    action

-- | The call of GHC's runtime that sets what the system does at a signal.
foreign import ccall unsafe "stg_sig_install"
  stgSigInstall :: CInt -> CInt -> Ptr () -> IO CInt

-- | Runs an action beside a socket that listens on a port of the
-- loopback, as a server of the machine.
withListener :: Int -> IO a -> IO a
withListener port action =
  bracket (Socket.socket Socket.AF_INET Socket.Stream Socket.defaultProtocol) Socket.close $ \sock -> do
    Socket.bind sock (Socket.SockAddrInet (fromIntegral port) (Socket.tupleToHostAddress (127, 0, 0, 1)))
    Socket.listen sock 1
    action

-- | Runs an action with the standard input of the process a pipe that
-- holds the line @y@ and whose writer has closed it: the result, and the
-- bytes that the action left in the pipe. The standard input is put back
-- after.
withLineOnInput :: IO a -> IO (a, ByteString)
withLineOnInput action =
  bracket (dup stdInput) (\saved -> dupTo saved stdInput >> closeFd saved) $ \_ -> do
    (reader, writer) <- createPipe
    _ <- fdWrite writer "y\n"
    closeFd writer
    _ <- dupTo reader stdInput
    closeFd reader
    result <- action
    -- An empty pipe that has ended reads as an error of end of file
    left <- fdRead stdInput 16 `catchIOError` const (pure BS.empty)
    pure (result, left)

-- | Runs an action with an environment variable set, or unset, and puts
-- its value back after.
withEnv :: String -> Maybe String -> IO a -> IO a
withEnv name value action =
  bracket (lookupEnv name) (set name) (\_ -> set name value >> action)
  where
    set key = maybe (unsetEnv key) (setEnv key)

-- | Runs an action with a @PATH@ that has no @bitcoind@: a new folder
-- with links to the programs that fake-version.sh runs.
withPathOfTools :: IO a -> IO a
withPathOfTools action =
  withFolderOf [] $ \folder -> do
    mapM_ (\tool -> findExecutable tool >>= mapM_ (\path -> createFileLink path (folder </> tool))) ["dirname", "mkdir", "cat"]
    withEnv "PATH" (Just folder) action
