{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Haskoin.Indexer.Follow.LoopSpec (spec) where

import Control.Concurrent (MVar, newEmptyMVar, putMVar, takeMVar, threadDelay)
import Control.Concurrent.Async (Async, cancel, race, wait, withAsync)
import Control.Monad (when)
import Data.Aeson (Value (..), decode)
import Data.Aeson.KeyMap qualified as KeyMap
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Haskoin.Block.Common (BlockHash)
import Haskoin.Indexer.Build.Runs (builtIndex)
import Haskoin.Indexer.Follow
import Haskoin.Indexer.Follow.Chain (ChainProblem (..))
import Haskoin.Indexer.Follow.Fold (FoldStep (..))
import Haskoin.Indexer.Follow.Join (DriveRoom (..), JoinStep (..))
import Haskoin.Indexer.Follow.Loop
import Haskoin.Indexer.Follow.Watch (WatchFailure (..))
import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.Node.BlocksFolder (openBlocksFolder)
import Haskoin.Indexer.RegtestAnswers (differences, everyAnswer)
import Haskoin.Indexer.RegtestData
import Haskoin.Indexer.RegtestIndex (followerSettings, settledAt, withIndexCopy)
import Haskoin.Indexer.Settled.Index (Failure (..), IndexFile (..), OpenFailure (..), describeOpenFailure, settingsFor, withIndex)
import Haskoin.Indexer.Layers (confirmed, settledLayers)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.WebCalls (Reply (..), get, serveFollower)
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Network.Constants (btcRegTest)
import Test.Hspec

spec :: Spec
spec = do
  lastingSpec
  linesSpec
  aroundAll withBuilds $ do
    routesSpec
    loopSpec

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
onFollower :: Builds -> Int -> (FilePath -> FollowSettings) -> ((Int -> IO ()) -> Follower -> IO a) -> IO a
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
    running :: Async FollowFailure
  }

-- | Runs an action with the loop of a follower that waits for its first
-- wake: its pauses after a failure end at once.
withLoop :: Follower -> (Loop -> IO a) -> IO a
withLoop follower action = do
  waiting <- newEmptyMVar
  given <- newEmptyMVar
  logged <- newIORef []
  let timing = Timing {wake = putMVar waiting () >> takeMVar given, pause = pure ()}
      logLine line = atomicModifyIORef' logged (\lines' -> (lines' <> [line], ()))
  withAsync (followLoop logLine timing follower) $ \running -> do
    takeMVar waiting
    action Loop {waiting, given, logged, running}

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

-- | The lines that a loop logged, once it logged so many, within 20 s.
linesLogged :: Loop -> Int -> IO [String]
linesLogged loop count = go (2000 :: Int)
  where
    go tries = do
      logged <- readIORef loop.logged
      if length logged >= count || tries == 0 then pure logged else threadDelay 10000 >> go (tries - 1)

-- | The height of the block of a reply of @\/block\/best@.
bestHeight :: Reply -> Maybe Integer
bestHeight reply = case decode reply.body of
  Just (Object block) | Just (Number height) <- KeyMap.lookup "height" block -> Just (truncate height)
  _ -> Nothing

-- | A hash of no block of the regtest files.
unknownBlock :: BlockHash
unknownBlock = blockHash "00000000000000000000000000000000000000000000000000000000000000aa"
