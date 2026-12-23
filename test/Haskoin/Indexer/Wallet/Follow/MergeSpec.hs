{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | What the follower of wallet mode does when a merge of the seen set
-- fails after a fold committed. The wallet index gives back the wallet of
-- its last commit, with the reason: the follower logs it, gives that
-- wallet to the readers, and goes on, and the next fold runs the merge
-- again. Given the wallet from before the commit instead, its next fold
-- would write a manifest over runs that the merge deleted, and a start
-- would no longer read the seen set.
module Haskoin.Indexer.Wallet.Follow.MergeSpec (spec) where

import Control.Monad (forM_, when)
import Data.ByteString qualified as BS
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isPrefixOf, sort)
import Data.Set qualified as Set
import Haskoin.Indexer.Files.Manifest (fileNameText)
import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Wallet.Follow (closeFollower)
import Haskoin.Indexer.Wallet.Follow.FollowerRun (chainPaying, followerWith, follows, madeSource, mergingSettings, noLookups)
import Haskoin.Indexer.Wallet.Follow.Steps (Context (..), Follower (..), currentState)
import Haskoin.Indexer.Wallet.Index
import Haskoin.Indexer.Wallet.MadeChain (Made (..), keyOfName)
import Haskoin.Indexer.Wallet.Seen.Snapshot (seenAmong)
import Haskoin.Indexer.Wallet.Seen.Writer (SeenPoint (..))
import Haskoin.Indexer.Wallet.Store (StorePoint (..), storeHeight)
import Haskoin.Indexer.Wallet.WalletRun (namedChain, openedWallet)
import Haskoin.Network.Constants (btcRegTest)
import System.Directory (doesFileExist)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = beforeAll (withFolderOf [] failedMerge) $
  describe "a merge of the seen set that fails after a fold committed" $ do
    it "is logged once, as a merge that runs again at the next fold" $ \run ->
      filter (mergeLine `isPrefixOf`) run.logs `shouldBe` [mergeLine <> "a file of the seen set ends before its blocks"]
    it "does not stop the follower: it reads the 100 blocks, and folds again after the failure" $ \run ->
      (run.newest, run.foldsAfter > 0) `shouldBe` (99, True)
    it "leaves a folder where a start finds in the seen set the key of every block that the folds took" $ \run ->
      fmap sort run.seen `shouldBe` Right (sort run.asked)

-- | The start of the line that the follower logs for a merge that failed.
mergeLine :: String
mergeLine = "A merge of the seen set failed, and runs again at the next fold: "

-- | What a run with a merge that failed shows.
data FailedMerge = FailedMerge
  { logs :: [String],
    -- | the height of the newest block of the last state given
    newest :: Int,
    -- | the folds that committed after the failure
    foldsAfter :: Int,
    -- | the keys of the blocks that the folds took, which a start asks
    -- the seen set about, and those that it finds
    asked :: [AddressKey],
    seen :: Either String [AddressKey]
  }

-- | A follower reads 100 blocks, whose coinbases pay x0 to x99 in turn,
-- no watched name. At the first commit of a merge of the seen set, the
-- first step of a flush in 2 steps, the files of the runs that the seen
-- set holds then are emptied, so that the next step cannot read them.
-- That step compares no checksum, which the first one does: it fails,
-- and does not end the follower. Once the follower logs why the merge
-- failed, the files get their bytes back. Then a start in the folder.
failedMerge :: FilePath -> IO FailedMerge
failedMerge folder = do
  let made = chainPaying ["x" <> show height | height <- [0 .. 99 :: Int]]
  runs <- newIORef Set.empty
  since <- newIORef []
  cut <- newIORef Nothing
  failed <- newIORef False
  foldsAfter <- newIORef (0 :: Int)
  logs <- newIORef []
  let point = \case
        StoreAt (SeenAt (FileWritten name)) -> modifyIORef' runs (Set.insert (fileNameText name)) >> modifyIORef' since (StoreAt (SeenAt (FileWritten name)) :)
        StoreAt (SeenAt (FileDropped name)) -> modifyIORef' runs (Set.delete (fileNameText name))
        StoreAt Committed -> do
          points <- readIORef since
          writeIORef since []
          -- A fold writes files of the store before its commit, a merge
          -- only a run of the seen set
          let byFold = any isWrote points
          failedYet <- readIORef failed
          when (byFold && failedYet) (modifyIORef' foldsAfter (+ 1))
          first <- (== Nothing) <$> readIORef cut
          when (not byFold && first) (emptyRuns folder runs cut)
        other -> modifyIORef' since (other :)
      logLine line = do
        modifyIORef' logs (line :)
        when (mergeLine `isPrefixOf` line) (writeIORef failed True >> giveBack cut)
  followed <- followerWith mergingSettings (\_ -> pure ()) logLine folder noLookups point (madeSource made)
  forM_ made (\one -> follows followed one.checked)
  final <- currentState followed
  let folded = storeHeight (walletStore final.wallet)
  closeFollower followed.readers
  reopened <- openedWallet mergingSettings folder [namedChain kinds "w"] quietHooks
  let asked = [keyOfName kinds ("x" <> show height) | height <- [0 .. folded]]
  seen <- seenAmong (walletSeen reopened) asked
  closeWallet reopened
  FailedMerge <$> (reverse <$> readIORef logs) <*> pure (newestHeight final.wallet) <*> readIORef foldsAfter <*> pure asked <*> pure seen
  where
    kinds = addressKinds btcRegTest
    isWrote = \case
      StoreAt (Wrote _) -> True
      _ -> False

-- | Empties the files of the runs of the seen set, keeping their bytes.
emptyRuns :: FilePath -> IORef (Set.Set String) -> IORef (Maybe [(FilePath, BS.ByteString)]) -> IO ()
emptyRuns folder runs cut = do
  names <- Set.toList <$> readIORef runs
  kept <- mapM (\name -> let path = folder </> name in (path,) <$> BS.readFile path) names
  forM_ kept (\(path, _) -> BS.writeFile path BS.empty)
  writeIORef cut (Just kept)

-- | Gives the emptied files that still exist their bytes back, once.
giveBack :: IORef (Maybe [(FilePath, BS.ByteString)]) -> IO ()
giveBack cut =
  readIORef cut >>= \case
    Just kept@(_ : _) -> do
      forM_ kept (\(path, bytes) -> doesFileExist path >>= (`when` BS.writeFile path bytes))
      writeIORef cut (Just [])
    _ -> pure ()
