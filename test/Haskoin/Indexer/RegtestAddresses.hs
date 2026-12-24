{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The addresses of the regtest chain, as the node's description of
-- its blocks gives them: for the tests of the address file.
--
-- This module uses nothing of the code under test but the type of an
-- address key. It reads the blocks of @chain.json@ in their order: the
-- transactions and the outputs are numbered as they come, an output is
-- spent when an input names it, and the node says which scripts have an
-- address. The key of a script is the one of
-- 'Haskoin.Indexer.Scan.RecordCases.keyOf'.
--
-- The blocks of Bitcoin Cash Node give a list of addresses, where those
-- of Bitcoin Core give one ('addressOfOutput'), and the names of their
-- addresses are of their network ('addressAs').
module Haskoin.Indexer.RegtestAddresses
  ( NodeAddress (..),
    nodeAddresses,
    addressOfOutput,
    addressOf,
    addressAs,
    scriptAs,
    named,
    namedAs,
  )
where

import Control.Applicative ((<|>))
import Data.ByteString (ByteString)
import Data.List (sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Ord (Down (..))
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32, Word64)
import Haskoin.Address (Address, addressToScriptBS, textToAddr)
import Haskoin.Indexer.RegtestData
import Haskoin.Indexer.Scan.AddressKey (AddressKey)
import Haskoin.Indexer.Scan.RecordCases (keyOf)
import Haskoin.Network.Constants (KnownNetwork, btcRegTest)
import Haskoin.Network.Data (Net (..), Network)

-- | What blocks of the node say of an address.
data NodeAddress = NodeAddress
  { key :: AddressKey,
    -- | the address as the node writes it
    name :: String,
    -- | the sum of the amounts of the outputs that pay it, in satoshis
    received :: Word64,
    -- | Its outputs that no input spends, newest transaction first, and
    -- those of one transaction by rising position: the number of the
    -- transaction, the position of the output among the outputs of its
    -- block, and the amount.
    unspent :: [(Word32, Word32, Word64)],
    -- | the index of each of these outputs in its transaction
    unspentIndexes :: [Word32],
    -- | The numbers of the transactions that pay it or spend from it,
    -- each once, newest first.
    history :: [Word32]
  }
  deriving (Eq, Show)

-- | The addresses of blocks that are a chain from its first block, by
-- rising key.
nodeAddresses :: [NodeBlock] -> [NodeAddress]
nodeAddresses nodes =
  [ NodeAddress
      { key,
        name,
        received = sum [amount | (_, _, amount, _) <- paid],
        unspent = [(tx, position, amount) | (tx, position, amount, _) <- unspentOf paid],
        unspentIndexes = [fromIntegral index | (_, _, _, (_, index)) <- unspentOf paid],
        history = Set.toDescList (Set.fromList ([tx | (tx, _, _, _) <- paid] <> Map.findWithDefault [] key spenders))
      }
  | (key, (name, paid)) <- Map.toAscList funded
  ]
  where
    unspentOf paid = sortOn (\(tx, position, _, _) -> (Down tx, position)) [output | output@(_, _, _, outpoint) <- paid, Set.notMember outpoint spent]
    txs = zip [0 ..] (concatMap (.transactions) nodes)
    -- The position of the first output of each transaction among the
    -- outputs of its block
    firstPositions = concat [init (scanl (+) 0 (map (length . (.outputs)) node.transactions)) | node <- nodes]
    -- Each output that the node gives an address: its key, its
    -- transaction, its position, its amount, and its name for an input
    outputs =
      [ (keyOf output.script, name, (number, fromIntegral (firstPosition + index), output.amount, (tx.txid, index)))
      | ((number, tx), firstPosition) <- zip txs firstPositions,
        (index, output) <- zip [0 :: Int ..] tx.outputs,
        Just name <- [addressOfOutput output]
      ]
    funded = Map.fromListWith (\(name, new) (_, old) -> (name, old <> new)) [(key, (show name, [paid])) | (key, name, paid) <- outputs]
    keyOfOutput = Map.fromList [(outpoint, key) | (key, _, (_, _, _, outpoint)) <- outputs]
    inputs = [(number, (txid, vout)) | (number, tx) <- txs, NodeInput {txid = Just txid, vout = Just vout} <- tx.inputs]
    spent = Set.fromList (map snd inputs)
    spenders = Map.fromListWith (<>) [(key, [number]) | (number, outpoint) <- inputs, Just key <- [Map.lookup outpoint keyOfOutput]]

-- | The address of an output, as haskoin-core gives one: the one that
-- Bitcoin Core names, or the one of a pay to public key hash or pay to
-- script hash script that Bitcoin Cash Node lists. The node also lists
-- addresses for the keys of other scripts, which have none.
addressOfOutput :: NodeOutput -> Maybe Text
addressOfOutput output = output.address <|> listed
  where
    listed = case (output.kind, output.addresses) of
      (kind, Just [one]) | kind `elem` ["pubkeyhash", "scripthash"] -> Just one
      _ -> Nothing

-- | An address of the regtest chain of Bitcoin Core, from the name that
-- the node gives it.
addressOf :: NodeAddress -> Address 'BtcRegTest
addressOf = addressAs btcRegTest

-- | An address of the chain of a network, from the name that the node
-- gives it.
addressAs :: (KnownNetwork n) => Network n -> NodeAddress -> Address n
addressAs network node = namedAs network (read node.name)

-- | The output script of an address of the chain of a network.
scriptAs :: (KnownNetwork n) => Network n -> NodeAddress -> ByteString
scriptAs network node = fromMaybe (error ("no script for " <> node.name)) (addressToScriptBS (addressAs network node))

-- | An address of regtest from its name.
named :: String -> Address 'BtcRegTest
named = namedAs btcRegTest

-- | An address of a network from its name.
namedAs :: (KnownNetwork n) => Network n -> String -> Address n
namedAs network name =
  fromMaybe (error ("not an address of " <> network.name <> ": " <> name)) (textToAddr (T.pack name))
