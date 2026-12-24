{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Haskoin.Indexer.FollowSpec (spec) where

import Control.Concurrent (getNumCapabilities, yield)
import Control.Concurrent.Async (async, cancel, waitCatch)
import Control.Concurrent.MVar (newEmptyMVar, takeMVar, tryPutMVar)
import Control.Exception (throwIO, try)
import Control.Monad (forM_, unless, void, when)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isInfixOf, isPrefixOf, isSuffixOf, sort)
import Data.Map.Strict qualified as Map
import Data.Word (Word32)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Answers (TxList (..), bestBlock, transactions)
import Haskoin.Indexer.Backoff (backstopSeconds)
import Haskoin.Indexer.Build.Runs (Stopped (..), builtIndex)
import Haskoin.Indexer.Files.Manifest (decodeManifest)
import Haskoin.Indexer.Files.Txids (idPrefix)
import Haskoin.Indexer.Follow
import Haskoin.Indexer.Follow.Chain (ChainProblem (..))
import Haskoin.Indexer.Follow.Fold (FoldStep (..), removeUnnamed, undoStoppedFold)
import Haskoin.Indexer.Follow.Join (JoinStep (..))
import Haskoin.Indexer.Follow.Loop (lasting)
import Haskoin.Indexer.Hex (blockHash, txHash)
import Haskoin.Indexer.Layers (Layers (..), settledLayers, tipHoldsTx)
import Haskoin.Indexer.Layers qualified as Layers (confirmed)
import Haskoin.Indexer.Layers.Mempool (hasTx)
import Haskoin.Indexer.MempoolTxs (Pooled (..), doomed, doomedChild, fromChain, mempoolOf, spend)
import Haskoin.Indexer.Node.BlocksFolder (BlocksFolder, openBlocksFolder)
import Haskoin.Indexer.Node.UndoFiles (undoChecksum)
import Haskoin.Indexer.OpenedFiles (filesOpenIn)
import Haskoin.Indexer.RegtestAnswers (differences, everyAnswer)
import Haskoin.Indexer.RegtestData
import Haskoin.Indexer.RegtestIndex (fileDigests, flatFiles, followerSettings, sameBytes, settledAt, soundSums, withIndexCopy)
import Haskoin.Indexer.Settled.Blocks (ChainBlock (..))
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index (Failure (..), IndexFile (..), describeOpenFailure, runLookup, settingsFor, withIndex)
import Haskoin.Indexer.Settled.Txs (idsOf)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Network.Data (Net (..))
import Haskoin.Transaction.Common (TxHash)
import Sediment.Verify (Damaged (..))
import System.Directory (copyFile, listDirectory, renameFile)
import System.FilePath (takeFileName, (</>))
import System.IO (IOMode (ReadWriteMode), SeekMode (AbsoluteSeek), hSeek, withBinaryFile)
import System.Timeout (timeout)
import Test.Hspec

spec :: Spec
spec = aroundAll withBuilds $ do
  describe "a follower that starts on the whole chain" $ do
    it "answers every question as the index that the first build made at the best block" $ \builds -> do
      answers <- onWholeChain builds (\_ follower -> withLayers follower everyAnswer)
      fmap (`differences` builds.answers240) answers `shouldBe` Right []
    it "leaves settled files that answer alone as those of the first build to the height of its last fold" $ \builds -> do
      -- 40 blocks above 200, by batches of 16: a fold of 12 when the
      -- layer holds 22 blocks settles 212 at the second batch and 224 at
      -- the third, and leaves blocks 225 to 240 in the layer
      answers <- onWholeChain builds (\_ follower -> withLayers follower (\layers -> everyAnswer (settledLayers layers.settled)))
      fmap (`differences` builds.answers224) answers `shouldBe` Right []
    it "finds a transaction of a block by its height, in the base file, the recent file and the tip layer" $ \builds -> do
      found <- onWholeChain builds (\_ follower -> withLayers follower (\layers -> mapM (idsAt layers) inEachPart))
      -- Transaction 1 of block 121 is transaction 122 of the chain,
      -- transaction 1 of block 208 is 492, the coinbase of block 230 is 519
      found `shouldBe` Right [Right [122], Right [492], Right [519]]
    it "says that the tip layer holds a transaction of its blocks, and none of the settled files or of no block" $ \builds -> do
      -- Blocks 121 and 208 are settled, block 230 is in the tip layer
      held <- onWholeChain builds (\_ follower -> withLayers follower (\layers -> pure (map (tipHoldsTx layers.tip) (map fst inEachPart <> [txHash "00000000000000000000000000000000000000000000000000000000000000aa"]))))
      held `shouldBe` Right [False, False, True, False]
    it "gives the ids of these transactions by their numbers, from the table of ids and from the tip layer" $ \builds -> do
      found <- onWholeChain builds (\_ follower -> withLayers follower (\layers -> runLookup (idsOf (Layers.confirmed layers) AddressFile [122, 492, 519])))
      found `shouldBe` Right (Right (map fst inEachPart))
    it "gives the ids of numbers on both sides of the last settled block with one call" $ \builds -> do
      -- The folds settle block 224: 513 is its coinbase, the last settled
      -- transaction, and 514 the coinbase of block 225, the first of the
      -- tip layer
      found <- onWholeChain builds (\_ follower -> withLayers follower (\layers -> runLookup ((Layers.confirmed layers).ids [513, 514])))
      found `shouldBe` Right (Right [txHash "b6b5c37921987e9c500b13360247790b2bd56f0779729be401df84390ae989ab", txHash "eb2c1d5791196a4b9e5af82141b3ab5b664644609fe5b87c01036e6854052b58"])
    it "keeps the order of the numbers when they fall from the tip layer to the settled blocks, as a history does" $ \builds -> do
      -- 514 is the coinbase of block 225, in the tip layer, and 513 the
      -- coinbase of block 224, settled
      found <- onWholeChain builds (\_ follower -> withLayers follower (\layers -> runLookup ((Layers.confirmed layers).ids [514, 513])))
      found `shouldBe` Right (Right [txHash "eb2c1d5791196a4b9e5af82141b3ab5b664644609fe5b87c01036e6854052b58", txHash "b6b5c37921987e9c500b13360247790b2bd56f0779729be401df84390ae989ab"])
    it "refuses a number past transaction 529, the coinbase of block 240 in the tip layer, as a defect of the file that names it" $ \builds -> do
      found <- onWholeChain builds (\_ follower -> withLayers follower (\layers -> runLookup (idsOf (Layers.confirmed layers) AddressFile [529, 530])))
      found `shouldSatisfy` \case
        Right (Left (IndexDefect AddressFile _)) -> True
        _ -> False
    it "finds none of these transactions in the block below theirs" $ \builds -> do
      found <- onWholeChain builds (\_ follower -> withLayers follower (\layers -> mapM (idsAt layers) [(txid, height - 1) | (txid, height) <- inEachPart]))
      found `shouldBe` Right [Right [], Right [], Right []]
    it "writes the flat files that the first build writes" $ \builds -> do
      written <- onWholeChain builds (\folder _ -> mapM (BS.readFile . (folder </>)) flatFiles)
      direct <- mapM (BS.readFile . ((builds.at224 </> "index") </>)) flatFiles
      written `shouldBe` Right direct
    it "leaves in the folder of the index the files of its manifest and the folder of the follower only" $ \builds -> do
      names <- onWholeChain builds (\folder _ -> sort <$> listDirectory folder)
      names `shouldBe` Right foldedNames
    it "refuses a best block whose chain leaves the settled blocks below the last one" $ \builds -> do
      refused <- onWholeChain builds (\_ follower -> followChain follower (Just (blockHash stale212)))
      -- Stale block 212 extends block 211, and the files settle 224
      refused `shouldBe` Right (Left (ChainRefused (DeepReorganisation (blockHash stale212) 211)))
    it "keeps its layers when it refuses a best block" $ \builds -> do
      best <- onWholeChain builds $ \_ follower -> do
        _ <- followChain follower (Just (blockHash stale212))
        withLayers follower bestHash
      best `shouldBe` Right (mainHash builds 240)
    it "takes a best block of its own chain below the last settled block for a node that is behind: the blocks in memory leave, and nothing fails" $ \builds -> do
      behind <- onWholeChain builds (\_ follower -> followChain follower (Just (mainHash builds 211)))
      -- The files settle 224, and block 211 is 13 below it on the same
      -- chain: no block left the chain of the node. Blocks 225 to 240,
      -- which the tip layer holds, are above the node's best block
      behind `shouldBe` Right (Right Followed {disconnected = map (mainHash builds) [240, 239 .. 225], connected = [], folded = []})
    it "answers up to its last settled block while the node is below it" $ \builds -> do
      best <- onWholeChain builds $ \_ follower -> do
        _ <- followChain follower (Just (mainHash builds 211))
        withLayers follower bestHash
      -- Block 224
      best `shouldBe` Right (blockHash "0ca361330e6e4d93a51cb4087098c61e305bfd9470d3f5fa1627d2db816f2a93")
    it "changes nothing while the node connects settled blocks again, and adds the blocks above them as the node names them" $ \builds -> do
      steps <- onWholeChain builds $ \_ follower -> do
        _ <- followChain follower (Just (mainHash builds 211))
        mapM (followChain follower . Just . mainHash builds) [220, 224, 230]
      -- Blocks 220 and 224 are settled; block 230 is 6 above block 224
      steps
        `shouldBe` Right
          [ Right Followed {disconnected = [], connected = [], folded = []},
            Right Followed {disconnected = [], connected = [], folded = []},
            Right Followed {disconnected = [], connected = map (mainHash builds) [225 .. 230], folded = []}
          ]
    it "answers every question as before once the node, which was below the last settled block, names its best block again" $ \builds -> do
      answers <- onWholeChain builds $ \_ follower -> do
        _ <- followChain follower (Just (mainHash builds 211))
        _ <- followChain follower (Just (mainHash builds 240))
        withLayers follower everyAnswer
      fmap (`differences` builds.answers240) answers `shouldBe` Right []
    it "refuses a best block that the node's files do not hold" $ \builds -> do
      refused <- onWholeChain builds (\_ follower -> followChain follower (Just unknownBlock))
      refused `shouldBe` Right (Left (ChainRefused (UnknownBest unknownBlock)))
    it "changes nothing when the node's files hold no new block" $ \builds -> do
      again <- onWholeChain builds (\_ follower -> followChain follower Nothing)
      again `shouldBe` Right (Right Followed {disconnected = [], connected = [], folded = []})

    it "names in the manifest the checksum of each base and recent file and of their tables, as the files are" $ \builds -> do
      sums <- onWholeChain builds (\folder _ -> soundSums folder)
      sums `shouldBe` Right (map (,True) foldedSorted)

  beforeAllWith foldedDigests . describe "the files of a follower that folded to 224, byte for byte" $
    sameBytes folded224Digests

  beforeAllWith reorganised . describe "a follower of a node that reorganises" $ do
    it "starts at the block with the most work that the node connected" $ \run ->
      run.started `shouldBe` staleHash run.builds 207
    it "finds a transaction of a block of its tip layer" $ \run ->
      run.foundBefore `shouldBe` True
    it "drops the blocks that leave the chain and adds those that join it" $ \run ->
      run.toMain `shouldBe` Right Followed {disconnected = map (staleHash run.builds) [207, 206, 205], connected = map (mainHash run.builds) [205 .. 209], folded = []}
    it "no longer finds a transaction of a block that left the chain" $ \run ->
      run.foundAfter `shouldBe` False
    it "adds a rival block that the node connected" $ \run ->
      run.toRival `shouldBe` Right Followed {disconnected = [], connected = [staleHash run.builds 210], folded = []}
    it "refuses a best block whose undo data the node's files do not hold yet" $ \run ->
      run.noUndo `shouldBe` Left (ChainRefused (NoUndoYet (mainHash run.builds 211)))
    it "folds the blocks that are deep enough on its way to the best block" $ \run ->
      -- Without stale block 210, blocks 201 to 209; with 210 to 225, 25
      -- blocks, and a fold of 12 settles 212; with 226 to 240, 28 blocks,
      -- and a fold of 12 settles 224
      run.toEnd `shouldBe` Right Followed {disconnected = [staleHash run.builds 210], connected = map (mainHash run.builds) [210 .. 240], folded = [212, 224]}
    it "ends with the answers of the index that the first build made at the best block" $ \run ->
      differences run.answers run.builds.answers240 `shouldBe` []
    it "is told that blocks leave the chain before it publishes the layers without them, and only then" $ \run ->
      -- Stale blocks 205 to 207 leave for blocks 205 to 209, and stale
      -- block 210 for blocks 210 to 240: each time, the layers still end
      -- at the highest block that leaves. The start, the rival block and
      -- the refused best block make no block leave
      run.toldAt `shouldBe` [Just (staleHash run.builds 207), Just (staleHash run.builds 210)]

  beforeAllWith confirming . describe "a follower whose mempool holds transactions of new blocks" $ do
    it "holds the transactions that it is given" $ \held ->
      held.heldBefore `shouldBe` [True, True, True, True]
    it "takes out of the mempool a transaction that a block confirms" $ \held ->
      -- c10ffbc1... is tx 1 of block 215
      held.heldAfter !! 0 `shouldBe` False
    it "takes out of the mempool a transaction that spends what a block spends, and the one that spends its output" $ \held ->
      -- doomed spends what tx 1 of block 216 spends
      (held.heldAfter !! 1, held.heldAfter !! 2) `shouldBe` (False, False)
    it "keeps a transaction that no new block touches" $ \held ->
      held.heldAfter !! 3 `shouldBe` True

  describe "a block whose undo record the node had half written when the follower first read it" $ do
    it "joins the chain once the node has written the whole record, when the start read the half record" $ \builds -> do
      followed <- withFolderOf regtestFiles $ \nodeCopy -> withIndexCopy builds.at200 $ \indexCopy -> do
        let growTo height = grownTo nodeCopy (hashAt builds.chain height) (hashAt builds.chain height)
        growTo 220
        -- The node is writing the undo record of block 220 in the room
        -- that it reserved: the undo data, the 1 byte at 10730 of
        -- rev00003.dat, is there, and its checksum, the 32 bytes from
        -- 10731 to 10762, still reads as zeros
        zeroBytes (nodeCopy </> "rev00003.dat") 10731 10763
        node <- openBlocksFolder btcRegTest nodeCopy
        withFollower (followerSettings indexCopy) node Nothing $ \follower -> do
          started <- withLayers follower bestHash
          growTo 220
          (started,) <$> followChain follower (Just (mainHash builds 220))
      -- The start ends at block 219, the last whose undo record is whole.
      -- 20 blocks above 200 are fewer than the 22 of a fold
      followed `shouldBe` Right (blockHash "1623186fbd8c4736ce4c0105f30b00307b9f0fff05051ee4ea5608f86e1b6fdb", Right Followed {disconnected = [], connected = [blockHash "1949b9c4275c70b3438255e0b7574d9ad1b83e8d7e08b1cd4414b5cbde0d356a"], folded = []})
    it "joins the chain once the node has written the whole record, when a later call read the half record" $ \builds -> do
      followed <- withFolderOf regtestFiles $ \nodeCopy -> withIndexCopy builds.at200 $ \indexCopy -> do
        let growTo height = grownTo nodeCopy (hashAt builds.chain height) (hashAt builds.chain height)
        growTo 219
        node <- openBlocksFolder btcRegTest nodeCopy
        withFollower (followerSettings indexCopy) node Nothing $ \follower -> do
          growTo 220
          -- The checksum of the undo record of block 220, as above
          zeroBytes (nodeCopy </> "rev00003.dat") 10731 10763
          _ <- followChain follower Nothing
          growTo 220
          followChain follower (Just (mainHash builds 220))
      followed `shouldBe` Right (Right Followed {disconnected = [], connected = [blockHash "1949b9c4275c70b3438255e0b7574d9ad1b83e8d7e08b1cd4414b5cbde0d356a"], folded = []})

  describe "a fold that stops" $ do
    forM_ [minBound .. maxBound] $ \step -> do
      it ("after the step " <> show step <> " leaves an index that the next start brings to the chain") $ \builds -> do
        answers <- onCopy builds $ \indexCopy node -> do
          stopped <- try (withFollower (stopping step (followerSettings indexCopy)) node Nothing (\_ -> pure ()))
          either (\Stopped -> pure ()) (\_ -> expectationFailure "the start ended before its fold stopped") stopped
          withFollower (followerSettings indexCopy) node Nothing (\follower -> withLayers follower everyAnswer)
        fmap (`differences` builds.answers240) answers `shouldBe` Right []
      when (step < Committed) $ do
        it ("after the step " <> show step <> " leaves an index that answers as its manifest says") $ \builds -> do
          answers <- onCopy builds $ \indexCopy node -> do
            _ <- try @Stopped (withFollower (stopping step (followerSettings indexCopy)) node Nothing (\_ -> pure ()))
            withIndex (settingsFor indexCopy) node (everyAnswer . settledLayers) >>= either (fail . describeOpenFailure) pure
          differences answers builds.answers200 `shouldBe` []
        it ("after the step " <> show step <> " leaves flat files that the repair of the stopped fold makes those of the first build at 200") $ \builds -> do
          written <- onCopy builds $ \indexCopy node -> do
            _ <- try @Stopped (withFollower (stopping step (followerSettings indexCopy)) node Nothing (\_ -> pure ()))
            stoppedAt <- either fail pure . decodeManifest =<< BS.readFile (indexCopy </> "manifest")
            either fail pure =<< undoStoppedFold indexCopy stoppedAt
            mapM (BS.readFile . (indexCopy </>)) flatFiles
          direct <- mapM (BS.readFile . ((builds.at200 </> "index") </>)) flatFiles
          written `shouldBe` direct
      it ("after the step " <> show step <> " leaves flat files that the next start makes those of the first build at 224") $ \builds -> do
        written <- onCopy builds $ \indexCopy node -> do
          _ <- try @Stopped (withFollower (stopping step (followerSettings indexCopy)) node Nothing (\_ -> pure ()))
          _ <- withFollower (followerSettings indexCopy) node Nothing (\_ -> pure ())
          mapM (BS.readFile . (indexCopy </>)) flatFiles
        direct <- mapM (BS.readFile . ((builds.at224 </> "index") </>)) flatFiles
        written `shouldBe` direct
    it "closes every file of the index when the start stops at its second fold" $ \builds -> do
      open <- onCopy builds $ \indexCopy node -> do
        journals <- newIORef (0 :: Int)
        let secondStops done = when (done == Journaled) $ do
              count <- atomicModifyIORef' journals (\n -> (n + 1, n + 1))
              when (count == 2) (throwIO Stopped)
        _ <- try @Stopped (withFollower (followerSettings indexCopy) {onFoldStep = secondStops} node Nothing (\_ -> pure ()))
        filesOpenIn indexCopy
      open `shouldBe` []

  it "fails for good, blames neither the index nor the node, and names --check-database, when a start meets one changed bit of txids.keys before any join" $ \builds -> do
    started <- onCopy builds $ \indexCopy node -> do
      changeByte (indexCopy </> "txids.keys") 5
      withFollower (followerSettings indexCopy) node Nothing (\_ -> pure ())
    either describeFollowFailure show started
      `shouldSatisfy` \why -> "The index and the undo data of the node do not agree: " `isPrefixOf` why && "--check-database" `isInfixOf` why
    either lasting (const False) started `shouldBe` True

  it "fails for good, and does not call the sound index damaged, when block 212 has an undo record that fits its parent and its shape and names another block" $ \builds -> do
    started <- withFolderOf regtestFiles $ \nodeCopy -> withIndexCopy builds.at200 $ \indexCopy -> do
      grownTo nodeCopy (hashAt builds.chain 212) (hashAt builds.chain 212)
      Just record <- Map.lookup (hashAt builds.chain 212) <$> loadUndoRecords
      -- Block 212 spends one output, of block 122. Its undo data is one
      -- transaction, one output, then the height: 80 74 is 244, twice
      -- 122, and 80 72 is twice 121. A rival block that spends an output
      -- of block 121 has such a record, and the checksum holds only the
      -- parent, block 211. The record is at byte 10224 (files.json)
      BS.take 4 record `shouldBe` BS.pack [0x01, 0x01, 0x80, 0x74]
      let undo = BS.pack [0x01, 0x01, 0x80, 0x72] <> BS.drop 4 (BS.dropEnd 32 record)
      putBytes nodeCopy "rev00003.dat" 10224 (undo <> undoChecksum (mainHash builds 211) undo)
      node <- openBlocksFolder btcRegTest nodeCopy
      withFollower (followerSettings indexCopy) node Nothing (\_ -> pure ())
    either describeFollowFailure show started
      `shouldSatisfy` \why ->
        "The index and the undo data of the node do not agree: an input of the block at height 212 spends " `isPrefixOf` why
          && "which the undo data places in the block at height 121, where the index has no such transaction. --check-database tells whether a sorted file of the index is damaged." `isSuffixOf` why
    either lasting (const False) started `shouldBe` True

  describe "a fold that finds a damaged recent file" $
    forM_ recent212 $ \name ->
      it ("fails for good on one changed bit of " <> name <> ", names the file, and changes no file of the index") $ \builds -> do
        (reason, earlier, later) <- withFolderOf regtestFiles $ \nodeCopy -> withIndexCopy builds.at200 $ \indexCopy -> do
          let growTo height = grownTo nodeCopy (hashAt builds.chain height) (hashAt builds.chain height)
          -- 25 blocks above 200: the start folds 12 and settles 212, and
          -- the 28 above it at block 240 are due for another fold
          growTo 225
          node <- openBlocksFolder btcRegTest nodeCopy
          run <- withFollower (followerSettings indexCopy) node Nothing $ \follower -> do
            changeByte (indexCopy </> name) 5
            earlier <- settledDigests indexCopy
            growTo 240
            refused <- followChain follower Nothing
            later <- settledDigests indexCopy
            pure (either (reasonOf indexCopy) (const Nothing) refused, earlier, later)
          either (fail . describeFollowFailure) pure run
        (reason, later) `shouldBe` (Just name, earlier)

  beforeAllWith joinedRun . describe "a join of the base and recent files" $ do
    it "joins them when the recent files hold the bytes of the setting, at the height of the last fold" $ \run ->
      run.joining `shouldBe` Right (Joined 224)
    it "writes the file of ids and its table that the first build writes at that height" $ \run ->
      run.ids `shouldBe` run.ids224
    it "writes the address file and its table that the first build writes at that height" $ \run ->
      run.addresses `shouldBe` run.addresses224
    it "leaves the flat files as they were before it" $ \run ->
      run.flatAfter `shouldBe` run.flatBefore
    it "leaves the flat files that the first build writes at that height" $ \run ->
      run.flatAfter `shouldBe` run.flat224
    it "writes the manifest of the first build at that height, with the names of the new base files" $ \run ->
      run.manifest `shouldBe` renamedBases run.manifest224
    it "names in the manifest the checksum of each new base file and of their tables, as the files are" $ \run ->
      run.sums `shouldBe` map (,True) ["txids-base-224", "txids-base-224.keys", "addresses-base-224", "addresses-base-224.keys"]
    it "leaves in the folder of the index the files of its manifest and the folder of the follower only" $ \run ->
      run.names `shouldBe` joinedNames
    it "leaves a follower that answers every question as the index that the first build made at the best block" $ \run ->
      differences run.answers run.builds.answers240 `shouldBe` []
    it "lets a question that took the layers before it answer from the files before" $ \run ->
      differences run.heldAnswers run.builds.answers240 `shouldBe` []
    it "closes the files before once no question uses them" $ \run -> do
      -- The kernels read each file through a descriptor for each core, 8 at
      -- most
      cores <- getNumCapabilities
      let forEachCore = replicate (min 8 cores)
      run.open `shouldBe` concatMap forEachCore ["addresses-base-224", "ids.dat", "spenders.dat", "txids-base-224", "txs.dat", "undo-groups.dat"]
    it "writes the address file of the first build also when it joins it in parts of one block each" $ \run -> do
      written <- onCopy run.builds $ \indexCopy node -> do
        _ <- withFollower ((followerSettings indexCopy) {joinAt = 1, partBytes = 1}) node Nothing joinBeside
        mapM (BS.readFile . (indexCopy </>)) ["addresses-base-224", "addresses-base-224.keys"]
      written `shouldBe` run.addresses224
    describe "byte for byte" $
      mapSubject (.digests) (sameBytes joined224Digests)

  describe "a join that is not made" $ do
    it "is not due while the recent files hold fewer bytes than the setting" $ \builds -> do
      -- The recent files of 224 hold a few kB, below the 2 GiB of the
      -- default
      joining <- onWholeChain builds (\_ follower -> joinBeside follower)
      joining `shouldBe` Right (Right NotDue)
    it "writes nothing when the drive has not the room for the files and the margin" $ \builds -> do
      (joining, names) <- onCopy builds $ \indexCopy node -> do
        let settings = (followerSettings indexCopy) {joinAt = 1, joinMargin = 2 ^ (62 :: Int)}
        joining <- withFollower settings node Nothing joinBeside
        (joining,) . sort <$> listDirectory indexCopy
      (fmap (fmap roomOf) joining, names) `shouldBe` (Right (Right (Just True)), foldedNames)
    it "deletes what it wrote when it fails, and the manifest before stays" $ \builds -> do
      (joining, names) <- onCopy builds $ \indexCopy node -> do
        -- The first address record of the recent file says, once the join
        -- has compared the files with their checksums, that 2,097,151
        -- bytes follow its size, ff ff 7f: more than the file has. The
        -- join writes the file of ids first.
        let damage step = when (step == RoomReserved) $
              withBinaryFile (indexCopy </> "addresses-recent-224") ReadWriteMode $ \handle -> do
                hSeek handle AbsoluteSeek 12
                BS.hPut handle "\xff\xff\x7f"
        joining <- withFollower ((followerSettings indexCopy) {joinAt = 1, onJoinStep = damage}) node Nothing joinBeside
        (joining,) . sort <$> listDirectory indexCopy
      (fmap (either joinRefused (const False)) joining, names) `shouldBe` (Right True, foldedNames)

  -- A join reads the sorted files by the descriptors that the follower
  -- opened, and their tables as the follower loaded them: a file of
  -- records is changed in the open file, a table before the follower
  -- loads it, once another follower has made the folds up to 224
  describe "a join that finds a damaged file" $ do
    forM_ foldedSorted $ \name ->
      it ("fails for good on one changed bit of " <> name <> ", names the file, and changes no file of the index") $ \builds -> do
        let table = ".keys" `isSuffixOf` name
        run <- onCopy builds $ \indexCopy node -> do
          when table $ do
            started <- withFollower (followerSettings indexCopy) node Nothing (\_ -> pure ())
            either (fail . describeFollowFailure) pure started
            changeByte (indexCopy </> name) 5
          withFollower ((followerSettings indexCopy) {joinAt = 1}) node Nothing $ \follower -> do
            unless table (changeByte (indexCopy </> name) 5)
            earlier <- settledDigests indexCopy
            joining <- joinBeside follower
            later <- settledDigests indexCopy
            pure (either (reasonOf indexCopy) (const Nothing) joining, earlier, later)
        (reason, earlier, later) <- either (fail . describeFollowFailure) pure run
        (reason, later) `shouldBe` (Just name, earlier)
    forM_ ["txids", "addresses-recent-224"] $ \name ->
      it ("fails for good when " <> name <> " is changed in the open file, and a sound copy then takes its name") $ \builds -> do
        run <- onCopy builds $ \indexCopy node -> withFollower ((followerSettings indexCopy) {joinAt = 1}) node Nothing $ \follower -> do
          let file = indexCopy </> name
          copyFile file (file <> ".copy")
          changeByte file 5
          renameFile (file <> ".copy") file
          either (reasonOf indexCopy) (const Nothing) <$> joinBeside follower
        run `shouldBe` Right (Just name)

  describe "a join that stops" $ do
    forM_ [minBound .. maxBound] $ \step -> do
      it ("after the step " <> show step <> " leaves an index that answers as the first build at the height of the last fold") $ \builds -> do
        answers <- onCopy builds $ \indexCopy node -> do
          stopJoinAt step indexCopy node
          withIndex (settingsFor indexCopy) node (everyAnswer . settledLayers) >>= either (fail . describeOpenFailure) pure
        differences answers builds.answers224 `shouldBe` []
      it ("after the step " <> show step <> " leaves an index that the next start brings to the chain") $ \builds -> do
        answers <- onCopy builds $ \indexCopy node -> do
          stopJoinAt step indexCopy node
          withFollower (followerSettings indexCopy) node Nothing (\follower -> withLayers follower everyAnswer)
        fmap (`differences` builds.answers240) answers `shouldBe` Right []
      it ("after the step " <> show step <> " leaves, after the next start, the files of its manifest and the folder of the follower only") $ \builds -> do
        names <- onCopy builds $ \indexCopy node -> do
          stopJoinAt step indexCopy node
          _ <- withFollower (followerSettings indexCopy) node Nothing (\_ -> pure ())
          sort <$> listDirectory indexCopy
        names `shouldBe` if step < JoinCommitted then foldedNames else joinedNames

  describe "the deletion of the sorted files that a manifest does not name" $ do
    it "keeps the files of the manifest that it is given and those of the manifest on the drive" $ \builds -> do
      names <- withIndexCopy builds.at224 $ \indexCopy -> do
        given <- either fail pure . decodeManifest =<< BS.readFile (indexCopy </> "manifest")
        -- The manifest on the drive names the base files of a join at
        -- 224, and the given one the base files of the first build
        BS.writeFile (indexCopy </> "manifest") . renamedBases =<< BS.readFile (indexCopy </> "manifest")
        forM_ (map fst sortedLeftovers) $ \name -> BS.writeFile (indexCopy </> name) ""
        removeUnnamed indexCopy given
        sort <$> listDirectory indexCopy
      names `shouldBe` sort (builtNames <> [name | (name, True) <- sortedLeftovers])
    it "deletes nothing when the manifest on the drive cannot be read" $ \builds -> do
      names <- withIndexCopy builds.at224 $ \indexCopy -> do
        given <- either fail pure . decodeManifest =<< BS.readFile (indexCopy </> "manifest")
        BS.writeFile (indexCopy </> "manifest") "not a manifest"
        forM_ (map fst sortedLeftovers) $ \name -> BS.writeFile (indexCopy </> name) ""
        removeUnnamed indexCopy given
        sort <$> listDirectory indexCopy
      names `shouldBe` sort (builtNames <> map fst sortedLeftovers)

  describe "a start that another thread stops, as a signal does" $ do
    it "ends while its fold works, before the fold reaches a point where it waits" $ \builds -> do
      ended <- stoppedStart builds (\ended _ _ -> pure ended)
      ended `shouldBe` Just ()
    it "closes every file of the index" $ \builds -> do
      open <- stoppedStart builds (\_ indexCopy _ -> filesOpenIn indexCopy)
      open `shouldBe` []
    it "leaves an index that the next start brings to the chain" $ \builds -> do
      answers <- stoppedStart builds $ \_ indexCopy node ->
        withFollower (followerSettings indexCopy) node Nothing (\follower -> withLayers follower everyAnswer)
      fmap (`differences` builds.answers240) answers `shouldBe` Right []

-- | What a follower that starts on the whole chain from the index settled
-- at 200, with folds to 224, did when it joined the base and recent
-- files of its index, and what the first build settled at 224 wrote.
data JoinRun = JoinRun
  { builds :: Builds,
    joining :: Either FollowFailure Joining,
    -- | the file of ids and its table, then the same of the first build
    ids :: [BS.ByteString],
    ids224 :: [BS.ByteString],
    -- | the address file and its table, then the same of the first build
    addresses :: [BS.ByteString],
    addresses224 :: [BS.ByteString],
    -- | the flat files before and after the join, and of the first build
    flatBefore :: [BS.ByteString],
    flatAfter :: [BS.ByteString],
    flat224 :: [BS.ByteString],
    -- | the manifest after the join, and the one of the first build
    manifest :: BS.ByteString,
    manifest224 :: BS.ByteString,
    -- | the files that the manifest names with a checksum after the join,
    -- each with whether it is the one of the file
    sums :: [(FilePath, Bool)],
    -- | the files of the folder after the join
    names :: [FilePath],
    -- | every answer after the join
    answers :: [(String, String)],
    -- | every answer of a question that took the layers before the join
    -- and asked after it
    heldAnswers :: [(String, String)],
    -- | the names of the files of the index that are open after the join
    open :: [FilePath],
    -- | the SHA-256 of each file of the folder after the join
    digests :: [(FilePath, String)]
  }

-- | See t'JoinRun'.
joinedRun :: Builds -> IO JoinRun
joinedRun builds = do
  let built = builds.at224 </> "index"
      readAll folder = mapM (BS.readFile . (folder </>))
  ids224 <- readAll built ["txids", "txids.keys"]
  addresses224 <- readAll built ["addresses", "addresses.keys"]
  flat224 <- readAll built flatFiles
  manifest224 <- BS.readFile (built </> "manifest")
  run <- onCopy builds $ \indexCopy node -> withFollower ((followerSettings indexCopy) {joinAt = 1}) node Nothing $ \follower -> do
    flatBefore <- readAll indexCopy flatFiles
    (joining, heldAnswers) <- withLayers follower $ \earlier -> do
      joining <- joinBeside follower
      (joining,) <$> everyAnswer earlier
    answers <- withLayers follower everyAnswer
    names <- sort <$> listDirectory indexCopy
    ids <- readAll indexCopy ["txids-base-224", "txids-base-224.keys"]
    addresses <- readAll indexCopy ["addresses-base-224", "addresses-base-224.keys"]
    flatAfter <- readAll indexCopy flatFiles
    manifest <- BS.readFile (indexCopy </> "manifest")
    sums <- soundSums indexCopy
    open <- sort . map takeFileName <$> filesOpenIn indexCopy
    digests <- fileDigests indexCopy
    pure JoinRun {builds, joining, ids, ids224, addresses, addresses224, flatBefore, flatAfter, flat224, manifest, manifest224, sums, names, answers, heldAnswers, open, digests}
  either (fail . describeFollowFailure) pure run

-- | The SHA-256 of each file of the folder of a follower that started
-- on the whole chain from the index settled at 200, and folded to 224.
foldedDigests :: Builds -> IO [(FilePath, String)]
foldedDigests builds = either (fail . describeFollowFailure) pure =<< onWholeChain builds (\folder _ -> fileDigests folder)

-- | The SHA-256 of each file of the index of a follower that started on
-- the whole chain from the index settled at 200, and folded to 224, as
-- the indexer of commit e3365d9 wrote them: the base files of the first
-- build at 200, the flat files that the folds appended to, the recent
-- files that they wrote, and the manifest. The same bytes came with 1
-- or 24 processors for the first build, and summaries of 1, 5 or 16
-- blocks, parts of 1 byte or 64 MiB and 1 or 64 walks at once for the
-- follower. 'sameBytes' says when they change. The manifest changed
-- since, when it got the checksums of the sorted files: its digest is the
-- one of the text that a program in Python writes from chain.json, without
-- the code of the indexer. The address files changed, and the manifest
-- with them, when their amounts got the index of each output
-- (2026-12-24).
--
-- The folder @follower@ is not pinned: what the follower remembers holds
-- the stamps of the node's files, which differ with each copy of them.
folded224Digests :: [(FilePath, String)]
folded224Digests =
  [ ("addresses", "8b4ebf714cfc165e996eec6e38364981f6942ae880cfd227dc5e856bb6abce73"),
    ("addresses-recent-224", "e05ecf51c348ba0f681d08d85f22bdcca1dcd8bae5d74fad0b0d4aeeebcb4351"),
    ("addresses-recent-224.keys", "a62c5d681720c301e9f4d685cc74d35ef872c3098282fe8a24271038bcec0478"),
    ("addresses.keys", "c93416df1abbedc251fcd7ed8d3afe577eb66399df48079592c58bdee037804b"),
    ("blocks.dat", "3a1dbab0eb3e789b31ac8aba0a2331bad368dc52a93ea8e8c6b375fc16845fdc"),
    ("ids.dat", "1761cef480257bfd3f896aee3fb0a2013727c019b97445beaf8e5eb8b9644358"),
    ("manifest", "7a504fbf3c8a13fa34b57cd5e6952c76206ded8fc7e0ca3565c81fdfcae53b98"),
    ("spenders.dat", "28a529d728de3c9faf4aecf68bb15f3f4259651894be4299405951062722d2f9"),
    ("txids", "59090bf5b6bc2a3ec7856654e9b4dfa31bdcbd0305647717401e6923464e0d9c"),
    ("txids-recent-224", "b9b5813289fb1ed3e4790b0d469f9d84a506ef38395f171cafd3704704096f21"),
    ("txids-recent-224.keys", "32eab653c3b9d22c9da884555534b50c2ae545dc00b1fd07c9b2684b6940e876"),
    ("txids.keys", "d7785f8b865a005b7669f1bd9d97eb9e19ca0269d4013222fb1ed4a7564dccaa"),
    ("txs.dat", "ba447d7c78e2be9aae9b8f8ab28828b9d328f9dba14f491eba76f23b90b53db5"),
    ("undo-groups.dat", "17463bb692bb15f8055f555abe260703327eff34877b720c1adde1faf4540010")
  ]

-- | The SHA-256 of the files that a join of the index of 'folded224Digests'
-- writes, as the indexer of commit e3365d9 wrote them: the new base
-- files and the manifest. The flat files stay those of the folds. The
-- same bytes came as for 'folded224Digests', and the manifest changed as
-- it did; 'sameBytes' says when they change.
joined224Digests :: [(FilePath, String)]
joined224Digests =
  [ ("addresses-base-224", "b5c1d4af1a4a80a6be8f99375300fed1a5ac46e5841970944701ee22afdb666b"),
    ("addresses-base-224.keys", "0c9ebc4bbaa7f6c71102bbbb155e58abc51116f985a9a1b199c46f43d61ff112"),
    ("manifest", "48d8ce5786730cde2af12644be415584036bbc350662764f2eede4ae1fabb3da"),
    ("txids-base-224", "b0c7ce2554dd6f95dcfd69c1616fdd6a552e6a036f4a9b3ac19fb2f0cc799ce1"),
    ("txids-base-224.keys", "fd103a599de427bd58079ea07a7e8bbf6a5487f9ff460ea81e523814ca12ad92")
  ]

-- | Starts a follower on a copy of the index settled at 200, which folds
-- to 224, and joins its base and recent files, stopped after a step of
-- the join, as a stop of the program would.
stopJoinAt :: JoinStep -> FilePath -> BlocksFolder 'BtcRegTest -> IO ()
stopJoinAt step indexCopy node = do
  let settings = (followerSettings indexCopy) {joinAt = 1, onJoinStep = \done -> when (done == step) (throwIO Stopped)}
  stopped <- try (withFollower settings node Nothing joinBeside)
  either (\Stopped -> pure ()) (\_ -> expectationFailure "the join ended before it stopped") stopped

-- | The files of the index after the folds to 224, before a join, and
-- the folder of what the follower remembers.
foldedNames :: [FilePath]
foldedNames = ["addresses", "addresses-recent-224", "addresses-recent-224.keys", "addresses.keys", "blocks.dat", "follower", "ids.dat", "manifest", "spenders.dat", "txids", "txids-recent-224", "txids-recent-224.keys", "txids.keys", "txs.dat", "undo-groups.dat"]

-- | The sorted files of the index after the folds to 224, in the order of
-- its manifest.
foldedSorted :: [FilePath]
foldedSorted = ["txids", "txids.keys", "txids-recent-224", "txids-recent-224.keys", "addresses", "addresses.keys", "addresses-recent-224", "addresses-recent-224.keys"]

-- | The recent files after the first of these folds, to 212.
recent212 :: [FilePath]
recent212 = ["txids-recent-212", "txids-recent-212.keys", "addresses-recent-212", "addresses-recent-212.keys"]

-- | The SHA-256 of each file of the folder of an index, but for the
-- folder of what the follower remembers.
settledDigests :: FilePath -> IO [(FilePath, String)]
settledDigests folder = filter (not . isPrefixOf "follower/" . fst) <$> fileDigests folder

-- | The file of the index in this folder that a fold or a join found
-- damaged, a failure that lasts.
reasonOf :: FilePath -> FollowFailure -> Maybe FilePath
reasonOf folder = \case
  FileDamaged damaged -> case [name | name <- foldedSorted <> recent212, folder </> name == damaged.file, damaged.wanted /= damaged.found] of
    [name] -> Just name
    _ -> Nothing
  _ -> Nothing

-- | The files of the index of the first build.
builtNames :: [FilePath]
builtNames = ["addresses", "addresses.keys", "blocks.dat", "ids.dat", "manifest", "spenders.dat", "txids", "txids.keys", "txs.dat", "undo-groups.dat"]

-- | Sorted files that a join or a fold could leave, with whether the
-- manifest of a join at 224 names them.
sortedLeftovers :: [(FilePath, Bool)]
sortedLeftovers =
  [ ("txids-base-224", True),
    ("txids-base-224.keys", True),
    ("addresses-base-224", True),
    ("addresses-base-224.keys", True),
    ("txids-base-300", False),
    ("addresses-base-300.keys.new", False),
    ("addresses-recent-212", False),
    ("txids-recent-212.keys", False)
  ]

-- | The files of the index after a join at 224, and the folder of what
-- the follower remembers.
joinedNames :: [FilePath]
joinedNames = ["addresses-base-224", "addresses-base-224.keys", "blocks.dat", "follower", "ids.dat", "manifest", "spenders.dat", "txids-base-224", "txids-base-224.keys", "txs.dat", "undo-groups.dat"]

-- | A manifest of the first build, with the names that a join at 224
-- gives its base files.
renamedBases :: BS.ByteString -> BS.ByteString
renamedBases = BC.unlines . map renamed . BC.lines
  where
    renamed line = case BC.words line of
      "txids-base" : "txids" : "txids.keys" : rest -> BC.unwords ("txids-base" : "txids-base-224" : "txids-base-224.keys" : rest)
      "addresses-base" : "addresses" : "addresses.keys" : rest -> BC.unwords ("addresses-base" : "addresses-base-224" : "addresses-base-224.keys" : rest)
      _ -> line

-- | Whether a join found no room, when it was not made.
roomOf :: Joining -> Maybe Bool
roomOf = \case
  NoRoom _ -> Just True
  _ -> Nothing

-- | Whether a failure is the one of a join.
joinRefused :: FollowFailure -> Bool
joinRefused = \case
  JoinRefused _ -> True
  _ -> False

-- | The first builds that the specs compare a follower with, the
-- answers of each, and the node's description of its blocks.
data Builds = Builds
  { at200 :: FilePath,
    at224 :: FilePath,
    answers200 :: [(String, String)],
    answers224 :: [(String, String)],
    answers240 :: [(String, String)],
    chain :: [NodeBlock],
    stale :: [NodeBlock]
  }

-- | Builds the index of the regtest chain settled at heights 200, 224
-- and 240, and runs an action with them.
withBuilds :: (Builds -> IO a) -> IO a
withBuilds action =
  builtIndex (settledAt 200) blocksFolder $ \at200 _ ->
    builtIndex (settledAt 224) blocksFolder $ \at224 _ ->
      builtIndex (settledAt 240) blocksFolder $ \at240 _ -> do
        node <- openBlocksFolder btcRegTest blocksFolder
        let answersOf out = withIndex (settingsFor (out </> "index")) node (everyAnswer . settledLayers) >>= either (fail . describeOpenFailure) pure
        answers200 <- answersOf at200
        answers224 <- answersOf at224
        answers240 <- answersOf at240
        chain <- loadChain
        stale <- loadStale
        action Builds {at200, at224, answers200, answers224, answers240, chain, stale}

-- | The hash of the block of the main chain at a height.
mainHash :: Builds -> Int -> BlockHash
mainHash builds height = blockHash (hashAt builds.chain height)

-- | The hash of the stale block at a height.
staleHash :: Builds -> Int -> BlockHash
staleHash builds height = blockHash (hashAt builds.stale height)

-- | What a follower did while the node's files grew through the
-- reorganisations of blocks 205 to 211, from an index settled at 200:
-- the files when stale block 207 was the best block, then block 209,
-- stale block 210, block 211 without its undo data, and the whole chain.
data Reorganised = Reorganised
  { builds :: Builds,
    -- | the best block after the start
    started :: BlockHash,
    -- | whether tx 2 of stale block 206, which no block of the main chain
    -- has, is found after the start, and after the reorganisation
    foundBefore :: Bool,
    foundAfter :: Bool,
    -- | what each call of the follower changed
    toMain :: Either FollowFailure Followed,
    toRival :: Either FollowFailure Followed,
    noUndo :: Either FollowFailure Followed,
    toEnd :: Either FollowFailure Followed,
    -- | every answer at the end
    answers :: [(String, String)],
    -- | the best block of the layers each time that the follower said
    -- that blocks leave the chain (@beforeLeave@), in their order;
    -- 'Nothing' when it said so during its start
    toldAt :: [Maybe BlockHash]
  }

-- | Follows a copy of the regtest folder as it grows: see t'Reorganised'.
reorganised :: Builds -> IO Reorganised
reorganised builds =
  withFolderOf regtestFiles $ \nodeCopy -> withIndexCopy builds.at200 $ \indexCopy -> do
    let growTo block undo = grownTo nodeCopy block undo
        staleTx = txHash (head' [tx.txid | block <- builds.stale, block.height == 206, tx <- drop 2 block.transactions])
        head' = \case
          first : _ -> first
          [] -> error "stale block 206 has no tx 2"
        found layers = either (fail . show) (pure . not . null) =<< transactions layers [staleTx]
    growTo (hashAt builds.stale 207) (hashAt builds.stale 207)
    node <- openBlocksFolder btcRegTest nodeCopy
    -- The follower, once its start ended, and the best blocks told
    following <- newIORef Nothing
    told <- newIORef []
    let tell = readIORef following >>= traverse (`withLayers` bestHash) >>= \best -> modifyIORef' told (best :)
    run <- withFollower (followerSettings indexCopy) {beforeLeave = tell} node Nothing $ \follower -> do
      writeIORef following (Just follower)
      started <- withLayers follower bestHash
      foundBefore <- withLayers follower found
      growTo (hashAt builds.chain 209) (hashAt builds.chain 209)
      toMain <- followChain follower Nothing
      foundAfter <- withLayers follower found
      growTo stale210 stale210
      toRival <- followChain follower Nothing
      growTo (hashAt builds.chain 211) (hashAt builds.chain 210)
      noUndo <- followChain follower (Just (mainHash builds 211))
      growTo (hashAt builds.chain 240) (hashAt builds.chain 240)
      toEnd <- followChain follower Nothing
      answers <- withLayers follower everyAnswer
      toldAt <- reverse <$> readIORef told
      pure Reorganised {builds, started, foundBefore, foundAfter, toMain, toRival, noUndo, toEnd, answers, toldAt}
    either (fail . describeFollowFailure) pure run

-- | Whether the mempool of a follower holds tx 1 of block 215,
-- 'doomed', 'doomedChild' and 'spend', in that order, when the node's
-- files end at block 213, and after the follower took blocks 214 to 220.
data Confirming = Confirming {heldBefore :: [Bool], heldAfter :: [Bool]}

-- | See t'Confirming'.
confirming :: Builds -> IO Confirming
confirming builds =
  withFolderOf regtestFiles $ \nodeCopy -> withIndexCopy builds.at200 $ \indexCopy -> do
    let growTo height = grownTo nodeCopy (hashAt builds.chain height) (hashAt builds.chain height)
    confirmed <- fromChain 215 1 1750150400
    let pool = [confirmed, doomed, doomedChild, spend]
        held layers = pure [hasTx layers.mempool one.txid | one <- pool]
    growTo 213
    node <- openBlocksFolder btcRegTest nodeCopy
    run <- withFollower (followerSettings indexCopy) node Nothing $ \follower -> do
      changeMempool follower (const (mempoolOf pool))
      heldBefore <- withLayers follower held
      growTo 220
      _ <- either (fail . describeFollowFailure) pure =<< followChain follower Nothing
      heldAfter <- withLayers follower held
      pure Confirming {heldBefore, heldAfter}
    either (fail . describeFollowFailure) pure run

-- | The settings of a follower whose first fold stops after a step, as a
-- stop of the program would.
stopping :: FoldStep -> FollowSettings -> FollowSettings
stopping step settings = settings {onFoldStep = \done -> when (done == step) (throwIO Stopped)}

-- | Starts a follower on a copy of the index settled at 200, whose first
-- fold works after its journal without a point where a stop could wait,
-- as a fold that writes does; stops the start from another thread, as
-- the program does on a signal; then runs an action with whether the
-- stop ended the start before the backstop, the copy, and the node.
stoppedStart :: Builds -> (Maybe () -> FilePath -> BlocksFolder 'BtcRegTest -> IO a) -> IO a
stoppedStart builds action =
  onCopy builds $ \indexCopy node -> do
    entered <- newEmptyMVar
    released <- newIORef False
    let work = readIORef released >>= \done -> unless done (yield >> work)
        held = (followerSettings indexCopy) {onFoldStep = \step -> when (step == Journaled) (void (tryPutMVar entered ()) >> work)}
    starting <- async (withFollower held node Nothing (\_ -> pure ()))
    takeMVar entered
    ended <- timeout (backstopSeconds * 1000000) (cancel starting)
    -- A start that the stop did not end goes on to its end
    writeIORef released True
    _ <- waitCatch starting
    action ended indexCopy node

-- | Runs an action on a copy of the index settled at 200, with the whole
-- regtest folder.
onCopy :: Builds -> (FilePath -> BlocksFolder 'BtcRegTest -> IO a) -> IO a
onCopy builds action =
  withIndexCopy builds.at200 $ \indexCopy -> do
    node <- openBlocksFolder btcRegTest blocksFolder
    action indexCopy node

-- | Runs an action with the follower of a copy of the index settled at
-- 200, on the whole regtest folder, and the folder of the copy.
onWholeChain :: Builds -> (FilePath -> Follower 'BtcRegTest -> IO a) -> IO (Either FollowFailure a)
onWholeChain builds action = onCopy builds (\indexCopy node -> withFollower (followerSettings indexCopy) node Nothing (action indexCopy))

-- | A transaction and the height of its block in each part of the chain
-- of a follower on the whole chain, after its folds to 224: the base
-- file (to 200), the recent file and the tip layer (225 to 240).
inEachPart :: [(TxHash, BlockHeight)]
inEachPart =
  [ (txHash "97f612f2be1b6a6055a1ecfbbb1faa15258a69eb809a8e5bfff561301cd3dd81", 121),
    (txHash "2fee3cbb91e3b64409956324637cd27816ccc1fa171a5c5db64f551de4943c0c", 208),
    (txHash "6148b313d766fe8d005788a6cfae9ecfcbf1e9bb8a4d97435eb5586e4f030789", 230)
  ]

-- | The numbers of the transactions of the block at a height of the layers
-- whose id starts as the one of a transaction.
idsAt :: Layers n -> (TxHash, BlockHeight) -> IO (Either Failure [Word32])
idsAt layers (txid, height) = runLookup ((Layers.confirmed layers).txidsAt (idPrefix txid) height)

-- | The hash of the best block of the layers.
bestHash :: Layers 'BtcRegTest -> IO BlockHash
bestHash layers = either (fail . show) (pure . (.hash)) =<< bestBlock layers CoinbaseOnly

-- | A hash of no block of the regtest files.
unknownBlock :: BlockHash
unknownBlock = blockHash "00000000000000000000000000000000000000000000000000000000000000aa"
