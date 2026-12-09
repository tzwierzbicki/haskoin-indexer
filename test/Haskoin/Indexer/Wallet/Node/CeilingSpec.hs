{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | When wallet mode turns the network of a node off, and on again.
module Haskoin.Indexer.Wallet.Node.CeilingSpec (spec) where

import Data.Aeson (decode)
import Data.ByteString.Lazy (ByteString)
import Data.Maybe (fromJust)
import Haskoin.Indexer.Wallet.Mode.File (Offline (..), Reads (..))
import Haskoin.Indexer.Wallet.Node.Ceiling
import Haskoin.Indexer.Wallet.Node.Kind (NodeBlocks (..), Pruning (..), blocksOf)
import Test.Hspec

spec :: Spec
spec = do
  stepSpec
  countSpec
  flagSpec
  onAgainSpec

stepSpec :: Spec
stepSpec = describe "the network of a pruned node" $ do
  it "goes off when the bytes not read pass the ceiling" $
    -- 3000 - 1999 = 1001 bytes not read > a ceiling of 1000
    linkStep 1000 (On Nothing) (facts 3000 1999 700 800 False) `shouldBe` TurnOff
  it "stays on at the ceiling" $
    -- 3000 - 2000 = 1000 bytes not read
    linkStep 1000 (On Nothing) (facts 3000 2000 700 800 False) `shouldBe` Leave
  it "stays on while the node is behind the index" $
    linkStep 1000 (On Nothing) (facts 3000 1999 700 800 True) `shouldBe` Leave
  it "stays on until the node has connected a block since it came back on" $
    linkStep 1000 (On (Just 800)) (facts 3000 1999 700 800 False) `shouldBe` Leave
  it "goes off again once the node has connected a block since it came back on" $
    linkStep 1000 (On (Just 800)) (facts 3000 1999 700 801 False) `shouldBe` TurnOff
  it "comes back on once the indexer has read every block that the node connected" $
    linkStep 1000 Off (facts 3000 1999 800 800 False) `shouldBe` TurnOn
  it "stays off while a block that the node connected is not read, whatever the size" $
    linkStep 1000 Off (facts 3000 2999 799 800 False) `shouldBe` Leave
  it "is never turned off on a node that keeps its blocks" $
    linkStep 1000 (On Nothing) (kept 900000000000 0 700 800) `shouldBe` Leave
  it "is never turned on by the ceiling on a node that keeps its blocks" $
    linkStep 1000 Off (kept 900000000000 0 800 800) `shouldBe` Leave
  it "is never turned off on a node that prunes by itself" $
    -- 3000 - 0 = 3000 bytes not read > a ceiling of 1000
    linkStep 1000 (On Nothing) (byItself 3000 0 700 800) `shouldBe` Leave
  where
    facts size readHeld readHeight height behind =
      LinkFacts {node = NodeBlocks {height, size, pruning = ByHand 100}, readHeld, readHeight, behind}
    kept = other KeepsAll
    byItself = other (Automatic 100)
    other pruning size readHeld readHeight height =
      LinkFacts {node = NodeBlocks {height, size, pruning}, readHeld, readHeight, behind = False}

countSpec :: Spec
countSpec = describe "the count of the bytes read" $ do
  it "runs from the node's lowest height to the last block read" $
    countedHeights 700 (node (ByHand 100) 800) `shouldBe` Just (100, 700)
  it "runs no higher than the node's height" $
    countedHeights 900 (node (ByHand 100) 800) `shouldBe` Just (100, 800)
  it "is empty when the indexer has read no block that the node holds" $
    countedHeights 50 (node (ByHand 100) 800) `shouldBe` Nothing
  it "is empty on a node that keeps its blocks" $
    countedHeights 700 (node KeepsAll 800) `shouldBe` Nothing
  it "is empty on a node that prunes by itself" $
    countedHeights 700 (node (Automatic 100) 800) `shouldBe` Nothing
  it "leaves no byte not read when the bytes read pass the node's size" $
    unreadBytes LinkFacts {node = NodeBlocks {height = 800, size = 1000, pruning = ByHand 100}, readHeld = 1200, readHeight = 800, behind = False}
      `shouldBe` 0
  where
    node pruning height = NodeBlocks {height, size = 1000, pruning}

flagSpec :: Spec
flagSpec = describe "the flag of the mode file" $ do
  it "marks the first node offline, and leaves the second as it was" $
    markOffline FirstNode True Offline {first = False, second = True} `shouldBe` Offline {first = True, second = True}
  it "clears the second node, and leaves the first as it was" $
    markOffline SecondNode False Offline {first = True, second = True} `shouldBe` Offline {first = True, second = False}
  it "says that the first node is offline" $
    isOffline FirstNode Offline {first = True, second = False} `shouldBe` True
  it "says that the second node is not" $
    isOffline SecondNode Offline {first = True, second = False} `shouldBe` False

-- What a start does when the flag says that the indexer turned the
-- network of a node off, by the node's answer to getblockchaininfo then
onAgainSpec :: Spec
onAgainSpec = describe "a network that the indexer turned off" $ do
  it "is turned on again on a node that prunes by hand" $
    onAgainOf "{\"blocks\":5000,\"size_on_disk\":9000,\"pruned\":true,\"pruneheight\":3121,\"automatic_pruning\":false}" `shouldBe` Right TurnOnAgain
  -- The indexer turns off only a node with prune=1, which a node reads
  -- when it starts, and a node starts with its network on
  it "is not turned on on a node that keeps its blocks now: the flag is only cleared" $
    onAgainOf "{\"blocks\":5000,\"size_on_disk\":9000,\"pruned\":false}" `shouldBe` Right ClearOnly
  it "is not turned on on a node that prunes by itself now: the flag is only cleared" $
    onAgainOf "{\"blocks\":5000,\"size_on_disk\":9000,\"pruned\":true,\"pruneheight\":3121,\"automatic_pruning\":true,\"prune_target_size\":576716800}" `shouldBe` Right ClearOnly
  where
    onAgainOf :: ByteString -> Either String OnAgain
    onAgainOf answer = (\blocks -> onAgain blocks.pruning) <$> blocksOf (fromJust (decode answer))
