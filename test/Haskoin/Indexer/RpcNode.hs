{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The RPC and the ZeroMQ notifications of a node, served in the test
-- process, for a spec that runs the follower of the node
-- ("Haskoin.Indexer.Follow.Node") with no node: each step of the node is a
-- step of the spec, so a case that needs a block between two calls of the
-- indexer does not depend on a race.
--
-- A test chooses what the node holds, a t'Holds', and may change it
-- between two calls; the node answers the calls of the follower from it,
-- in the words of the program of its network, Bitcoin Core 32.1 or
-- Bitcoin Cash Node 29.2. A test publishes a message when the
-- node would: the node says nothing by itself. The server of the RPC is
-- Warp; the publisher writes the frames of ZMTP 3.0 to every subscriber,
-- whatever it subscribed to, which the subscriber of the indexer sorts.
module Haskoin.Indexer.RpcNode
  ( Holds (..),
    RpcNode (..),
    withRpcNode,
    blockJoined,
    txCame,
  )
where

import Control.Concurrent.Async (withAsync)
import Control.Concurrent.MVar (modifyMVar_, newMVar, readMVar)
import Control.Exception (IOException, bracket, try)
import Control.Monad (forever, void)
import Data.Bits (shiftR)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Short (fromShort)
import Data.Bytewise.Json (Value (..), object, parseMaybe, toJSON, (.:), (.=))
import Data.Bytewise.Json qualified as Json
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.List (find)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Word (Word32, Word64)
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.Layers.Mempool (Member (..))
import Haskoin.Indexer.MempoolTxs (Pooled (..))
import Haskoin.Indexer.Networks (Client (..), NetworkFacts (..), NodeWay (..), factsOf)
import Haskoin.Indexer.Node.Rpc (Rpc, RpcAddress (..), newRpc)
import Haskoin.Indexer.Node.Zmq (command, frame, greeting)
import Haskoin.Network.Data (Net, Network)
import Haskoin.Transaction.Common (TxHash, txHashToHex)
import Haskoin.Util (encodeHex)
import Network.HTTP.Types (status200)
import Network.Socket qualified as Socket
import Network.Socket.ByteString (sendAll)
import Network.Wai (responseLBS, strictRequestBody)
import Network.Wai.Handler.Warp (testWithApplication)

-- | What the node holds.
data Holds (n :: Net) = Holds
  { -- | the hash of its best block, as it writes it
    best :: Text,
    -- | the transactions of its mempool
    mempool :: [Pooled n],
    -- | the sequence of the next change of its mempool
    sequence :: Word64,
    -- | whether it has loaded the mempool that it kept on its drive, as
    -- @getmempoolinfo@ says; 'Nothing' for an answer that does not say
    loaded :: Maybe Bool
  }

-- | A node that runs.
data RpcNode (n :: Net) = RpcNode
  { -- | its RPC, with a user and a password
    rpc :: Rpc,
    -- | what it holds, which a test changes
    holds :: IORef (Holds n),
    -- | publishes a message of a topic, given its body, with the next
    -- counter of the topic, from 0
    publish :: ByteString -> ByteString -> IO (),
    -- | the methods that it was called with so far, in their order
    called :: IO [Text]
  }

-- | Runs an action with a node of the program of a network, which holds
-- something at first.
withRpcNode :: Network n -> Holds n -> (RpcNode n -> IO a) -> IO a
withRpcNode network start action = do
  holds <- newIORef start
  methods <- newIORef []
  withPublisher $ \address publish ->
    testWithApplication (pure (application holds methods address)) $ \port -> do
      rpc <- newRpc RpcAddress {host = "127.0.0.1", port, user = Just ("user", "password")} "/no-cookie"
      action RpcNode {rpc, holds, publish, called = reverse <$> readIORef methods}
  where
    application holds methods address request respond = do
      body <- strictRequestBody request
      now <- readIORef holds
      let answered call = do
            let (method, params) = callOf call
            atomicModifyIORef' methods (\seen -> (method : seen, ()))
            pure (answerJson call (answerOf way now address method params))
      answer <- case Json.decode body of
        Just (Array calls) -> toJSON <$> mapM answered calls
        Just call -> answered call
        Nothing -> pure Null
      respond (responseLBS status200 [("Content-Type", "application/json")] (Json.encode answer))
    way = (factsOf network).client.way

-- | The method and the parameters of a call.
callOf :: Value -> (Text, [Value])
callOf = \case
  Object call | Just (String method) <- parseMaybe (.: "method") call, Just (Array params) <- parseMaybe (.: "params") call -> (method, params)
  _ -> ("", [])

-- | The answer to a call, as the node writes it: its result, or its error
-- as a code and a message.
answerJson :: Value -> Either (Int, Text) Value -> Value
answerJson call answer =
  object
    [ "result" .= either (const Null) id answer,
      "error" .= either (\(code, message) -> object ["code" .= code, "message" .= message]) (const Null) answer,
      "id" .= case call of
        Object fields -> parseMaybe (.: "id") fields :: Maybe Value
        _ -> Nothing
    ]

-- | What a node that holds something answers to a call, given how the
-- indexer follows its program and the address of its notifications: the
-- calls of the follower of the node, and the error of the node for any
-- other method.
answerOf :: NodeWay -> Holds n -> String -> Text -> [Value] -> Either (Int, Text) Value
answerOf way holds address method params = case (method, params) of
  ("getbestblockhash", []) -> Right (String holds.best)
  ("getrawmempool", []) -> Right (toJSON ids)
  ("getrawmempool", [Bool False, Bool True]) -> Right (object ["txids" .= ids, "mempool_sequence" .= holds.sequence])
  ("getrawtransaction", [String txid]) -> maybe (Left (-5, "No such mempool or blockchain transaction. Use gettransaction for wallet transactions.")) (\one -> Right (String (encodeHex (fromShort one.member.raw)))) (pooled txid)
  ("getmempoolentry", [String txid]) -> maybe (Left (-5, "Transaction not in mempool")) (\one -> Right (object ["time" .= one.member.time])) (pooled txid)
  ("getmempoolinfo", []) -> Right (object (("size" .= length holds.mempool) : ["loaded" .= loaded | Just loaded <- [holds.loaded]]))
  ("getzmqnotifications", []) -> Right (toJSON [object ["type" .= kind, "address" .= address, "hwm" .= (1000 :: Int)] | kind <- published])
  ("getnetworkinfo", []) -> Right (object ["version" .= version, "subversion" .= agent])
  ("getconnectioncount", []) -> Right (Number 8)
  ("getblockchaininfo", []) -> Right (object ["headers" .= (0 :: Int), "initialblockdownload" .= False])
  _ -> Left (-32601, "Method not found")
  where
    ids = [txHashToHex one.txid | one <- holds.mempool]
    (published, version, agent) :: ([Text], Int, Text) = case way of
      SequenceWay -> (["pubsequence"], 320100, "/Satoshi:32.1.0/")
      HintsWay -> (["pubhashtx", "pubhashblock"], 29020000, "/Bitcoin Cash Node:29.2.0(EB32.0)/")
    pooled txid = find (\one -> txHashToHex one.txid == txid) holds.mempool

-- | Runs an action with a publisher of ZeroMQ: its address, as the node
-- names it, and what publishes a message of a topic to every subscriber
-- that connected, with the next counter of the topic. A subscriber is
-- greeted when it connects; what it sends is not read.
withPublisher :: (String -> (ByteString -> ByteString -> IO ()) -> IO a) -> IO a
withPublisher action = do
  subscribers <- newMVar []
  counters <- newIORef Map.empty
  let listening = do
        sock <- Socket.socket Socket.AF_INET Socket.Stream Socket.defaultProtocol
        Socket.bind sock (Socket.SockAddrInet 0 (Socket.tupleToHostAddress (127, 0, 0, 1)))
        Socket.listen sock 5
        pure sock
      -- A subscriber is known before it is greeted: it hears every
      -- message published after its greeting
      accepting sock = forever $ do
        (subscriber, _) <- Socket.accept sock
        modifyMVar_ subscribers $ \known -> do
          sendAll subscriber (greeting <> frame True False (command "READY" [("Socket-Type", "PUB")]))
          pure (subscriber : known)
      publish topic body = do
        counter <- atomicModifyIORef' counters (\known -> let count = Map.findWithDefault (0 :: Word32) topic known in (Map.insert topic (count + 1) known, count))
        let message = frame False True topic <> frame False True body <> frame False False (littleEndian 4 (fromIntegral counter))
        mapM_ (\subscriber -> void (try @IOException (sendAll subscriber message))) =<< readMVar subscribers
  bracket listening (\sock -> Socket.close sock >> readMVar subscribers >>= mapM_ Socket.close) $ \sock -> do
    port <- Socket.socketPort sock
    withAsync (accepting sock) (\_ -> action ("tcp://127.0.0.1:" <> show port) publish)

-- | The body of the message of the channel @sequence@ that says that a
-- block joined the best chain, given its hash as the node writes it.
blockJoined :: Text -> ByteString
blockJoined hash = hex hash <> "C"

-- | The body of the message of the channel @sequence@ that says that a
-- transaction entered the mempool at a sequence of the mempool.
txCame :: TxHash -> Word64 -> ByteString
txCame txid at = hex (txHashToHex txid) <> "A" <> littleEndian 8 at

-- | A number in so many bytes, the least significant first.
littleEndian :: Int -> Word64 -> ByteString
littleEndian size number = BS.pack [fromIntegral (number `shiftR` (8 * place)) | place <- [0 .. size - 1]]
