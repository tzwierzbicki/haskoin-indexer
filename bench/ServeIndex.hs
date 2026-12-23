{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | An index served as the indexer serves it, to a fixed best block and
-- with no node: a tool of the developers, for the standard benchmark
-- (@bench\/standard.py@).
--
-- > serve-index BLOCKS INDEX --best HASH --port PORT [--network NAME] [--host HOST]
--
-- The answers of a benchmark must not change from one run to the next.
-- The program itself follows a node, whose new blocks change them, and
-- whose mempool no later run can have again. This one starts the same
-- follower ("Haskoin.Indexer.Follow"), with its tip layer over the files
-- of the index, stops it at the block of @--best@, and puts the same
-- server, gate, compression and routes over it ("Haskoin.Indexer.Run.Serve").
-- It has no mempool. @\/health@ says that the node is well and that the
-- best block is a minute old, always the same bytes: a report of an old
-- block is an error of status 503. This program makes that report once,
-- and the indexer once a second.
--
-- The start of the follower writes in the folder @follower@ of the index,
-- and folds when the best block is far enough above the settled ones:
-- give it a copy. It runs on the cores of the runtime (@+RTS -N4@).
--
-- It prints a line of JSON when it serves, then one for each line of its
-- standard input: what the process used so far. It ends when its input
-- ends, so that it never outlives the script that started it. The bytes
-- allocated are exact, since a collection comes first; the time of that
-- collection lies between @cpu before@ and @cpu@, so that the time from the
-- @cpu@ of one line to the @cpu before@ of the next has no part of it.
module Main (main) where

import Control.Concurrent (getNumCapabilities)
import Data.Aeson (Value, encode, object, (.=))
import Data.ByteString.Lazy.Char8 qualified as L
import Data.Text qualified as T
import GHC.Stats (GCDetails (..), RTSStats (..), getRTSStats)
import Haskoin.Block.Common (BlockHash, hexToBlockHash)
import Haskoin.Indexer.Audience (Audience (..))
import Haskoin.Indexer.Follow (Follower, describeFollowFailure, followSettings, withFollower, withLayers)
import Haskoin.Indexer.Follow.Node (BlocksFrom (..), NodeState (..), Stage (..))
import Haskoin.Indexer.Layers.Tip (tipBlocks)
import Haskoin.Indexer.Layers (Layers (..))
import Haskoin.Indexer.Networks (networkNamed)
import Haskoin.Indexer.Node.BlocksFolder (openBlocksFolder)
import Haskoin.Indexer.Node.Rpc (NodeFacts (..))
import Haskoin.Indexer.Run.Caller (Tell (..))
import Haskoin.Indexer.Run.Serve (Listen (..), Work (..), serveBeside, withPort)
import Haskoin.Indexer.Settled.Index (settingsFor)
import Haskoin.Indexer.Web.Answers (NodeAnswers (..), followedSource, layerTips, noNode)
import Haskoin.Indexer.Web.Application (application)
import Haskoin.Indexer.Web.Compress (compressed)
import Haskoin.Indexer.Web.Gate (newGate, turnsOn)
import Haskoin.Indexer.Web.Health (Moment (..), Tips (..), defaultHealthLimits)
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Network.Constants (KnownNetwork, SomeNetwork (..), btc, withNetwork)
import Haskoin.Network.Data (Network)
import System.CPUTime (getCPUTime)
import System.Environment (getArgs)
import System.Exit (die)
import System.IO (BufferMode (..), hPutStrLn, hSetBuffering, isEOF, stderr, stdout)
import System.Mem (performMajorGC)
import Text.Read (readMaybe)

-- | What the command line asks.
data Options = Options
  { blocks :: FilePath,
    index :: FilePath,
    net :: SomeNetwork,
    best :: Maybe BlockHash,
    address :: String,
    listenAt :: Maybe Int
  }

main :: IO ()
main = do
  options <- maybe (die usage) pure . parseOptions =<< getArgs
  -- The lines go to a pipe, which the script reads one by one
  hSetBuffering stdout LineBuffering
  -- The network of the options is opened here, once: the follower is typed by it
  withNetwork options.net (serveOn options)
  where
    usage = "serve-index BLOCKS INDEX --best HASH --port PORT [--network NAME] [--host HOST]"

-- | Serves the index of the options, on the node's files of a network,
-- until the standard input ends.
serveOn :: (KnownNetwork n) => Options -> Network n -> IO ()
serveOn options network = do
  port <- maybe (die "--port is missing") pure options.listenAt
  best <- maybe (die "--best is missing") pure options.best
  node <- openBlocksFolder network options.blocks
  withPort tell options.address port $ \socket -> do
    served <- withFollower (followSettings (settingsFor options.index)) node (Just best) $ \follower -> do
      gate <- newGate . turnsOn =<< getNumCapabilities
      answers <- wellNode network follower
      source <- followedSource network answers follower
      tips <- withLayers follower (\layers -> pure (layerTips layers, length (tipBlocks layers.tip)))
      let ready = L.putStrLn (encode (object ["serving" .= (fst tips).height, "tip blocks" .= snd tips]))
      serveBeside
        tell
        Listen {socket, host = options.address, port, ready}
        -- No signal: the end of the input closes the server
        (\_ -> pure ())
        Work {run = Just () <$ answerLines, halt = \_ -> pure ()}
        (compressed (application tell.logged defaultLimits gate source))
    either (die . describeFollowFailure) (const (pure ())) served

-- | Where the lines of the server go: the standard error, as the standard
-- output holds JSON only.
tell :: Tell
tell = Tell {said = hPutStrLn stderr, warned = hPutStrLn stderr, logged = hPutStrLn stderr, audience = ProgramUser}

-- | What the answers ask of a node that is well, at the moment a minute
-- after the best block of the follower: see the head of the module.
wellNode :: (KnownNetwork n) => Network n -> Follower n -> IO (NodeAnswers n)
wellNode network follower = do
  tips <- withLayers follower (pure . layerTips)
  let moment =
        Moment
          { from = FromBlockFiles,
            limits = defaultHealthLimits,
            network,
            version = "0.1.0",
            now = fromIntegral tips.blockTime + 60,
            node = NodeState {stage = Following, facts = Just NodeFacts {connections = 10, headers = tips.height, initial = False}, held = 0, primed = True}
          }
  pure (noNode defaultHealthLimits network "") {moment = pure moment}

-- | Prints what the process used so far for each line of the standard
-- input, until it ends.
answerLines :: IO ()
answerLines = do
  ended <- isEOF
  if ended then pure () else getLine >> used >>= L.putStrLn . encode >> answerLines

-- | What the process used so far: see the head of the module.
used :: IO Value
used = do
  before <- getCPUTime
  performMajorGC
  after <- getCPUTime
  stats <- getRTSStats
  pure $
    object
      [ "cpu before" .= inSeconds before,
        "cpu" .= inSeconds after,
        "allocated bytes" .= stats.allocated_bytes,
        "collections" .= stats.gcs,
        "major collections" .= stats.major_gcs,
        "collector cpu" .= (fromIntegral stats.gc_cpu_ns / 1e9 :: Double),
        "live bytes" .= stats.gc.gcdetails_live_bytes,
        "heap bytes" .= stats.max_mem_in_use_bytes
      ]
  where
    inSeconds picoseconds = fromIntegral picoseconds / 1e12 :: Double

-- | The options of a command line.
parseOptions :: [String] -> Maybe Options
parseOptions (blocks : index : rest) = go Options {blocks, index, net = SomeNetwork btc, best = Nothing, address = "127.0.0.1", listenAt = Nothing} rest
  where
    go options = \case
      [] -> Just options
      "--network" : name : more -> networkNamed name >>= \net -> go options {net} more
      "--best" : hash : more -> hexToBlockHash (T.pack hash) >>= \found -> go options {best = Just found} more
      "--host" : address : more -> go options {address} more
      "--port" : port : more -> readMaybe port >>= \number -> go options {listenAt = Just number} more
      _ -> Nothing
parseOptions _ = Nothing
