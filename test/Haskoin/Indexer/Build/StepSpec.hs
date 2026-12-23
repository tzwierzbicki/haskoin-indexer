{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | What the steps of the first build share: which markers a step that
-- starts over deletes, which files of the index, and which steps read the parts of the files of
-- step 2 that the build deletes.
module Haskoin.Indexer.Build.StepSpec (spec) where

import Control.Monad (forM_)
import Data.ByteString qualified as BS
import Haskoin.Indexer.Build.Runs (foldersIn, writtenFiles)
import Haskoin.Indexer.Build.ScanFiles (ScanFolders (..), ScanPart (..))
import Haskoin.Indexer.Build.Step
import Haskoin.Indexer.Files.Manifest (manifestPath)
import Haskoin.Indexer.RegtestData (withFolderOf)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath (takeDirectory, (</>))
import Test.Hspec

spec :: Spec
spec = do
  describe "startOver" $ do
    it "deletes, for step 2, the manifest and the marker of every step" $
      afterStartOver ScanStep `shouldReturn` (False, [False, False, False, False])
    it "deletes, for step 3, the manifest and the markers of steps 3 and 4, and keeps those of steps 2 and 5" $
      afterStartOver SpendersStep `shouldReturn` (False, [True, False, True, False])
    it "deletes, for step 5, the manifest and the markers of steps 5 and 4, and keeps those of steps 2 and 3" $
      afterStartOver TxidsStep `shouldReturn` (False, [True, True, False, False])
    it "deletes, for step 4, the manifest and its own marker, and keeps those of the steps before" $
      afterStartOver AddressesStep `shouldReturn` (False, [True, True, True, False])
    it "deletes the files that the step and the later steps write to the index, and keeps those of the steps before" $
      withFolderOf [] $ \out -> do
        let folders = foldersIn out
        createDirectoryIfMissing True folders.index
        forM_ (concatMap (indexFiles folders) [minBound .. maxBound]) (`BS.writeFile` "x")
        startOver folders TxidsStep
        mapM (doesFileExist . (folders.index <>)) ["/txs.dat", "/spenders.dat", "/blocks.dat", "/txids", "/txids.keys", "/addresses", "/addresses.keys"]
          `shouldReturn` [True, True, True, False, False, False, False]
    it "deletes, for step 2, the files of the follower, and keeps the folder of the node and each file that the indexer did not write" $
      withFolderOf [] $ \out -> do
        let folders = foldersIn out
            kept = ["addresses.txt", "lock", "node/blocks/blk00000.dat", "txids-notes"]
        createDirectoryIfMissing True (folders.index </> "node" </> "blocks")
        forM_ (["addresses-base-212", "addresses-base-212.keys", "addresses-recent-224", "addresses-recent-224.keys", "txids-base-212", "txids-base-212.keys", "txids-recent-224", "txids-recent-224.keys", "fold-journal"] <> kept) $ \name ->
          BS.writeFile (folders.index </> name) "x"
        startOver folders ScanStep
        map fst <$> writtenFiles folders.index `shouldReturn` kept

  describe "readersOf" $
    it "says that step 3 reads the spend records, and steps 3 and 5 read txids.dat" $
      map readersOf [SpendRecords, IdStarts] `shouldBe` [[SpendersStep], [SpendersStep, TxidsStep]]

  describe "stepNumber" $
    it "numbers the steps as the design does, in the order of the build: 2, 3, 5, 4" $
      map stepNumber [minBound .. maxBound] `shouldBe` [2, 3, 5, 4]
  where
    -- A folder with the manifest and the marker of every step, after a
    -- step starts over: whether the manifest is still there, and each
    -- marker, in the order of the build
    afterStartOver step =
      withFolderOf [] $ \out -> do
        let folders = foldersIn out
            markers = map (stepMarker folders) [minBound .. maxBound]
        forM_ (manifestPath folders.index : markers) $ \path -> do
          createDirectoryIfMissing True (takeDirectory path)
          BS.writeFile path "complete"
        startOver folders step
        (,) <$> doesFileExist (manifestPath folders.index) <*> mapM doesFileExist markers
