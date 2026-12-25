{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The REST interface of a node, served in the test process: it answers
-- as Bitcoin Core or Bitcoin Cash Node answered for the chain of a regtest
-- fixture, from the bytes of the fixture's blocks and the answers recorded
-- in @test\/data\/rest@ (its README says how).
--
-- A test chooses what the node holds, a t'View' of its chain, and may
-- change it between two requests, or make the node fail at a path: close
-- the connection, cut an answer, or keep silent. The server is Warp, an
-- HTTP server that shares no code with the client under test.
module Haskoin.Indexer.RestNode
  ( -- * The answers of the recorded nodes
    RestChain (..),
    loadRestChain,
    hashOfHeight,
    withoutSpent,

    -- * What the node holds
    View (..),
    mainView,
    nodeAnswer,

    -- * The server
    Answer (..),
    Server (..),
    withServer,
    withNodeOf,
    withResettingNode,
  )
where

import Control.Concurrent.Async (withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (bracket)
import Control.Monad (unless)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as BL
import Data.Bytewise (encode)
import Data.Bytewise.Json (FromJSON (..), Value, eitherDecodeStrict, object, withObject, (.:), (.=))
import Data.Bytewise.Json qualified as Json
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8, encodeUtf8)
import Data.Vector qualified as V
import Haskoin.Block.Common (BlockHash, blockHashToHex)
import Haskoin.Indexer.Backoff (backstop, hang)
import Haskoin.Indexer.Hex (blockHash, hex, txHash)
import Haskoin.Indexer.RegtestData
import Haskoin.Network.Data (Net)
import Haskoin.Transaction.Common (OutPoint (..), TxHash, txHashToHex)
import Network.HTTP.Types (mkStatus)
import Network.Socket (Family (AF_INET), SockAddr (SockAddrInet), SocketOption (Linger), SocketType (Stream), StructLinger (..), accept, bind, close, defaultProtocol, listen, setSockOpt, socket, socketPort, tupleToHostAddress)
import Network.Socket.ByteString (recv, sendAll)
import Network.Wai (Response, rawPathInfo, responseLBS, responseRaw)
import Network.Wai.Handler.Warp (defaultSettings, setOnClose, setOnOpen, testWithApplicationSettings)
import Text.Read (readMaybe)

-- | What the recorded node answered for the chain of a fixture.
data RestChain (n :: Net) = RestChain
  { fixture :: Fixture n,
    -- | the main chain, from height 0
    chain :: [NodeBlock],
    -- | the stale blocks, as @stale.json@ has them
    stale :: [NodeBlock],
    -- | the bytes of every block of the block files
    blocks :: Map BlockHash ByteString,
    -- | the answer of @\/rest\/spenttxouts@ for each block of the main
    -- chain and each stale block that the node connected
    spent :: Map BlockHash ByteString,
    -- | the chain info, as the node gave it
    chainInfo :: Value,
    -- | the outpoints of the recorded @\/rest\/getutxos@, and its answer
    unspentAsked :: [OutPoint],
    unspentAnswer :: ByteString
  }

-- | The recorded answers of @test\/data\/rest@.
data Recorded = Recorded [Text] [(Text, Text)] Value [(Text, Int)] Text

instance FromJSON Recorded where
  parseJSON = withObject "recorded" $ \recorded -> do
    staleSpent <- recorded .: "stale" >>= mapM (withObject "stale" (\one -> (,) <$> one .: "hash" <*> one .: "spent"))
    samples <- recorded .: "samples"
    unspent <- samples .: "getutxos"
    Recorded
      <$> recorded .: "chain"
      <*> pure staleSpent
      <*> samples .: "chaininfo"
      <*> (unspent .: "outpoints" >>= mapM pair)
      <*> unspent .: "answer"
    where
      pair value =
        parseJSON value >>= \case
          [txid, index] -> (,) <$> parseJSON txid <*> parseJSON index
          _ -> fail "an outpoint is a pair"

-- | The answers of the node of a fixture: Bitcoin Core for
-- 'bitcoinRegtest', Bitcoin Cash Node for 'cashRegtest'.
loadRestChain :: Fixture n -> IO (RestChain n)
loadRestChain fixture = do
  chain <- loadChainFrom fixture
  stale <- loadStaleFrom fixture
  blocks <- Map.mapKeys blockHash <$> loadBlocksFrom fixture
  let file = if fixture.folder == bitcoinRegtest.folder then "test/data/rest/core-spent.json" else "test/data/rest/bchn-spent.json"
  Recorded chainSpent staleSpent chainInfo outpoints answer <- either fail pure . eitherDecodeStrict =<< BS.readFile file
  pure
    RestChain
      { fixture,
        chain,
        stale,
        blocks,
        spent = Map.fromList ([(blockHash node.hash, hex one) | (node, one) <- zip chain chainSpent] <> [(blockHash hash, hex one) | (hash, one) <- staleSpent]),
        chainInfo,
        unspentAsked = [OutPoint {hash = txHash txid, index = fromIntegral index} | (txid, index) <- outpoints],
        unspentAnswer = hex answer
      }

-- | The hash of the block of the main chain at a height.
hashOfHeight :: RestChain n -> Int -> BlockHash
hashOfHeight rest height = blockHash (hashAt rest.chain height)

-- | The answers of a node that does not have the spent outputs of a
-- block.
withoutSpent :: BlockHash -> RestChain n -> RestChain n
withoutSpent hash rest = rest {spent = Map.delete hash rest.spent}

-- | What the node holds: the hash of its block at each height, from 0, the
-- height below which it deleted its blocks, and the transactions of its
-- mempool.
data View = View
  { heights :: V.Vector BlockHash,
    prunedBelow :: Maybe Int,
    mempool :: Map TxHash ByteString
  }

-- | The main chain of the fixture, every block kept, an empty mempool.
mainView :: RestChain n -> View
mainView rest = View {heights = V.fromList (map (blockHash . (.hash)) rest.chain), prunedBelow = Nothing, mempool = Map.empty}

-- | What the server does for a request.
data Answer
  = -- | an answer, with its status and its body, and a @Content-Length@
    Answer Int ByteString
  | -- | this answer, then the end of the connection: the node closed it
    -- while it waited for the next request
    ClosingAfter Answer
  | -- | the head of this answer and so many bytes of its body, then the
    -- end of the connection
    CutAfter Int Answer
  | -- | the end of the connection, and no answer
    Silent
  | -- | no answer, until the client closes the connection
    Stalled
  deriving (Eq, Show)

-- | What the node answers to a path, with the words of Bitcoin Core 32.1
-- and Bitcoin Cash Node 29.2.0, which are the same: each is in
-- @test\/data\/rest\/README.md@, but for the words of a pruned block, which
-- are those of @rest.cpp@.
nodeAnswer :: RestChain n -> View -> ByteString -> Answer
nodeAnswer rest view path
  | path == "/rest/chaininfo.json" = Answer 200 (BL.toStrict (Json.encode info))
  | Just height <- bin "/rest/blockhashbyheight/" >>= readMaybe . C.unpack =
      maybe (Answer 404 "Block height out of range\r\n") (Answer 200 . encode) (view.heights V.!? height)
  | Just hash <- hashIn "/rest/block/" = case Map.lookup hash rest.blocks of
      _ | pruned hash -> words' (hexOf hash <> " not available (pruned data)")
      Just bytes -> Answer 200 bytes
      Nothing -> words' (hexOf hash <> " not found")
  | Just hash <- hashIn "/rest/spenttxouts/" = maybe (words' (hexOf hash <> " undo not available")) (Answer 200) (Map.lookup hash rest.spent)
  | Just hash <- hashIn "/rest/headers/1/" = Answer 200 (if inView hash then maybe "" (BS.take 80) (Map.lookup hash rest.blocks) else "")
  | Just txid <- decodeUtf8 <$> bin "/rest/tx/" = maybe (words' (txid <> " not found")) (Answer 200) (Map.lookup (txHash txid) view.mempool)
  | path == unspentPathOf rest = Answer 200 rest.unspentAnswer
  | otherwise = Answer 404 ""
  where
    bin prefix = BS.stripPrefix prefix path >>= BS.stripSuffix ".bin"
    hashIn prefix = blockHash . decodeUtf8 <$> bin prefix
    hexOf = blockHashToHex
    words' text = Answer 404 (C.pack (T.unpack text) <> "\r\n")
    inView hash = isJust (V.elemIndex hash view.heights)
    pruned hash = maybe False (\below -> maybe False (< below) (V.elemIndex hash view.heights)) view.prunedBelow
    info =
      object $
        [ "chain" .= ("regtest" :: Text),
          "blocks" .= (V.length view.heights - 1),
          "bestblockhash" .= V.last view.heights,
          "pruned" .= isJust view.prunedBelow
        ]
          <> maybe [] (\below -> ["pruneheight" .= below]) view.prunedBelow

-- | The path of the recorded @\/rest\/getutxos@.
unspentPathOf :: RestChain n -> ByteString
unspentPathOf rest = "/rest/getutxos" <> BS.concat ["/" <> encodeUtf8 (txHashToHex outpoint.hash) <> "-" <> C.pack (show outpoint.index) | outpoint <- rest.unspentAsked] <> ".bin"

-- | A server that runs: its port, the count of the connections that it
-- took so far, and of those that are open now.
data Server = Server
  { port :: Int,
    connections :: IO Int,
    open :: IO Int
  }

-- | Runs an action with a server that answers each path as told.
withServer :: (ByteString -> IO Answer) -> (Server -> IO a) -> IO a
withServer answerOf action = do
  opened <- newIORef (0 :: Int)
  closed <- newIORef (0 :: Int)
  let settings = setOnOpen (\_ -> True <$ countOne opened) (setOnClose (\_ -> countOne closed) defaultSettings)
  testWithApplicationSettings settings (pure application) $ \port ->
    action Server {port, connections = readIORef opened, open = (-) <$> readIORef opened <*> readIORef closed}
  where
    countOne count = atomicModifyIORef' count (\n -> (n + 1, ()))
    application request respond = answerOf (rawPathInfo request) >>= respond . response
    response :: Answer -> Response
    response = \case
      Answer status body -> responseLBS (mkStatus status "Status") [("Content-Type", "application/octet-stream"), ("Content-Length", C.pack (show (BS.length body)))] (BL.fromStrict body)
      ClosingAfter answer -> raw (bytesOf answer)
      CutAfter count answer -> raw (cutAfter count answer)
      Silent -> raw ""
      Stalled -> responseRaw (\receive _ -> let drain = receive >>= \bytes -> unless (BS.null bytes) drain in drain) (responseLBS (mkStatus 500 "Raw") [] "")
    -- Sends these bytes and ends the connection, as Warp does after a raw
    -- answer
    raw bytes = responseRaw (\_ send -> if BS.null bytes then pure () else send bytes) (responseLBS (mkStatus 500 "Raw") [] "")

-- | The bytes of an answer: its head and its body.
bytesOf :: Answer -> ByteString
bytesOf answer = headOf answer <> bodyOf answer
  where
    bodyOf = \case
      Answer _ body -> body
      _ -> ""

-- | The head of an answer and so many bytes of its body.
cutAfter :: Int -> Answer -> ByteString
cutAfter count answer = BS.take (BS.length (headOf answer) + count) (bytesOf answer)

headOf :: Answer -> ByteString
headOf = \case
  Answer status body -> "HTTP/1.1 " <> C.pack (show status) <> " Status\r\nContent-Type: application/octet-stream\r\nContent-Length: " <> C.pack (show (BS.length body)) <> "\r\n\r\n"
  _ -> ""

-- | Runs an action with a node that resets its first connection after the
-- head of this answer and so many bytes of its body, and gives the whole
-- answer on the second one. The action gets the port, and an action that
-- waits for the reset. The node has sockets of its own: Warp ends a
-- connection, and cannot reset it.
withResettingNode :: Int -> Answer -> (Int -> IO () -> IO a) -> IO a
withResettingNode count answer action = do
  reset <- newEmptyMVar
  bracket (socket AF_INET Stream defaultProtocol) close $ \listening -> do
    bind listening (SockAddrInet 0 (tupleToHostAddress (127, 0, 0, 1)))
    listen listening 2
    port <- fromIntegral <$> socketPort listening
    let answering bytes = do
          (connection, _) <- accept listening
          _ <- recv connection 4096
          connection <$ sendAll connection bytes
        node = do
          first' <- answering (cutAfter count answer)
          -- A close with a linger of 0 seconds is a reset
          setSockOpt first' Linger (StructLinger 1 0)
          close first'
          putMVar reset ()
          bracket (answering (bytesOf answer)) close (const hang)
    withAsync node $ \_ -> action port (backstop "the reset of the connection" (takeMVar reset))

-- | Runs an action with a server that answers as the node of a chain with
-- the view that it reads at each request: a test may change the view
-- between two requests.
withNodeOf :: RestChain n -> IO View -> (Server -> IO a) -> IO a
withNodeOf rest view = withServer (\path -> (\now -> nodeAnswer rest now path) <$> view)
