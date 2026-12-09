-- | The id of a wallet index: its text, a new one, and the one that the
-- folder of the index keeps, in a copy of it too.
module Haskoin.Indexer.Managed.IndexIdSpec (spec) where

import Data.Maybe (fromMaybe)
import Haskoin.Indexer.FolderLock (folderIdentity, identityName)
import Haskoin.Indexer.Managed.IndexId
import Haskoin.Indexer.Managed.Node (otherOwner)
import Haskoin.Indexer.RegtestData (withFolderOf)
import System.Directory (createDirectory)
import System.FilePath ((</>))
import System.Process (callProcess)
import Test.Hspec

spec :: Spec
spec = describe "the id of a wallet index" $ do
  textSpec
  folderSpec

-- | The id of an index, as a case gives it.
thisIndex :: IndexId
thisIndex = fromMaybe (error "the id of an index") (parseIndexId "5f0c2b7e9a14d3c68e21f0a4b7d95c3e")

textSpec :: Spec
textSpec = describe "as text" $ do
  it "is read back from its 32 hex digits" $
    indexIdText <$> parseIndexId "5f0c2b7e9a14d3c68e21f0a4b7d95c3e" `shouldBe` Just "5f0c2b7e9a14d3c68e21f0a4b7d95c3e"
  it "is read from the name of a folder by its device and inode, as the node file of an index made before the file index-id gives it" $
    indexIdText <$> parseIndexId "801-20001" `shouldBe` Just "801-20001"
  it "is not read from another text" $
    -- Empty, 31 digits, upper case, 33 digits, a name cut short, no hex
    map parseIndexId ["", "5f0c2b7e9a14d3c68e21f0a4b7d95c3", "5F0C2B7E9A14D3C68E21F0A4B7D95C3E", "5f0c2b7e9a14d3c68e21f0a4b7d95c3e0", "801-", "zz"]
      `shouldBe` [Nothing, Nothing, Nothing, Nothing, Nothing, Nothing]
  it "is new each time: two new ids differ, and each has 32 hex digits that read back" $ do
    one <- newIndexId
    other <- newIndexId
    (one /= other, map (length . indexIdText) [one, other], map (parseIndexId . indexIdText) [one, other])
      `shouldBe` (True, [32, 32], [Just one, Just other])

folderSpec :: Spec
folderSpec = describe "kept in the folder of the index" $ do
  it "is the same in a copy of the folder" $
    withFolderOf [] $ \scratch -> do
      createDirectory (scratch </> "index")
      writeIndexId (scratch </> "index") thisIndex
      callProcess "cp" ["-a", scratch </> "index", scratch </> "copy"]
      keptIndexId (scratch </> "copy") `shouldReturn` Right thisIndex
  it "names an index made before its file as the node file of its node names it" $
    withOldIndex $ \index old ->
      fmap (\kept -> otherOwner kept (Just old) True) <$> keptIndexId index `shouldReturn` Right Nothing
  it "names, in a copy made after the next start of an index made before its file, the index as the node file of its node names it" $
    withOldIndex $ \index old -> do
      _ <- keptIndexId index
      callProcess "cp" ["-a", index, index <> "-copy"]
      fmap (\kept -> otherOwner kept (Just old) True) <$> keptIndexId (index <> "-copy") `shouldReturn` Right Nothing
  it "is refused when the file holds no id" $
    withFolderOf [] $ \scratch -> do
      createDirectory (scratch </> "index")
      writeFile (scratch </> "index" </> "index-id") "5f0c2b7e\n"
      keptIndexId (scratch </> "index") `shouldReturn` Left ("its file " <> (scratch </> "index" </> "index-id") <> " holds no id")

-- | Runs a case on the folder of an index made before the file
-- @index-id@, with the node file that the node of that index has, as the
-- earlier version wrote it: the folder by its device and inode.
withOldIndex :: (FilePath -> String -> IO ()) -> IO ()
withOldIndex check = withFolderOf [] $ \scratch -> do
  let index = scratch </> "index"
  identity <- folderIdentity index
  check index ("pid 4242\nrpc 4001\nsequence 4002\nmode wallet\nindex " <> identityName identity <> "\n")
