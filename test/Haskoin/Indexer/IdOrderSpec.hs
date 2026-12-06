{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The indexer on blocks whose transactions are in the order of their
-- ids, as the blocks of Bitcoin Cash are since November 2018: a
-- transaction may spend an output of a transaction that comes after it
-- in its block. The regtest chain of Bitcoin Cash Node has such spends
-- in blocks 117 to 119 (@test\/data\/bch-regtest\/README.md@, "Spends of
-- a later transaction in the same block"): 281 inputs spend an output of
-- a later transaction of their block, 3 in block 117, 1 in block 118 and
-- 277 in block 119.
--
-- The same questions about these blocks are asked of the first build,
-- of a follower whose tip layer holds them, and of a follower that
-- folded them into its settled files. Each answer is compared with the
-- node's description of its chain, @chain.json@. The addresses of
-- outputs with tokens are left out: the scanner gives them no address
-- key yet, so the expectations about addresses look at blocks 117 and
-- 119, which have none. The follower is also compared with the first
-- build, question by question and file by file, as
-- "Haskoin.Indexer.FollowSpec" does on the chain of Bitcoin Core.
module Haskoin.Indexer.IdOrderSpec (spec) where

import Data.ByteString qualified as BS
import Data.List (sortOn)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Word (Word32)
import Haskoin.Address (Address)
import Haskoin.Indexer.Answers (Limits (..), addressTxs, transactions, unspents)
import Haskoin.Indexer.Build.FirstBuild qualified as FirstBuild
import Haskoin.Indexer.Build.Runs (builtIndexAs)
import Haskoin.Indexer.Files.Manifest (Manifest (..))
import Haskoin.Indexer.Follow (FollowSettings (..), Joining (..), describeFollowFailure, joinBeside, withFollower, withLayers)
import Haskoin.Indexer.Hex (txHash)
import Haskoin.Indexer.Layers (Layers (..), settledLayers)
import Haskoin.Indexer.Layers.Tip (tipHeight)
import Haskoin.Indexer.Node.BlocksFolder (openBlocksFolder)
import Haskoin.Indexer.RegtestAddresses (NodeAddress (..), addressAs, addressOfOutput, nodeAddresses, namedAs)
import Haskoin.Indexer.RegtestAnswers (Starts (..), differences, everyAnswerOf)
import Haskoin.Indexer.RegtestData
import Haskoin.Indexer.RegtestIndex (flatFiles, followerSettings, withIndexCopy)
import Haskoin.Indexer.Settled.Index (Index (..), describeOpenFailure, settingsFor, withIndex)
import Haskoin.Store.Data (BlockRef (..), Spender (..), StoreInput (..), StoreOutput (..), Transaction (..), TxRef (..), Unspent (..))
import Haskoin.Transaction.Common (OutPoint (..), TxHash)
import System.FilePath ((</>))
import Test.Hspec

spec :: Spec
spec = aroundAll withBuilds $ do
  describe "the first build" $
    aroundAllWith (\action builds -> action Asked {chain = builds.chain, layers = builds.settled}) laterSpends
  describe "a follower whose tip layer holds blocks 117 to 130" $
    aroundAllWith (onFollower 100) $ do
      aroundWith (\action run -> action run.asked) laterSpends
      it "answers every question as the first build at block 130" $ \run ->
        differences run.answers run.builds.answers130 `shouldBe` []
  describe "a follower that folded blocks 117 to 128" $
    aroundAllWith (onFollower 2) $ do
      aroundWith (\action run -> action run.asked) laterSpends
      it "settles block 128, and keeps blocks 129 and 130 in its tip layer" $ \run ->
        (run.asked.layers.settled.manifest.height, tipHeight run.asked.layers.tip) `shouldBe` (128, 130)
      it "writes the flat files that the first build writes to block 128" $ \run -> do
        direct <- mapM (BS.readFile . ((run.builds.at128 </> "index") </>)) flatFiles
        run.flat `shouldBe` direct
      it "answers every question as the first build at block 130" $ \run ->
        differences run.answers run.builds.answers130 `shouldBe` []
  beforeAllWith joined . describe "a join of the base and recent files after that fold" $ do
    it "joins them at block 128" $ \run ->
      run.joining `shouldBe` Joined 128
    it "writes the file of ids, the address file and their tables that the first build writes to block 128" $ \run -> do
      direct <- mapM (BS.readFile . ((run.builds.at128 </> "index") </>)) ["txids", "txids.keys", "addresses", "addresses.keys"]
      run.bases `shouldBe` direct
    it "answers every question as the first build at block 130" $ \run ->
      differences run.answers run.builds.answers130 `shouldBe` []

-- | The answers about blocks 117 to 119 that the node's description of
-- its chain gives.
laterSpends :: SpecWith Asked
laterSpends = do
  it "gives output 0 of tx 8 of block 117 the spender that comes before it in the block: input 0 of tx 1" $ \asked -> do
    found <- transactions asked.layers [txP1]
    map (map (.spender) . take 1 . (.outputs)) <$> found `shouldBe` Right [[Just Spender {txid = txC1, index = 0}]]
  it "gives input 0 of tx 1 of block 117 the output that it spends, which comes after it in the block: OP_TRUE and 1,000,000,000 satoshis" $ \asked -> do
    found <- transactions asked.layers [txC1]
    -- OP_TRUE is the byte 0x51; 10 coins × 100,000,000 = 1,000,000,000
    map (map spentOutput . (.inputs)) <$> found `shouldBe` Right [[Just ("\x51", 1000000000)]]
  it "gives each output of blocks 117 to 119 the input that spends it, as the inputs of the chain do" $ \asked -> do
    let txs = laterTxs asked.chain
        spenders = Map.fromList [((spent, vout), (txHash tx.txid, index)) | block <- asked.chain, tx <- block.transactions, (index, NodeInput {txid = Just spent, vout = Just vout}) <- zip [0 ..] tx.inputs]
    found <- transactions asked.layers [txHash tx.txid | tx <- txs]
    map (map (fmap (\spender -> (spender.txid, spender.index)) . (.spender)) . (.outputs)) <$> found
      `shouldBe` Right [[Map.lookup (tx.txid, vout) spenders | vout <- [0 .. length tx.outputs - 1]] | tx <- txs]
  it "gives each input of blocks 117 to 119 the amount of the output that it spends, as the undo data of the node does" $ \asked -> do
    let txs = laterTxs asked.chain
    found <- transactions asked.layers [txHash tx.txid | tx <- txs]
    map (map (fmap snd . spentOutput) . (.inputs)) <$> found `shouldBe` Right [[(.amount) <$> input.prevout | input <- tx.inputs] | tx <- txs]
  it "gives each input of blocks 117 to 119 that spends an output with no tokens the address of that output" $ \asked -> do
    let txs = laterTxs asked.chain
        paid = Map.fromList [((tx.txid, vout), cashAddress <$> addressOfOutput output) | block <- asked.chain, tx <- block.transactions, (vout, output) <- zip [0 ..] tx.outputs]
        given found = [[Just address | (StoreInput {address}, NodeInput {prevout = Just NodePrevout {tokenPrefix = Nothing}}) <- zip tx.inputs node.inputs] | (tx, node) <- zip found txs]
    found <- transactions asked.layers [txHash tx.txid | tx <- txs]
    given <$> found `shouldBe` Right [[Map.lookup (spent, vout) paid | NodeInput {txid = Just spent, vout = Just vout, prevout = Just NodePrevout {tokenPrefix = Nothing}} <- tx.inputs] | tx <- txs]
  it "lists, in the history of each address, the transactions of blocks 117 and 119 that pay it or spend from it, newest first" $ \asked -> do
    let addresses = nodeAddresses asked.chain
        ids = Map.fromList (zip [0 ..] [txHash tx.txid | block <- asked.chain, tx <- block.transactions])
        numbers = Set.fromList (numbersAt [117, 119] asked.chain)
    found <- mapM (\node -> addressTxs asked.layers (addressAs cashRegtest.network node) everything) addresses
    map (fmap (\refs -> [ref.txid | ref@TxRef {block = BlockRef {height}} <- refs, height `elem` [117, 119]])) found
      `shouldBe` [Right [ids Map.! number | number <- node.history, Set.member number numbers] | node <- addresses]
  it "gives the addresses the outputs of blocks 117 and 119 that no input spends" $ \asked -> do
    let spent = Set.fromList [(txid, vout) | block <- asked.chain, tx <- block.transactions, NodeInput {txid = Just txid, vout = Just vout} <- tx.inputs]
        addresses = map (addressAs cashRegtest.network) (nodeAddresses asked.chain)
    found <- unspents asked.layers addresses everything
    fmap (inOrder . map unspentOf . filter (\output -> inBlocks [117, 119] output.block)) found
      `shouldBe` Right
        ( inOrder
            [ (Just (cashAddress name), txHash tx.txid, fromIntegral vout, output.amount)
            | block <- atHeights [117, 119] asked.chain,
              tx <- block.transactions,
              (vout, output) <- zip [0 :: Int ..] tx.outputs,
              Just name <- [addressOfOutput output],
              Set.notMember (tx.txid, vout) spent
            ]
        )
  where
    spentOutput = \case
      StoreCoinbase {} -> Nothing
      StoreInput {pkscript, value} -> Just (pkscript, value)
    unspentOf output = (output.address, output.outpoint.hash, output.outpoint.index, output.value)
    inOrder = sortOn (\(_, txid, vout, _) -> (txid, vout))
    inBlocks heights = \case
      BlockRef {height} -> height `elem` heights
      MemRef {} -> False

-- | Tx 8 of block 117, which the README names P1: its output 0 is spent
-- by tx 1 of the same block, C1, and its output 1 by tx 7, W.
txP1 :: TxHash
txP1 = txHash "e5b06b97384ad65570c48e55c4c4c8ed7572a7df2b2610b765d97c921ef79313"

-- | Tx 1 of block 117, which the README names C1.
txC1 :: TxHash
txC1 = txHash "05eb4007cd145500aa42af9b1f5ae1ce8c5470e88745306bd5a7e305bce005f6"

-- | The transactions of blocks 117 to 119, in their order.
laterTxs :: [NodeBlock] -> [NodeTx]
laterTxs chain = concatMap (.transactions) (atHeights [117, 118, 119] chain)

-- | The blocks of the chain at these heights.
atHeights :: [Int] -> [NodeBlock] -> [NodeBlock]
atHeights heights chain = [block | block <- chain, block.height `elem` heights]

-- | The numbers of the transactions of the blocks at these heights, in
-- the order of the chain: the transactions of the chain are numbered
-- from 0.
numbersAt :: [Int] -> [NodeBlock] -> [Word32]
numbersAt heights chain = [number | (number, height) <- zip [0 ..] [block.height | block <- chain, _ <- block.transactions], height `elem` heights]

-- | An address of the regtest chain of Bitcoin Cash Node, from its name.
cashAddress :: T.Text -> Address
cashAddress = namedAs cashRegtest.network . T.unpack

-- | Every entry of a list.
everything :: Limits
everything = Limits {limit = 0, offset = 0, start = Nothing}

-- | Layers to ask, and the node's description of their chain.
data Asked = Asked
  { chain :: [NodeBlock],
    layers :: Layers
  }

-- | The first builds of the regtest chain of Bitcoin Cash Node that the
-- specs start from and compare with.
data Builds = Builds
  { -- | the build whose last settled block is 116, below the spends
    at116 :: FilePath,
    -- | the build whose last settled block is 128, where the fold ends
    at128 :: FilePath,
    -- | the layers of the build of the whole chain, to block 130
    settled :: Layers,
    -- | every answer of the build of the whole chain
    answers130 :: [(String, String)],
    chain :: [NodeBlock]
  }

-- | Builds the index of the regtest chain of Bitcoin Cash Node settled
-- at heights 116, 128 and 130, and runs an action with them, the last
-- one open.
withBuilds :: (Builds -> IO ()) -> IO ()
withBuilds action =
  build 116 $ \at116 _ ->
    build 128 $ \at128 _ ->
      build 130 $ \at130 _ -> do
        node <- openBlocksFolder cashRegtest.network (blocksFolderOf cashRegtest)
        chain <- loadChainFrom cashRegtest
        opened <- withIndex (settingsFor (at130 </> "index")) node $ \index -> do
          let settled = settledLayers index
          answers130 <- cashAnswers settled
          action Builds {at116, at128, settled, answers130, chain}
        either (fail . describeOpenFailure) pure opened
  where
    -- The chain ends at block 130: the blocks above the height are not
    -- settled
    build :: Int -> (FilePath -> [FirstBuild.Event] -> IO ()) -> IO ()
    build height = builtIndexAs cashRegtest.network (\settings -> settings {FirstBuild.unsettledBlocks = 130 - height}) (blocksFolderOf cashRegtest)

-- | Every answer of layers of the regtest chain of Bitcoin Cash Node,
-- with lists that start at the blocks of the spends and of the fold,
-- and at each transaction of blocks 116 to 118.
cashAnswers :: Layers -> IO [(String, String)]
cashAnswers = everyAnswerOf cashRegtest Starts {heights = [116, 117, 118, 119, 128, 130, 1000], txsOf = [116, 117, 118]}

-- | What a follower of a copy of the build settled at 116 holds after
-- its start, which summarises blocks 117 to 130 into its tip layer.
data Run = Run
  { builds :: Builds,
    asked :: Asked,
    -- | every answer after the start
    answers :: [(String, String)],
    -- | the flat files of the index after the start
    flat :: [BS.ByteString]
  }

-- | Runs an action with a follower of a copy of the build settled at
-- 116, whose tip layer keeps so many blocks: with 100, it folds none of
-- the 14 blocks above 116; with 2, it folds 12 of them, as folds of 12
-- blocks fall due at 2 + 12.
onFollower :: Int -> (Run -> IO ()) -> Builds -> IO ()
onFollower keep action builds = do
  node <- openBlocksFolder cashRegtest.network (blocksFolderOf cashRegtest)
  ran <- withIndexCopy builds.at116 $ \indexCopy ->
    withFollower (followerSettings indexCopy) {keep} node Nothing $ \follower ->
      withLayers follower $ \layers -> do
        answers <- cashAnswers layers
        flat <- mapM (BS.readFile . (indexCopy </>)) flatFiles
        action Run {builds, asked = Asked {chain = builds.chain, layers}, answers, flat}
  either (fail . describeFollowFailure) pure ran

-- | What a join did after the fold of 'onFollower' 2.
data JoinRun = JoinRun
  { builds :: Builds,
    joining :: Joining,
    -- | the new base files of ids and of addresses, each with its table
    bases :: [BS.ByteString],
    -- | every answer after the join
    answers :: [(String, String)]
  }

-- | See t'JoinRun'.
joined :: Builds -> IO JoinRun
joined builds = do
  node <- openBlocksFolder cashRegtest.network (blocksFolderOf cashRegtest)
  ran <- withIndexCopy builds.at116 $ \indexCopy ->
    withFollower (followerSettings indexCopy) {keep = 2, joinAt = 1} node Nothing $ \follower -> do
      joining <- either (fail . describeFollowFailure) pure =<< joinBeside follower
      bases <- mapM (BS.readFile . (indexCopy </>)) ["txids-base-128", "txids-base-128.keys", "addresses-base-128", "addresses-base-128.keys"]
      answers <- withLayers follower cashAnswers
      pure JoinRun {builds, joining, bases, answers}
  either (fail . describeFollowFailure) pure ran
