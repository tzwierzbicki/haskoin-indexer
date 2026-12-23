{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- | The generator of the test data of Bitcoin Cash
-- (@test\/data\/bch-regtest@): a real Bitcoin Cash Node writes the files,
-- and describes the chain by RPC.
--
-- Two regtest nodes run in a work folder, with no peer:
--
-- * the miner checks every block before the recorder gets it, signs every
--   transaction, and builds one block from its mempool. Its files are
--   thrown away;
-- * the recorder only receives the blocks, by @submitheader@ and
--   @submitblock@, as a node receives them from its peers. Its block files
--   and undo files are the test data, and it describes the chain.
--
-- The chain is that of the trial @store-compare@ on Bitcoin Cash
-- ("Trial.Cash.Scenario", "Trial.Cash.Chain"): the private keys, the clock
-- of the nodes and the order of the blocks are fixed, so each run makes
-- the same chain, and the same files, byte for byte. This module adds what
-- the data needs beside the chain: the node's description of each block
-- (@chain.json@, @stale.json@), the copy of its files without the zero
-- bytes it reserved, and where each record is (@files.json@).
--
-- It replaces @generate.py@, the generator in Python that made the data
-- first: a run gives the same bytes in every file.
module Trial.Cash.TestData
  ( Made (..),
    generate,
  )
where

import Control.Monad (forM, forM_, unless, when)
import Data.ByteString qualified as B
import Data.Bytewise.Json (Value (..), floatingOrInteger)
import Data.Bytewise.Json.KeyMap qualified as KeyMap
import Data.IORef (readIORef)
import Data.List (sort, sortOn)
import Data.Maybe (isJust)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Haskoin.Indexer.Node.Rpc (Rpc)
import System.Directory (doesPathExist)
import System.FilePath ((</>))
import Trial.Cash.Chain (Chain (..), newChain)
import Trial.Cash.Kit (newKit)
import Trial.Cash.Scenario (runScenario)
import Trial.Cash.TestData.Bytes (Nft (..), Token (..), hexOf, tokenPrefix)
import Trial.Cash.TestData.Described
import Trial.Cash.TestData.Files (copyBlockFiles, readBlockFiles, survey)
import Trial.Json (Json, dumpsIndented)
import Trial.Nodes (Bitcoind (..), minerOptions, withLoneNode)
import Trial.Rpc (callNode, field, integer, items, maybeField, quit, text)

-- | What a run made, beside the files: the name that the node gives
-- itself, where each case of the chain is, and the order in which the
-- recorder connected the blocks, which the check of the files uses.
data Made = Made
  { version :: !Text,
    cases :: ![([Int], Text)],
    connected :: ![Text]
  }

-- | Makes the test data with a @bitcoind@ of Bitcoin Cash Node, its two
-- data folders in a work folder, the data in a folder: the block files in
-- its folder @blocks@, in the place of those it held, and the JSON files.
-- Both nodes stop when it ends, also on an error.
generate :: FilePath -> FilePath -> FilePath -> IO Made
generate bitcoind work out = do
  forM_ ["miner", "recorder"] $ \name ->
    doesPathExist (work </> name) >>= \there -> when there (quit (work </> name <> " exists: the work folder must hold no data folder"))
  let program = Bitcoind {path = bitcoind, client = "Bitcoin Cash Node"}
  (made, main, stale) <-
    withLoneNode program "miner" (work </> "miner") minerOptions $ \miner ->
      withLoneNode program "recorder" (work </> "recorder") (minerOptions <> ["-disablewallet"]) $ \recorder ->
        makeChain miner recorder
  zerosCut <- copyBlockFiles (work </> "recorder" </> "regtest" </> "blocks") (out </> "blocks")
  files <- readBlockFiles (out </> "blocks")
  layout <- either quit pure (survey files zerosCut made.connected)
  writeJson (out </> "chain.json") (listJson blockJson main)
  writeJson (out </> "stale.json") (listJson blockJson stale)
  writeJson (out </> "files.json") (layoutJson layout)
  pure made

-- | Makes the chain on the miner and the recorder, and describes it as
-- the recorder has it: the main chain and the stale blocks.
makeChain :: Rpc -> Rpc -> IO (Made, [Block], [Block])
makeChain miner recorder = do
  version <- text . field "subversion" <$> callNode recorder "getnetworkinfo" []
  unless ("Bitcoin Cash Node" `T.isInfixOf` version) $ quit ("the node is " <> T.unpack version <> ", not Bitcoin Cash Node")
  kit <- newKit miner
  chain <- newChain miner recorder kit (pure (pure ()))
  runScenario chain
  best <- mapM (\node -> text <$> callNode node "getbestblockhash" []) [miner, recorder]
  unless (and (zipWith (==) best (drop 1 best))) $ quit "the two nodes do not agree on the best block"
  (main, stale) <- describeChain chain
  cases <- sort <$> readIORef chain.cases
  connected <- readIORef chain.connected
  pure (Made {version, cases, connected}, main, stale)

-- | The main chain and the stale blocks, as the recorder describes them,
-- with a check of what it says of each branch. The stale blocks are in the
-- order of their heights, then of their hashes.
describeChain :: Chain -> IO ([Block], [Block])
describeChain chain = do
  count <- integer <$> callNode node "getblockcount" []
  main <- forM [0 .. count] $ \height -> callNode node "getblockhash" [Number (fromInteger height)] >>= describeBlock node Nothing . text
  received <- readIORef chain.received
  connected <- Set.fromList <$> readIORef chain.connected
  let onMain = Set.fromList (map (.hash) main)
  stale <- forM (filter (`Set.notMember` onMain) received) $ \hash -> describeBlock node (Just (Set.member hash connected)) hash
  let sorted = sortOn (\b -> (b.height, b.hash)) stale
  tips <- items <$> callNode node "getchaintips" []
  either quit pure (tipsAgree sorted [(text (field "hash" t), text (field "status" t)) | t <- tips])
  pure (main, sorted)
  where
    node = chain.recorder

-- | The node's own word on each branch, its tip and its status, must agree
-- with what the generator saw of the stale blocks: @valid-fork@, fully
-- validated, so connected once; @valid-headers@, never; @parked@, never,
-- because the node set it aside when it came, as a branch that leaves the
-- best chain more than one block below its tip.
tipsAgree :: [Block] -> [(Text, Text)] -> Either String ()
tipsAgree stale tips = forM_ [t | t@(_, status) <- tips, status /= "active"] $ \(hash, status) -> do
  unless (status `elem` ["valid-fork", "valid-headers", "parked"]) $ Left ("a branch of the recorder is " <> T.unpack status)
  case lookup hash [(b.hash, b.connected) | b <- stale] of
    Just (Just connected) | connected == (status == "valid-fork") -> Right ()
    _ -> Left ("the recorder says " <> T.unpack status <> " of block " <> T.unpack hash)

-- | A block as the recorder describes it, of a stale block whether it was
-- connected.
describeBlock :: Rpc -> Maybe Bool -> Text -> IO Block
describeBlock node connected hash = do
  block <- callNode node "getblock" [String hash, Number 3]
  header <- text <$> callNode node "getblockheader" [String hash, Bool False]
  pure (blockOfNode connected header block)

-- | A block of @getblock@ with its transactions and their spent outputs
-- (verbosity 3), and its header in hex.
blockOfNode :: Maybe Bool -> Text -> Value -> Block
blockOfNode connected header v =
  Block
    { connected,
      height = fromInteger (integer (field "height" v)),
      hash = text (field "hash" v),
      previous = text <$> maybeField "previousblockhash" v,
      header,
      txCount = fromInteger (integer (field "nTx" v)),
      size = fromInteger (integer (field "size" v)),
      transactions = map txOfNode (items (field "tx" v))
    }

-- | A transaction of @getblock@.
txOfNode :: Value -> Tx
txOfNode v =
  Tx
    { txid = text (field "txid" v),
      size = fromInteger (integer (field "size" v)),
      fee = satoshis <$> maybeField "fee" v,
      inputs = map inputOfNode (items (field "vin" v)),
      outputs = map outputOfNode (items (field "vout" v))
    }

-- | An input of @getblock@. Its spent output is absent when the node has
-- no undo data for the block.
inputOfNode :: Value -> Input
inputOfNode v
  | isJust (maybeField "coinbase" v) = CoinbaseInput
  | otherwise = Spends Spend {txid = text (field "txid" v), vout = integer (field "vout" v), prevout = spentOfNode <$> present (maybeField "prevout" v)}

-- | A spent output of @getblock@.
spentOfNode :: Value -> Spent
spentOfNode v =
  Spent
    { height = integer (field "height" v),
      fromCoinbase = case field "generated" v of
        Bool b -> b
        other -> error ("not true or false: " <> show other),
      amount = satoshis (field "value" v),
      field = fieldOfNode v
    }

-- | An output of @getblock@: its addresses are none when the node gives
-- none.
outputOfNode :: Value -> Output
outputOfNode v =
  Output
    { amount = satoshis (field "value" v),
      field = fieldOfNode v,
      kind = text (field "type" script),
      addresses = maybe [] (map text . items) (maybeField "addresses" script)
    }
  where
    script = field "scriptPubKey" v

-- | The script field of an output or a spent output of @getblock@, with
-- the prefix that its tokens stand for.
fieldOfNode :: Value -> Field
fieldOfNode v = Field {script = text (field "hex" (field "scriptPubKey" v)), token, prefix = prefixOf <$> token}
  where
    token = tokenOfNode <$> present (maybeField "tokenData" v)
    prefixOf t = either (error . ("tokens of no prefix: " <>)) hexOf (tokenPrefix t)

-- | The tokens of an output, as the node gives them. An object of other
-- keys is an error: the files would not say all that the node said.
tokenOfNode :: Value -> Token
tokenOfNode v = case keysOf v of
  ["amount", "category"] -> Token {category, amount, nft = Nothing}
  ["amount", "category", "nft"] | keysOf nftValue == ["capability", "commitment"] -> Token {category, amount, nft = Just nft}
  _ -> error ("tokens of an unknown form: " <> show v)
  where
    category = text (field "category" v)
    amount = text (field "amount" v)
    nftValue = field "nft" v
    nft = Nft {capability = text (field "capability" nftValue), commitment = text (field "commitment" nftValue)}
    keysOf = \case
      Object o -> sort (KeyMap.keys o)
      _ -> []

-- | A value that is there and not null.
present :: Maybe Value -> Maybe Value
present = \case
  Just Null -> Nothing
  other -> other

-- | An amount of the node, in decimal coins, as an exact count of
-- satoshis: an amount with a fraction of a satoshi is an error.
satoshis :: Value -> Integer
satoshis = \case
  Number n | Right whole <- (floatingOrInteger (n * 100000000) :: Either Double Integer) -> whole
  other -> error ("not a whole number of satoshis: " <> show other)

-- | Writes JSON as Python's @json.dumps(value, indent=1)@, and a new line.
writeJson :: FilePath -> Json -> IO ()
writeJson path json = B.writeFile path (T.encodeUtf8 (dumpsIndented json <> "\n"))
