{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

module Haskoin.Indexer.Follow.RememberedSpec (spec) where

import Data.ByteString qualified as BS
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Text qualified as T
import Haskoin.Indexer.Build.Runs (builtIndex)
import Haskoin.Indexer.Files.Blocks (Blocks, blocksTable, entrySize)
import Haskoin.Indexer.Follow
import Haskoin.Indexer.Follow.Remembered
import Haskoin.Indexer.Follow.Summaries (SummaryKey (..), decodeSummary, encodeSummary)
import Haskoin.Indexer.Follow.Watch (WatchFailure (..))
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.Node.BlocksFolder (BlocksFolder, FileStamp (..), openBlocksFolder)
import Haskoin.Indexer.RegtestAnswers (differences, everyAnswer)
import Haskoin.Indexer.RegtestData (NodeBlock, blocksFolder, changeByte, cutFile, hashAt, loadChain, regtestFiles, withFolderOf)
import Haskoin.Indexer.RegtestIndex (flatFiles, followerSettings, settledAt, withIndexCopy)
import Haskoin.Indexer.Scan.Summary (Summary (..))
import Haskoin.Network.Constants (btcRegTest)
import System.Directory (getModificationTime, removeDirectoryRecursive, setModificationTime)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = do
  trustSpec
  aroundAll (\action -> builtIndex (settledAt 200) blocksFolder (\out _ -> action out)) $ do
    beforeAllWith (\out -> twoStarts out blocksFolder 0 (\_ -> pure ())) . describe "a restart on node's files that did not change" $ do
      it "walks every file of the node at the first start" $ \(first, _) ->
        fmap (\(facts, _) -> facts.walked) first `shouldBe` Right everyFile
      it "summarises at the first start every block that it adds, and reads no summary" $ \(first, _) ->
        -- Blocks 201 to 240
        fmap (\(facts, _) -> (facts.summariesRead, facts.summarised)) first `shouldBe` Right (0, 40)
      it "walks no file of the node at the restart" $ \(_, second) ->
        fmap (\(facts, _) -> facts.walked) second `shouldBe` Right []
      it "reads at the restart the summary of every block of its tip layer, and summarises none" $ \(_, second) ->
        -- The first start folded to 224, and kept blocks 225 to 240
        fmap (\(facts, _) -> (facts.summariesRead, facts.summarised)) second `shouldBe` Right (16, 0)
      it "answers at the restart every question as after the first start" $ \(first, second) ->
        differences <$> fmap snd second <*> fmap snd first `shouldBe` Right []
    beforeAllWith (restartThenFold (\_ -> pure ())) . describe "a restart that folds the blocks of the summaries that it read" $ do
      it "reads the summary of each of the 40 blocks above 200 from its file, and summarises none" $ \(second, _, _) ->
        fmap (\(facts, _) -> (facts.summariesRead, facts.summarised)) second `shouldBe` Right (40, 0)
      it "writes from them the flat files of the first build at 224, the table of ids included" $ \(_, folded, direct) ->
        folded `shouldBe` direct
    beforeAllWith (restartThenFold (\index -> loadChain >>= \chain -> withoutInputs (summaryFile index chain 209))) . describe "a restart that finds a summary written before the index of the input" $ do
      it "summarises again block 209, whose summary has its 255 spender records in 12 bytes, with no input, and reads the 39 others" $ \(second, _, _) ->
        fmap (\(facts, _) -> (facts.summariesRead, facts.summarised)) second `shouldBe` Right (39, 1)
      it "writes the flat files of the first build at 224, with the input of each spender of block 209" $ \(_, folded, direct) ->
        folded `shouldBe` direct
    beforeAllWith rememberedTables . describe "a remembered walk" $ do
      it "holds for the table of blocks that it checked" $ \tables ->
        -- The first start walked before its folds: blocks 0 to 200
        usableFor tables.memory.node (tables.table 201) tables.memory `shouldBe` True
      it "holds for a table that starts with the blocks that it checked, as after a fold" $ \tables ->
        usableFor tables.memory.node (tables.table 225) tables.memory `shouldBe` True
      it "does not hold for a table of fewer blocks, as the one of a first build at a lower height" $ \tables ->
        usableFor tables.memory.node (tables.table 191) tables.memory `shouldBe` False
      it "does not hold for another folder of the node" $ \tables ->
        usableFor (otherFolder tables.memory.node) (tables.table 225) tables.memory `shouldBe` False
    describe "a restart after a change" $ do
      it "walks again a file of the node whose size changed" $ \out -> do
        (_, second) <- withFolderOf regtestFiles $ \node ->
          twoStarts out node 0 (\_ -> BS.appendFile (node </> "blk00004.dat") (BS.replicate 8 0))
        fmap (\(facts, _) -> facts.walked) second `shouldBe` Right ["blk00004.dat"]
      it "walks again a file of the node written with the same bytes, even with the time of the change of its bytes set back" $ \out -> do
        let rewrite node = do
              let path = node </> "blk00004.dat"
              modified <- getModificationTime path
              BS.writeFile path =<< BS.readFile path
              setModificationTime path modified
        (_, second) <- withFolderOf regtestFiles $ \node -> twoStarts out node 0 (\_ -> rewrite node)
        fmap (\(facts, _) -> facts.walked) second `shouldBe` Right ["blk00004.dat"]
      it "answers every question as after the first start when it walked a changed file again" $ \out -> do
        (first, second) <- withFolderOf regtestFiles $ \node ->
          twoStarts out node 0 (\_ -> BS.appendFile (node </> "blk00004.dat") (BS.replicate 8 0))
        differences <$> fmap snd second <*> fmap snd first `shouldBe` Right []
      it "walks again every file that changed within the window before the walk of the first start" $ \out -> do
        -- The files were copied just before, and the window is an hour
        (_, second) <- withFolderOf regtestFiles $ \node -> twoStarts out node hour (\_ -> pure ())
        fmap (\(facts, _) -> facts.walked) second `shouldBe` Right everyFile
      it "walks every file of the node when the remembered walk is cut short" $ \out -> do
        (_, second) <- twoStarts out blocksFolder 0 (\index -> cutFile (walkPath index) 1000)
        fmap (\(facts, _) -> facts.walked) second `shouldBe` Right everyFile
      it "walks every file of the node when a byte of the remembered walk changed" $ \out -> do
        (_, second) <- twoStarts out blocksFolder 0 (\index -> changeByte (walkPath index) 100)
        fmap (\(facts, _) -> facts.walked) second `shouldBe` Right everyFile
      it "walks every file of the node when the remembered walk is the one of another folder of the node" $ \out -> do
        let moved index = readRemembered index >>= maybe (fail "no remembered walk") (\memory -> writeRemembered index memory {node = otherFolder memory.node})
        (_, second) <- twoStarts out blocksFolder 0 moved
        fmap (\(facts, _) -> facts.walked) second `shouldBe` Right everyFile
      it "walks every file of the node when the remembered walk checked another table of blocks" $ \out -> do
        let otherIndex index = readRemembered index >>= maybe (fail "no remembered walk") (\memory -> writeRemembered index memory {digest = BS.replicate 32 0})
        (_, second) <- twoStarts out blocksFolder 0 otherIndex
        fmap (\(facts, _) -> facts.walked) second `shouldBe` Right everyFile
      it "refuses a table of blocks whose places changed since the remembered walk, as a walk of every file does" $ \out -> do
        -- Block 100 is at byte 27508 of blk00000.dat, and 260 bytes long:
        -- 27508 is 74 6b 00 00, at byte 84 of its record of 180 bytes
        (_, second) <- twoStarts out blocksFolder 0 (\index -> changeByte (index </> "blocks.dat") (100 * 180 + 84))
        fmap (const ()) second `shouldBe` Left (FilesRefused (SettledMoved 100 Place {file = 0, offset = 27509, size = 260}))
      it "summarises again the block whose summary file has a changed byte, and reads the others" $ \out -> do
        chain <- loadChain
        (_, second) <- twoStarts out blocksFolder 0 (\index -> changeByte (summaryFile index chain 230) 200)
        -- Blocks 225 to 229 and 231 to 240 read, 230 summarised
        fmap (\(facts, _) -> (facts.summariesRead, facts.summarised)) second `shouldBe` Right (15, 1)
      it "summarises again the block whose summary was written for groups of another count of undo entries, and reads the others" $ \out -> do
        chain <- loadChain
        (_, second) <- twoStarts out blocksFolder 0 (\index -> regrouped (summaryFile index chain 230))
        fmap (\(facts, _) -> (facts.summariesRead, facts.summarised)) second `shouldBe` Right (15, 1)
      it "writes again as it was the summary file that had a changed byte" $ \out -> do
        chain <- loadChain
        written <- withIndexCopy out $ \index -> do
          node <- openBlocksFolder btcRegTest blocksFolder
          let settings = (followerSettings index) {trustAfter = 0}
          _ <- startOn settings node
          intact <- BS.readFile (summaryFile index chain 230)
          changeByte (summaryFile index chain 230) 200
          _ <- startOn settings node
          (== intact) <$> BS.readFile (summaryFile index chain 230)
        written `shouldBe` True
      it "walks every file and summarises every block of the tip layer when the folder of the follower is gone" $ \out -> do
        (_, second) <- twoStarts out blocksFolder 0 (removeDirectoryRecursive . followerFolder)
        fmap (\(facts, _) -> (length facts.walked, facts.summariesRead, facts.summarised)) second `shouldBe` Right (10, 0, 16)

trustSpec :: Spec
trustSpec = describe "the stamp of a file of the node" $ do
  it "vouches for its bytes when its last change is older than the window before the stamp" $
    -- 930 < 1000 - 60
    trusted 60 1000 (stampAt 900 930) `shouldBe` True
  it "does not vouch for them when the file changed within the window before the stamp" $
    -- 950 >= 1000 - 60
    trusted 60 1000 (stampAt 900 950) `shouldBe` False
  it "does not vouch for them when what the system says of the file changed within the window" $
    trusted 60 1000 (stampAt 100 950) `shouldBe` False
  where
    stampAt modified changed = FileStamp {device = 1, inode = 2, size = 3, modified, changed}

-- | What a start told, and every answer after it, or why it failed.
type Start = Either FollowFailure (Started, [(String, String)])

-- | Two starts of a follower on a copy of the index settled at 200 of a
-- build folder, on a folder of the node, with a window in nanoseconds,
-- and a change of the copy of the index between them.
twoStarts :: FilePath -> FilePath -> Int -> (FilePath -> IO ()) -> IO (Start, Start)
twoStarts out nodeFolder window between =
  withIndexCopy out $ \index -> do
    node <- openBlocksFolder btcRegTest nodeFolder
    let settings = (followerSettings index) {trustAfter = fromIntegral window}
    first <- startOn settings node
    between index
    second <- startOn settings node
    pure (first, second)

-- | A first start of a follower on a copy of the index settled at 200
-- that keeps every block it adds and folds none, an action on the copy,
-- then a restart that folds twice, to 224, with what the restart told;
-- the flat files of the copy after the restart, and those of the first
-- build at 224.
restartThenFold :: (FilePath -> IO ()) -> FilePath -> IO (Start, [BS.ByteString], [BS.ByteString])
restartThenFold between out = do
  (second, folded) <- withIndexCopy out $ \index -> do
    node <- openBlocksFolder btcRegTest blocksFolder
    let settings = (followerSettings index) {trustAfter = 0}
    _ <- startOn settings {keep = 100} node
    between index
    second <- startOn settings node
    (second,) <$> mapM (BS.readFile . (index </>)) flatFiles
  direct <- builtIndex (settledAt 224) blocksFolder (\built _ -> mapM (BS.readFile . ((built </> "index") </>)) flatFiles)
  pure (second, folded, direct)

-- | A start of a follower: what it told, and every answer after it.
startOn :: FollowSettings -> BlocksFolder -> IO Start
startOn settings node = do
  told <- newIORef Nothing
  answered <- withFollower settings {onStart = writeIORef told . Just} node Nothing (\follower -> withLayers follower everyAnswer)
  facts <- readIORef told
  pure (answered >>= \answers -> maybe (error "the start told nothing") (\fact -> Right (fact, answers)) facts)

-- | The remembered walk of a first start on a copy of the index settled
-- at 200, and the tables of the first blocks of its table after its
-- folds, which has 225.
data Tables = Tables
  { memory :: Remembered,
    table :: Int -> Blocks
  }

-- | See t'Tables'.
rememberedTables :: FilePath -> IO Tables
rememberedTables out =
  withIndexCopy out $ \index -> do
    node <- openBlocksFolder btcRegTest blocksFolder
    _ <- startOn ((followerSettings index) {trustAfter = 0}) node
    memory <- maybe (fail "no remembered walk") pure =<< readRemembered index
    bytes <- BS.readFile (index </> "blocks.dat")
    pure Tables {memory, table = \count -> either error id (blocksTable count (BS.take (count * entrySize) bytes))}

-- | The key of another folder of the node: the same, with another inode.
otherFolder :: NodeKey -> NodeKey
otherFolder node = NodeKey {device = node.device, inode = node.inode + 1, magic = node.magic, key = node.key}

-- | The file of the summary of the block of the main chain at a height.
summaryFile :: FilePath -> [NodeBlock] -> Int -> FilePath
summaryFile index chain height = followerFolder index </> (T.unpack (hashAt chain height) <> ".summary")

-- | Writes the summary of a file again, with a right checksum, as one
-- written for groups of 8 undo entries: an index of another count.
regrouped :: FilePath -> IO ()
regrouped path = do
  Just bytes <- readChecked path
  Right (key, summary) <- pure (decodeSummary bytes)
  Just again <- pure (encodeSummary (SummaryKey key.hash key.block key.undo 8) summary)
  writeChecked path again

-- | Writes the summary of a file again, with a right checksum, as a
-- version before 2026-12-05 wrote it: each spender record of 14 bytes
-- without its last 2, the index of the input.
withoutInputs :: FilePath -> IO ()
withoutInputs path = do
  Just bytes <- readChecked path
  Right (key, summary) <- pure (decodeSummary bytes)
  let records = [BS.take 14 (BS.drop at summary.spenders) | at <- [0, 14 .. BS.length summary.spenders - 14]]
      old = Summary {entry = summary.entry, places = summary.places, wholeIds = summary.wholeIds, undoGroups = summary.undoGroups, txids = summary.txids, spenders = BS.concat (map (BS.take 12) records), fundings = summary.fundings, spent = summary.spent}
  Just again <- pure (encodeSummary key old)
  writeChecked path again

-- | The names of the files of the regtest folder that a walk of every
-- file reads, in its order: the undo files, then the block files.
everyFile :: [FilePath]
everyFile = ["rev00000.dat", "rev00001.dat", "rev00002.dat", "rev00003.dat", "rev00004.dat", "blk00000.dat", "blk00001.dat", "blk00002.dat", "blk00003.dat", "blk00004.dat"]

-- | An hour, in nanoseconds.
hour :: Int
hour = 3600 * 1000000000
