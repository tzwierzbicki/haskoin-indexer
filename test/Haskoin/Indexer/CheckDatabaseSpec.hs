{-# LANGUAGE NamedFieldPuns #-}

-- | The check of the database, on sound and damaged copies of the index of
-- the regtest chain, and its lines and exit code from each kind of result
-- of "Sediment.Verify".
module Haskoin.Indexer.CheckDatabaseSpec (spec) where

import Control.Monad (forM_)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.List (isInfixOf, isPrefixOf)
import Haskoin.Indexer.Build.Runs (builtIndex)
import Haskoin.Indexer.CheckDatabase (checkFiles, reportOf)
import Haskoin.Indexer.RegtestData (blocksFolder, changeByte, cutFile)
import Haskoin.Indexer.RegtestIndex (withIndexCopy)
import Sediment.Checksum (checksumFile, checksumFromHex)
import Sediment.Verify (Damaged (..), Verified (..), VerifyFailure (..))
import System.Directory (removeFile)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  filesSpec
  reportSpec

-- | The check of a folder.
filesSpec :: Spec
filesSpec = aroundAll (\action -> builtIndex id blocksFolder (\out _ -> action out)) . describe "the check of the index of the regtest chain" $ do
  it "finds the 4 files that have a checksum sound, 11,071 bytes, and ends with 0" $ \out ->
    withIndexCopy out $ \folder ->
      -- 6,360 + 28 of the ids and 4,647 + 36 of the addresses
      reportOf folder <$> checkFiles folder
        `shouldReturn` (["All 4 files checked (11071 bytes) are sound."], ExitSuccess)
  forM_ ["txids", "txids.keys", "addresses", "addresses.keys"] $ \name ->
    it ("names " <> name <> " when one bit of it changed, and ends with 1") $ \out ->
      withIndexCopy out $ \folder -> do
        wanted <- checksumFile (folder </> name)
        changeByte (folder </> name) 5
        found <- checksumFile (folder </> name)
        checked <- checkFiles folder
        checked `shouldBe` Left (DamagedFiles [Damaged {file = folder </> name, wanted, found}])
        snd (reportOf folder checked) `shouldBe` ExitFailure 1
  it "names every damaged file, in the order of the manifest" $ \out ->
    withIndexCopy out $ \folder -> do
      forM_ ["addresses", "txids"] $ \name -> changeByte (folder </> name) 5
      checked <- checkFiles folder
      damagedIn checked `shouldBe` Just [folder </> "txids", folder </> "addresses"]
  it "cannot check an index with a flat file shorter than the counts of its manifest, and names the file" $ \out ->
    withIndexCopy out $ \folder -> do
      -- 1,343 records of 6 bytes are 8,058
      cutFile (folder </> "spenders.dat") 8057
      whyNot folder >>= (`shouldSatisfy` maybe False (isInfixOf (folder </> "spenders.dat")))
  it "cannot check an index without one of its files, and names the file" $ \out ->
    withIndexCopy out $ \folder -> do
      removeFile (folder </> "txids.keys")
      whyNot folder >>= (`shouldSatisfy` maybe False (isInfixOf (folder </> "txids.keys")))
  it "cannot check a folder without a manifest, and names the manifest" $ \out ->
    withIndexCopy out $ \folder -> do
      removeFile (folder </> "manifest")
      whyNot folder >>= (`shouldSatisfy` maybe False (isInfixOf (folder </> "manifest")))
  -- The check of a sound and a damaged wallet index is in
  -- "Haskoin.Indexer.Wallet.StoreSpec", which folds one
  it "cannot check a wallet index whose file wallet it cannot read, and says so" $ \out ->
    withIndexCopy out $ \folder -> do
      BS.writeFile (folder </> "wallet") BS.empty
      whyNot folder >>= (`shouldSatisfy` maybe False (isPrefixOf "its file wallet, of a wallet index, is refused: "))
  where
    damagedIn = \case
      Left (DamagedFiles damaged) -> Just [file | Damaged {file} <- damaged]
      _ -> Nothing
    whyNot folder =
      checkFiles folder >>= \case
        Left (CannotVerify why) -> pure (Just why)
        _ -> pure Nothing

-- | The lines and the exit code of each kind of result.
reportSpec :: Spec
reportSpec = describe "the report of a check of the database" $ do
  it "says how many files and bytes are sound, and ends with 0" $
    reportOf "/i" (Right Verified {files = 8, bytes = 3456})
      `shouldBe` (["All 8 files checked (3456 bytes) are sound."], ExitSuccess)
  it "names each damaged file on a line of its own, then says to build again, and ends with 1" $ do
    wanted <- sumOf "0123456789abcdef"
    found <- sumOf "fedcba9876543210"
    let damaged name = Damaged {file = name, wanted, found}
    reportOf "/i" (Left (DamagedFiles [damaged "/i/txids-recent-978132", damaged "/i/addresses.keys"]))
      `shouldBe` ( [ "Damaged: /i/txids-recent-978132 (the manifest says 0123456789abcdef, the file has fedcba9876543210)",
                     "Damaged: /i/addresses.keys (the manifest says 0123456789abcdef, the file has fedcba9876543210)",
                     "2 damaged files in /i. The index must be built again."
                   ],
                   ExitFailure 1
                 )
  it "says why a folder cannot be checked, and ends with 1" $
    reportOf "/i" (Left (CannotVerify "no manifest"))
      `shouldBe` (["The files of /i cannot be checked: no manifest"], ExitFailure 1)
  it "puts each of several reasons on a line of its own, under the first line" $
    reportOf "/i" (Left (CannotVerify "/i/a cannot be read\n/i/b is damaged"))
      `shouldBe` (["The files of /i cannot be checked:", "/i/a cannot be read", "/i/b is damaged"], ExitFailure 1)
  where
    sumOf hex = maybe (fail (hex <> " is not a checksum")) pure (checksumFromHex (BC.pack hex))
