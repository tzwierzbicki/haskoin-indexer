{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The folder of a wallet index at a start: the mode file read and
-- written, its one writer, the generation folders that it no longer
-- names, and the test of hard links.
module Haskoin.Indexer.Wallet.Mode.FolderSpec (spec) where

import Control.Concurrent.Async (concurrently_)
import Data.IORef (newIORef, readIORef, writeIORef)
import GHC.IO.Exception (IOErrorType (..), IOException (..))
import Data.List (sort)
import Haskoin.Indexer.ModeFiles (firstWalletFile, firstWalletIndex, generation)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Wallet.Mode.File (Background (..), ModeFile (..), ModeFileError (..), Offline (..), Reads (..))
import Haskoin.Indexer.Wallet.Mode.Folder
import Haskoin.Indexer.Wallet.Mode.Start (Holds (..))
import System.Directory (copyFile, createDirectory, doesFileExist, listDirectory)
import System.FilePath ((</>))
import System.IO (readFile')
import Test.Hspec

spec :: Spec
spec = do
  readSpec
  writerSpec
  unnamedSpec
  linksSpec

readSpec :: Spec
readSpec = describe "the mode file of a folder" $ do
  it "is none in a folder without one" $
    withFolderOf [] $ \folder ->
      readModeFile folder `shouldReturn` Nothing
  it "is written as its text, in the file wallet" $
    withFolderOf [] $ \folder -> do
      writeModeFile folder firstWalletIndex
      readFile' (folder </> "wallet") `shouldReturn` firstWalletFile
  it "is read back as written" $
    withFolderOf [] $ \folder -> do
      writeModeFile folder firstWalletIndex
      readModeFile folder `shouldReturn` Just (Right firstWalletIndex)
  it "is refused with the reason of the system when it cannot be read, as a folder in its place, and never taken for no file" $
    withFolderOf [] $ \folder -> do
      createDirectory (folder </> "wallet")
      readModeFile folder `shouldReturn` Just (Left (Unreadable "is a directory"))
  it "is given with whether the folder holds a manifest" $
    withFolderOf [] $ \folder -> do
      writeFile (folder </> "manifest") ""
      writeModeFile folder firstWalletIndex
      readHolds folder `shouldReturn` Holds {manifest = True, modeFile = Just (Right firstWalletIndex)}

unnamedSpec :: Spec
unnamedSpec = describe "the generation folders that the mode file does not name" $ do
  it "are deleted, and named in the order of their names, and nothing else of the folder is" $
    withFolderOf [] $ \folder -> do
      mapM_ (createDirectory . (folder </>)) ["wallet-3", "wallet-1", "wallet-2", "wallet-x", "node"]
      writeFile (folder </> "wallet-2" </> "descriptors") ""
      let mode = firstWalletIndex {live = generation 2}
      writeModeFile folder mode
      removed <- removeUnnamed folder mode
      kept <- sort <$> listDirectory folder
      (removed, kept) `shouldBe` (["wallet-1", "wallet-3"], ["node", "wallet", "wallet-2", "wallet-x"])
  it "do not include the generation that a sync with a second node builds" $
    withFolderOf [] $ \folder -> do
      mapM_ (createDirectory . (folder </>)) ["wallet-1", "wallet-2"]
      removeUnnamed folder firstWalletIndex {background = Just Background {new = generation 2, reads = FirstNode, hold = False}}
        `shouldReturn` []

writerSpec :: Spec
writerSpec = describe "a change of the mode file" $ do
  it "writes the whole file, changed, when its check holds" $
    withFolderOf [] $ \folder -> do
      writer <- newModeWriter folder firstWalletIndex
      changeMode writer (const (pure True)) (\mode -> mode {waits = True}) `shouldReturn` True
      readFile' (folder </> "wallet") `shouldReturn` "haskoin-indexer-wallet 1\nnetwork btcreg\nwidth 64\nlive wallet-1\nwaits word\nend\n"
  it "changes nothing, and writes nothing, when its check does not hold" $
    withFolderOf [] $ \folder -> do
      writer <- newModeWriter folder firstWalletIndex
      changeMode writer (const (pure False)) (\mode -> mode {waits = True}) `shouldReturn` False
      (,) <$> currentMode writer <*> doesFileExist (folder </> "wallet") `shouldReturn` (firstWalletIndex, False)
  it "runs its check on the fields as the change before it left them" $
    withFolderOf [] $ \folder -> do
      writer <- newModeWriter folder firstWalletIndex
      _ <- changeMode writer (const (pure True)) (\mode -> mode {waits = True})
      seen <- newIORef False
      _ <- changeMode writer (\mode -> True <$ writeIORef seen mode.waits) id
      readIORef seen `shouldReturn` True
  it "keeps the changes of two threads that change their own fields at once" $
    withFolderOf [] $ \folder -> do
      writer <- newModeWriter folder firstWalletIndex
      concurrently_
        (changeMode writer (const (pure True)) (\mode -> mode {waits = True}))
        (changeMode writer (const (pure True)) (\mode -> mode {offline = Offline {first = True, second = False}}))
      readFile' (folder </> "wallet") `shouldReturn` "haskoin-indexer-wallet 1\nnetwork btcreg\nwidth 64\nlive wallet-1\nwaits word\noffline first\nend\n"
  it "writes nothing when it changes nothing" $
    withFolderOf [] $ \folder -> do
      writer <- newModeWriter folder firstWalletIndex
      changeMode writer (const (pure True)) id `shouldReturn` True
      doesFileExist (folder </> "wallet") `shouldReturn` False

linksSpec :: Spec
linksSpec = describe "the test of hard links" $ do
  it "finds that the filesystem of the temporary folder makes them, and leaves no file" $
    withFolderOf [] $ \folder -> do
      hardLinksWork folder `shouldReturn` Right ()
      listDirectory folder `shouldReturn` []
  it "refuses a filesystem that refuses the link, with the reason of the system, and leaves no file" $
    withFolderOf [] $ \folder -> do
      linksWork (\_ _ -> ioError (IOError Nothing PermissionDenied "createLink" "Operation not permitted" Nothing Nothing)) folder
        `shouldReturn` Left "Operation not permitted"
      listDirectory folder `shouldReturn` []
  it "refuses a filesystem that makes a copy in the place of a link, and leaves no file" $
    withFolderOf [] $ \folder -> do
      linksWork copyFile folder `shouldReturn` Left "the second name is a copy of the file, not a link to it"
      listDirectory folder `shouldReturn` []
  it "removes what a test that stopped left before it, and leaves no file" $
    withFolderOf [] $ \folder -> do
      writeFile (folder </> "link-test") "left"
      writeFile (folder </> "link-test-link") "left"
      hardLinksWork folder `shouldReturn` Right ()
      listDirectory folder `shouldReturn` []
