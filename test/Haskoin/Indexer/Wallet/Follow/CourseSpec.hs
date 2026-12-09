{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Haskoin.Indexer.Wallet.Follow.CourseSpec (spec) where

import Control.Monad (forM_)
import Data.Aeson (Value, object, (.=))
import Data.Text (Text)
import Haskoin.Indexer.Follow.Node (RunBy (..))
import Haskoin.Indexer.Hex (blockHash)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Wallet.Follow (closeFollower)
import Haskoin.Indexer.Wallet.Follow.Course
import Haskoin.Indexer.Wallet.Follow.FollowerRun (chainPaying, follows, followerIn, madeSource, noLookups)
import Haskoin.Indexer.Wallet.Follow.Steps (Context (..), Follower (..), currentState)
import Haskoin.Indexer.Wallet.Index (walletStore)
import Haskoin.Indexer.Wallet.MadeChain (Made (..))
import Haskoin.Indexer.Wallet.Store (storeHeight)
import Haskoin.Indexer.Wallet.Node.Kind (NodeBlocks (..), NodeKind (..), Pruning (..))
import Test.Hspec

spec :: Spec
spec = do
  describe "pruneNotice" $ do
    it "says at a start that the indexer prunes a node of the user's that prunes on request" $
      pruneNotice RunByUser PrunesByHand `shouldBe` Just "The node of --node prunes on request (prune=1): the indexer deletes the node's blocks that the index has read and folded."
    it "says nothing of the node that the indexer runs, which it always prunes" $
      pruneNotice RunByIndexer PrunesByHand `shouldBe` Nothing
    it "says nothing of a node of the user's that keeps its blocks" $
      pruneNotice RunByUser KeepsBlocks `shouldBe` Nothing
  describe "chainFactsOf" $ do
    it "reads the height, the size, the pruning, the best block and the chain work of the node" $
      -- 0x4b2 = 1202
      chainFactsOf (info "00000000000000000000000000000000000000000000000000000000000004b2")
        `shouldBe` Right ChainFacts {blocks = NodeBlocks {height = 600, size = 181234, pruning = KeepsAll}, best = blockHash best, work = 1202}
    it "refuses a chain work that is not hex" $
      chainFactsOf (info "zz") `shouldBe` Left "a chain work that is not hex: zz"
  describe "isBehind" $ do
    it "says behind when the node's chain has less work than the last folded block" $
      isBehind (factsOfWork 1201) (Just 1202) `shouldBe` True
    it "says not behind when the node's chain has as much work" $
      isBehind (factsOfWork 1202) (Just 1202) `shouldBe` False
    it "says not behind before the first fold" $
      isBehind (factsOfWork 0) Nothing `shouldBe` False
  describe "a node behind the index" $
    it "is told with the height of the newest block that the index holds, not the height of its last fold" $ do
      -- After blocks 0 to 5, the store holds blocks 0 to 2, folded, and
      -- the tip layer 3 to 5; the node is at height 1, below both
      told <- withFolderOf [] $ \folder -> do
        let made = chainPaying ["x" <> show height | height <- [0 .. 5 :: Int]]
        run <- followerIn folder noLookups (\_ -> pure ()) (madeSource made)
        forM_ made (follows run . (.checked))
        wallet <- (\follower -> follower.wallet) <$> currentState run
        let stage = behindStage 1 wallet
            facts = (storeHeight (walletStore wallet), stage, describeStage stage)
        facts <$ closeFollower run.readers
      told `shouldBe` (2, NodeBehind 1 5, "The node is behind the index (its height 1, the index's 5). The index waits for it.")
  describe "journalBottom" $ do
    it "is the lowest height of the journal" $
      journalBottom [1040, 1038, 1039] `shouldBe` Just 1038
    it "is none for an empty journal" $
      journalBottom [] `shouldBe` Nothing
  describe "undoable" $ do
    it "undoes folded blocks above the fork when the journal holds each" $
      -- the fork at 1037: blocks 1038 to 1040 are folded, and journaled
      undoable 1037 1040 [1038, 1039, 1040] `shouldBe` True
    it "refuses when the journal lacks a folded block above the fork" $
      -- block 1037 is folded, and the journal starts at 1038
      undoable 1036 1040 [1038, 1039, 1040] `shouldBe` False
    it "undoes blocks of the tip layer alone with no journal" $
      -- the fork at 1041 is above the folded height 1040
      undoable 1041 1040 [] `shouldBe` True
  describe "the lines of a sync" $ do
    it "say how far the index has read, and the node's height" $
      readingLine 1200 5000 `shouldBe` "The wallet index has read blocks 0 to 1200 of 0 to 5000."
    it "say the node's height alone before the first block" $
      readingLine (-1) 5000 `shouldBe` "The wallet index reads the node's chain: blocks 0 to 5000."
    it "say when the index has the node's chain" $
      caughtUpLine 5000 `shouldBe` "The wallet index has the node's chain: blocks 0 to 5000. It follows the node."
  where
    best :: Text
    best = "0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206"
    info :: Text -> Value
    info work = object ["blocks" .= (600 :: Int), "size_on_disk" .= (181234 :: Int), "pruned" .= False, "bestblockhash" .= best, "chainwork" .= work]
    factsOfWork work = ChainFacts {blocks = NodeBlocks {height = 600, size = 181234, pruning = KeepsAll}, best = blockHash best, work}
