{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The client of the REST interface of a node, against Warp
-- ("Haskoin.Indexer.RestNode"): what it gives for each answer, and for
-- each way that a connection can end.
module Haskoin.Indexer.Node.Rest.ClientSpec (spec) where

import Control.Exception (bracket)
import Data.ByteString qualified as BS
import Data.IORef (atomicModifyIORef', newIORef)
import Data.Text.Encoding (encodeUtf8)
import Haskoin.Indexer.Node.Rest.Client
import Haskoin.Indexer.RestNode (Answer (..), Server (..), withServer)
import Network.Socket qualified as Socket
import Test.Hspec

spec :: Spec
spec = do
  describe "readHead" $ do
    -- The head of an answer of Bitcoin Core 32.1 to /rest/block of block
    -- 0 of regtest, which has 285 bytes
    let core = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nDate: Sun, 07 Dec 2026 18:40:12 GMT\r\nContent-Length: 285"
    it "reads the status and the length of the body of an answer of Bitcoin Core, and keeps the connection of HTTP/1.1 open" $
      readHead core `shouldBe` Right (Head {status = 200, size = 285, keep = True})
    it "closes the connection after an answer that says Connection: close" $
      readHead (core <> "\r\nConnection: close") `shouldBe` Right (Head {status = 200, size = 285, keep = False})
    it "closes the connection of HTTP/1.0 unless the answer says keep-alive" $
      readHead "HTTP/1.0 404 Not Found\r\nContent-Length: 0" `shouldBe` Right (Head {status = 404, size = 0, keep = False})
    it "refuses an answer without a Content-Length" $
      readHead "HTTP/1.1 200 OK\r\nContent-Type: text/plain" `shouldBe` Left "no Content-Length"
    it "refuses a body in chunks" $
      readHead "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked" `shouldBe` Left "a body in chunks"

  describe "get" $ do
    it "gives the body of an answer of 200" $
      withServer (const (pure (Answer 200 "the bytes of a block"))) $ \server ->
        withConnection server (\connection -> get connection 1000 "/rest/x.bin") `shouldReturn` Right "the bytes of a block"
    it "sends every request on the one connection that it keeps open" $
      withServer (const (pure (Answer 200 "the bytes"))) $ \server -> do
        withConnection server $ \connection -> mapM_ (const (get connection 1000 "/rest/x.bin")) [1 .. 3 :: Int]
        server.connections `shouldReturn` 1
    it "gives the words of the node with its 404" $
      withServer (const (pure (Answer 404 "Block height out of range\r\n"))) $ \server ->
        withConnection server (\connection -> get connection 32 "/rest/blockhashbyheight/241.bin") `shouldReturn` Left (NotFound "Block height out of range")
    it "gives the words of a node that still starts with its 503" $
      -- What CheckWarmup of rest.cpp answers while the node loads its
      -- chain, in UTF-8
      withServer (const (pure (Answer 503 (encodeUtf8 "Service temporarily unavailable: Loading block index…\r\n")))) $ \server ->
        withConnection server (\connection -> get connection 32 "/rest/blockhashbyheight/0.bin") `shouldReturn` Left (Busy "Service temporarily unavailable: Loading block index…")
    it "gives any other status with the words of the node" $
      withServer (const (pure (Answer 400 "Invalid hash: 12\r\n"))) $ \server ->
        withConnection server (\connection -> get connection 1000 "/rest/block/12.bin") `shouldReturn` Left (OtherStatus 400 "Invalid hash: 12")
    it "takes the words of a 404 whole, also above the largest body that the request takes" $
      -- 64 bytes of hash and 11 of words, above the 32 bytes of a hash
      withServer (const (pure (Answer 404 "0000000000000000000000000000000000000000000000000000000000000001 not found\r\n"))) $ \server ->
        withConnection server (\connection -> get connection 32 "/rest/block/x.bin") `shouldReturn` Left (NotFound "0000000000000000000000000000000000000000000000000000000000000001 not found")
    it "refuses a body of 200 above the largest that the request takes" $
      withServer (const (pure (Answer 200 (BS.replicate 33 7)))) $ \server ->
        withConnection server (\connection -> get connection 32 "/rest/blockhashbyheight/0.bin") `shouldReturn` Left (TooLarge 33)
    it "sends a request again, on a new connection, when the node closed the connection after the answer before" $ do
      answers <- answersInTurn [ClosingAfter (Answer 200 "first"), Answer 200 "second"]
      withServer answers $ \server -> do
        withConnection server (\connection -> mapM (get connection 1000) ["/rest/a.bin", "/rest/b.bin"]) `shouldReturn` [Right "first", Right "second"]
        server.connections `shouldReturn` 2
    it "fails when the node closes a new connection without an answer" $
      withServer (const (pure Silent)) $ \server ->
        withConnection server (\connection -> get connection 1000 "/rest/a.bin") `shouldReturn` Left (Closed "no answer")
    it "fails when the node closes the connection inside the body, with the bytes that came and the size" $
      withServer (const (pure (CutAfter 10 (Answer 200 (BS.replicate 285 1))))) $ \server ->
        withConnection server (\connection -> get connection 1000 "/rest/block/x.bin") `shouldReturn` Left (Cut 10 285)
    it "gives up a node that sends nothing within the wait" $
      withServer (const (pure Stalled)) $ \server ->
        withConnectionOf (defaultSettings {wait = 100000}) server (\connection -> get connection 1000 "/rest/a.bin") `shouldReturn` Left TimedOut
    it "opens a new connection for the request after closeConnection" $
      withServer (const (pure (Answer 200 "the bytes"))) $ \server -> do
        withConnection server $ \connection -> do
          _ <- get connection 1000 "/rest/a.bin"
          closeConnection connection
          get connection 1000 "/rest/b.bin" `shouldReturn` Right "the bytes"
        server.connections `shouldReturn` 2
    it "fails with the reason of the system when nothing listens at the port" $ do
      port <- closedPort
      connection <- newConnection defaultSettings "127.0.0.1" port
      get connection 1000 "/rest/a.bin" `shouldReturn` Left (Unreachable "Connection refused")
  where
    withConnection = withConnectionOf defaultSettings
    withConnectionOf settings server = bracket (newConnection settings "127.0.0.1" server.port) closeConnection

-- | Answers that the server gives in turn, one for each request, then the
-- last one again.
answersInTurn :: [Answer] -> IO (a -> IO Answer)
answersInTurn answers = do
  left <- newIORef answers
  pure (const (next left))
  where
    next left = atomicModifyIORef' left $ \case
      [one] -> ([one], one)
      one : more -> (more, one)
      [] -> ([], Silent)

-- | A port of the loopback where nothing listens: one that the system gave
-- a socket, which is closed again.
closedPort :: IO Int
closedPort = bracket (Socket.socket Socket.AF_INET Socket.Stream Socket.defaultProtocol) Socket.close $ \sock -> do
  Socket.bind sock (Socket.SockAddrInet 0 (Socket.tupleToHostAddress (127, 0, 0, 1)))
  fromIntegral <$> Socket.socketPort sock
