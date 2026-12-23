{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Managed.Sync
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The wait for the node of the indexer: for its RPC, and for the chain
-- that it downloads the first time.
--
-- == The problem
--
-- The first build reads every block of the chain from the node's files,
-- and takes the chain as the files hold it then. A node that the indexer
-- has just started has no block: it downloads and checks the chain, for
-- hours on mainnet. An index built meanwhile would hold the first blocks
-- only, and the follower would then read the rest block by block.
--
-- == The design
--
-- 'awaitChain' asks the node every 2 seconds how far it is
-- (@getblockchaininfo@), and returns when the node says that its first
-- download is over. It gives a line at each new hundredth of the chain,
-- by the node's own measure of its progress, which counts the
-- transactions and not the blocks: the first blocks are almost empty.
-- A node of regtest downloads nothing, and says for ever that its first
-- download goes on while its best block is old: the wait is over at
-- once for it.
--
-- Only a first build waits. Once the index is there, the indexer serves
-- what it has while the node catches up, and @\/health@ says how old its
-- best block is, as with a node that the user runs.
--
-- 'readiness' is what the start of the node asks of the RPC
-- ("Haskoin.Indexer.Managed.Node"): both programs answer every call
-- with the error -28 and what they are doing while they load their files.
--
-- A release of Bitcoin Cash Node past its date of expiry refuses every
-- call but @stop@ ('expired'), and the indexer never starts its node with
-- @expire=0@. Such a node cannot tell how far it is, and the indexer
-- could wait for ever: 'awaitChain' ends then, and the program says what
-- to do ('expiredAtFirstStart').
module Haskoin.Indexer.Managed.Sync
  ( -- * The RPC of a node that starts
    readiness,

    -- * The first download of the chain
    ChainState (..),
    chainState,
    chainStateOf,
    downloaded,
    percentOf,
    describeChainState,
    awaitChain,
    expiredAtFirstStart,
  )
where

import Control.Concurrent (threadDelay)
import Data.Bytewise.Json (Value, parseEither, withObject, (.:))
import Data.Text qualified as T
import Haskoin.Indexer.Audience (Audience (ProgramUser))
import Haskoin.Indexer.Follow.Node (RunBy (..), updateAdvice)
import Haskoin.Indexer.Managed.Node (Readiness (..))
import Haskoin.Indexer.Networks (NetworkFacts (..), factsOf)
import Haskoin.Indexer.Node.Rpc (Rpc, RpcFailure (..), call, expired)
import Haskoin.Network.Data (Network)

-- | Whether the RPC of a node answers, and what the node does when it
-- loads its files.
readiness :: Rpc -> IO Readiness
readiness rpc =
  call rpc "getblockchaininfo" [] >>= \case
    Right _ -> pure Ready
    -- The error of a node that warms up
    Left (NodeError (-28) what) -> pure (Warming (T.unpack what))
    -- Any other error is an answer of a node that has loaded
    Left (NodeError _ _) -> pure Ready
    Left _ -> pure Silent

-- | How far a node is with its chain.
data ChainState = ChainState
  { -- | the height of its best block
    blocks :: !Int,
    -- | the height of its best header
    headers :: !Int,
    -- | the part of the chain that it has checked, from 0 to 1, by its
    -- own estimate
    progress :: !Double,
    -- | whether it says that its first download goes on
    initial :: !Bool
  }
  deriving (Eq, Show)

-- | How far the node is, as it says.
chainState :: Rpc -> IO (Either RpcFailure ChainState)
chainState rpc = (>>= chainStateOf) <$> call rpc "getblockchaininfo" []

-- | How far a node is, from its answer to @getblockchaininfo@.
chainStateOf :: Value -> Either RpcFailure ChainState
chainStateOf = either (Left . Unreadable) Right . parseEither (withObject "info" (\info -> ChainState <$> info .: "blocks" <*> info .: "headers" <*> info .: "verificationprogress" <*> info .: "initialblockdownload"))

-- | Whether a node of a network has the chain: its first download is
-- over, or the network is regtest, which has none.
downloaded :: Network n -> ChainState -> Bool
downloaded network state = (factsOf network).regtest || not state.initial

-- | The hundredths of the chain that a node has checked, rounded down:
-- 100 only when it has all of it.
percentOf :: ChainState -> Int
percentOf state = max 0 (min 100 (floor (state.progress * 100)))

-- | The line that says how far a node is.
describeChainState :: ChainState -> String
describeChainState state = "The node has checked " <> show (percentOf state) <> "% of the chain, up to block " <> show state.blocks <> " of " <> show state.headers <> "."

-- | Waits until a node of a network has the chain, and gives a line for
-- each new hundredth: the state of the node at the end, and whether
-- there was a wait. A node that has the chain already gives no line. An
-- RPC that does not answer is asked again: the indexer starts its node
-- again when it ends. 'Nothing' for a node past its date of expiry,
-- which answers no call.
awaitChain :: Network n -> Rpc -> (String -> IO ()) -> IO (Maybe (Bool, ChainState))
awaitChain network rpc tell = go Nothing
  where
    go said =
      chainState rpc >>= \case
        Right state
          | downloaded network state -> pure (Just (said /= Nothing, state))
          | said /= Just (percentOf state) -> tell (describeChainState state) >> pause >> go (Just (percentOf state))
        Left failure | expired failure -> pure Nothing
        _ -> pause >> go said
    pause = threadDelay 2000000

-- | What the indexer says when its node is past its date of expiry
-- before the first build.
expiredAtFirstStart :: String
expiredAtFirstStart = "The node refuses every call of the indexer: its release of Bitcoin Cash Node is past its date of expiry, and the indexer cannot build its index without it. " <> updateAdvice (RunByIndexer ProgramUser)
