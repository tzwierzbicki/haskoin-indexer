{-# LANGUAGE OverloadedStrings #-}

-- | A file opened again for each core.
module Haskoin.Indexer.Kernel.DescriptorsSpec (spec) where

import Control.Concurrent (forkOn, getNumCapabilities, newEmptyMVar, putMVar, takeMVar)
import Control.Exception (bracket)
import Control.Monad (forM)
import Data.ByteString qualified as B
import Data.List (nub)
import Haskoin.Indexer.Kernel.Descriptors
import Haskoin.Indexer.RegtestData (withFolderOf)
import System.Directory (removeFile, renameFile)
import System.FilePath ((</>))
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)
import System.Posix.IO.ByteString (fdRead)
import System.Posix.Types (Fd)
import Test.Hspec

spec :: Spec
spec = describe "openAgain" $ do
  it "gives each core a descriptor of its own, up to 8 of them" $
    withFile "ids" $ \_ first ->
      withAgain first $ \again -> do
        cores <- getNumCapabilities
        every <- onEachCore again
        length (nub every) `shouldBe` min 8 cores
  it "opens the file of the descriptor, also when its name now leads to another file" $
    withFile "ids" $ \name first -> do
      B.writeFile (name <> ".new") "new"
      renameFile (name <> ".new") name
      withAgain first $ \again -> do
        others <- filter (/= first) . nub <$> onEachCore again
        mapM (`fdRead` 3) others >>= mapM_ (`shouldBe` "ids")
  it "opens the file of the descriptor, also when it is deleted" $
    withFile "ids" $ \name first -> do
      removeFile name
      withAgain first $ \again -> do
        others <- filter (/= first) . nub <$> onEachCore again
        mapM (`fdRead` 3) others >>= mapM_ (`shouldBe` "ids")
  it "leaves the descriptor of the caller open when the others are closed" $
    withFile "ids" $ \_ first -> do
      withAgain first (const (pure ()))
      fdRead first 3 `shouldReturn` "ids"

-- | A file of these bytes in a folder of its own, with its name and a
-- descriptor.
withFile :: B.ByteString -> (FilePath -> Fd -> IO a) -> IO a
withFile bytes action = withFolderOf [] $ \folder -> do
  let name = folder </> "file"
  B.writeFile name bytes
  bracket (openFd name ReadOnly defaultFileFlags) closeFd (action name)

withAgain :: Fd -> (Descriptors -> IO a) -> IO a
withAgain first = bracket (openAgain first) closeAgain

-- | The descriptor that a thread of each core gets.
onEachCore :: Descriptors -> IO [Fd]
onEachCore again = do
  cores <- getNumCapabilities
  answers <- forM [0 .. cores - 1] $ \core -> do
    answer <- newEmptyMVar
    answer <$ forkOn core (descriptor again >>= putMVar answer)
  mapM takeMVar answers
