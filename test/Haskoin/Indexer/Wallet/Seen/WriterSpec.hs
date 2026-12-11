{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The seen set on the drive, at every width: every key that a fold adds
-- is seen after each fold, each step of a merge, a restart and a crash at
-- each point; a flush ends after its own steps when folds and merges of
-- one step come between them; a snapshot reads its state while merges
-- delete its files; linked files survive the merges and the deletions of
-- the other folder; a check reads one block of each file at most; and
-- the false alarms are the keys that share a fingerprint with one that
-- the set holds.
module Haskoin.Indexer.Wallet.Seen.WriterSpec (spec) where

import Control.Exception (Exception, bracket, throwIO, try)
import Control.Monad (foldM, forM, forM_, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short (toShort)
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (sort)
import Data.List.NonEmpty qualified as NE
import Data.Maybe (fromJust, isJust)
import Data.Set qualified as Set
import Haskoin.Indexer.CountedFile (countedReads)
import Haskoin.Indexer.Files.Manifest (fileNameText)
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..))
import Haskoin.Indexer.Wallet.Seen.Coder (Width, defaultWidth, widthBits, widthOfBits, widths)
import Haskoin.Indexer.Wallet.Seen.Snapshot
import Haskoin.Indexer.Wallet.Seen.State (Merging (..), Policy (..), Run (..), RunFile (..), SeenState (..), Tier (..), stateNames)
import Haskoin.Indexer.Wallet.Seen.Writer
import System.Directory (listDirectory, removeFile)
import System.FilePath ((</>))
import Test.Hspec
import Test.Hspec.QuickCheck (modifyMaxSuccess)
import Test.QuickCheck (Gen, chooseInt, forAll, ioProperty, listOf, vectorOf)
import Test.QuickCheck qualified as QC
import Test.QuickCheck.Gen (unGen)
import Test.QuickCheck.Random (mkQCGen)

spec :: Spec
spec = do
  forM_ widths $ \width -> describe ("at " <> show (widthBits width) <> " bits") $ do
    modifyMaxSuccess (const 10) $
      it "sees every key that a fold added after each fold and each step of a merge, and after a restart" $
        QC.property $ forAll ((,) <$> QC.elements [maxBound, 1, 2] <*> foldsOf 8 600) $ \(cadence, folds) -> ioProperty $ withFolderOf [] $ \folder -> do
          writer <- openNew width folder
          added <- newIORef []
          let check w = readIORef added >>= \keys -> seenAll w keys >>= (`shouldBe` True)
          _ <- foldAllWith cadence writer folds ignore (\blocks -> modifyIORef' added (concatMap keysOf blocks <>)) check
          reopened <- reopen width folder
          seenAll reopened (concatMap (concatMap keysOf) folds)
    it "sees every key of the folds committed before a crash at any point, and of all folds once it goes on" $
      crashes testPolicy width maxBound (fixedFolds 8 300)
    it "sees the same after a crash at any point when each fold is followed by one step of a merge at most" $
      -- One run a fold: with two, the merges of one step that they make
      -- take every step, and no merge of several steps starts
      crashes testPolicy {foldKeys = 300} width 1 (fixedFolds 8 300)

  -- A first sync far behind its node folds 432 blocks at a time, then 144
  describe "folds of 900 keys, then of 300, at 64 bits" $
    it "sees every key of the folds committed before a crash at any point, and of all folds once it goes on" $
      crashes testPolicy defaultWidth maxBound (fixedFolds 3 900 <> drop 3 (fixedFolds 8 300))

  describe "writeFold" $ do
    it "adds only the keys of the blocks that it is given" $ withFolderOf [] $ \folder -> do
      writer <- openNew width56 folder
      _ <- foldAll writer [[hex "aaaaaaaaaaaaaaaaaaaaaaaa"]] ignore
      reopened <- reopen width56 folder
      bracket (openSnapshot reopened) closeSnapshot $ \snapshot ->
        isSeen snapshot (keyOf (hex "bbbbbbbbbbbbbbbbbbbbbbbb")) `shouldReturn` Right False
    it "writes a run of tier 0 for each 256 keys of a fold given in pieces of 100" $ withFolderOf [] $ \folder -> do
      writer <- openNew width56 folder
      let keys = randomKeys 83 600
      Right change <- writeFold writer (piecesOf (map BS.concat (chunks 100 keys))) (const (pure ()))
      -- 600 keys, distinct at 56 bits: runs of 256, 256 and 88
      [(run.tier, sum [file.count | file <- run.files]) | run <- change.state.runs] `shouldBe` [(Fresh 0, 256), (Fresh 0, 256), (Fresh 0, 88)]
    it "refuses a piece that is not whole keys, and leaves no file of the runs that it wrote" $ withFolderOf [] $ \folder -> do
      writer <- openNew width56 folder
      -- 300 whole keys make a run of 256 before the piece of 13 bytes
      written <- writeFold writer (piecesOf [BS.concat (randomKeys 84 300), BS.replicate 13 0]) (const (pure ()))
      either id (const "written") written `shouldBe` "the address keys of a fold are not whole keys"
      listDirectory folder `shouldReturn` []
    it "writes no file for a fold of no key" $ withFolderOf [] $ \folder -> do
      writer <- openNew width56 folder
      _ <- foldAll writer [[]] ignore
      listDirectory folder `shouldReturn` ["seen-manifest"]

  describe "openWriter" $ do
    it "deletes the files that the manifest does not name" $ withFolderOf [] $ \folder -> do
      writer <- openNew width56 folder
      _ <- foldAll writer (fixedFolds 1 10) ignore
      BS.writeFile (folder </> "seen-0-99") "left by a write that stopped"
      _ <- reopen width56 folder
      listDirectory folder >>= (`shouldBe` ["seen-0-0", "seen-manifest"]) . sort
    it "refuses a state that names a file that is not there" $ withFolderOf [] $ \folder -> do
      writer <- openNew width56 folder
      _ <- foldAll writer (fixedFolds 1 10) ignore
      removeFile (folder </> "seen-0-0")
      Right state <- readAlone width56 folder
      opened <- openWriter testPolicy folder state
      either (const "refused") (const "opened") opened `shouldBe` ("refused" :: String)
    it "opens a set made at 56 bits at 56 bits when it is given the default width, and sees its keys" $ withFolderOf [] $ \folder -> do
      let folds = fixedFolds 2 10
      writer <- openNew width56 folder
      _ <- foldAll writer folds ignore
      reopened <- reopen defaultWidth folder
      seen <- seenAll reopened (concatMap (concatMap keysOf) folds)
      (widthBits (writerState reopened).width, seen) `shouldBe` (56, True)

    it "merges every fresh run into the base at the next steps of a set opened again under an earlier flush" $ withFolderOf [] $ \folder -> do
      let folds = fixedFolds 12 300
      lazy <- openUnder testPolicy {flushShare = 1} width56 folder >>= \w -> foldAll w folds ignore
      -- The fresh runs hold more than the two blocks of a part, so that a
      -- policy of a large share has a flush due
      sum [file.blocks | run <- (writerState lazy).runs, run.tier /= Base, file <- run.files] > 2 `shouldBe` True
      eager <- openUnder testPolicy {flushShare = 1000} width56 folder >>= \w -> foldAll w [[]] ignore
      [run.tier | run <- (writerState eager).runs] `shouldBe` [Base]
      seenAll eager (concatMap (concatMap keysOf) folds) `shouldReturn` True

  describe "writeStep" $
    it "ends a flush of 4 parts after its 4 steps when a fold and merges of one step come between them" $ withFolderOf [] $ \folder -> do
      -- Folds of 50 keys: each run of tier 0 is one block of 4,103 bytes,
      -- and so is each run of a merge of one step, two blocks into one.
      -- The 7 early folds, with every step, make a base of 2 blocks. Then
      -- 14 folds, each followed by one step: after the 7th of them, runs of
      -- tiers 0, 1 and 2 hold 3 blocks, 12,309 bytes, above a part of
      -- 8,216, and the step starts a flush of the base and them: 5 blocks,
      -- 20,515 bytes, above 2 parts (16,432), within 4 (32,864). Its other
      -- 3 steps come after the 8th, 10th and 14th; the steps after the
      -- 9th and 11th to 13th merge runs of tier 0 or 1 in one step.
      let (early, beside) = splitAt 7 (fixedFolds 21 50)
      writer <- openNew width56 folder >>= \w -> foldAll w early ignore
      nexts <- newIORef []
      let record w = modifyIORef' nexts (fmap (.next) (writerState w).merging :)
      finished <- foldAllWith 1 writer beside ignore (const (pure ())) record
      -- The part that a merge of several steps writes next, after each
      -- change that moves it
      map NE.head . NE.group . reverse <$> readIORef nexts `shouldReturn` [Nothing, Just 1, Just 2, Just 3, Nothing]
      [length run.files | run <- (writerState finished).runs, run.tier == Base] `shouldBe` [4]
      seenAll finished (concatMap (concatMap keysOf) (early <> beside)) `shouldReturn` True

  describe "a snapshot" $
    it "finds every key of its state after the merges delete its files" $ withFolderOf [] $ \folder -> do
      let (early, late) = splitAt 3 (fixedFolds 12 300)
      writer <- openNew width56 folder >>= \w -> foldAll w early ignore
      snapshot <- openSnapshot writer
      _ <- foldAll writer late ignore
      left <- Set.fromList <$> listDirectory folder
      -- The merges deleted files that the snapshot holds
      any (\name -> not (Set.member (fileNameText name) left)) (stateNames (writerState writer)) `shouldBe` True
      seenAmong snapshot (map keyOf (concatMap (concatMap keysOf) early)) `shouldReturn` Right (map keyOf (concatMap (concatMap keysOf) early))
      closeSnapshot snapshot

  describe "linkInto" $ do
    it "keeps every key of the linked state in the new folder once the first one is deleted" $ withFolderOf [] $ \first -> withFolderOf [] $ \second -> do
      let (early, late) = splitAt 4 (fixedFolds 12 300)
      (a, b) <- linkedPair first second early
      _ <- foldAll a late ignore
      listDirectory first >>= mapM_ (removeFile . (first </>))
      b' <- foldAll b late ignore
      seenAll b' (concatMap (concatMap keysOf) (early <> late)) `shouldReturn` True
    it "gives the new files of the new folder names that the first folder never gives" $ withFolderOf [] $ \first -> withFolderOf [] $ \second -> do
      (a, b) <- linkedPair first second (fixedFolds 4 300)
      a' <- foldAll a (fixedFolds 1 30) ignore
      b' <- foldAll b (fixedFolds 1 30) ignore
      let fresh state other = Set.difference (Set.fromList (stateNames state)) (Set.fromList (stateNames other))
      Set.disjoint (fresh (writerState a') (writerState b')) (fresh (writerState b') (writerState a')) `shouldBe` True

  describe "isSeen" $ do
    it "reads at most one block of 4,096 bytes of each file" $ withFolderOf [] $ \folder -> do
      writer <- openNew width56 folder >>= \w -> foldAll w (fixedFolds 12 300) ignore
      let added = concatMap (concatMap keysOf) (fixedFolds 12 300)
      forM_ (take 50 added <> randomKeys 77 50) $ \key -> do
        (snapshot, readsSoFar) <- countedSnapshot writer
        _ <- isSeen snapshot (keyOf key)
        perFile <- readsSoFar
        closeSnapshot snapshot
        all (\asked -> length asked <= 1 && all (\(offset, count) -> count == 4096 && offset `mod` 4096 == 0) asked) perFile `shouldBe` True
    it "sees a key not added that shares its fingerprint with one added" $ withFolderOf [] $ \folder -> do
      writer <- openNew width56 folder >>= \w -> foldAll w [[hex "0102030405060708090a0b0c"]] ignore
      bracket (openSnapshot writer) closeSnapshot $ \snapshot ->
        -- The first 7 bytes are those of the key added
        isSeen snapshot (keyOf (hex "01020304050607ffffffffff")) `shouldReturn` Right True

  describe "seenAmong" $ do
    it "reads each block once for a batch of keys" $ withFolderOf [] $ \folder -> do
      writer <- openNew width56 folder >>= \w -> foldAll w (fixedFolds 12 300) ignore
      (snapshot, readsSoFar) <- countedSnapshot writer
      _ <- seenAmong snapshot (map keyOf (randomKeys 78 5000))
      perFile <- readsSoFar
      closeSnapshot snapshot
      all (\asked -> length asked == Set.size (Set.fromList asked)) perFile `shouldBe` True
    it "says seen exactly for the keys whose fingerprint was added" $ withFolderOf [] $ \folder -> do
      -- Keys whose 48-bit fingerprints lie in a space of 2^20, so that
      -- about 1 in 100 of the keys not added shares a fingerprint
      let added = crowdedKeys 79 10000
          probes = crowdedKeys 80 20000
          addedPrints = Set.fromList (map (BS.take 6) added)
      writer <- openNew width48 folder >>= \w -> foldAll w (map (\keys -> [BS.concat keys]) (chunks 1000 added)) ignore
      bracket (openSnapshot writer) closeSnapshot $ \snapshot ->
        seenAmong snapshot (map keyOf probes)
          `shouldReturn` Right (map keyOf (filter (\key -> Set.member (BS.take 6 key) addedPrints) probes))
    it "says the same of keys given packed, one after the other, in their order" $ withFolderOf [] $ \folder -> do
      let added = crowdedKeys 83 10000
          probes = crowdedKeys 84 20000
          addedPrints = Set.fromList (map (BS.take 6) added)
      writer <- openNew width48 folder >>= \w -> foldAll w (map (\keys -> [BS.concat keys]) (chunks 1000 added)) ignore
      bracket (openSnapshot writer) closeSnapshot $ \snapshot ->
        seenAmongBytes snapshot (BS.concat probes)
          `shouldReturn` Right (map keyOf (filter (\key -> Set.member (BS.take 6 key) addedPrints) probes))
    it "refuses packed keys that are not whole keys" $ withFolderOf [] $ \folder -> do
      writer <- openNew width48 folder >>= \w -> foldAll w [[hex "0102030405060708090a0b0c"]] ignore
      bracket (openSnapshot writer) closeSnapshot (`seenAmongBytes` BS.replicate 13 1)
        `shouldReturn` Left "the address keys of a fold are not whole keys"
    it "gives false alarms at the rate that the fingerprints held set, within a quarter" $ withFolderOf [] $ \folder -> do
      -- 10,000 keys added in a space of 2^20 = 1,048,576 fingerprints:
      -- about 9,953 distinct, so a key not added is seen with a chance of
      -- 9,953 / 1,048,576 = 0.949%: 949 of 100,000. The count is binomial,
      -- with a deviation of 30.7: a quarter, 237, is 7.7 deviations, which
      -- a fair draw passes with a chance of 1 in 10^14. The bound is loose
      -- so that it never fails by chance, and tight enough to catch a set
      -- that holds twice the fingerprints, or half of them.
      let added = crowdedKeys 81 10000
          probes = filter (`Set.notMember` Set.fromList added) (crowdedKeys 82 100000)
      writer <- openNew width48 folder >>= \w -> foldAll w (map (\keys -> [BS.concat keys]) (chunks 1000 added)) ignore
      Right seen <- bracket (openSnapshot writer) closeSnapshot (`seenAmong` map keyOf probes)
      length seen `shouldSatisfy` (\n -> n >= 712 && n <= 1186)

-- | Where a test stops: a point of a change, the end of its write
-- before its commit, or a commit.
data Event
  = At !SeenPoint
  | Written
  | CommittedFold
  | CommittedStep
  deriving (Eq, Show)

-- | The stop of a crash that a test plays.
data Stop = Stop
  deriving (Show)

instance Exception Stop

-- | Fingerprints of 48 and 56 bits.
width48, width56 :: Width
width48 = fromJust (widthOfBits 48)
width56 = fromJust (widthOfBits 56)

-- | Runs of two blocks at most in a part, so that a few folds of a few
-- hundred keys make merges of several steps, flushes and tiers, and runs
-- of folds of 256 keys at most, so that a fold of 300 keys writes two,
-- and a crash can stop it between them.
testPolicy :: Policy
testPolicy = Policy {fanIn = 2, flushShare = 4, partBytes = 2 * 4108, foldKeys = 256}

-- | Nothing to tell.
ignore :: Event -> IO ()
ignore _ = pure ()

-- | A writer of an empty seen set in a folder.
openNew :: Width -> FilePath -> IO Writer
openNew = openUnder testPolicy

-- | The writer of the set of a folder, under a policy.
openUnder :: Policy -> Width -> FilePath -> IO Writer
openUnder policy width folder = readAlone width folder >>= either fail pure >>= \state -> openWriter policy folder state >>= either fail pure

-- | The writer of the state that the manifest of a folder holds.
reopen :: Width -> FilePath -> IO Writer
reopen = openNew

-- | Folds blocks of keys, each fold followed by every step of a merge
-- that is due, and commits each change alone.
foldAll :: Writer -> [[ByteString]] -> (Event -> IO ()) -> IO Writer
foldAll writer folds tell = foldAllWith maxBound writer folds tell (const (pure ())) (const (pure ()))

-- | 'foldAll', with at most so many steps of merges after each fold, so
-- that a merge of several steps runs beside the folds and the merges of
-- one step, an action after each fold is committed, given its blocks,
-- and a check after each change.
foldAllWith :: Int -> Writer -> [[ByteString]] -> (Event -> IO ()) -> ([ByteString] -> IO ()) -> (Writer -> IO ()) -> IO Writer
foldAllWith cadence writer folds tell folded check = foldM one writer folds
  where
    one w blocks = do
      change <- writeFold w (piecesOf blocks) (tell . At) >>= either fail pure
      w' <- commit w change CommittedFold
      folded blocks
      check w'
      steps cadence w'
    steps :: Int -> Writer -> IO Writer
    steps 0 w = pure w
    steps left w =
      writeStep w (tell . At) >>= either fail pure >>= \case
        Nothing -> pure w
        Just change -> commit w change CommittedStep >>= \w' -> check w' >> steps (left - 1) w'
    commit w change event = do
      tell Written
      commitAlone (writerFolder w) change.state
      tell event
      applyChange w change (tell . At)

-- | Plays a crash at each point of the folds, each fold followed by so
-- many steps of merges at most, one run for each point: every key
-- of the folds committed before it is seen once the set is opened again,
-- the folder holds only the files that its manifest names, and once the
-- folds go on, every key is seen. The folds must pass through a merge of
-- several steps, whose crashes leave a merge half done.
crashes :: Policy -> Width -> Int -> [[ByteString]] -> IO ()
crashes policy width cadence folds = do
  (total, halfDone) <- withFolderOf [] $ \folder -> do
    count <- newIORef (0 :: Int)
    merging <- newIORef False
    writer <- openUnder policy width folder
    let sawMerge w = when (isJust (writerState w).merging) (writeIORef merging True)
    _ <- foldAllWith cadence writer folds (const (modifyIORef' count (+ 1))) (const (pure ())) sawMerge
    (,) <$> readIORef count <*> readIORef merging
  halfDone `shouldBe` True
  forM_ [1 .. total] $ \stopAt -> withFolderOf [] $ \folder -> do
    count <- newIORef (0 :: Int)
    committed <- newIORef (0 :: Int)
    let tell event = do
          modifyIORef' count (+ 1)
          when (event == CommittedFold) (modifyIORef' committed (+ 1))
          n <- readIORef count
          when (n == stopAt) (throwIO Stop)
    writer <- openUnder policy width folder
    stopped <- try (foldAllWith cadence writer folds tell (const (pure ())) (const (pure ())))
    either (\Stop -> pure ()) (const (expectationFailure ("no stop at point " <> show stopAt))) stopped
    done <- readIORef committed
    reopened <- openUnder policy width folder
    -- Each result is paired with the point, so that a failure names it
    let atPoint = fmap (stopAt,)
    atPoint (seenAll reopened (concatMap (concatMap keysOf) (take done folds))) `shouldReturn` (stopAt, True)
    atPoint (onlyNamed folder (writerState reopened)) `shouldReturn` (stopAt, True)
    finished <- foldAllWith cadence reopened (drop done folds) ignore (const (pure ())) (const (pure ()))
    atPoint (seenAll finished (concatMap (concatMap keysOf) folds)) `shouldReturn` (stopAt, True)
    atPoint (onlyNamed folder (writerState finished)) `shouldReturn` (stopAt, True)

-- | Whether the files of a folder are the manifest and the files that a
-- state names, when the state names any.
onlyNamed :: FilePath -> SeenState -> IO Bool
onlyNamed folder state = do
  names <- Set.fromList <$> listDirectory folder
  let named = Set.fromList (map fileNameText (stateNames state))
  pure (names == named || names == Set.insert "seen-manifest" named)

-- | Whether a snapshot of a writer sees every one of these keys.
seenAll :: Writer -> [ByteString] -> IO Bool
seenAll writer keys = do
  snapshot <- openSnapshot writer
  seen <- seenAmong snapshot (map keyOf keys)
  one <- forM (take 20 keys) (isSeen snapshot . keyOf)
  closeSnapshot snapshot
  pure (seen == Right (map keyOf keys) && all (== Right True) one)

-- | Two writers: one that folded these blocks in a folder, and one of a
-- second folder that its files were linked into.
linkedPair :: FilePath -> FilePath -> [[ByteString]] -> IO (Writer, Writer)
linkedPair first second folds = do
  a <- openNew width56 first >>= \w -> foldAll w folds ignore
  linked <- linkInto a second >>= either fail pure
  commitAlone second linked
  b <- reopen width56 second
  pure (a, b)

-- | A snapshot of a writer whose reads are counted, and the reads of
-- each file so far.
countedSnapshot :: Writer -> IO (Snapshot, IO [[(Int, Int)]])
countedSnapshot writer = do
  plain <- openSnapshot writer
  counted <- forM (snapshotFiles plain) $ \file -> do
    (reading, asked) <- countedReads file.file
    pure (SnapshotFile {part = file.part, table = file.table, file = reading}, asked)
  pure (snapshotOf width56 (map fst counted) (closeSnapshot plain), mapM snd counted)

-- | An address key from its 12 bytes.
keyOf :: ByteString -> AddressKey
keyOf = AddressKey . toShort

-- | The keys of a block: its bytes, 12 for each key.
keysOf :: ByteString -> [ByteString]
keysOf block = [BS.take 12 (BS.drop i block) | i <- [0, 12 .. BS.length block - 12]]

-- | Pieces of a list, so many items each.
chunks :: Int -> [a] -> [[a]]
chunks size items = case splitAt size items of
  (piece, []) -> [piece]
  (piece, rest) -> piece : chunks size rest

-- | Random folds of up to so many folds, of blocks of up to so many keys
-- in all, with keys given twice.
foldsOf :: Int -> Int -> Gen [[ByteString]]
foldsOf most perFold = do
  count <- chooseInt (1, most)
  vectorOf count $ do
    keys <- chooseInt (0, perFold) >>= \n -> vectorOf n key
    twice <- listOf (QC.elements (if null keys then [BS.replicate 12 0] else keys))
    pure (map BS.concat (chunks 50 (keys <> take 10 twice)))
  where
    key = BS.pack <$> vectorOf 12 QC.arbitrary

-- | Folds of so many random keys each, the same at each run.
fixedFolds :: Int -> Int -> [[ByteString]]
fixedFolds count perFold = [map BS.concat (chunks 50 (randomKeys seed perFold)) | seed <- [1 .. count]]

-- | So many random keys of 12 bytes, the same for a seed.
randomKeys :: Int -> Int -> [ByteString]
randomKeys seed count = unGen (vectorOf count (BS.pack <$> vectorOf 12 QC.arbitrary)) (mkQCGen seed) 30

-- | Random keys whose first 6 bytes, the fingerprint at 48 bits, lie
-- in a space of 2^20: their first 28 bits are 0.
crowdedKeys :: Int -> Int -> [ByteString]
crowdedKeys seed count = map crowd (randomKeys seed count)
  where
    crowd bytes = BS.replicate 3 0 <> BS.singleton (BS.index bytes 3 `mod` 16) <> BS.drop 4 bytes
