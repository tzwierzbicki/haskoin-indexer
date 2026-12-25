{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Node.Rest
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What the indexer asks the REST interface of a node, and the formats of
-- the answers: the binary form of each, as Bitcoin Core 32.1 and Bitcoin
-- Cash Node 29.2.0 write it (@rest.cpp@ of each). The node serves it on
-- the port of its RPC, without a password, when it runs with @-rest=1@.
--
-- == What it asks
--
-- * @\/rest\/chaininfo.json@: the height of the node's chain, its best
--   block, and how far it is pruned.
-- * @\/rest\/blockhashbyheight\/H.bin@: the hash of the block of the
--   node's chain at a height, 32 bytes. Bitcoin Cash Node has it since
--   29.2.0.
-- * @\/rest\/block\/HASH.bin@: the bytes of a block, as the node keeps it.
-- * @\/rest\/spenttxouts\/HASH.bin@: the outputs that the inputs of a block
--   spend ("Haskoin.Indexer.Wallet.Rest.Block" reads them). Bitcoin Cash
--   Node has it since 29.1.0.
-- * @\/rest\/headers\/1\/HASH.bin@: the header of a block, when the
--   node's chain holds it. Both programs take this form of the path.
-- * @\/rest\/tx\/TXID.bin@: a transaction, which both programs look for in
--   their mempool first.
-- * @\/rest\/getutxos\/TXID-N\/....bin@: outputs that the node's chain
--   has not spent, up to 15 a request, without the mempool: an output that
--   only a transaction of the mempool spends is still given.
--
-- 'spentCoins' looks up the outputs that a transaction of the mempool
-- spends with the last two: in the node's chain, then in the transactions
-- of its mempool.
--
-- == What a 404 says
--
-- Both programs answer 404 with a line of text for what they do not have:
-- a height above their chain (@Block height out of range@), a block they
-- never had (@... not found@), a block they deleted
-- (@... not available (pruned data)@), the spent outputs of a block that
-- was never connected or whose undo data they deleted
-- (@... undo not available@). With @-rest=0@ every path is 404 with no
-- text: 'chainInfo' says so ('restIsOff').
--
-- == The bound of an answer
--
-- Every answer is read into memory whole ("Haskoin.Indexer.Node.Rest.Client"),
-- so a body above a bound is refused before it is read. The two large
-- answers, a block and its spent outputs, go to memory that the caller
-- gives. For a block, and
-- the other answers, the bound is 'largestAnswer': a block has at most 4
-- MB on Bitcoin, and 32 MB on Bitcoin Cash until its adaptive limit grows.
-- The outputs that a block spends have no bound of their own, so the bound
-- of their answer follows from the inputs of the block, which is read
-- first ('spentBytesWhile').
module Haskoin.Indexer.Node.Rest
  ( -- * The calls
    ChainInfo (..),
    chainInfo,
    restIsOff,
    hashAtHeight,
    blockBytes,
    askBlockAhead,
    spentBytesWhile,
    headerOf,
    txOf,
    unspentOf,
    spentCoins,
    largestAnswer,
    largestOutpoints,

    -- * Pure parts
    chainInfoOf,
    hashOf,
    headerFrom,
    txFrom,
    unspentFrom,
    unspentPath,
  )
where

import Control.Monad (forM, replicateM, unless, when)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT)
import Data.Bits (testBit)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Short (toShort)
import Data.Bytewise (Get, decode, encode, getBytes, getLE, remaining, runGet, skip)
import Data.Bytewise.Json (FromJSON (..), eitherDecodeStrict, withObject, (.:), (.:?))
import Data.Containers.ListUtils (nubOrd)
import Data.Int (Int32)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Word (Word64, Word8)
import Foreign.ForeignPtr (ForeignPtr)
import Haskoin.Block.Common (BlockHash, BlockHeader (..), BlockHeight, blockHashToHex)
import Haskoin.Indexer.Kernel.Scan (ScanError (..), scanTx)
import Haskoin.Indexer.Kernel.Sha256 (doubleSha256)
import Haskoin.Indexer.Layers.Outputs (Coin (..))
import Haskoin.Indexer.Node.BlockFiles (compactSize)
import Haskoin.Indexer.Node.Rest.Client (Connection, Failure (..), askAhead, get, getInto, getWhile)
import Haskoin.Indexer.Scan.Record (TxRecord (..))
import Haskoin.Network.Data (KnownChain, Net (..))
import Haskoin.Transaction.Common (OutPoint (..), Satoshi (..), Tx (..), TxHash, TxOut (..), decodeTx, txHashToHex)

-- | What @\/rest\/chaininfo.json@ says of the node's chain.
data ChainInfo = ChainInfo
  { -- | the height of its best block
    blocks :: !BlockHeight,
    best :: !BlockHash,
    -- | Whether the node deletes old blocks: the lowest height from which
    -- it has every block, or 'Nothing' for a node that keeps every block.
    -- It may still have some blocks below that height.
    prunedBelow :: !(Maybe BlockHeight)
  }
  deriving (Eq, Show)

instance FromJSON ChainInfo where
  parseJSON = withObject "chaininfo" $ \info -> do
    blocks <- info .: "blocks"
    best <- info .: "bestblockhash"
    pruned <- info .: "pruned"
    height <- info .:? "pruneheight"
    pure ChainInfo {blocks, best, prunedBelow = if pruned then Just (fromMaybe 0 height) else Nothing}

-- | The largest answer that the indexer takes, but for spent outputs: 256
-- MiB, a block of Bitcoin Cash eight times the 32 MB of today. A larger
-- block is refused as too large: a refusal that stops wallet mode, never a
-- wrong answer. The bound is then a constant to raise.
largestAnswer :: Int
largestAnswer = 256 * 1024 * 1024

-- | The most outpoints of one request of @\/rest\/getutxos@: 15 in both
-- programs (@MAX_GETUTXOS_OUTPOINTS@).
largestOutpoints :: Int
largestOutpoints = 15

-- | What the node's chain is now.
chainInfo :: Connection -> IO (Either Failure ChainInfo)
chainInfo connection = (>>= chainInfoOf) <$> get connection 65536 "/rest/chaininfo.json"

-- | The chain info from its JSON.
chainInfoOf :: ByteString -> Either Failure ChainInfo
chainInfoOf = either (Left . Unreadable . ("the chain info: " <>)) Right . eitherDecodeStrict

-- | Whether a failure of 'chainInfo' says that the node runs without
-- @-rest=1@: its HTTP server then answers every path of REST with 404 and
-- no text, where the REST interface always has @chaininfo@.
restIsOff :: Failure -> Bool
restIsOff = \case
  NotFound words' -> T.null words'
  _ -> False

-- | The hash of the block of the node's chain at a height: 'NotFound' above
-- its best block.
hashAtHeight :: Connection -> BlockHeight -> IO (Either Failure BlockHash)
hashAtHeight connection height = (>>= hashOf) <$> get connection 32 ("/rest/blockhashbyheight/" <> C.pack (show height) <> ".bin")

-- | A hash from its 32 bytes, in the order of the hash.
hashOf :: ByteString -> Either Failure BlockHash
hashOf bytes
  | BS.length bytes == 32 = either (Left . Unreadable) Right (decode bytes)
  | otherwise = Left (Unreadable ("a hash of " <> show (BS.length bytes) <> " bytes"))

-- | The bytes of a block, as the node keeps it, in the memory that an
-- action gives for so many bytes. Nothing is checked here:
-- "Haskoin.Indexer.Wallet.Rest.Block" checks them.
blockBytes :: (Int -> IO (ForeignPtr Word8)) -> Connection -> BlockHash -> IO (Either Failure ByteString)
blockBytes memory connection hash = getInto memory connection largestAnswer (blockPath hash)

-- | Asks the node for the bytes of a block, which a later 'blockBytes' on
-- the connection reads: the node works on them meanwhile ('askAhead').
askBlockAhead :: Connection -> BlockHash -> IO ()
askBlockAhead connection = askAhead connection . blockPath

blockPath :: BlockHash -> ByteString
blockPath hash = "/rest/block/" <> hex hash <> ".bin"

-- | The outputs that the inputs of a block spend, in the binary form of
-- the node, unchecked, in memory given, as 'blockBytes'. The node looks for
-- them while an action checks the bytes of the block ('getWhile'). The most
-- bytes that the answer may have follow from the block checked: what its
-- inputs can spend ('Haskoin.Indexer.Wallet.Rest.Block.largestSpent').
-- After a refusal of the action, nothing is read.
spentBytesWhile ::
  (Int -> IO (ForeignPtr Word8)) ->
  Connection ->
  (checked -> Int) ->
  BlockHash ->
  IO (Either refusal checked) ->
  IO (Either refusal (checked, Either Failure ByteString))
spentBytesWhile memory connection largest hash = getWhile memory connection largest ("/rest/spenttxouts/" <> hex hash <> ".bin")

-- | The header of a block, if the node's chain holds the block: the node
-- gives no header for a block that it does not know, or that is not in its
-- chain now.
headerOf :: Connection -> BlockHash -> IO (Either Failure (Maybe BlockHeader))
headerOf connection hash = (>>= headerFrom hash) <$> get connection 80 ("/rest/headers/1/" <> hex hash <> ".bin")

-- | The header of an answer of @\/rest\/headers@ for one block of this
-- hash: none, or the 80 bytes of a header whose hash is the one asked.
headerFrom :: BlockHash -> ByteString -> Either Failure (Maybe BlockHeader)
headerFrom hash bytes
  | BS.null bytes = Right Nothing
  | BS.length bytes /= 80 = Left (Unreadable ("a header of " <> show (BS.length bytes) <> " bytes"))
  | doubleSha256 bytes /= encode hash = Left (Unreadable "a header of another block")
  | otherwise = either (Left . Unreadable) (Right . Just) (decode bytes)

-- | A transaction of the node's mempool, or of its chain where the node
-- can find it: its bytes and the transaction, or 'Nothing' when the node
-- does not have it.
txOf :: (KnownChain n) => Connection -> TxHash -> IO (Either Failure (Maybe (ByteString, Tx n)))
txOf connection txid =
  get connection largestAnswer ("/rest/tx/" <> encodeUtf8 (txHashToHex txid) <> ".bin") >>= \case
    Left (NotFound _) -> pure (Right Nothing)
    Left failure -> pure (Left failure)
    Right bytes -> pure (Just . (bytes,) <$> txFrom txid bytes)

-- | A transaction from its bytes, which must be one whole transaction with
-- this id: the scanner checks the bytes and gives the id, as for a block.
txFrom :: (KnownChain n) => TxHash -> ByteString -> Either Failure (Tx n)
txFrom txid bytes = case scanTx bytes of
  Left refused -> Left (Unreadable ("not a transaction: " <> show refused.refusal <> " at byte " <> show refused.offset))
  Right record
    | record.txid /= txid -> Left (Unreadable "a transaction with another id")
    | otherwise -> either (Left . Unreadable) Right (decodeTx bytes)

-- | Each of these outputs that the node's chain has not spent: its amount
-- and its script, or 'Nothing'. In the order of the outpoints, in requests
-- of 'largestOutpoints'.
--
-- The node reads its chain without its mempool, so an output that only a
-- transaction of the mempool spends is given, and an output of a
-- transaction of the mempool is not.
unspentOf :: Connection -> [OutPoint] -> IO (Either Failure [Maybe Coin])
unspentOf connection = fmap (fmap concat . sequence) . mapM ask . chunks
  where
    ask outpoints = (>>= unspentFrom (length outpoints)) <$> get connection largestAnswer (unspentPath outpoints)
    chunks = \case
      [] -> []
      outpoints -> take largestOutpoints outpoints : chunks (drop largestOutpoints outpoints)

-- | The outputs that these outpoints name, where the node has them now:
-- the outputs that its chain has not spent ('unspentOf'), then the
-- outputs of the transactions of its mempool ('txOf' of each parent of an
-- outpoint not found). An outpoint that neither has is left out: its
-- output was spent in the chain, or its transaction left the mempool.
--
-- Both are needed. After a reorganisation, a transaction of a block that
-- left comes back to the mempool, and a child of it in the mempool spends
-- an output that the chain no longer has. An output never changes, so an
-- output found is right; only whether it is found depends on the moment.
spentCoins :: Connection -> [OutPoint] -> IO (Either Failure (Map OutPoint Coin))
spentCoins connection outpoints = runExceptT $ do
  inChain <- ExceptT (unspentOf connection outpoints)
  let found = Map.fromList [(outpoint, coin) | (outpoint, Just coin) <- zip outpoints inChain]
      parents = nubOrd [outpoint.hash | outpoint <- outpoints, Map.notMember outpoint found]
  inMempool <- forM parents $ \txid ->
    -- Only the outputs are read, which every network writes alike: the
    -- rules of Bitcoin read the transaction of any network
    ExceptT (txOf @'Btc connection txid) >>= \case
      Nothing -> pure []
      Just (_, tx) -> pure [(outpoint, coinOf output) | outpoint <- outpoints, outpoint.hash == txid, output <- take 1 (drop (fromIntegral outpoint.index) tx.outputs)]
  pure (Map.union found (Map.fromList (concat inMempool)))
  where
    coinOf output = Coin {value = output.value.get, script = toShort output.script}

-- | The path of @\/rest\/getutxos@ for these outpoints, without the
-- mempool.
unspentPath :: [OutPoint] -> ByteString
unspentPath outpoints = "/rest/getutxos" <> BS.concat ["/" <> encodeUtf8 (txHashToHex outpoint.hash) <> "-" <> C.pack (show outpoint.index) | outpoint <- outpoints] <> ".bin"

-- | The outputs of an answer of @\/rest\/getutxos@ to so many outpoints.
--
-- The answer is the height and the hash of the node's best block, a
-- bitmap with a bit for each outpoint asked, least significant bit first,
-- set for each output that the chain has not spent, and those outputs, in
-- the order of the outpoints: each with 4 bytes that mean nothing, the
-- height of its block in 4 bytes, its amount in 8 and its script, the
-- token prefix of Bitcoin Cash included.
unspentFrom :: Int -> ByteString -> Either Failure [Maybe Coin]
unspentFrom asked = either (Left . Unreadable . ("the unspent outputs: " <>)) Right . runGet answer
  where
    answer :: Get [Maybe Coin]
    answer = do
      _height <- getLE @Int32
      skip 32
      bitmap <- getBytes =<< compactSize
      unless (BS.length bitmap == (asked + 7) `div` 8) $ fail ("a bitmap of " <> show (BS.length bitmap) <> " bytes for " <> show asked <> " outpoints")
      let hits = [testBit (BS.index bitmap (i `div` 8)) (i `mod` 8) | i <- [0 .. asked - 1]]
      count <- compactSize
      when (count /= length (filter id hits)) $ fail (show count <> " outputs for " <> show (length (filter id hits)) <> " bits")
      coins <- replicateM count (skip 8 >> coin)
      left <- remaining
      unless (left == 0) $ fail (show left <> " bytes after the outputs")
      pure (place hits coins)
    coin = do
      value <- getLE @Word64
      script <- getBytes =<< compactSize
      pure Coin {value, script = toShort script}
    place (True : hits) (found : coins) = Just found : place hits coins
    place (False : hits) coins = Nothing : place hits coins
    place _ _ = []

-- | A block hash as the node prints it.
hex :: BlockHash -> ByteString
hex = encodeUtf8 . blockHashToHex
