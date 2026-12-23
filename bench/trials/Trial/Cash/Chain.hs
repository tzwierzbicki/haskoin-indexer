{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- | The blocks of the chain of Bitcoin Cash of a trial: the miner builds
-- and checks each one, and the node that both servers follow (the
-- recorder) gets it as a node gets a block from a peer, by
-- @submitheader@ and @submitblock@. The generator of the test data
-- ("Trial.Cash.TestData") makes its chain with it too, and keeps the
-- recorder's files.
--
-- The miner can leave its best chain for another branch ('checkout'), so
-- the trial can make competing blocks. The recorder is never told which
-- one is valid. The chain notes the order in which the recorder got the
-- blocks and connected them ('Chain.received', 'Chain.connected'), which
-- the description of the test data needs. After each delivery, the chain
-- runs what its maker asks ('Chain.delivered'): the trial waits there
-- until both servers have the block, so that they see each case, stale
-- blocks included.
module Trial.Cash.Chain
  ( Mined (..),
    Chain (..),
    newChain,
    resumedChain,
    noteCase,
    tick,
    setTime,
    mine,
    mineFromMempool,
    checkout,
    announce,
    deliver,
    extend,
    fillTo,
    mature,
    tipOf,
    land,
  )
where

import Control.Monad (forM_, unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Bytewise.Json (Value (..))
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Haskoin.Block.Common (Block (..))
import Haskoin.Indexer.Node.Rpc (Rpc)
import Haskoin.Transaction.Common (Satoshi (..), Tx (..), TxOut (..))
import Haskoin.Util (decodeHex, encodeHex)
import Trial.Cash.Kit
import Trial.Cash.Tx
import Trial.Rpc (callNode, field, firstOf, integer, items, maybeField, quit, text)

-- | A block of the chain.
data Mined = Mined
  { hash :: !Text,
    height :: !Int,
    previous :: !Text,
    raw :: !ByteString,
    -- | its first output, for the blocks that the chain mined
    coinbase :: !(Maybe Coin)
  }

-- | The chain that the miner builds, and what it has delivered.
data Chain = Chain
  { miner :: !Rpc,
    recorder :: !Rpc,
    kit :: !Kit,
    -- | the time of the last block
    time :: !(IORef Integer),
    blocks :: !(IORef (Map Text Mined)),
    -- | the tip of the miner
    tip :: !(IORef Mined),
    -- | the coinbase of each height, of the blocks mined as the main chain
    coinbases :: !(IORef (Map Int Coin)),
    -- | where each special case is, by heights
    cases :: !(IORef [([Int], Text)]),
    -- | the hashes of the blocks that the recorder got, in the order it
    -- got them
    received :: !(IORef [Text]),
    -- | the hashes of the blocks that the recorder connected, in the order
    -- it first connected them, from the tip where the chain started
    connected :: !(IORef [Text]),
    -- | what to do once the recorder has blocks: decided before they go
    delivered :: !(IO (IO ()))
  }

-- | A chain from the genesis block of the miner, at the first time of the
-- test data, that runs an action decided before each delivery after it.
newChain :: Rpc -> Rpc -> Kit -> IO (IO ()) -> IO Chain
newChain miner recorder kit delivered = do
  genesisHash <- text <$> callNode miner "getblockhash" [Number 0]
  raw <- rawBlock miner genesisHash
  fresh miner recorder kit delivered Mined {hash = genesisHash, height = 0, previous = "", raw, coinbase = Nothing} firstBlockTime

-- | A chain whose tip is the miner's best block, with nothing to do after
-- a delivery: the chain of the later stages of a run.
resumedChain :: Rpc -> Rpc -> Kit -> IO Chain
resumedChain miner recorder kit = do
  best <- text <$> callNode miner "getbestblockhash" []
  header <- callNode miner "getblockheader" [String best]
  raw <- rawBlock miner best
  let tip = Mined {hash = best, height = fromInteger (integer (field "height" header)), previous = maybe "" text (maybeField "previousblockhash" header), raw, coinbase = Nothing}
  now <- floor <$> getPOSIXTime
  fresh miner recorder kit (pure (pure ())) tip now

-- | The bytes of a block of a node.
rawBlock :: Rpc -> Text -> IO ByteString
rawBlock node hash = fromMaybe (error "not hex") . decodeHex . text <$> callNode node "getblock" [String hash, Number 0]

-- | A chain of a tip and a time.
fresh :: Rpc -> Rpc -> Kit -> IO (IO ()) -> Mined -> Integer -> IO Chain
fresh miner recorder kit delivered tip0 time0 = do
  time <- newIORef time0
  blocks <- newIORef (Map.singleton tip0.hash tip0)
  tip <- newIORef tip0
  coinbases <- newIORef Map.empty
  cases <- newIORef []
  received <- newIORef []
  connected <- newIORef [tip0.hash]
  pure Chain {miner, recorder, kit, time, blocks, tip, coinbases, cases, received, connected, delivered}

-- | Notes a special case of the chain, at the heights of its blocks.
noteCase :: Chain -> Text -> [Mined] -> IO ()
noteCase chain description blocks = modifyIORef' chain.cases (<> [(Set.toAscList (Set.fromList (map (.height) blocks)), description)])

-- | The tip of the miner.
tipOf :: Chain -> IO Mined
tipOf chain = readIORef chain.tip

-- | Sets the time of the last block: the next one comes 'blockInterval'
-- after it.
setTime :: Chain -> Integer -> IO ()
setTime chain = writeIORef chain.time

-- | The time of the next block, set on the miner's clock.
tick :: Chain -> IO Integer
tick chain = do
  modifyIORef' chain.time (+ blockInterval)
  now <- readIORef chain.time
  _ <- callNode chain.miner "setmocktime" [Number (fromInteger now)]
  pure now

-- | One more block on the miner's tip, with transactions after its
-- coinbase in the order of their ids, which the recorder does not get yet.
-- The coinbase pays the subsidy alone, to a lock or the usual one of its
-- height: the fees of the block are lost. Of the main chain or not.
mine :: Chain -> Maybe Lock -> [CashTx] -> Bool -> IO Mined
mine chain lock txs main = do
  now <- tick chain
  tip <- tipOf chain
  let height = tip.height + 1
      paid = fromMaybe (chain.kit.usualKinds !! (height `mod` length chain.kit.usualKinds)) lock
      block = buildBlock tip.hash height now paid.script txs
  refusal <- callNode chain.miner "submitblock" [String (encodeHex (blockBytes block))]
  unless (refusal == Null) $ quit ("the miner refused block " <> show height <> ": " <> show refusal)
  minedAs chain block height paid main

-- | A block that the miner builds from its mempool, which must hold these
-- transactions alone. Its coinbase claims their fees.
mineFromMempool :: Chain -> Lock -> [CashTx] -> IO Mined
mineFromMempool chain lock txs = do
  _ <- tick chain
  forM_ txs $ \tx -> callNode chain.miner "sendrawtransaction" [String (txHex tx)]
  hashes <- items <$> callNode chain.miner "generatetoaddress" [Number 1, String (fromMaybe (error "a lock of no address") lock.address)]
  block <- firstOf "the miner made no block" hashes >>= fmap parseBlock . rawBlock chain.miner . text
  when (sort (map txid (drop 1 block.txs)) /= sort (map txid txs)) $ quit "the miner did not take exactly the transactions given"
  tip <- tipOf chain
  minedAs chain block (tip.height + 1) lock True

-- | A new tip of the miner, and of the main chain or not.
minedAs :: Chain -> CashBlock -> Int -> Lock -> Bool -> IO Mined
minedAs chain block height lock main = do
  first <- firstOf "a block with no coinbase" block.txs
  paid <- firstOf "a coinbase with no output" first.outputs
  let coinbase = Coin {txid = txid first, vout = 0, amount = toInteger paid.value.get, lock, token = Nothing}
      mined = Mined {hash = blockId block, height, previous = previousId block, raw = blockBytes block, coinbase = Just coinbase}
  best <- text <$> callNode chain.miner "getbestblockhash" []
  tip <- tipOf chain
  when (best /= mined.hash || mined.previous /= tip.hash) $ quit "the new block is not the tip of the miner"
  modifyIORef' chain.blocks (Map.insert mined.hash mined)
  writeIORef chain.tip mined
  when main $ modifyIORef' chain.coinbases (Map.insert height coinbase)
  pure mined

-- | Makes a block mined before the tip of the miner again.
checkout :: Chain -> Mined -> IO ()
checkout chain target = do
  blocks <- readIORef chain.blocks
  tip <- tipOf chain
  let back b = blocks Map.! b.previous
      -- walk both back to the block they share, with the last block left
      shared here there passed
        | here.hash == there.hash = (here, passed)
        | here.height >= there.height = shared (back here) there (Just here)
        | otherwise = shared here (back there) passed
      (common, left) = shared tip target Nothing
  forM_ left $ \l -> callNode chain.miner "invalidateblock" [String l.hash]
  when (target.hash /= common.hash) $ () <$ callNode chain.miner "reconsiderblock" [String target.hash]
  best <- text <$> callNode chain.miner "getbestblockhash" []
  when (best /= target.hash) $ quit "the miner did not move to the block asked"
  writeIORef chain.tip target

-- | Gives the recorder the headers alone, as a peer does before the blocks.
announce :: Chain -> [Mined] -> IO ()
announce chain = mapM_ (\b -> callNode chain.recorder "submitheader" [String (encodeHex (B.take 80 b.raw))])

-- | Gives the recorder blocks, in this order, its clock at the chain's.
deliver :: Chain -> [Mined] -> IO ()
deliver chain blocks = do
  after <- chain.delivered
  forM_ blocks $ \block -> do
    now <- readIORef chain.time
    _ <- callNode chain.recorder "setmocktime" [Number (fromInteger now)]
    answer <- callNode chain.recorder "submitblock" [String (encodeHex block.raw)]
    -- inconclusive: stored, not connected
    unless (answer `elem` [Null, String "inconclusive"]) $ quit ("the recorder refused block " <> show block.height <> ": " <> show answer)
    modifyIORef' chain.received (<> [block.hash])
    noteConnected chain
  after

-- | Notes the blocks that just joined the best chain of the recorder: those
-- from its best block back to one it connected before. A block that the
-- chain did not make ends the walk.
noteConnected :: Chain -> IO ()
noteConnected chain = do
  best <- text <$> callNode chain.recorder "getbestblockhash" []
  blocks <- readIORef chain.blocks
  before <- Set.fromList <$> readIORef chain.connected
  let walk hash
        | Set.member hash before = []
        | Just block <- Map.lookup hash blocks = hash : walk block.previous
        | otherwise = []
  modifyIORef' chain.connected (<> reverse (walk best))

-- | Mines one block of the main chain and delivers it.
extend :: Chain -> Maybe Lock -> [CashTx] -> IO Mined
extend chain lock txs = do
  block <- mine chain lock txs True
  deliver chain [block]
  pure block

-- | Mines and delivers blocks with a coinbase only, up to a height.
fillTo :: Chain -> Int -> IO ()
fillTo chain height = do
  tip <- tipOf chain
  when (tip.height < height) (extend chain Nothing [] >> fillTo chain height)

-- | The coinbase of the main chain at a height, spendable in the next block.
mature :: Chain -> Int -> IO Coin
mature chain height = do
  tip <- tipOf chain
  when (tip.height + 1 - height < coinbaseMaturity) $ quit ("the coinbase of block " <> show height <> " is not mature")
  (Map.! height) <$> readIORef chain.coinbases

-- | A block of the miner on its tip, with these transactions, made now and
-- given to the recorder, whose clock stays the clock of now.
land :: Chain -> [CashTx] -> IO Mined
land chain txs = do
  now <- floor <$> getPOSIXTime
  -- the chain adds the interval
  setTime chain (now - blockInterval)
  block <- mine chain Nothing txs True
  answer <- callNode chain.recorder "submitblock" [String (encodeHex block.raw)]
  unless (answer `elem` [Null, String "inconclusive"]) $ quit ("the node refused block " <> T.unpack block.hash <> ": " <> show answer)
  pure block
