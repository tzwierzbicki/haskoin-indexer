{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Node.ChainMap
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The map of the chain: which blocks of the node's files are the main
-- chain, where each one is, and where its undo record is.
--
-- == The problem
--
-- The block files hold the blocks in the order in which they came, with
-- blocks that left the main chain, and, on a node that is syncing, blocks
-- that are downloaded and not yet connected. The undo files hold one
-- record for each block that the node connected, and a record does not
-- name its block. This module is pure: from what the walks of
-- "Haskoin.Indexer.Node.BlockFiles" and "Haskoin.Indexer.Node.UndoFiles"
-- found, it gives the main chain in height order.
--
-- It works in three steps, each a function:
--
-- 1. 'linkBlocks' links the blocks by the hash of the block before, from
--    the first block of the network: a t'BlockTree'.
-- 2. 'pairByOrder' and 'pairByChecksum' give blocks their undo records,
--    one undo file at a time: a t'Pairing'.
-- 3. 'bestChain' and 'chainTo' choose the main chain: a t'ChainMap'.
--
-- == Which chain
--
-- The node's best block names the main chain, and 'chainTo' takes its
-- hash, which the indexer gets from the node by RPC. Ask the node first
-- and read the files after: the best block of a moment before is then in
-- the files with its undo record, whatever the node did since.
--
-- 'bestChain' needs no answer from the node. It takes __the chain with
-- the most work among the chains whose every block but the first has an
-- undo record__. The node writes the undo record of a block when it has
-- checked the whole block and connects it, so such a chain was the node's
-- main chain at one time, up to each of its blocks. A block that is
-- downloaded and waits for a block before it has no record, and is not
-- taken, however much work its chain has: on a node in its first sync,
-- 'bestChain' ends at the last block that the node connected. When two
-- chains have the same work, it takes the one whose last block is first
-- in the files, since the node keeps the block that came first.
--
-- 'bestChain' is not the node's answer in three cases, and 'chainTo' is
-- right in all three: while the node moves from one branch to another, as
-- the files do not say which blocks it has disconnected; after an
-- @invalidateblock@ of the user; and when two blocks of the same work
-- spend nothing or the same outputs, since their undo records are then
-- the same bytes and both blocks have one.
--
-- == Pairing blocks with undo records
--
-- The pairing rests on three facts about the node, which the source of
-- Bitcoin Core 32.1 states (@BlockManager::WriteBlockUndo@) and the
-- regtest data confirms:
--
-- (1) The undo record of a block is in the undo file with the number of
--     its block file.
-- (2) A block has at most one record, written when the node first
--     connects it, at the end of the undo file.
-- (3) The node connects a block only on top of the block before it.
--
-- From (3), a block that was connected has all the blocks before it
-- connected, and connected earlier. So when __all the blocks of a block
-- file are on one chain__, the records of its undo file belong to its
-- lowest blocks, as many as there are records, in height order.
-- 'pairByOrder' pairs them so, and reads no undo data. Nothing here
-- depends on which chain is the main one, nor on how many of the blocks
-- are connected yet.
--
-- A count of records does not do instead. A file with as many records as
-- it has blocks of the main chain is paired right by the order when the
-- main chain is the one that the node names: each of these blocks then
-- has a record, by (2), and no other block has one. But 'bestChain'
-- chooses the main chain by the undo records, so the pairing cannot rest
-- on the main chain. And when two blocks of a file have the same parent,
-- their records are in the order in which the node connected them, which
-- the files do not tell.
--
-- "On one chain" is tested against the /trunk/: the chain with the most
-- work among all the linked blocks, connected or not. A file whose blocks
-- are all on the trunk is paired by order. This is a few files short of
-- every file whose blocks are on one chain, and costs one lookup for each
-- block.
--
-- For any other file, the undo file is read whole and
-- __the checksums decide__ ('pairByChecksum'). The checksum of a record
-- holds the hash of the parent of its block, so with (1) it names the
-- block among the blocks of the file, unless two of them have the same
-- parent. The count of entries of the record must also be the count of
-- transactions of the block without the coinbase, which tells most of
-- such blocks apart. What is left is a /family/: blocks of one file with
-- the same parent and the same count of transactions. A family is settled
-- when the files leave no choice:
--
-- * its blocks have a coinbase only: the undo data of each is the one
--   byte @00@, so the one record is right for each of them, also for one
--   that the node never connected;
-- * or it has a record for each block, and the records are the same
--   bytes.
--
-- Any other family is a t'Doubt'. The checksum cannot settle it, and
-- nothing in the two files can: only the outputs that the blocks spend
-- tell their records apart. Its blocks take its records in the order in
-- which the blocks came, which is the order in which a node that follows
-- the chain connects two blocks of the same work, and a block that is
-- left without one shares the last. The t'Pairing' lists the doubt with
-- every record that each of its blocks can have. The reader of such a
-- block must check the undo data against the block, and take another
-- record of the doubt when they disagree: the undo data has one output
-- for each input, and each output is the one that the chain has at the
-- height that the undo data gives. A doubt needs two rival blocks with
-- the same count of transactions, above one, in the same block file: it
-- is rare, and the regtest data has none.
--
-- A pairing by order is not checked here, to keep the map cheap. It is
-- checked later and for free: whoever reads an undo record verifies its
-- checksum ('Haskoin.Indexer.Node.UndoFiles.checkUndo'), which proves the
-- pairing in a file whose blocks are on one chain, by (1). Should a
-- checksum fail there, one of the three facts is false for that file:
-- 'pairByChecksum' on that file gives the right pairing, and
-- 'replacePairing' puts it in the place of the wrong one.
--
-- == What this module refuses
--
-- * Files without the first block of the network ('NoFirstBlock'): a
--   pruned node, or the files of another network.
-- * In 'chainTo', a best block that is not in the files, or a block
--   before it that has no undo record. The files were read before the
--   node wrote them: read them again.
--
-- A block whose parent is not in the files has no height: it is
-- 'unlinked', and is in no chain. A block that is in the files twice
-- keeps its first place, as the node does when it reads its files again
-- (@-reindex@).
module Haskoin.Indexer.Node.ChainMap
  ( -- * The tree of blocks
    LinkedBlock (..),
    BlockTree (..),
    linkBlocks,
    blocksOfFile,

    -- * Blocks and their undo records
    Pairing (..),
    Doubt (..),
    pairByOrder,
    pairByChecksum,
    replacePairing,

    -- * The main chain
    ChainMap (..),
    ChainBlock (..),
    bestChain,
    chainTo,
    MapError (..),
  )
where

import Control.DeepSeq (NFData (..), force)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Either (isRight)
import Data.IntMap.Strict qualified as IntMap
import Data.List (groupBy, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Ord (Down (..))
import Data.Serialize (decode)
import Data.Set (Set)
import Data.Set qualified as Set
import Haskoin.Block.Common (BlockHash, BlockHeader (..), BlockHeight, headerHash)
import Haskoin.Block.Headers (headerWork)
import Haskoin.Indexer.Kernel.Sha256 (doubleSha256)
import Haskoin.Indexer.Node.BlockFiles (BlockRecord (..), Place (..))
import Haskoin.Indexer.Node.UndoFiles (UndoRecord (..), checkUndo, checksumSize)
import Haskoin.Network.Data (Network (..))

-- | A block of the files that links to the first block of the network.
data LinkedBlock = LinkedBlock
  { -- | its height: 0 for the first block
    height :: !BlockHeight,
    hash :: !BlockHash,
    header :: !BlockHeader,
    -- | where the block is in the block files
    place :: !Place,
    -- | the count of its transactions, the coinbase included
    txCount :: !Int,
    -- | the work of the chain that ends with this block
    work :: !Integer
  }
  deriving (Eq, Show)

-- | The blocks of the block files, linked by the hash of the block
-- before.
data BlockTree = BlockTree
  { -- | the first block of the network
    first :: !LinkedBlock,
    -- | every block that links to the first block, the first included
    blocks :: !(Map BlockHash LinkedBlock),
    -- | the same blocks by height, then by place
    byHeight :: [LinkedBlock],
    -- | The blocks of the chain with the most work among the linked blocks,
    -- whether the node connected them or not. 'pairByOrder' uses it.
    trunk :: !(Set BlockHash),
    -- | The blocks whose parent, or a block before it, is not in the
    -- files. A node that is syncing downloads blocks ahead, so it has
    -- some. They have no height and no undo record.
    unlinked :: ![BlockRecord],
    -- | The later copies of blocks that are in the files more than once.
    -- A node that was stopped by a crash can have some for a time.
    duplicates :: ![BlockRecord]
  }
  deriving (Eq, Show)

-- | Why the files give no map of the chain.
data MapError
  = -- | The first block of the network is not in the block files.
    NoFirstBlock
  | -- | The best block that 'chainTo' was given is not in the block files,
    -- or does not link to the first block.
    UnknownTip !BlockHash
  | -- | This block of the chain that 'chainTo' was asked for has no undo
    -- record.
    NoUndoRecord !BlockHash
  deriving (Eq, Show)

-- | A block of the files before it is linked.
data Candidate = Candidate
  { hash :: !BlockHash,
    header :: !BlockHeader,
    record :: !BlockRecord
  }

-- | The tree of the blocks of all the block files of a node. The order of
-- the records does not matter.
linkBlocks :: Network -> [BlockRecord] -> Either MapError BlockTree
linkBlocks net records = case Map.lookup firstHash byHash of
  Nothing -> Left NoFirstBlock
  Just firstCandidate ->
    let first = linked Nothing firstCandidate
        blocks = grow (Map.singleton first.hash first) [first]
     in Right
          BlockTree
            { first,
              blocks,
              byHeight = sortOn (\b -> (b.height, b.place)) (Map.elems blocks),
              trunk = Set.fromList (map (.hash) (lineage blocks (heaviest first (Map.elems blocks)))),
              -- Both lists are built now: left for later, they would keep
              -- every record of the files in memory
              unlinked = force [c.record | c <- Map.elems byHash, Map.notMember c.hash blocks],
              duplicates = force duplicates
            }
  where
    firstHash = headerHash net.genesisHeader
    (byHash, duplicates) = firstCopies (mapMaybe candidate records)
    -- The children of each block, in the order of the files
    byParent = Map.fromListWith (flip (<>)) [(c.header.prev, [c]) | c <- sortOn (.record.place) (Map.elems byHash)]
    -- Adds the children of each block of the list, then theirs. A loop
    -- and not a recursion from parent to child: a chain has a million
    -- blocks.
    grow blocks [] = blocks
    grow blocks (parent : rest) =
      let children = map (linked (Just parent)) (Map.findWithDefault [] parent.hash byParent)
       in grow (foldl' (\known child -> Map.insert child.hash child known) blocks children) (children <> rest)

-- | A block from its record. The hash comes from the SHA-256 kernel, as a
-- map hashes a million headers. A record always holds 80 bytes, which
-- always decode.
candidate :: BlockRecord -> Maybe Candidate
candidate record = do
  header <- rightToMaybe (decode record.header)
  hash <- rightToMaybe (decode (doubleSha256 record.header))
  pure Candidate {hash, header, record}
  where
    rightToMaybe = either (const Nothing) Just

-- | Each block once, at the first of its places, and the other copies.
firstCopies :: [Candidate] -> (Map BlockHash Candidate, [BlockRecord])
firstCopies = foldl' add (Map.empty, []) . sortOn (.record.place)
  where
    add (byHash, copies) c
      | Map.member c.hash byHash = (byHash, c.record : copies)
      | otherwise = (Map.insert c.hash c byHash, copies)

-- | A block that links to the first block, from its parent, which the
-- first block does not have.
linked :: Maybe LinkedBlock -> Candidate -> LinkedBlock
linked parent c =
  LinkedBlock
    { height = maybe 0 ((+ 1) . (.height)) parent,
      hash = c.hash,
      header = c.header,
      place = c.record.place,
      txCount = c.record.txCount,
      work = maybe 0 (.work) parent + headerWork c.header
    }

-- | The block whose chain has the most work, among a block and others. Of
-- two with the same work, the one that is first in the files.
heaviest :: LinkedBlock -> [LinkedBlock] -> LinkedBlock
heaviest = foldl' (\best b -> if rank b > rank best then b else best)
  where
    rank b = (b.work, Down b.place)

-- | The chain that ends with a block, from the first block. A linked block
-- has its parent among the linked blocks, and the first block has none.
lineage :: Map BlockHash LinkedBlock -> LinkedBlock -> [LinkedBlock]
lineage blocks = go []
  where
    go after b = maybe (b : after) (go (b : after)) (Map.lookup b.header.prev blocks)

-- | The linked blocks of each block file but the first block of the
-- network, which has no undo record: the blocks that the undo file with
-- the same number can hold a record for.
blocksOfFile :: BlockTree -> Map Int [LinkedBlock]
blocksOfFile tree =
  Map.fromListWith (<>) [(b.place.file, [b]) | b <- Map.elems tree.blocks, b.hash /= tree.first.hash]

-- | The undo records of blocks.
data Pairing = Pairing
  { -- | the place of the undo record of each block that has one
    undo :: !(Map BlockHash Place),
    -- | the blocks whose record the files cannot settle
    doubts :: [Doubt],
    -- | The records that belong to no block of their file. A node that
    -- was stopped by a crash can have some for a time.
    unmatched :: [Place]
  }
  deriving (Eq, Show)

instance NFData Pairing where
  rnf pairing = rnf pairing.undo `seq` rnf pairing.doubts `seq` rnf pairing.unmatched

-- | The pairings of several undo files, as one.
instance Semigroup Pairing where
  a <> b = Pairing (a.undo <> b.undo) (a.doubts <> b.doubts) (a.unmatched <> b.unmatched)

instance Monoid Pairing where
  mempty = Pairing Map.empty [] []

-- | Blocks of one file with the same parent and the same count of
-- transactions, and the records of their undo file whose checksum is
-- right for that parent. The files do not tell which record belongs to
-- which block: see the head of the module.
data Doubt = Doubt
  { -- | in the order in which the blocks came
    blocks :: [BlockHash],
    -- | in the order of the undo file
    records :: [Place]
  }
  deriving (Eq, Show)

instance NFData Doubt where
  rnf doubt = rnf doubt.blocks `seq` rnf doubt.records

-- | Pairs the blocks of one block file with the records of its undo file
-- by their order alone, when the order decides: every block is on the
-- trunk. Then the records belong to the lowest blocks, in height order.
--
-- 'Nothing' when the order does not decide, and also when the result
-- would show that the facts it relies on are false for this file: more
-- records than blocks, or a record whose count of entries is not the one
-- of its block. 'pairByChecksum' then decides.
pairByOrder ::
  BlockTree ->
  -- | the blocks of one block file, from 'blocksOfFile'
  [LinkedBlock] ->
  -- | the records of the undo file with the same number, in its order
  [UndoRecord] ->
  Maybe Pairing
pairByOrder tree blocks records
  | null records = Just mempty
  | all onTrunk blocks && length records <= length blocks && and (zipWith fits lowest records) =
      Just (Pairing (Map.fromList (zip (map (.hash) lowest) (map (.place) records))) [] [])
  | otherwise = Nothing
  where
    onTrunk b = Set.member b.hash tree.trunk
    lowest = sortOn (.height) blocks
    fits b record = record.txCount == entries b

-- | The count of entries in the undo data of a block: one for each
-- transaction but the coinbase.
entries :: LinkedBlock -> Int
entries b = b.txCount - 1

-- | Blocks of one file with the same parent and the same count of
-- transactions, and the records found for them so far.
data Family = Family
  { parent :: !BlockHash,
    -- | in the order in which the blocks came
    members :: [LinkedBlock],
    -- | The records whose checksum is right for the parent, last first,
    -- each with its checksum. Never more than the members.
    found :: [(Place, ByteString)]
  }

-- | Pairs the blocks of one block file with the records of its undo file
-- by the checksums, which needs the bytes of each record.
--
-- A record belongs to a block when its checksum is right for the parent
-- of the block, and its count of entries is right for the block. See the
-- head of the module for the blocks that this cannot tell apart, which
-- are listed as 'doubts'. A record that fits no block, or that is one
-- more than the blocks it fits, is 'unmatched'.
pairByChecksum ::
  -- | the blocks of one block file, from 'blocksOfFile'
  [LinkedBlock] ->
  -- | the records of the undo file with the same number, in its order,
  -- each with its undo data and checksum
  [(UndoRecord, ByteString)] ->
  Pairing
pairByChecksum blocks records =
  foldMap settle (concat (Map.elems waiting) <> complete) <> Pairing Map.empty [] (reverse unmatched)
  where
    (waiting, complete, unmatched) = foldl' assign (families blocks, [], []) records
    -- Gives a record to the first family that accepts it. A family that
    -- has a record for each block waits for no other.
    assign (waitingNow, done, lost) (record, bytes) =
      case break (accepts bytes) (Map.findWithDefault [] record.txCount waitingNow) of
        (before, family : after) ->
          let grown = family {found = (record.place, BS.takeEnd checksumSize bytes) : family.found}
              rest = Map.insert record.txCount (before <> after) waitingNow
           in if length grown.found == length grown.members
                then (rest, grown : done, lost)
                else (Map.insert record.txCount (before <> (grown : after)) waitingNow, done, lost)
        _ -> (waitingNow, done, record.place : lost)
    accepts bytes family = isRight (checkUndo family.parent bytes)

-- | The families of the blocks of one file, by their count of entries.
-- The families of one count are in the order of their lowest block, which
-- is about the order of the records: the search of a record then ends at
-- the first family or near it, also in a file of a hundred thousand
-- blocks that all have a coinbase only.
families :: [LinkedBlock] -> Map Int [Family]
families blocks =
  Map.fromListWith
    (flip (<>))
    [(entries first, [Family first.header.prev members []]) | members@(first : _) <- sortOn lowest (Map.elems byKin)]
  where
    -- The blocks with the same parent and the same count of entries, in
    -- the order in which they came
    byKin = Map.fromListWith (flip (<>)) [((b.header.prev, entries b), [b]) | b <- sortOn (.place) blocks]
    lowest members = minimum (map (.height) members)

-- | The pairing of a family, once every record of the file has found its
-- family. The blocks take the records in the order in which both came,
-- and a block without one shares the last.
settle :: Family -> Pairing
settle family = case reverse family.found of
  [] -> mempty
  records@(firstRecord : _) ->
    let places = map fst records
        shared = places <> repeat (last places)
        coinbaseOnly = all ((== 0) . entries) family.members
        sameBytes = all ((== snd firstRecord) . snd) records
        settled = coinbaseOnly || (length records == length family.members && sameBytes)
     in Pairing
          { undo = Map.fromList (zip (map (.hash) family.members) shared),
            doubts = [Doubt (map (.hash) family.members) places | not settled],
            unmatched = []
          }

-- | Puts the pairing of one undo file in the place of what a pairing has
-- for the file with this number. This is the correction of a pairing by
-- order that a checksum has shown wrong.
replacePairing ::
  -- | the number of the file
  Int ->
  -- | the new pairing of that file, from 'pairByChecksum'
  Pairing ->
  Pairing ->
  Pairing
replacePairing number new old =
  new
    <> Pairing
      { undo = Map.filter elsewhere old.undo,
        doubts = [d | d <- old.doubts, all elsewhere d.records],
        unmatched = filter elsewhere old.unmatched
      }
  where
    elsewhere place = place.file /= number

-- | The main chain, and the blocks that are not in it.
data ChainMap = ChainMap
  { -- | the main chain, from the first block to the best block
    chain :: [ChainBlock],
    -- | The blocks that left the main chain or never were in it, by
    -- height, then by place.
    stale :: [LinkedBlock],
    -- | The blocks that build on the best block, by height, then by
    -- place. On a node that is syncing, they are downloaded and not yet
    -- connected.
    ahead :: [LinkedBlock]
  }
  deriving (Eq, Show)

-- | A block of the main chain.
data ChainBlock = ChainBlock
  { -- | the block: its height, hash, header, place, count of transactions
    -- and work
    block :: !LinkedBlock,
    -- | Where its undo data is in the undo file that has the number of
    -- its block file. 'Nothing' for the first block only, which has none.
    undo :: !(Maybe Place)
  }
  deriving (Eq, Show)

-- | The chain with the most work among the chains whose every block but
-- the first has an undo record. See the head of the module for when this
-- is not the main chain of the node.
bestChain :: BlockTree -> Pairing -> ChainMap
bestChain tree pairing = chainMap tree pairing (heaviest tree.first (descendants hasUndo tree tree.first))
  where
    hasUndo b = Map.member b.hash pairing.undo

-- | The chain that ends with this block: the node's best block, which
-- names its main chain.
chainTo :: BlockHash -> BlockTree -> Pairing -> Either MapError ChainMap
chainTo tipHash tree pairing = case Map.lookup tipHash tree.blocks of
  Nothing -> Left (UnknownTip tipHash)
  Just tip -> case filter (\b -> Map.notMember b.hash pairing.undo) (drop 1 (lineage tree.blocks tip)) of
    [] -> Right (chainMap tree pairing tip)
    b : _ -> Left (NoUndoRecord b.hash)

-- | The map of the chain that ends with a block.
chainMap :: BlockTree -> Pairing -> LinkedBlock -> ChainMap
chainMap tree pairing tip =
  ChainMap
    { chain = [ChainBlock b (Map.lookup b.hash pairing.undo) | b <- blocks],
      stale = filter (\b -> not (onChain b) && Set.notMember b.hash aheadHashes) tree.byHeight,
      ahead
    }
  where
    blocks = lineage tree.blocks tip
    -- The chain has one block at each height, so a block is found in it
    -- by its height, without a search by hash
    byHeight = IntMap.fromDistinctAscList (zip [0 ..] (map (.hash) blocks))
    onChain b = IntMap.lookup (fromIntegral b.height) byHeight == Just b.hash
    ahead = drop 1 (descendants (const True) tree tip)
    aheadHashes = Set.fromList (map (.hash) ahead)

-- | A block, then the blocks that have it before them through blocks that
-- pass the test only, by height, then by place.
--
-- The blocks are taken one height at a time: a block of a height needs
-- only the blocks kept at the height below, which are a few. So a chain of
-- a million blocks costs a million small steps, and no set of a million
-- hashes.
descendants :: (LinkedBlock -> Bool) -> BlockTree -> LinkedBlock -> [LinkedBlock]
descendants passes tree from = from : climb [from.hash] (groupBy sameHeight above)
  where
    above = dropWhile ((<= from.height) . (.height)) tree.byHeight
    sameHeight a b = a.height == b.height
    climb parents (level : higher)
      | kept@(_ : _) <- filter (\b -> b.header.prev `elem` parents && passes b) level =
          kept <> climb (map (.hash) kept) higher
    climb _ _ = []
