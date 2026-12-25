{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The blocks of a range read through REST, from a node in the test
-- process that answers as the recorded nodes did ("Haskoin.Indexer.RestNode").
--
-- The reading of each whole regtest chain is compared with the scan of the
-- whole index, from the block and undo files
-- ('Haskoin.Indexer.Scan.Summary.scanSummary'): the same ids, the same key
-- and amount for each output with an address, the same count and sum of
-- all outputs, and the same key and amount for each spent output, in the
-- records of the whole index. The other cases change what the node holds
-- or answers, and check where the reading stops and why. The hashes are
-- those of @chain.json@ and @stale.json@ of @test\/data\/regtest@.
module Haskoin.Indexer.Wallet.Rest.RangeSpec (spec) where

import Control.Concurrent.Async (cancel, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar, tryPutMVar)
import Control.DeepSeq (NFData)
import Control.Exception (bracket, throwIO)
import Control.Monad (replicateM, void, when)
import Data.ByteString qualified as BS
import Data.ByteString.Short (toShort)
import Data.Bytewise (decode, encode)
import Data.Function ((&))
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Set qualified as Set
import Data.Text.Encoding (encodeUtf8)
import Data.Vector qualified as V
import Data.Vector.Storable qualified as VS
import Data.Word (Word16, Word32, Word64)
import Haskoin.Block.Common (BlockHeight, blockHashToHex)
import Haskoin.Indexer.Backoff (backstop, hang, waitUntil)
import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Indexer.Kernel.ScanRecords (addressKinds)
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.Node.Rest.Client (Connection, Failure (..), closeConnection, defaultSettings, newConnection)
import Haskoin.Indexer.RegtestData (Fixture (..), NodeBlock (..), bitcoinRegtest, cashRegtest)
import Haskoin.Indexer.RestNode
import Haskoin.Indexer.Scan.BuildRecord (BlockRecords (..), BlockResult (..), FundingRecord (..), IdPrefix (..), SpendRecord (..), WholeId (..))
import Haskoin.Indexer.Scan.RecordCases (Asked (..), atIndex, loadAskedFrom, recordGroupSize)
import Haskoin.Indexer.Scan.Summary (BlockAt (..), Scanned (..), SpentOutput (..), scanSummary)
import Haskoin.Indexer.Scan.Tokens (marked)
import Haskoin.Indexer.Wallet.Rest.Block
import Haskoin.Indexer.Wallet.Rest.Lent (copied)
import Haskoin.Indexer.Wallet.Rest.Range
import Haskoin.Transaction.Common (OutPoint (..))
import Test.Hspec

spec :: Spec
spec = do
  describe "readRange on a whole chain" $ do
    it "gives every block of the Bitcoin Core regtest chain, with four connections, with the facts that the whole index scans from the block and undo files" $
      sameAsTheWholeIndex bitcoinRegtest 4
    it "gives every block of the Bitcoin Cash Node regtest chain, with one connection, with the facts that the whole index scans from the block and undo files" $
      sameAsTheWholeIndex cashRegtest 1
    it "reads the whole chain on the four connections that it has, and opens no other" $ do
      rest <- loadRestChain bitcoinRegtest
      withServer (pure . nodeAnswer rest (mainView rest)) $ \server -> do
        end <- withConnections server.port 4 $ \connections ->
          readRange connections (addressKinds rest.fixture.network) firstPosition 240 (const ()) (\_ _ () -> pure ())
        opened <- server.connections
        (snd end, opened) `shouldSatisfy` (\(why, count) -> why == AtBest && count <= 4)

  describe "readRange with a function of each block" $
    it "gives the action, with the block of each height, what the function made of that block" $ do
      rest <- loadRestChain bitcoinRegtest
      -- Four connections, so that the readers read ahead of the action
      (given, _) <- readKept (.hash) (\_ made -> made) (\path -> pure (nodeAnswer rest (mainView rest) path)) rest 4 firstPosition maxBound
      -- The hash of each block of the main chain, as chain.json gives it
      given `shouldBe` [(fromIntegral block.height, blockHash block.hash) | block <- rest.chain]

  describe "readRange through one connection" $
    it "gives each block with the bytes that the node sent, though the next block is read before the action looks at it" $ do
      rest <- loadRestChain bitcoinRegtest
      asked <- newIORef Set.empty
      let answers path = atomicModifyIORef' asked (\paths -> (Set.insert path paths, ())) >> pure (nodeAnswer rest (mainView rest) path)
          -- The spent outputs of a block are asked once its bytes are read
          nextRead height = Set.member ("/rest/spenttxouts/" <> encodeUtf8 (blockHashToHex (hashOfHeight rest (height + 1))) <> ".bin") <$> readIORef asked
      given <- withServer answers $ \server ->
        bracket (newConnection defaultSettings "127.0.0.1" server.port) closeConnection $ \connection -> do
          given <- newIORef []
          _ <- readRange [connection] (addressKinds rest.fixture.network) firstPosition 240 (const ()) $ \height lent () -> do
            -- 240 is the best block: there is no next one
            when (height < 240) $ waitUntil "the next block to be read" (nextRead (fromIntegral height))
            block <- copied lent
            modifyIORef' given ((height, block.bytes, block.spentBytes) :)
          reverse <$> readIORef given
      -- Only the heights are compared: the bytes of a failure would be a
      -- message of many megabytes
      let sent = Map.fromList [(fromIntegral block.height, (rest.blocks Map.! blockHash block.hash, rest.spent Map.! blockHash block.hash)) | block <- rest.chain]
          asSent = [height | (height, bytes, spentBytes) <- given, Map.lookup height sent == Just (bytes, spentBytes)]
      asSent `shouldBe` [0 .. 240]

  describe "readRange while the action stands still" $ do
    it "asks the node for the blocks up to twice as many heights ahead as it has connections, and reads those of as many heights as it has connections" $ do
      -- Two connections. While the action has block H, blocks H+1 and H+2 are
      -- read, whose spent outputs are then asked, and H+3 and H+4 are asked
      rest <- loadRestChain bitcoinRegtest
      asked <- newIORef Set.empty
      -- The height that the action has, or will have next
      present <- newIORef 0
      tooFar <- newIORef []
      let blockAt prefix height = prefix <> encodeUtf8 (blockHashToHex (hashOfHeight rest height)) <> ".bin"
          -- The most heights that each request may be ahead of the action
          limits = Map.fromList [(blockAt prefix height, (height, most)) | height <- [0 .. 60], (prefix, most) <- [("/rest/block/", 4), ("/rest/spenttxouts/", 2)]]
          answers path = do
            now <- readIORef present
            when (maybe False (\(height, most) -> height > now + most) (Map.lookup path limits)) $ atomicModifyIORef' tooFar (\paths -> ((now, path) : paths, ()))
            atomicModifyIORef' asked (\paths -> (Set.insert path paths, ()))
            pure (nodeAnswer rest (mainView rest) path)
      (heights, _) <- readingWith answers rest 2 firstPosition 60 $ \height -> do
        let requests = [blockAt "/rest/block/" (min 60 (height + 4)), blockAt "/rest/spenttxouts/" (min 60 (height + 2))]
        waitUntil "the requests ahead of the action" ((\paths -> all (`Set.member` paths) requests) <$> readIORef asked)
        writeIORef present (height + 1)
      far <- readIORef tooFar
      (heights, far) `shouldBe` ([0 .. 60], [])
    it "asks again for the blocks whose answers the node cut, and gives every block in order" $ do
      -- The node cuts the first answer for each block after 100 bytes, as it
      -- does with an answer that nobody read for long
      rest <- loadRestChain bitcoinRegtest
      asked <- newIORef Set.empty
      let answers path = do
            again <- atomicModifyIORef' asked (\paths -> (Set.insert path paths, Set.member path paths))
            let answer = nodeAnswer rest (mainView rest) path
            pure (if "/rest/block/" `BS.isPrefixOf` path && not again then CutAfter 100 answer else answer)
      (heights, end) <- readingWith answers rest 4 firstPosition 240 (const (pure ()))
      (heights, end) `shouldBe` ([0 .. 240], (positionAt 241 "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0", AtBest))
    it "stops, and says that the node cannot be reached, when the node ended before it answered for a block asked ahead" $ do
      -- One connection: while the action has block 48, block 49 is read and
      -- block 50 asked. Then the node ends
      rest <- loadRestChain bitcoinRegtest
      port <- newEmptyMVar
      askedFor50 <- newEmptyMVar
      gone <- newEmptyMVar
      let answers path
            | path == "/rest/block/5570e69f3f7afbee2c83b5f35ed883207fca8b9e8487c10c5f7ded0326b68060.bin" = putMVar askedFor50 () >> takeMVar gone >> pure Silent
            | otherwise = pure (nodeAnswer rest (mainView rest) path)
      withAsync (withServer answers (\server -> putMVar port server.port >> hang)) $ \node -> do
        at <- takeMVar port
        (heights, (position, end)) <- readingFrom at rest 1 (positionAt 48 "711534db73025121e68af6b8ad8bb5c2d0a4d16ef0d84c5aa81133b7ca46a7d6") 240 $ \height ->
          when (height == 48) $ backstop "the end of the node" (takeMVar askedFor50 >> cancel node >> putMVar gone ())
        (heights, position) `shouldBe` ([48, 49], positionAt 50 "6a95494805b6e8a1b3c1d8a9a61a91d0775c9df180e4493f0de59253e99483ee")
        describeEnd position end `shouldBe` "The block at height 50 could not be read. The REST interface of the node cannot be reached: Connection refused."

    it "leaves no connection open whose answer nobody read, when the action fails" $ do
      -- One connection: while the action has block 48, block 50 is asked
      rest <- loadRestChain bitcoinRegtest
      askedFor50 <- newEmptyMVar
      let answers path = do
            when (path == "/rest/block/5570e69f3f7afbee2c83b5f35ed883207fca8b9e8487c10c5f7ded0326b68060.bin") $ putMVar askedFor50 ()
            pure (nodeAnswer rest (mainView rest) path)
      withServer answers $ \server ->
        withConnections server.port 1 $ \connections -> do
          readRange connections (addressKinds rest.fixture.network) (positionAt 48 "711534db73025121e68af6b8ad8bb5c2d0a4d16ef0d84c5aa81133b7ca46a7d6") 240 (const ()) (\_ _ () -> backstop "the request for block 50" (takeMVar askedFor50) >> throwIO (userError "the action failed"))
            `shouldThrow` (== userError "the action failed")
          waitUntil "the server to see the connection closed" ((== 0) <$> server.open)

  describe "readRange while the action reads on the connections of the readers" $
    it "gives every block in order, and the action the blocks that it asks for" $ do
      -- Two connections. The action reads block 10 on each of them for each
      -- block that it gets, as a merge of late keys does. It starts once a
      -- reader has asked ahead: block 52 is above the window of block 48
      rest <- loadRestChain bitcoinRegtest
      askedFor52 <- newEmptyMVar
      let kinds = addressKinds rest.fixture.network
          block52 = "/rest/block/" <> encodeUtf8 (blockHashToHex (hashOfHeight rest 52)) <> ".bin"
          answers path = do
            when (path == block52) $ void (tryPutMVar askedFor52 ())
            pure (nodeAnswer rest (mainView rest) path)
      given <- newIORef []
      aside <- newIORef []
      (_, end) <- withServer answers $ \server -> withConnections server.port 2 $ \connections ->
        readRange connections kinds (positionAt 48 "711534db73025121e68af6b8ad8bb5c2d0a4d16ef0d84c5aa81133b7ca46a7d6") 240 (const ()) $ \height _ () -> do
          when (height == 48) $ backstop "the request for block 52" (takeMVar askedFor52)
          asked <- mapM (\connection -> fmap (.hash) <$> readBlock connection kinds (hashOfHeight rest 10)) connections
          modifyIORef' aside (asked <>)
          modifyIORef' given (height :)
      heights <- reverse <$> readIORef given
      others <- readIORef aside
      -- 193 blocks × 2 connections = 386 reads of block 10
      (heights, end, others) `shouldBe` ([48 .. 240], AtBest, replicate 386 (Right (hashOfHeight rest 10)))

  describe "readRange at the end of the chain" $ do
    it "gives the blocks up to the best block, then stops at the height after it, with the hash of the best block" $ do
      rest <- loadRestChain bitcoinRegtest
      (heights, end) <- readHeights rest (constantly (mainView rest)) 4 (positionAt 239 "6295a55cc615e472ba40ee0d5cbaa122139414873c944e35b4f0059fc6f6c5ed")
      (heights, end) `shouldBe` ([239, 240], (positionAt 241 "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0", AtTip))
    it "says that the chain changed, not that it ended, when the node's chain ends below the position without the block given last" $ do
      -- The node's chain is now 205 to 207 stale, which ends at 207: below
      -- 208, and without block 207 of the main chain
      rest <- loadRestChain bitcoinRegtest
      (heights, end) <- readHeights rest (constantly (staleView rest)) 1 (positionAt 208 "06b8cf5a791e175dcf6be22b644cd90289ccba9cac99a2d1cabbb3e617a33da0")
      (heights, end) `shouldBe` ([], (positionAt 208 "06b8cf5a791e175dcf6be22b644cd90289ccba9cac99a2d1cabbb3e617a33da0", Reorganised))

  describe "describeEnd" $ do
    it "names the block that the node deleted, with the node's words" $
      describeEnd (positionAt 55 "11b93d55521b0feac2d4f16136afa60950d1084fc8d0de5bdc6ada278d3a0b31") (Pruned "751cd90ab02292d293f02aa31c5951690cdada11f21f866e66a79da6ea785b91 not available (pruned data)")
        `shouldBe` "The node deleted the block at height 55: 751cd90ab02292d293f02aa31c5951690cdada11f21f866e66a79da6ea785b91 not available (pruned data)."
    it "names the block that could not be read, and why, with hashes in hex" $
      describeEnd (positionAt 50 "6a95494805b6e8a1b3c1d8a9a61a91d0775c9df180e4493f0de59253e99483ee") (Stopped (Refused (HashDiffers (blockHash "6a95494805b6e8a1b3c1d8a9a61a91d0775c9df180e4493f0de59253e99483ee"))))
        `shouldBe` "The block at height 50 could not be read. The header of the block is the one of block 6a95494805b6e8a1b3c1d8a9a61a91d0775c9df180e4493f0de59253e99483ee, not the one asked."
    it "names in hex the block that left the node's chain" $
      describeEnd (positionAt 239 "6295a55cc615e472ba40ee0d5cbaa122139414873c944e35b4f0059fc6f6c5ed") Reorganised
        `shouldBe` "The node's chain changed: block 6295a55cc615e472ba40ee0d5cbaa122139414873c944e35b4f0059fc6f6c5ed left it, at height 238."

  describe "readRange up to a top" $ do
    it "gives the blocks up to the top, asks no height above it, and stops after it, with the hash of the block at the top" $ do
      rest <- loadRestChain bitcoinRegtest
      asked <- newIORef []
      (given, end) <- readWith (\path -> modifyIORef' asked (path :) >> pure (nodeAnswer rest (mainView rest) path)) rest 4 (positionAt 236 "35ef8cb3dec35a16f262605e8e0cfc41361190e688e92393bfee897a508ebbc7") 238
      above <- filter (`elem` ["/rest/blockhashbyheight/239.bin", "/rest/blockhashbyheight/240.bin"]) <$> readIORef asked
      (map fst given, end, above) `shouldBe` ([236, 237, 238], (positionAt 239 "6295a55cc615e472ba40ee0d5cbaa122139414873c944e35b4f0059fc6f6c5ed", AtBest), [])

  describe "readRange when the chain changes" $ do
    it "stops at the first block that does not follow the block given before it, when the node's chain no longer holds that block" $ do
      -- Block 205 of the main chain is given, then the node changes to the
      -- stale blocks 205 to 207: block 206 stale follows block 205 stale
      rest <- loadRestChain bitcoinRegtest
      view <- newIORef (mainView rest)
      let switch path = when (path == "/rest/spenttxouts/68c4b79e66e7c36f67e0c04c3b820d04819dded6b3a2e963e53d601a2fb9a157.bin") (writeIORef view (staleView rest))
      (heights, end) <- readHeightsWith rest (readIORef view) switch 1 (positionAt 204 "7312878621d9ee0a3dfaa678b82bc4f02d80b0452a571189d4615cd397113d4b")
      (heights, end) `shouldBe` ([204, 205], (positionAt 206 "68c4b79e66e7c36f67e0c04c3b820d04819dded6b3a2e963e53d601a2fb9a157", Reorganised))
    it "gives a block that it asked before the chain changed, then says that the chain changed" $ do
      -- One connection: while the action has block 204, block 206 of the main
      -- chain is asked. Then the node changes to the stale blocks 205 to 207:
      -- block 207 stale does not follow block 206 of the main chain
      rest <- loadRestChain bitcoinRegtest
      view <- newIORef (mainView rest)
      askedFor206 <- newEmptyMVar
      let block206 = "/rest/block/" <> encodeUtf8 (blockHashToHex (hashOfHeight rest 206)) <> ".bin"
          answers path = do
            now <- readIORef view
            when (path == block206) $ void (tryPutMVar askedFor206 ())
            pure (nodeAnswer rest now path)
      (heights, end) <- readingWith answers rest 1 (positionAt 204 "7312878621d9ee0a3dfaa678b82bc4f02d80b0452a571189d4615cd397113d4b") maxBound $ \height ->
        when (height == 204) $ backstop "the request for block 206" (takeMVar askedFor206) >> writeIORef view (staleView rest)
      (heights, end) `shouldBe` ([204, 205, 206], (positionAt 207 "1ce3f24ce4a3c68451f315a8ca12ad1767ead0c9463f5229807956a6f9257372", Reorganised))
    it "refuses a block that does not follow the block given before it, when the node's chain still holds that block, and names the block that it follows" $ do
      -- At height 206 the node gives block 206 stale, which follows block
      -- 205 stale, while its chain holds block 205 of the main chain
      rest <- loadRestChain bitcoinRegtest
      let main = mainView rest
          mixed = main {heights = main.heights V.// [(206, blockHash "650bb2c1ca1c347387a2053edea94289026486b653906ec45d617e06ec087fd7")]}
      (heights, end) <- readHeights rest (constantly mixed) 1 (positionAt 205 "603efc39fa4aa40feaaf9552b1fced916c34fc11d9804c21bde3ed8b67756686")
      (heights, end) `shouldBe` ([205], (positionAt 206 "68c4b79e66e7c36f67e0c04c3b820d04819dded6b3a2e963e53d601a2fb9a157", PreviousDiffers (blockHash "214e9412afedca487ca33b656ca49fe4f875d6198a95318674c75ccbfbae2df3")))

  describe "readRange when the node drops a height and covers it again between two requests" $ do
    it "says that the chain changed, when the height comes back on another branch" $ do
      -- The node has blocks 0 to 204 when the reader asks for the hash at
      -- 206, then the stale blocks 205 to 207: block 205 of the main
      -- chain, given last, left it
      rest <- loadRestChain bitcoinRegtest
      view <- newIORef ((mainView rest) {heights = V.take 205 (mainView rest).heights})
      let regrow path = when (path == "/rest/blockhashbyheight/206.bin") (writeIORef view (staleView rest))
      (heights, end) <- readHeightsWith rest (readIORef view) regrow 1 (positionAt 206 "68c4b79e66e7c36f67e0c04c3b820d04819dded6b3a2e963e53d601a2fb9a157")
      (heights, end) `shouldBe` ([], (positionAt 206 "68c4b79e66e7c36f67e0c04c3b820d04819dded6b3a2e963e53d601a2fb9a157", Reorganised))
    it "reads on to the best block, when the height comes back on the block given last" $ do
      -- The node has blocks 0 to 205 when the reader asks for the hash at
      -- 206, then the whole main chain again, whose best block is 240
      rest <- loadRestChain bitcoinRegtest
      view <- newIORef ((mainView rest) {heights = V.take 206 (mainView rest).heights})
      let regrow path = when (path == "/rest/blockhashbyheight/206.bin") (writeIORef view (mainView rest))
      (heights, end) <- readHeightsWith rest (readIORef view) regrow 1 (positionAt 206 "68c4b79e66e7c36f67e0c04c3b820d04819dded6b3a2e963e53d601a2fb9a157")
      (heights, end) `shouldBe` ([206 .. 240], (positionAt 241 "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0", AtTip))

  describe "readRange when the node has no answer" $ do
    it "stops at a block that the node deleted below the height of its pruning, with the words of the node" $ do
      -- After the spent outputs of block 54, the node deletes its blocks
      -- below 60
      rest <- loadRestChain bitcoinRegtest
      view <- newIORef (mainView rest)
      let prune path = when (path == "/rest/spenttxouts/11b93d55521b0feac2d4f16136afa60950d1084fc8d0de5bdc6ada278d3a0b31.bin") (writeIORef view ((mainView rest) {prunedBelow = Just 60}))
      (heights, end) <- readHeightsWith rest (readIORef view) prune 1 (positionAt 50 "6a95494805b6e8a1b3c1d8a9a61a91d0775c9df180e4493f0de59253e99483ee")
      (heights, end) `shouldBe` ([50 .. 54], (positionAt 55 "11b93d55521b0feac2d4f16136afa60950d1084fc8d0de5bdc6ada278d3a0b31", Pruned "751cd90ab02292d293f02aa31c5951690cdada11f21f866e66a79da6ea785b91 not available (pruned data)"))
    it "stops at a block of the chain whose spent outputs the node does not have, though it did not prune it, with the words of the node" $ do
      rest <- loadRestChain bitcoinRegtest
      let without100 = withoutSpent (blockHash "1d7a94a23b9c0f838c110be3a8bf2157f7bba3e29bc9c4c332257143939b53ef") rest
      (heights, end) <- readHeights without100 (constantly (mainView rest)) 4 (positionAt 98 "06338d678ae3108ac839ad1b06b9121494ef5e1a11df1d0e36d5a1b5d4cdc9c7")
      (heights, end) `shouldBe` ([98, 99], (positionAt 100 "74365b254b8a1b5e79ea378701571add82faf6540f9defb319c1e1b71e052d42", Missing "1d7a94a23b9c0f838c110be3a8bf2157f7bba3e29bc9c4c332257143939b53ef undo not available"))

  describe "readRange when a connection ends" $ do
    it "stops at a block whose answer the node cut short, with the bytes that came and the size" $ do
      -- Block 50 has 260 bytes: the node sends 100
      rest <- loadRestChain bitcoinRegtest
      let cut path answer = if path == "/rest/block/5570e69f3f7afbee2c83b5f35ed883207fca8b9e8487c10c5f7ded0326b68060.bin" then CutAfter 100 answer else answer
      (heights, end) <- readHeightsAnswering rest (constantly (mainView rest)) cut 4 (positionAt 48 "711534db73025121e68af6b8ad8bb5c2d0a4d16ef0d84c5aa81133b7ca46a7d6")
      (heights, end) `shouldBe` ([48, 49], (positionAt 50 "6a95494805b6e8a1b3c1d8a9a61a91d0775c9df180e4493f0de59253e99483ee", Stopped (Failed (Cut 100 260))))
    it "reads to the end of the chain when the node closes each connection after the spent outputs of each block" $ do
      rest <- loadRestChain bitcoinRegtest
      let closing path answer = if "/rest/spenttxouts/" `BS.isPrefixOf` path then ClosingAfter answer else answer
      (heights, end) <- readHeightsAnswering rest (constantly (mainView rest)) closing 4 firstPosition
      (heights, end) `shouldBe` ([0 .. 240], (positionAt 241 "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0", AtTip))

    it "reads to the end of the chain when the node closes each connection after the bytes of each block" $ do
      rest <- loadRestChain bitcoinRegtest
      let closing path answer = if "/rest/block/" `BS.isPrefixOf` path then ClosingAfter answer else answer
      (heights, end) <- readHeightsAnswering rest (constantly (mainView rest)) closing 4 firstPosition
      (heights, end) `shouldBe` ([0 .. 240], (positionAt 241 "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0", AtTip))

  describe "readBlock" $
    it "reads a block on a connection on which the block before was refused" $ do
      -- At the path of block 50, the node sends block 49: the spent
      -- outputs of block 50 are asked, and nobody reads them
      rest <- loadRestChain bitcoinRegtest
      let answers path = pure (if path == "/rest/block/5570e69f3f7afbee2c83b5f35ed883207fca8b9e8487c10c5f7ded0326b68060.bin" then Answer 200 (rest.blocks Map.! hashOfHeight rest 49) else nodeAnswer rest (mainView rest) path)
          block51 = hashOfHeight rest 51
      withServer answers $ \server ->
        bracket (newConnection defaultSettings "127.0.0.1" server.port) closeConnection $ \connection -> do
          let readHash = fmap (fmap (.hash)) . readBlock connection (addressKinds rest.fixture.network)
          readHash (hashOfHeight rest 50) `shouldReturn` Left (Refused (HashDiffers (blockHash "6a95494805b6e8a1b3c1d8a9a61a91d0775c9df180e4493f0de59253e99483ee")))
          readHash block51 `shouldReturn` Right block51

  describe "readRange when an answer is refused" $ do
    it "stops at a block whose bytes the checks refuse, with the refusal" $ do
      -- At the path of block 50, the node sends block 49
      rest <- loadRestChain bitcoinRegtest
      let other path answer = if path == "/rest/block/5570e69f3f7afbee2c83b5f35ed883207fca8b9e8487c10c5f7ded0326b68060.bin" then Answer 200 (rest.blocks Map.! hashOfHeight rest 49) else answer
      (heights, end) <- readHeightsAnswering rest (constantly (mainView rest)) other 4 (positionAt 48 "711534db73025121e68af6b8ad8bb5c2d0a4d16ef0d84c5aa81133b7ca46a7d6")
      (heights, end) `shouldBe` ([48, 49], (positionAt 50 "6a95494805b6e8a1b3c1d8a9a61a91d0775c9df180e4493f0de59253e99483ee", Stopped (Refused (HashDiffers (blockHash "6a95494805b6e8a1b3c1d8a9a61a91d0775c9df180e4493f0de59253e99483ee")))))
    it "stops at a block whose spent outputs are larger than its inputs can spend, before it reads them" $ do
      -- Block 50 is its coinbase alone: 5 × (1 + 1) = 10 bytes at most.
      -- The node sends 11
      rest <- loadRestChain bitcoinRegtest
      let large path answer = if path == "/rest/spenttxouts/5570e69f3f7afbee2c83b5f35ed883207fca8b9e8487c10c5f7ded0326b68060.bin" then Answer 200 (BS.replicate 11 0) else answer
      (heights, end) <- readHeightsAnswering rest (constantly (mainView rest)) large 4 (positionAt 48 "711534db73025121e68af6b8ad8bb5c2d0a4d16ef0d84c5aa81133b7ca46a7d6")
      (heights, end) `shouldBe` ([48, 49], (positionAt 50 "6a95494805b6e8a1b3c1d8a9a61a91d0775c9df180e4493f0de59253e99483ee", Stopped (Failed (TooLarge 11))))
  where
    constantly = pure
    positionAt height hash = Position {height, previous = blockHash hash}

-- | The view of the node whose chain is the main chain up to block 204,
-- then the stale blocks 205 to 207.
staleView :: RestChain n -> View
staleView rest =
  main
    { heights =
        V.take 205 main.heights
          <> V.fromList (map blockHash ["214e9412afedca487ca33b656ca49fe4f875d6198a95318674c75ccbfbae2df3", "650bb2c1ca1c347387a2053edea94289026486b653906ec45d617e06ec087fd7", "2174c3e4fc530aca09585c66d6bcab56a7af9e0203a2811f4f6a1ba72e18b3d7"])
    }
  where
    main = mainView rest

-- | The heights of the blocks that a reading gives, and where and why it
-- stops, from a node of this view that answers as recorded.
readHeights :: RestChain n -> IO View -> Int -> Position -> IO ([BlockHeight], (Position, End))
readHeights rest view = readHeightsWith rest view (const (pure ()))

-- | 'readHeights' with an action that runs after each answer, with its
-- path.
readHeightsWith ::
  RestChain n -> IO View -> (BS.ByteString -> IO ()) -> Int -> Position -> IO ([BlockHeight], (Position, End))
readHeightsWith rest view afterAnswer count start =
  fmap (\(blocks, end) -> (map fst blocks, end)) $
    readWith (\path -> do now <- view; let answer = nodeAnswer rest now path in answer <$ afterAnswer path) rest count start maxBound

-- | 'readHeights' from a node that changes its answer to each path.
readHeightsAnswering ::
  RestChain n ->
  IO View ->
  (BS.ByteString -> Answer -> Answer) ->
  Int ->
  Position ->
  IO ([BlockHeight], (Position, End))
readHeightsAnswering rest view change count start =
  fmap (\(blocks, end) -> (map fst blocks, end)) $
    readWith (\path -> change path . (\now -> nodeAnswer rest now path) <$> view) rest count start maxBound

-- | Reads from a position up to a top height ('maxBound' for none) with
-- so many connections to a server, and keeps the facts of each block that
-- it gives.
readWith ::
  (BS.ByteString -> IO Answer) ->
  RestChain n ->
  Int ->
  Position ->
  BlockHeight ->
  IO ([(BlockHeight, Facts)], (Position, End))
readWith = readKept (const ()) (\block () -> restFacts block)

-- | 'readWith' with a function that the readers apply to each block, and
-- what to keep of each block and of what the function made of it.
readKept ::
  (NFData made) =>
  (CheckedBlock -> made) ->
  (CheckedBlock -> made -> kept) ->
  (BS.ByteString -> IO Answer) ->
  RestChain n ->
  Int ->
  Position ->
  BlockHeight ->
  IO ([(BlockHeight, kept)], (Position, End))
readKept make keep answers rest count start top =
  withServer answers $ \server ->
    withConnections server.port count $ \connections -> do
      given <- newIORef []
      end <- readRange connections (addressKinds rest.fixture.network) start top make $ \height lent made -> do
        block <- copied lent
        modifyIORef' given ((height, keep block made) :)
      (,end) . reverse <$> readIORef given

-- | The heights of the blocks that a reading gives, with an action that runs
-- while it has the block of each height.
readingWith ::
  (BS.ByteString -> IO Answer) -> RestChain n -> Int -> Position -> BlockHeight -> (Int -> IO ()) -> IO ([BlockHeight], (Position, End))
readingWith answers rest count start top action =
  withServer answers $ \server -> readingFrom server.port rest count start top action

-- | 'readingWith' from a server that runs at a port.
readingFrom :: Int -> RestChain n -> Int -> Position -> BlockHeight -> (Int -> IO ()) -> IO ([BlockHeight], (Position, End))
readingFrom port rest count start top action =
  withConnections port count $ \connections -> do
    given <- newIORef []
    end <- readRange connections (addressKinds rest.fixture.network) start top (const ()) $ \height _ () ->
      action (fromIntegral height) >> modifyIORef' given (height :)
    (,end) . reverse <$> readIORef given

withConnections :: Int -> Int -> ([Connection] -> IO a) -> IO a
withConnections port count = bracket (replicateM count (newConnection defaultSettings "127.0.0.1" port)) (mapM_ closeConnection)

-- | Reads the whole chain of a fixture with so many connections, and
-- compares each block with the scan of the whole index.
sameAsTheWholeIndex :: Fixture n -> Int -> Expectation
sameAsTheWholeIndex fixture count = do
  rest <- loadRestChain fixture
  asked <- take (length rest.chain) <$> loadAskedFrom fixture
  (given, _) <- readWith (\path -> pure (nodeAnswer rest (mainView rest) path)) rest count firstPosition maxBound
  given `shouldBe` zip [0 ..] (map (wholeFacts fixture . snd) asked)

-- | What wallet mode needs of a block, in the records of the whole index.
data Facts = Facts
  { -- | the id of each transaction
    ids :: [WholeId],
    -- | each output with an address, with the number of its transaction
    -- in the block and its position among the outputs of the block
    fundings :: [FundingRecord],
    outputCount :: Int,
    amount :: Word64,
    -- | the key and the amount of the output that each input spends
    spent :: [SpentOutput],
    -- | the outpoint of each input, by the first 8 bytes of the id and the
    -- index, with the number of its transaction and its index in it
    outpoints :: [(IdPrefix, Word32, Word32, Word16)]
  }
  deriving (Eq, Show)

-- | The facts of a block as the whole index scans them from the block and
-- undo files, with the transactions numbered from 0.
wholeFacts :: Fixture n -> Asked -> Facts
wholeFacts fixture asked =
  Facts
    { ids = VS.toList scanned.records.wholeIds,
      fundings = VS.toList scanned.records.fundings,
      outputCount = scanned.records.totals.outputCount,
      amount = scanned.records.totals.amount,
      spent = scanned.spent,
      outpoints = [(spend.txid, spend.output, spend.spender, spend.input) | spend <- VS.toList scanned.records.spends]
    }
  where
    scanned = either error id (scanSummary (addressKinds fixture.network) recordGroupSize at asked.blockBytes (fromMaybe "" asked.undoRecord))
    at =
      BlockAt
        { header = either error id (decode (BS.take 80 asked.blockBytes)),
          block = Place 0 0 (BS.length asked.blockBytes),
          undo = (\record -> Place 0 0 (BS.length record - 32)) <$> asked.undoRecord,
          height = asked.blockHeight,
          txCount = asked.expectedTxs,
          firstTx = 0,
          firstOutput = 0,
          work = 0
        }

-- | The facts of a block read through REST, in the records of the whole
-- index: the amount of an output with an address has the index of the
-- output there, and the mark of the tokens when it holds some.
restFacts :: CheckedBlock -> Facts
restFacts block =
  Facts
    { ids = [WholeId (toShort (encode txid)) | txid <- txIds block],
      fundings =
        [ FundingRecord {key, tx = fromIntegral tx, position, amount = marked output.tokens output.value & atIndex index}
        | (position, (tx, index, output)) <- zip [0 ..] [(tx, index, output) | tx <- [0 .. txCount block - 1], (index, output) <- zip [0 ..] (VS.toList (outputsOf block tx))],
          Just key <- [output.key]
        ],
      outputCount = VS.length block.outputs,
      amount = sum [output.value | output <- VS.toList block.outputs],
      spent = [SpentOutput {amount = if isJust input.spent.key then marked input.spent.tokens input.spent.value & atIndex (outpointOf block input).index else input.spent.value, key = input.spent.key} | input <- VS.toList block.inputs],
      outpoints =
        [ (IdPrefix (toShort (BS.take 8 (encode outpoint.hash))), outpoint.index, fromIntegral tx, index)
        | tx <- [1 .. txCount block - 1],
          (index, input) <- zip [0 ..] (VS.toList (inputsOf block tx)),
          let outpoint = outpointOf block input
        ]
    }
