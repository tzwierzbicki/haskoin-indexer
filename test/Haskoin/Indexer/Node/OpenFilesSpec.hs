{-# LANGUAGE OverloadedStrings #-}

-- | The files of the node kept open: the choice of the file to let go,
-- the word that says who closes a file, and a file kept open while a
-- read uses it.
module Haskoin.Indexer.Node.OpenFilesSpec (spec) where

import Control.Concurrent.Async (forConcurrently)
import Control.Exception (try)
import Control.Monad (forM, forM_)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Internal (createAndTrim)
import Data.List (isPrefixOf, mapAccumL, stripPrefix, uncons)
import Data.Maybe (fromMaybe)
import Haskoin.Indexer.Backoff (waitFor)
import Haskoin.Indexer.Node.OpenFiles
import Haskoin.Indexer.OpenedFiles (openedPaths)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Sediment.CacheFirst (readAt)
import System.Directory (removeFile)
import System.FilePath ((</>))
import System.IO.Error (isDoesNotExistError)
import System.Posix.Files (fileSize, getFdStatus)
import System.Posix.Types (Fd)
import Test.Hspec
import Test.QuickCheck (chooseInt, forAll, listOf, (===))

spec :: Spec
spec = do
  describe "oldestUnused" $ do
    it "chooses the file read the longest ago among those that no read uses" $
      -- Key 3 was read first, but a read uses it (word 2): key 2 goes
      oldestUnused [(1, 0, 5), (2, 0, 3), (3, 2, 1)] `shouldBe` Just 2
    it "chooses none when a read uses every file" $
      oldestUnused [(1, 2, 5), (2, 4, 3)] `shouldBe` Nothing

  describe "changeWord" $ do
    -- The word starts at 0: a file kept, that no read uses
    it "lets reads use a file while it is kept" $
      outcomes [Enter, Enter, Leave, Leave, Enter] `shouldBe` [True, True, False, False, True]
    it "closes a file let go with no user at once, and a read that comes after neither uses nor closes it" $
      outcomes [Retire, Enter, Enter] `shouldBe` [True, False, False]
    it "closes a file let go when its last user leaves, and a read that comes after neither uses nor closes it" $
      outcomes [Enter, Enter, Retire, Leave, Enter, Leave, Enter] `shouldBe` [True, True, False, False, False, True, False]
    it "closes a file once, after its last user, whatever the order of the reads and of its letting go" $
      forAll ((,) <$> chooseInt (0, 6) <*> listOf (chooseInt (0, 12))) $ \(readers, picks) ->
        play readers picks === (1, False)

  describe "newOpenFiles" $
    it "makes room in the table of descriptors for its whole bound at once" $ do
      -- As the indexer does before it keeps files ('keptBound')
      _ <- raiseOpenFiles
      _ <- newOpenFiles 1000
      (>= 1000) <$> tableSize `shouldReturn` True
  describe "withOpenFile" $ do
    it "keeps a file open while a read uses it, though a bound of 1 must keep another" $
      withFolderOf [] $ \folder -> do
        BS.writeFile (folder </> "a") "aaaa"
        BS.writeFile (folder </> "b") "bb"
        files <- newOpenFiles 1
        sizes <- withOpenFile files 1 (folder </> "a") $ \descriptor size -> do
          inner <- withOpenFile files 2 (folder </> "b") (\_ other -> pure other)
          -- Closed, its number would name file b, of 2 bytes, at once
          again <- fromIntegral . fileSize <$> getFdStatus descriptor
          pure (size, inner, again)
        sizes `shouldBe` (4, 2, 4 :: Int)
    it "gives each read its own file while threads read three files through a bound of 1" $
      withFolderOf [] $ \folder -> do
        forM_ [("a", "a"), ("b", "bb"), ("c", "ccc")] $ \(name, bytes) -> BS.writeFile (folder </> name) bytes
        files <- newOpenFiles 1
        -- Each thread reads file a, b, c in turn, 300 times: of 1, 2, 3 bytes
        sizes <- forConcurrently [1 .. 8 :: Int] $ \_ ->
          forM (take 900 (cycle [(1, "a"), (2, "b"), (3, "c")])) $ \(key, name) ->
            withOpenFile files key (folder </> name) $ \descriptor size -> do
              again <- fromIntegral . fileSize <$> getFdStatus descriptor
              pure (key == size && size == again)
        all and sizes `shouldBe` True
    it "closes a kept file whose name was deleted at the next sweep, though no read asks for it again" $
      withFolderOf [] $ \folder -> do
        BS.writeFile (folder </> "a") "aaaa"
        BS.writeFile (folder </> "b") "bb"
        files <- newOpenFiles 4
        _ <- withOpenFile files 1 (folder </> "a") (\_ size -> pure size)
        removeFile (folder </> "a")
        -- A sweep is due a sixteenth of a second after the last one: reads
        -- of b, with a growing pause, until one of them swept. The system
        -- names a descriptor of a deleted file "PATH (deleted)"
        let readB = withOpenFile files 2 (folder </> "b") (\_ size -> pure size) >> (filter ((folder </> "a") `isPrefixOf`) <$> openedPaths)
        waitFor "a read to close the deleted file" null readB `shouldReturn` []

  describe "withOpenFileUnasked" $ do
    it "reads the old bytes of a deleted file until a sweep lets it go, then fails as for a missing file, and the file is closed" $
      withFolderOf [] $ \folder -> do
        BS.writeFile (folder </> "a") "aaaa"
        files <- newOpenFiles 4
        let readA = try (withOpenFileUnasked files 1 (folder </> "a") firstFour)
        readA `shouldReturn` Right "aaaa"
        removeFile (folder </> "a")
        end <- waitFor "a sweep to let the deleted file go" (/= Right "aaaa") readA
        first isDoesNotExistError end `shouldBe` Left True
        filter ((folder </> "a") `isPrefixOf`) <$> openedPaths `shouldReturn` []
    it "fails too once a read that asks the system has found the name of the file gone" $
      withFolderOf [] $ \folder -> do
        BS.writeFile (folder </> "a") "aaaa"
        files <- newOpenFiles 4
        withOpenFileUnasked files 1 (folder </> "a") firstFour `shouldReturn` "aaaa"
        removeFile (folder </> "a")
        withOpenFile files 1 (folder </> "a") (\_ size -> pure size) `shouldThrow` isDoesNotExistError
        withOpenFileUnasked files 1 (folder </> "a") firstFour `shouldThrow` isDoesNotExistError

-- | The first four bytes of an open file.
firstFour :: Fd -> IO ByteString
firstFour descriptor = createAndTrim 4 $ \buffer -> readAt "a" descriptor buffer 4 0

-- | The count of descriptors that the table of the process holds room
-- for, which the system gives as "FDSize:" in @/proc/self/status@.
tableSize :: IO Int
tableSize = do
  status <- lines <$> readFile "/proc/self/status"
  case [read size | line <- status, Just size <- [stripPrefix "FDSize:" line]] of
    size : _ -> pure size
    [] -> fail "no FDSize in /proc/self/status"

-- | Whether each change of the word of a file kept, that no read uses,
-- lets its read use the file ('Enter') or closes it ('Leave', 'Retire').
outcomes :: [Change] -> [Bool]
outcomes = snd . mapAccumL (flip changeWord) 0

-- | A party of 'play': a read that will ask for the file, a read that
-- uses it, or the letting go of the file.
data Party = Asking | Using | LettingGo

-- | Plays reads of a file kept, and its letting go: each pick moves one
-- party still at work by one change, the first one when the picks run
-- out. Gives the count of closes of the file, and whether a read used it
-- once it was closed, or it was closed while a read used it.
play :: Int -> [Int] -> (Int, Bool)
play readers = go 0 (LettingGo : replicate readers Asking) (0, 0, False)
  where
    go _ [] (_, closes, wrong) _ = (closes, wrong)
    go word parties state picks =
      let (pick, more) = fromMaybe (0, []) (uncons picks)
          at = pick `mod` length parties
          rest next = take at parties <> next <> drop (at + 1) parties
          move what = changeWord what word
       in case parties !! at of
            Asking -> case move Enter of
              (word', True) -> go word' (rest [Using]) (entering state) more
              (word', False) -> go word' (rest []) state more
            Using -> case move Leave of
              (word', shut) -> go word' (rest []) (closing shut (leaving state)) more
            LettingGo -> case move Retire of
              (word', shut) -> go word' (rest []) (closing shut state) more
    entering (using, closes, wrong) = (using + 1, closes, wrong || closes > 0)
    leaving (using, closes, wrong) = (using - 1 :: Int, closes, wrong)
    closing shut (using, closes, wrong) = (using, closes + fromEnum shut, wrong || (shut && using > 0))
