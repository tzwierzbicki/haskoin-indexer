{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- | The stage of the one-minute blocks of Bitcoin Cash: blocks dated
-- across the switch (CHIP-2025-03), then a longer branch from below the
-- switch whose blocks reach its time later, so that the switch moves up;
-- at each step both servers are asked every block from below the first
-- switch to the best, with its subsidy.
--
-- Bitcoin Cash Node 29.2.0 has no rule of one-minute blocks: it takes the
-- blocks of the full subsidy, and only the servers are compared. It takes
-- back 10 blocks at most from a peer (@-maxreorgdepth@), and refuses a
-- block more than 2 hours ahead of its clock, which follows the blocks.
-- At the end, the blocks of 2027 leave the chain, for two blocks of today:
-- a later stage on the node, as that of @hw@ ("Trial.Hw"), mines at the
-- clock of now.
module Trial.Cash.FasterBlocks
  ( fasterBlocksStage,
  )
where

import Control.Monad (forM)
import Data.Bytewise.Json (Value (..), decodeStrict)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Haskoin.Indexer.Node.Rpc (Rpc)
import Trial.Ask (Reply (..), Request, Source (..), ask, get)
import Trial.Cash.Chain
import Trial.Cash.Kit (newKit)
import Trial.Cash.Tx (blockInterval)
import Trial.Chain (chainFacts)
import Trial.Env
import Trial.Options (Ports (..))
import Trial.Requests (Facts (..))
import Trial.Rpc (callNode, field, integer, items, maybeField, quit, shown)

-- | The time of the switch of Bitcoin Cash to one-minute blocks
-- (2027-05-15 12:00 UTC): a chain switches at its first block whose
-- median time past is this time or later, and every block above it pays a
-- tenth of the subsidy. Neither server can be given another time for
-- regtest.
fasterBlocksTime :: Integer
fasterBlocksTime = 1810382400

-- | A block of the miner on its tip at a time, given to the node.
dated :: Chain -> Integer -> IO Mined
dated chain when' = do
  -- the chain adds the interval
  setTime chain (when' - blockInterval)
  extend chain Nothing []

-- | Blocks across the switch to one-minute blocks, a branch that moves the
-- switch up, and their removal: see the head of the module.
fasterBlocksStage :: Env -> Rpc -> IO ()
fasterBlocksStage env miner = do
  best <- rpc env "getbestblockhash" []
  median <- integer . field "mediantime" <$> rpc env "getblockheader" [best]
  if median >= fasterBlocksTime
    then say "the chain is past the switch to one-minute blocks already: no stage of it"
    else crossSwitch env miner

-- | The steps of the stage.
crossSwitch :: Env -> Rpc -> IO ()
crossSwitch env miner = do
  chain <- newKit miner >>= resumedChain miner env.node
  today <- tipOf chain
  -- 26 blocks 600 s apart: the 18th is dated at the switch, and the 23rd,
  -- whose median time past is the time of the block 5 below it, switches
  first <- forM [0 .. 25] $ \i -> dated chain (fasterBlocksTime + 600 * (i - 17))
  bothAtBest env
  let low = (first !! 0).height - 1
  compareSubsidies env "one-minute blocks" low True
  -- A branch of 20 blocks from the 17th, 60 s apart from 600 s before the
  -- switch: it replaces 9 blocks, and its 15th block switches, the first
  -- whose 11 times hold 6 at or after the switch
  let fork = first !! 16
  checkout chain fork
  branch <- forM [0 .. 19] $ \k -> dated chain (fasterBlocksTime - 600 + 60 * (k + 1))
  bothAtBest env
  say
    ( "blocks "
        <> shown (first !! 0).height
        <> " to "
        <> shown (first !! 25).height
        <> " crossed the switch, and a branch of "
        <> shown (length branch)
        <> " blocks from block "
        <> shown fork.height
        <> " replaced the "
        <> shown (length first - 17)
        <> " above it"
    )
  compareSubsidies env "one-minute blocks, after a reorganisation" low True
  checkout chain today
  _ <- rpc env "invalidateblock" [String (first !! 0).hash]
  now <- floor <$> getPOSIXTime
  back <- forM [0, 1] $ \k -> dated chain (now + k)
  _ <- rpc env "setmocktime" [Number 0]
  _ <- callNode miner "setmocktime" [Number 0]
  bothAtBest env
  say ("blocks " <> shown (first !! 0).height <> " to " <> shown (branch !! 19).height <> " left the chain, for " <> shown (length back) <> " blocks of today")
  compareSubsidies env "one-minute blocks taken back" low False

-- | Asks both servers the blocks from a height to the best, with the
-- stale blocks of the chain.
compareSubsidies :: Env -> Text -> Int -> Bool -> IO ()
compareSubsidies env stage low switch = do
  asked <- subsidyRequests env low switch
  facts <- chainFacts env
  compareStage env stage asked facts.stale False

-- | The blocks from a height to the best, whole and without their
-- transactions, and /health, which says the switch in its limit of the
-- age of the best block. Prints the height where the subsidy that
-- haskoin-store gives falls to a tenth, and ends the run if it does
-- nowhere while the chain has the switch.
subsidyRequests :: Env -> Int -> Bool -> IO [Request]
subsidyRequests env low switch = do
  top <- fromInteger . integer <$> rpc env "getblockcount" []
  let g = get "faster blocks" . T.encodeUtf8
      heights from to = T.intercalate "," (map shown [from .. to])
      asked =
        map g ["/block/best", "/block/best?notx=true", "/block/latest", "/block/latest?notx=true", "/health"]
          <> concat [[g ("/block/heights?heights=" <> heights i (min (i + 24) top) <> notx) | notx <- ["&notx=true", ""]] | i <- [low, low + 25 .. top]]
  reply <- ask env.asker FromLoopback env.ports.store (g ("/block/heights?notx=true&heights=" <> heights low top))
  let blocks = maybe [] items (decodeStrict reply.body)
      subsidies = [(integer (field "height" b), integer (field "subsidy" b)) | b <- blocks, fromMaybe (Bool True) (maybeField "mainchain" b) == Bool True]
      switched = [h | ((_, before), (h, after)) <- zip subsidies (drop 1 subsidies), after * 10 == before]
      nowhere = "haskoin-store gives no block of " <> shown low <> " to " <> shown top <> " a tenth of the subsidy of the block before it"
  case switched of
    h : _ -> say ("haskoin-store gives a tenth of the subsidy from block " <> shown h <> " on")
    [] -> if switch then quit (T.unpack nowhere) else say nowhere
  pure asked
