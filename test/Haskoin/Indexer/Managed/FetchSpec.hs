{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The program of the node of the indexer: where it is found, and its
-- download, from a server of the test that gives the archives of
-- @test\/data\/managed@.
module Haskoin.Indexer.Managed.FetchSpec (spec) where

import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as L
import Data.IORef (modifyIORef, newIORef, readIORef)
import Data.List (sort)
import Data.Text qualified as T
import Haskoin.Indexer.Managed.Fetch
import Haskoin.Indexer.Managed.Program (Bitcoind (..), Identity (..), Place (..))
import Haskoin.Indexer.Managed.Release (Archive (..), downloadOf)
import Haskoin.Indexer.Networks (bitcoinCashNode, bitcoinCore)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Network.HTTP.Client (defaultManagerSettings, newManager)
import Network.HTTP.Types (status200, status404)
import Network.Wai (pathInfo, responseLBS)
import Network.Wai.Handler.Warp (testWithApplication)
import System.Directory (copyFile, doesDirectoryExist, executable, getPermissions, listDirectory)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  questionSpec
  downloadSpec
  findSpec
  linesSpec

questionSpec :: Spec
questionSpec = do
  describe "the question before a download of Bitcoin Core" $ do
    it "says what the indexer would download, from where, how much, where it keeps the program, and the hash that it holds" $
      -- 93,921,790 bytes are 94 MB
      downloadQuestion core coreX86 "/home/u/.haskoin-indexer/bitcoin-core-32.1/bitcoind"
        `shouldBe` "The machine has no bitcoind of Bitcoin Core. The indexer can download Bitcoin Core 32.1 for its node: 94 MB, from https://bitcoincore.org/bin/bitcoin-core-32.1/bitcoin-32.1-x86_64-linux-gnu.tar.gz.\n\
                   \It keeps bitcoind in /home/u/.haskoin-indexer/bitcoin-core-32.1/bitcoind, and only when the archive has the SHA-256 61545c17c3120fb7412f896d248b11993af04ec8817aad3649c55b2afb044963.\n\
                   \Download it? [Y/n] "
    it "says after a no how to go on without a download" $
      downloadRefused core `shouldBe` "Nothing was downloaded. Install Bitcoin Core 32.1 yourself, and give its program with --bitcoind PATH."
    it "gives the two ways to go on to a program that cannot ask" $
      cannotAskDownload core
        `shouldBe` "The machine has no bitcoind of Bitcoin Core, and the indexer cannot ask whether to download Bitcoin Core 32.1: its standard input is not a terminal. Start the indexer once in a terminal to answer, or install Bitcoin Core 32.1 yourself and give its program with --bitcoind PATH."
    it "says that it knows no archive for a machine that the release has none for" $
      noArchive core "s390x" `shouldBe` "The indexer knows no archive of Bitcoin Core 32.1 for this machine (s390x). Install Bitcoin Core 32.1 yourself, and give its program with --bitcoind PATH."
  describe "the question before a download of Bitcoin Cash Node" $ do
    it "says what the indexer would download, from where, how much, where it keeps the program, and the hash that it holds" $
      -- 33,409,630 bytes are 33 MB
      downloadQuestion cashNode cashNodeX86 "/home/u/.haskoin-indexer/bitcoin-cash-node-29.2.0/bitcoind"
        `shouldBe` "The machine has no bitcoind of Bitcoin Cash Node. The indexer can download Bitcoin Cash Node 29.2.0 for its node: 33 MB, from https://github.com/bitcoin-cash-node/bitcoin-cash-node/releases/download/v29.2.0/bitcoin-cash-node-29.2.0-x86_64-linux-gnu.tar.gz.\n\
                   \It keeps bitcoind in /home/u/.haskoin-indexer/bitcoin-cash-node-29.2.0/bitcoind, and only when the archive has the SHA-256 23bbe9ff749136a9b832a2a59023ce76a5391322c1ea2f4f24b5b91f035081bc.\n\
                   \Download it? [Y/n] "
    it "says after a no how to go on without a download" $
      downloadRefused cashNode `shouldBe` "Nothing was downloaded. Install Bitcoin Cash Node 29.2.0 yourself, and give its program with --bitcoind PATH."
    it "gives the two ways to go on to a program that cannot ask" $
      cannotAskDownload cashNode
        `shouldBe` "The machine has no bitcoind of Bitcoin Cash Node, and the indexer cannot ask whether to download Bitcoin Cash Node 29.2.0: its standard input is not a terminal. Start the indexer once in a terminal to answer, or install Bitcoin Cash Node 29.2.0 yourself and give its program with --bitcoind PATH."
    it "says that it knows no archive for Linux on 64-bit RISC-V, for which the release has none" $
      noArchive cashNode "riscv64" `shouldBe` "The indexer knows no archive of Bitcoin Cash Node 29.2.0 for this machine (riscv64). Install Bitcoin Cash Node 29.2.0 yourself, and give its program with --bitcoind PATH."
    it "keeps the program in a folder of its own, beside the one of Bitcoin Core" $
      (ownBitcoind "/home/u/.haskoin-indexer" cashNode, ownBitcoind "/home/u/.haskoin-indexer" core)
        `shouldBe` ("/home/u/.haskoin-indexer/bitcoin-cash-node-29.2.0/bitcoind", "/home/u/.haskoin-indexer/bitcoin-core-32.1/bitcoind")
  where
    core = downloadOf bitcoinCore
    cashNode = downloadOf bitcoinCashNode
    coreX86 =
      Archive
        { name = "bitcoin-32.1-x86_64-linux-gnu.tar.gz",
          url = "https://bitcoincore.org/bin/bitcoin-core-32.1/bitcoin-32.1-x86_64-linux-gnu.tar.gz",
          sha256 = "61545c17c3120fb7412f896d248b11993af04ec8817aad3649c55b2afb044963",
          size = 93921790,
          bitcoind = "bitcoin-32.1/bin/bitcoind"
        }
    cashNodeX86 =
      Archive
        { name = "bitcoin-cash-node-29.2.0-x86_64-linux-gnu.tar.gz",
          url = "https://github.com/bitcoin-cash-node/bitcoin-cash-node/releases/download/v29.2.0/bitcoin-cash-node-29.2.0-x86_64-linux-gnu.tar.gz",
          sha256 = "23bbe9ff749136a9b832a2a59023ce76a5391322c1ea2f4f24b5b91f035081bc",
          size = 33409630,
          bitcoind = "bitcoin-cash-node-29.2.0/bin/bitcoind"
        }

downloadSpec :: Spec
downloadSpec = describe "the download of Bitcoin Core" $ do
  it "keeps bitcoind alone, as a program, when the archive has the SHA-256 that the indexer holds" $
    fetched "release.tar.gz" releaseHash "bitcoin-32.1/bin/bitcoind" $ \folder result sizes -> do
      result `shouldBe` Right ()
      BS.readFile (folder </> "bitcoind") `shouldReturn` "#!/bin/sh\necho not a node\n"
      (executable <$> getPermissions (folder </> "bitcoind")) `shouldReturn` True
      listDirectory folder `shouldReturn` ["bitcoind"]
      -- The archive has 268 bytes
      sizes `shouldBe` [268]
  it "keeps nothing of an archive with another SHA-256, and gives both" $
    fetched "release.tar.gz" (replicate 64 '0') "bitcoin-32.1/bin/bitcoind" $ \folder result _ -> do
      result `shouldSatisfy` \case
        Left (WrongHash _ expected found) -> expected == replicate 64 '0' && found == releaseHash
        _ -> False
      listDirectory folder `shouldReturn` []
  it "says the status of a server that has no such archive" $
    fetched "nothing.tar.gz" releaseHash "bitcoin-32.1/bin/bitcoind" $ \folder result _ -> do
      result `shouldSatisfy` \case
        Left (NoArchive _ why) -> why == "the server answered with the status 404"
        _ -> False
      listDirectory folder `shouldReturn` []
  it "keeps nothing of an archive that has no bitcoind where the release has it" $
    fetched "release.tar.gz" releaseHash "bitcoin-32.1/bin/bitcoin-qt" $ \folder result _ -> do
      result `shouldSatisfy` \case
        Left (NoProgram _ why) -> why == "the archive has no file bitcoin-32.1/bin/bitcoin-qt"
        _ -> False
      listDirectory folder `shouldReturn` []
  it "keeps nothing of a file with the right SHA-256 that gzip did not write" $
    -- release.tar, not compressed, under its own SHA-256 as sha256sum gives it
    fetched "release.tar" "666051e02e0427cd56697ce0ac24d30a92d50c411e0d59808abd133ba855db60" "bitcoin-32.1/bin/bitcoind" $ \folder result _ -> do
      result `shouldSatisfy` \case
        Left (NoProgram {}) -> True
        _ -> False
      listDirectory folder `shouldReturn` []

-- | The SHA-256 of @test\/data\/managed\/release.tar.gz@, as @sha256sum@
-- gives it.
releaseHash :: String
releaseHash = "3ea372244aca96c4287149fb70f737f6eb658f473668dd2944f63327e5e9ba10"

-- | Downloads a file of the test data, as an archive with a SHA-256 and
-- a path of bitcoind, into a new folder: the folder, the result, and the
-- sizes that the download gave.
fetched :: FilePath -> String -> FilePath -> (FilePath -> Either FetchFailure () -> [Int] -> IO ()) -> IO ()
fetched file sha256 bitcoind check =
  testWithApplication (pure server) $ \port -> withFolderOf [] $ \folder -> do
    manager <- newManager defaultManagerSettings
    sizes <- newIORef []
    -- The download does not read the size
    let archive = Archive {name = file, url = "http://127.0.0.1:" <> show port <> "/" <> file, sha256, size = 0, bitcoind}
    result <- fetchBitcoind manager archive (folder </> "bitcoind") (\size -> modifyIORef sizes (size :))
    check folder result =<< readIORef sizes
  where
    server request respond = case pathInfo request of
      [name] | name `elem` ["release.tar.gz", "release.tar"] -> respond . responseLBS status200 [] =<< L.readFile ("test/data/managed" </> T.unpack name)
      _ -> respond (responseLBS status404 [] "no such file")

findSpec :: Spec
findSpec = do
  describe "the program that the user gives" $ do
    it "is the one to run when this user can run it, with what it says that it is" $
      findGiven "test/data/managed/fake-node.sh" `shouldReturn` Right (Bitcoind Given "test/data/managed/fake-node.sh" (Unknown "Fake node daemon version v0.0.0"))
    it "is refused when there is no such file" $
      findGiven "/nowhere/bitcoind" `shouldReturn` Left "/nowhere/bitcoind"
    it "is refused when it is a file that is no program" $
      findGiven "test/data/managed/release.tar" `shouldReturn` Left "test/data/managed/release.tar"
  describe "the program that the indexer downloaded before" $ do
    it "is there when this user can run it, with what it says that it is" $
      findDownloaded "test/data/managed/fake-node.sh" `shouldReturn` Just (Bitcoind Downloaded "test/data/managed/fake-node.sh" (Unknown "Fake node daemon version v0.0.0"))
    it "is none when it was not downloaded" $
      findDownloaded "/nowhere/bitcoind" `shouldReturn` Nothing
  describe "what a program says that it is" $ do
    it "is nothing when the program cannot run" $
      askIdentity "test/data/managed/release.tar" `shouldReturn` Unknown ""
    -- fake-version.sh makes its data folder before it answers, as
    -- Bitcoin Core 32.1 does: in home/.bitcoin, beside it, without
    -- -datadir
    it "is asked of Bitcoin Core with no write in the home folder of the user" $
      askedVersion "Bitcoin Core daemon version v32.1.0 bitcoind" $ \folder identity -> do
        identity `shouldBe` Known bitcoinCore "32.1.0"
        sort <$> listDirectory folder `shouldReturn` ["bitcoind", "datadir", "version"]
    it "is asked of Bitcoin Cash Node with no write in the home folder of the user" $
      askedVersion "Bitcoin Cash Node Daemon version v29.2.0-07576013c" $ \folder identity -> do
        identity `shouldBe` Known bitcoinCashNode "29.2.0"
        sort <$> listDirectory folder `shouldReturn` ["bitcoind", "datadir", "version"]
    it "leaves nothing of the data folder that the program was given" $
      askedVersion "Bitcoin Core daemon version v32.1.0 bitcoind" $ \folder _ -> do
        given <- takeWhile (/= '\n') <$> readFile (folder </> "datadir")
        doesDirectoryExist given `shouldReturn` False

-- | Asks fake-version.sh, copied as @bitcoind@ into a new folder with the
-- line that it answers in the file @version@, for its version: the
-- folder and what the program said that it is.
askedVersion :: String -> (FilePath -> Identity -> IO ()) -> IO ()
askedVersion line check =
  withFolderOf [] $ \folder -> do
    copyFile "test/data/managed/fake-version.sh" (folder </> "bitcoind")
    writeFile (folder </> "version") (line <> "\n")
    check folder =<< askIdentity (folder </> "bitcoind")

linesSpec :: Spec
linesSpec = describe "what the indexer says of a download that kept no program" $ do
  it "gives both hashes of an archive that is not the one expected, and says that nothing was kept" $
    describeFetchFailure (downloadOf bitcoinCashNode) (WrongHash "https://example.org/a.tar.gz" "aa" "bb")
      `shouldBe` "The archive from https://example.org/a.tar.gz has the SHA-256 bb, and the indexer holds aa for it: it is not the release that the indexer knows. Nothing of it was kept."
  it "tells how to go on without a download of Bitcoin Core" $
    describeFetchFailure (downloadOf bitcoinCore) (NoArchive "https://example.org/a.tar.gz" "the server answered with the status 404")
      `shouldBe` "The archive of Bitcoin Core cannot be downloaded from https://example.org/a.tar.gz: the server answered with the status 404. Install Bitcoin Core yourself and give its program with --bitcoind PATH, or try again."
  it "tells how to go on without a download of Bitcoin Cash Node" $
    describeFetchFailure (downloadOf bitcoinCashNode) (NoArchive "https://example.org/a.tar.gz" "the server answered with the status 404")
      `shouldBe` "The archive of Bitcoin Cash Node cannot be downloaded from https://example.org/a.tar.gz: the server answered with the status 404. Install Bitcoin Cash Node yourself and give its program with --bitcoind PATH, or try again."
