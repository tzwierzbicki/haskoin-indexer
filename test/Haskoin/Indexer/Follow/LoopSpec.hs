{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Haskoin.Indexer.Follow.LoopSpec (spec) where

import Control.Concurrent (MVar, myThreadId, newEmptyMVar, putMVar, readMVar, takeMVar, tryPutMVar)
import Control.Concurrent.Async (Async, cancel, race, wait, withAsync)
import Control.Monad (void, when)
import Data.Bytewise.Json (Value (..), decode, parseMaybe, toRealFloat, (.:))
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isPrefixOf, isSuffixOf)
import Data.Text (Text)
import Haskoin.Block.Common (BlockHash)
import Haskoin.Indexer.Answers (balances)
import Haskoin.Indexer.Backoff (blockedOnStm, waitFor)
import Haskoin.Indexer.Build.Runs (builtIndex)
import Haskoin.Indexer.Follow
import Haskoin.Indexer.Follow.Chain (ChainProblem (..))
import Haskoin.Indexer.Follow.Fold (FoldStep (..))
import Haskoin.Indexer.Follow.Join (DriveRoom (..), JoinStep (..))
import Haskoin.Indexer.Follow.Loop
import Haskoin.Indexer.Follow.Node (BlocksFrom (..), NodeState (..), Stage (..), newNode, readNodeState, wholeIndex, withNodeTiming)
import Haskoin.Indexer.Follow.Watch (WatchFailure (..))
import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Indexer.Layers (confirmed, settledLayers)
import Haskoin.Indexer.MempoolTxs (Pooled (..), child, mh5c, spend)
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.Node.BlocksFolder (openBlocksFolder)
import Haskoin.Indexer.Programs (eventuallyGives)
import Haskoin.Indexer.RegtestAnswers (differences, everyAnswer)
import Haskoin.Indexer.RegtestData
import Haskoin.Indexer.RegtestIndex (fileDigests, followerSettings, settledAt, withIndexCopy)
import Haskoin.Indexer.RpcNode (Holds (..), RpcNode (..), blockJoined, txCame, withRpcNode)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index
  ( Failure (..),
    IndexFile (..),
    OpenFailure (..),
    describeOpenFailure,
    settingsFor,
    withIndex,
  )
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Indexer.WebCalls (Reply (..), get, serveFollower)
import Haskoin.Network.Constants (btcRegTest)
import Haskoin.Network.Data (Net (..))
import Haskoin.Store.Data (Balance (..))
import Haskoin.Transaction.Common (Satoshi (..))
import Sediment.Checksum (Checksum (..))
import Sediment.Verify (Damaged (..))
import System.FilePath (takeDirectory, takeFileName, (</>))
import Test.Hspec

spec :: Spec
spec = do
  lastingSpec
  linesSpec
  aroundAll withBuilds $ do
    routesSpec
    loopSpec
    heldSpec
    behindSpec

lastingSpec :: Spec
lastingSpec = describe "a failure of the follower" $ do
  it "stops it for a reorganisation deeper than the tip layer" $
    lasting (ChainRefused (DeepReorganisation (blockHash stale212) 211)) `shouldBe` True
  it "stops it when the node's files no longer hold a settled block at its place" $
    lasting (FilesRefused (SettledMoved 100 Place {file = 0, offset = 8, size = 285})) `shouldBe` True
  it "stops it when a file of the node is shorter than a walk read it" $
    lasting (FilesRefused (FileShrank "blk00004.dat")) `shouldBe` True
  it "stops it when the index cannot be opened after a fold" $
    lasting (IndexRefused (NoManifest "no such file")) `shouldBe` True
  it "stops it when a file of the index holds what cannot be right" $
    lasting (BlockRefused (IndexDefect TxsFile "it ends early")) `shouldBe` True
  it "stops it when a block of the node's files is not what the index says" $
    lasting (BlockRefused (NodeDefect Place {file = 0, offset = 8, size = 285} "no undo record of the node's files fits the block")) `shouldBe` True
  it "lets it try again when the node's files do not hold the best block yet" $
    lasting (ChainRefused (UnknownBest (blockHash stale212))) `shouldBe` False
  it "lets it try again when the node's files do not hold an undo record yet" $
    lasting (ChainRefused (NoUndoYet (blockHash stale212))) `shouldBe` False
  it "lets it try again when the system refused a read of the node's files" $
    lasting (FilesRefused (NodeUnreadable "resource exhausted")) `shouldBe` False
  it "lets it try again when the system refused a read of the index" $
    lasting (BlockRefused (Unreadable "resource exhausted")) `shouldBe` False
  it "lets it try again when a fold could not write" $
    lasting (FoldRefused "no space left on device") `shouldBe` False
  it "lets it try again when a join could not write" $
    lasting (JoinRefused "no space left on device") `shouldBe` False
  it "stops it when a file of the index does not have its checksum" $
    lasting (FileDamaged Damaged {file = "txids", wanted = Checksum 1, found = Checksum 2}) `shouldBe` True

  it "says, for a damaged file, to delete all of the index but the folder of the node, whose blocks the new index reads" $
    describeFollowFailure (FileDamaged Damaged {file = "txids", wanted = Checksum 1, found = Checksum 2})
      `shouldSatisfy` isSuffixOf "The index must be built again: stop the indexer, delete everything in its folder except the folder node, and start it again."

linesSpec :: Spec
linesSpec = describe "the log of a call of the follower" $ do
  it "names the blocks that joined the chain, from the best block" $
    followedLines 240 Followed {disconnected = [], connected = hashes 10, folded = []}
      `shouldBe` ["Blocks 231 to 240 joined the chain."]
  it "names one block that joined the chain alone" $
    followedLines 240 Followed {disconnected = [], connected = hashes 1, folded = []}
      `shouldBe` ["Block 240 joined the chain."]
  it "names the blocks that left the chain before those that joined it" $
    -- The new chain leaves the old one at 204: 3 blocks above it left,
    -- and 5 joined, to 209
    followedLines 209 Followed {disconnected = hashes 3, connected = hashes 5, folded = []}
      `shouldBe` ["Blocks 205 to 207 left the chain.", "Blocks 205 to 209 joined the chain."]
  it "names the last settled block of each fold" $
    followedLines 240 Followed {disconnected = [], connected = hashes 28, folded = [212, 224]}
      `shouldBe` ["Blocks 213 to 240 joined the chain.", "The blocks up to 212 are settled in the files of the index.", "The blocks up to 224 are settled in the files of the index."]
  it "says nothing of a call that changed nothing" $
    followedLines 240 Followed {disconnected = [], connected = [], folded = []} `shouldBe` []
  it "says why a failure that may pass stopped a call" $
    retryLine (FoldRefused "no space left on device")
      `shouldBe` "The indexer cannot follow the chain now, and tries again later: The blocks could not be written into the settled files: no space left on device"
  it "says that a join joined the base and recent files, with the height of the last settled block" $
    joiningLines (Joined 224) `shouldBe` ["The base and recent files of the index are joined into new base files, up to block 224."]
  it "says what room a join needs on the drive, and what is free, in GB" $
    -- 70,123,456,789 bytes are 70.1 GB, and 5,000,000,000 are 5.0 GB
    joiningLines (NoRoom DriveRoom {needed = 70123456789, free = 5000000000})
      `shouldBe` ["The base and recent files of the index are not joined: the join needs 70.1 GB on the drive, and 5.0 GB are free. The index goes on with its recent files, and the join is tried again after the next fold."]
  it "says nothing when no join was due" $
    joiningLines NotDue `shouldBe` []
  it "says why a join failed, and that it is tried again after the next fold" $
    joinRetryLine (JoinRefused "no space left on device")
      `shouldBe` "The indexer cannot join its base and recent files now, and tries again after the next fold: no space left on device"
  where
    -- Hashes of blocks, whose count alone matters here
    hashes count = replicate count (blockHash block210)

routesSpec :: SpecWith Builds
routesSpec = describe "the routes of a follower" $ do
  it "answer the balance of an address from the settled files and the tip layer, as the whole chain gives it" $ \builds -> do
    -- The index settles block 200, and the tip layer holds 201 to 240
    body <- onFollower builds 240 defaults $ \_ follower -> do
      app <- serveFollower defaultLimits follower
      (.body) <$> get app "/address/balances?addresses=mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx"
    body `shouldBe` "[{\"address\":\"mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx\",\"confirmed\":5999989223,\"unconfirmed\":0,\"utxo\":4,\"txs\":260,\"received\":8549861723}]"
  it "answer a block that the node's files gained once the loop woke the follower" $ \builds -> do
    best <- onFollower builds 230 defaults $ \grow follower -> do
      app <- serveFollower defaultLimits follower
      withLoop follower $ \loop -> do
        grow 240
        _ <- wakeWith loop Nothing
        bestHeight <$> get app "/block/best?notx=true"
    best `shouldBe` Just 240
  it "answer a block that joined the chain while a fold runs beside the calls" $ \builds -> do
    (entered, released, held) <- firstFoldHeld
    -- The node stored block 214 after 217: its files hold every block
    -- up to 220 once they hold block 220
    best <- onFollower builds 220 held $ \grow follower -> do
      app <- serveFollower defaultLimits follower
      withLoop follower $ \loop -> do
        -- Blocks 221 to 231 make a tip layer of 31 blocks, of which a
        -- fold takes 12, held after its journal
        grow 231
        _ <- wakeWith loop Nothing
        takeMVar entered
        grow 240
        _ <- wakeWith loop Nothing
        during <- bestHeight <$> get app "/block/best?notx=true"
        putMVar released ()
        pure during
    best `shouldBe` Just 240
  it "answer as the whole chain after the blocks that joined it during a fold, and the folds that they made due" $ \builds -> do
    (entered, released, held) <- firstFoldHeld
    (logged, answers) <- onFollower builds 220 held $ \grow follower ->
      withLoop follower $ \loop -> do
        grow 231
        _ <- wakeWith loop Nothing
        takeMVar entered
        grow 240
        _ <- wakeWith loop Nothing
        putMVar released ()
        -- Two lines of blocks, and one of each fold
        logged <- linesLogged loop 4
        (logged,) <$> withLayers follower everyAnswer
    -- The tip layer of 201 to 240 holds 40 blocks: a fold settles 201 to
    -- 212, and a second 213 to 224, which leaves 16, fewer than 10 + 12
    logged
      `shouldBe` [ "Blocks 221 to 231 joined the chain.",
                   "Blocks 232 to 240 joined the chain.",
                   "The blocks up to 212 are settled in the files of the index.",
                   "The blocks up to 224 are settled in the files of the index."
                 ]
    differences answers builds.answers240 `shouldBe` []

loopSpec :: SpecWith Builds
loopSpec = describe "the loop of the follower" $ do
  it "logs the blocks that joined the chain at a wake" $ \builds -> do
    logged <- onFollower builds 230 defaults $ \grow follower ->
      withLoop follower $ \loop -> do
        grow 240
        _ <- wakeWith loop Nothing
        readIORef loop.logged
    logged `shouldBe` ["Blocks 231 to 240 joined the chain."]
  it "ends with a reorganisation deeper than the tip layer" $ \builds -> do
    -- The start folds to 224, and stale block 212 extends block 211
    ended <- onFollower builds 240 followerSettings $ \_ follower ->
      withLoop follower (\loop -> wakeWith loop (Just (blockHash stale212)))
    ended `shouldBe` Left (ChainRefused (DeepReorganisation (blockHash stale212) 211))
  it "logs a failure that a later call may mend, and waits for the next wake" $ \builds -> do
    (ended, logged) <- onFollower builds 240 defaults $ \_ follower ->
      withLoop follower $ \loop -> do
        ended <- wakeWith loop (Just unknownBlock)
        (ended,) <$> readIORef loop.logged
    (ended, logged)
      `shouldBe` ( Right (),
                   ["The indexer cannot follow the chain now, and tries again later: The node's files do not hold the best block 00000000000000000000000000000000000000000000000000000000000000aa yet."]
                 )
  it "joins the base and recent files when it starts with recent files that hold the bytes of the setting, and logs it" $ \builds -> do
    -- The start folds to 224
    logged <- onFollower builds 240 joinEarly $ \_ follower ->
      withLoop follower (\loop -> linesLogged loop 1)
    logged `shouldBe` ["The base and recent files of the index are joined into new base files, up to block 224."]
  it "makes a fold that falls due during a join after the join, and answers the blocks that joined meanwhile" $ \builds -> do
    entered <- newEmptyMVar
    released <- newEmptyMVar
    joins <- newIORef (0 :: Int)
    let held folder =
          (joinEarly folder)
            { onJoinStep = \step -> when (step == RoomReserved) $ do
                count <- atomicModifyIORef' joins (\seen -> (seen + 1, seen))
                when (count == 0) (putMVar entered () >> takeMVar released)
            }
    -- The start folds 201 to 212 and leaves 213 to 231: 19 blocks, fewer
    -- than 10 + 12. The loop then joins at 212, and waits in the join.
    (during, logged, answers) <- onFollower builds 231 held $ \grow follower ->
      withLoop follower $ \loop -> do
        takeMVar entered
        -- 28 blocks: a fold is due
        grow 240
        _ <- wakeWith loop Nothing
        during <- withLayers follower (\layers -> pure (confirmed layers).best)
        putMVar released ()
        logged <- linesLogged loop 4
        (during,logged,) <$> withLayers follower everyAnswer
    (during, logged)
      `shouldBe` ( 240,
                   [ "Blocks 232 to 240 joined the chain.",
                     "The base and recent files of the index are joined into new base files, up to block 212.",
                     "The blocks up to 224 are settled in the files of the index.",
                     "The base and recent files of the index are joined into new base files, up to block 224."
                   ]
                 )
    differences answers builds.answers240 `shouldBe` []
  it "ends with a fold that finds a damaged recent file, and leaves the files of the index as they were" $ \builds -> do
    -- The start folds to 212; the 28 blocks above it at block 240 are due
    -- for a fold
    (ended, earlier, later) <- withFolderOf regtestFiles $ \nodeCopy -> withIndexCopy builds.at200 $ \indexCopy -> do
      let grow to = grownTo nodeCopy (hashAt builds.chain to) (hashAt builds.chain to)
      grow 225
      node <- openBlocksFolder btcRegTest nodeCopy
      run <- withFollower (followerSettings indexCopy) node Nothing $ \follower -> do
        changeByte (indexCopy </> "txids-recent-212") 5
        earlier <- indexDigests indexCopy
        withLoop follower $ \loop -> do
          grow 240
          putMVar loop.given Nothing
          ended <- wait loop.running
          (damagedOf indexCopy ended,earlier,) <$> indexDigests indexCopy
      either (fail . describeFollowFailure) pure run
    (ended, later) `shouldBe` (Just "txids-recent-212", earlier)
  it "ends with a join that finds a damaged base file, and leaves the files of the index as they were" $ \builds -> do
    -- The start folds to 224, and the loop joins first
    (ended, earlier, later) <- withFolderOf regtestFiles $ \nodeCopy -> withIndexCopy builds.at200 $ \indexCopy -> do
      grownTo nodeCopy (hashAt builds.chain 240) (hashAt builds.chain 240)
      node <- openBlocksFolder btcRegTest nodeCopy
      run <- withFollower (joinEarly indexCopy) node Nothing $ \follower -> do
        changeByte (indexCopy </> "txids") 5
        earlier <- indexDigests indexCopy
        ended <- withLoop follower (\loop -> wait loop.running)
        (damagedOf indexCopy ended,earlier,) <$> indexDigests indexCopy
      either (fail . describeFollowFailure) pure run
    (ended, later) `shouldBe` (Just "txids", earlier)
  it "leaves, when it is stopped in a fold, an index that the next start brings to the chain" $ \builds -> do
    entered <- newEmptyMVar
    -- Never filled: the fold waits until the loop is stopped
    released <- newEmptyMVar
    let held settings = (followerSettings settings) {onFoldStep = \step -> when (step == SpentInPlace) (putMVar entered () >> takeMVar released)}
    answers <- withFolderOf regtestFiles $ \nodeCopy -> withIndexCopy builds.at200 $ \indexCopy -> do
      grownTo nodeCopy (hashAt builds.chain 220) (hashAt builds.chain 220)
      node <- openBlocksFolder btcRegTest nodeCopy
      _ <- withFollower (held indexCopy) node Nothing $ \follower ->
        withLoop follower $ \loop -> do
          grownTo nodeCopy (hashAt builds.chain 240) (hashAt builds.chain 240)
          putMVar loop.given Nothing
          -- The fold has written the spenders of older outputs in place:
          -- the program stops the loop there, as on a signal
          takeMVar entered
          cancel loop.running
      withFollower (followerSettings indexCopy) node Nothing (\follower -> withLayers follower everyAnswer)
    fmap (`differences` builds.answers240) answers `shouldBe` Right []

-- The node of these cases is served in the test process
-- ("Haskoin.Indexer.RpcNode"). Its best block is block 205 when the
-- indexer connects, and it then connects block 206, whose transaction 1,
-- 831a3f..., pays the output 1 that 'spend' spends. 'spend' pays
-- 1,499,980,000 to mh5C, which no transaction of the chain pays.
heldSpec :: SpecWith Builds
heldSpec = do
  beforeAllWith (heldRun [spend] (\_ -> pure ())) . describe "a follower of Bitcoin Core that read the node's whole mempool just before the block that a transaction of it spends an output of" $ do
    it "leaves that transaction out, and counts it as held, until it has that block" $ \run ->
      run.heldBefore `shouldBe` 1
    it "has the transaction in its answers once it has followed the block" $ \run ->
      run.balance
        `shouldBe` Right
          [ Balance
              { address = mh5c,
                confirmed = Satoshi 0,
                unconfirmed = Satoshi 1499980000,
                utxo = 1,
                txs = 1,
                received = Satoshi 1499980000
              }
          ]
    it "counts no held transaction then, so that /health no longer says that the mempool is restoring" $ \run ->
      run.heldAfter `shouldBe` 0
    it "says in its log why it reads the whole mempool again" $ \run ->
      run.logged
        `shouldBe` [ "The indexer has the node's mempool: 0 transactions, and 1 that spends outputs that it does not have.",
                     "Block 206 joined the chain.",
                     "The indexer reads the node's whole mempool again: transactions were left out because the indexer did not have outputs that they spend, and a new block came since.",
                     "The indexer has the node's mempool: 1 transaction."
                   ]
  beforeAllWith (heldRun [] (`takes` spend)) . describe "a follower of Bitcoin Core that the node told of a transaction just before the block that it spends an output of" $ do
    it "leaves that transaction out, and counts it as held, until it has that block" $ \run ->
      run.heldBefore `shouldBe` 1
    it "has the transaction in its answers once it has followed the block" $ \run ->
      run.balance
        `shouldBe` Right
          [ Balance
              { address = mh5c,
                confirmed = Satoshi 0,
                unconfirmed = Satoshi 1499980000,
                utxo = 1,
                txs = 1,
                received = Satoshi 1499980000
              }
          ]
    it "counts no held transaction then, so that /health no longer says that the mempool is restoring" $ \run ->
      run.heldAfter `shouldBe` 0
  -- child spends output 0 of spend, which the node does not give
  beforeAllWith (heldRun [child] (\_ -> pure ())) . describe "a follower of Bitcoin Core that holds a transaction whose output no block brings" $ do
    it "still counts it as held after a new block" $ \run ->
      run.heldAfter `shouldBe` 1
    it "reads the node's whole mempool once after the new block, and not again and again" $ \run ->
      -- One list at the connection, and one after block 206
      run.lists `shouldBe` 2

-- | What a follower of the whole index did beside a node of Bitcoin Core
-- that connected block 206 after the indexer had its mempool: see
-- 'heldRun'.
data HeldRun = HeldRun
  { -- | the count of the held transactions before block 206
    heldBefore :: Int,
    -- | the balance of mh5C and the count of the held transactions, once
    -- the indexer had the mempool again after block 206
    balance :: Either Failure [Balance 'BtcRegTest],
    heldAfter :: Int,
    -- | the lines of the log, but the first, which names the port of the
    -- node's notifications
    logged :: [String],
    -- | how many times the node was asked for the list of its mempool
    lists :: Int
  }

-- | Runs the loop of a follower of the whole index beside a node of
-- Bitcoin Core served in the test process, whose best block is block 205
-- and whose mempool holds transactions. Once the indexer has read that
-- mempool, the node does what a case tells it; once the count of the held
-- transactions is 1, the node connects block 206. The run ends when the
-- indexer says that it has the node's mempool a second time and the
-- loop waits for the node's next message: a follower that read without
-- end would read again before it waits.
heldRun :: [Pooled 'BtcRegTest] -> (Beside -> IO ()) -> Builds -> IO HeldRun
heldRun pool tell builds =
  withFolderOf regtestFiles $ \nodeCopy -> withIndexCopy builds.at200 $ \indexCopy -> do
    let grow to = grownTo nodeCopy (hashAt builds.chain to) (hashAt builds.chain to)
    grow 205
    files <- openBlocksFolder btcRegTest nodeCopy
    logged <- newIORef []
    let logLine line = atomicModifyIORef' logged (\lines' -> (lines' <> [line], ()))
    withRpcNode btcRegTest Holds {best = hashAt builds.chain 205, mempool = pool, sequence = 1, loaded = Just True} $ \served -> do
      node <- newNode btcRegTest served.rpc Nothing FromBlockFiles
      let heldNow = (.held) <$> readNodeState node
      ran <- withFollower (defaults indexCopy) files (Just (blockHash (hashAt builds.chain 205))) $ \follower ->
        withNodeTiming logLine node (wholeIndex logLine node follower) $ \timing -> do
          -- The thread of the loop that waits for the node's messages
          waker <- newEmptyMVar
          let noted = timing {wake = (myThreadId >>= void . tryPutMVar waker) >> timing.wake}
          withAsync (followLoop logLine noted follower) $ \_ -> do
            void (eventuallyGives (\state -> state.stage == Following) (readNodeState node))
            tell Beside {served, grow, hashOf = hashAt builds.chain}
            heldBefore <- eventuallyGives (== 1) heldNow
            connects Beside {served, grow, hashOf = hashAt builds.chain} 206
            -- The line of the connection, of the first mempool, of block
            -- 206, of the second read and of the second mempool
            _ <- linesIn logged 5
            -- The loop then waits for the node's next message, in the
            -- memory of the thread; a follower that read without end
            -- would read again first
            void (readMVar waker >>= blockedOnStm)
            balance <- withLayers follower (`balances` [mh5c])
            heldAfter <- heldNow
            lists <- length . filter (== "getrawmempool") <$> served.called
            lines' <- readIORef logged
            pure HeldRun {heldBefore, balance, heldAfter, logged = drop 1 lines', lists}
      either (fail . describeFollowFailure) (either fail pure) ran

-- | A node served in the test process, beside the copy of its block
-- files that a follower reads.
data Beside = Beside
  { served :: RpcNode 'BtcRegTest,
    -- | grows the files to the block of the main chain at a height
    grow :: Int -> IO (),
    -- | the hash of the block of the main chain at a height
    hashOf :: Int -> Text
  }

-- | The node connects the block of the main chain at a height: its files
-- hold the block, its RPC names it, and its channel @sequence@ says it.
connects :: Beside -> Int -> IO ()
connects beside height = do
  beside.grow height
  now <- readIORef beside.served.holds
  writeIORef beside.served.holds Holds {best = beside.hashOf height, mempool = now.mempool, sequence = now.sequence, loaded = now.loaded}
  beside.served.publish "sequence" (blockJoined (beside.hashOf height))

-- | The node takes a transaction into its mempool, and says so on its
-- channel @sequence@.
takes :: Beside -> Pooled 'BtcRegTest -> IO ()
takes beside one = do
  now <- readIORef beside.served.holds
  writeIORef beside.served.holds Holds {best = now.best, mempool = now.mempool <> [one], sequence = now.sequence + 1, loaded = now.loaded}
  beside.served.publish "sequence" (txCame one.txid now.sequence)

behindSpec :: SpecWith Builds
behindSpec = beforeAllWith nodeBehind . describe "the loop of a follower whose node is behind, at a block of the index's chain below the last settled one" $ do
  it "goes on" $ \run ->
    run.ended `shouldBe` Right ()
  it "logs the blocks that left, and those that came back once the node named its best block again" $ \run ->
    run.logged `shouldBe` ["Blocks 225 to 240 left the chain.", "Blocks 225 to 240 joined the chain."]
  it "tells its timing that the node is behind, which can then wait before the next wake, and not again once the node is level" $ \run ->
    -- Once after the wake with block 211, and not after the one with
    -- block 240
    run.told `shouldBe` 1

-- | What the loop of a follower did when its node named block 211 and then
-- block 240: the start folds to 224 and keeps blocks 225 to 240 in memory,
-- and block 211 is 13 below block 224, on the same chain.
data Behind = Behind
  { -- | the failure that ended the loop at the wake with block 211, if it
    -- ended
    ended :: Either FollowFailure (),
    logged :: [String],
    -- | how many times the loop told its timing that the node is behind
    told :: Int
  }

-- | See t'Behind'.
nodeBehind :: Builds -> IO Behind
nodeBehind builds =
  onFollower builds 240 followerSettings $ \_ follower ->
    withLoop follower $ \loop -> do
      ended <- wakeWith loop (Just (blockHash "24d714d4ccd28ece7a9fba86c9b2df709ba827276106eb39937dcda5ea323d3d"))
      _ <- wakeWith loop (Just (blockHash "612cbab6a6daba43b63cd2e85eedb12afb4521941ea8a4131f6308b7136ffeb0"))
      logged <- readIORef loop.logged
      told <- readIORef loop.behinds
      pure Behind {ended, logged, told}

-- | The first builds that the specs compare with: the folder of the
-- index settled at 200, the answers of the index settled at 240, and the
-- node's description of its chain.
data Builds = Builds
  { at200 :: FilePath,
    answers240 :: [(String, String)],
    chain :: [NodeBlock]
  }

-- | Builds the index of the regtest chain settled at 200 and at 240, and
-- runs an action with them.
withBuilds :: (Builds -> IO a) -> IO a
withBuilds action =
  builtIndex (settledAt 200) blocksFolder $ \at200 _ ->
    builtIndex id blocksFolder $ \at240 _ -> do
      node <- openBlocksFolder btcRegTest blocksFolder
      answers240 <- withIndex (settingsFor (at240 <> "/index")) node (everyAnswer . settledLayers) >>= either (fail . describeOpenFailure) pure
      chain <- loadChain
      action Builds {at200, answers240, chain}

-- | Runs an action with the follower of a copy of the index settled at
-- 200, with settings for its folder, on a copy of the node's files that
-- ends with the block of the main chain at a height and its undo record,
-- and what grows that copy to a later height. The follower must start
-- well.
onFollower ::
  Builds ->
  Int ->
  (FilePath -> FollowSettings) ->
  ((Int -> IO ()) -> Follower 'BtcRegTest -> IO a) ->
  IO a
onFollower builds height settingsOf action =
  withFolderOf regtestFiles $ \nodeCopy -> withIndexCopy builds.at200 $ \indexCopy -> do
    let grow to = grownTo nodeCopy (hashAt builds.chain to) (hashAt builds.chain to)
    grow height
    node <- openBlocksFolder btcRegTest nodeCopy
    either (fail . describeFollowFailure) pure =<< withFollower (settingsOf indexCopy) node Nothing (action grow)

-- | The settings of a follower of the index in a folder, as the program
-- has them: a tip layer of 100 blocks and folds of 144, so that the 40
-- blocks above 200 never fold.
defaults :: FilePath -> FollowSettings
defaults = followSettings . settingsFor

-- | The name of the file of the index in this folder that a failure says
-- is damaged.
damagedOf :: FilePath -> FollowFailure -> Maybe FilePath
damagedOf folder = \case
  FileDamaged damaged | takeDirectory damaged.file == folder -> Just (takeFileName damaged.file)
  _ -> Nothing

-- | The SHA-256 of each file of the folder of an index, but for the
-- folder of what the follower remembers.
indexDigests :: FilePath -> IO [(FilePath, String)]
indexDigests folder = filter (not . isPrefixOf "follower/" . fst) <$> fileDigests folder

-- | The settings of 'followerSettings', with a join as soon as the recent
-- files hold a byte.
joinEarly :: FilePath -> FollowSettings
joinEarly folder = (followerSettings folder) {joinAt = 1}

-- | A loop of the follower that a test wakes, and what it logged.
data Loop = Loop
  { -- | full when the loop waits for a wake
    waiting :: MVar (),
    -- | the best block of the next wake
    given :: MVar (Maybe BlockHash),
    logged :: IORef [String],
    -- | how many times the loop said that the node is behind
    behinds :: IORef Int,
    running :: Async FollowFailure
  }

-- | Runs an action with the loop of a follower that waits for its first
-- wake: its pauses after a failure end at once.
withLoop :: Follower 'BtcRegTest -> (Loop -> IO a) -> IO a
withLoop follower action = do
  waiting <- newEmptyMVar
  given <- newEmptyMVar
  logged <- newIORef []
  behinds <- newIORef 0
  let timing = Timing {wake = putMVar waiting () >> takeMVar given, pause = pure (), behind = atomicModifyIORef' behinds (\count -> (count + 1, ()))}
      logLine line = atomicModifyIORef' logged (\lines' -> (lines' <> [line], ()))
  withAsync (followLoop logLine timing follower) $ \running -> do
    takeMVar waiting
    action Loop {waiting, given, logged, behinds, running}

-- | Wakes a loop with a best block, and waits until its call ended: the
-- failure that ended the loop, or the loop that waits for the next wake.
wakeWith :: Loop -> Maybe BlockHash -> IO (Either FollowFailure ())
wakeWith loop named = putMVar loop.given named >> race (wait loop.running) (takeMVar loop.waiting)

-- | Settings of a follower whose first fold waits after its journal until
-- it is released, with the variable that it fills when it waits and the
-- one that releases it.
firstFoldHeld :: IO (MVar (), MVar (), FilePath -> FollowSettings)
firstFoldHeld = do
  entered <- newEmptyMVar
  released <- newEmptyMVar
  folds <- newIORef (0 :: Int)
  let hold = do
        count <- atomicModifyIORef' folds (\seen -> (seen + 1, seen))
        when (count == 0) (putMVar entered () >> takeMVar released)
  pure (entered, released, \settings -> (followerSettings settings) {onFoldStep = \step -> when (step == Journaled) hold})

-- | The lines that a loop logged, once it logged so many.
linesLogged :: Loop -> Int -> IO [String]
linesLogged loop = linesIn loop.logged

-- | The lines of a log, once it has so many.
linesIn :: IORef [String] -> Int -> IO [String]
linesIn log' count = go
  where
    go = waitFor ("the log to have " <> show count <> " lines") ((>= count) . length) (readIORef log')

-- | The height of the block of a reply of @\/block\/best@.
bestHeight :: Reply -> Maybe Integer
bestHeight reply = case decode reply.body of
  Just (Object block) | Just (Number height) <- parseMaybe (.: "height") block -> Just (truncate (toRealFloat height :: Double))
  _ -> Nothing

-- | A hash of no block of the regtest files.
unknownBlock :: BlockHash
unknownBlock = blockHash "00000000000000000000000000000000000000000000000000000000000000aa"
