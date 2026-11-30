{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Node.Zmq
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- A subscriber of what Bitcoin Core publishes over ZeroMQ: the channel of
-- @-zmqpubsequence@, which says each change of the mempool and of the
-- best block as it happens (@architecture.md@, "The mempool and the
-- node").
--
-- == What a node publishes
--
-- Each message has three parts: a topic, a body and a counter of the
-- messages of that topic, four bytes, least significant first. The socket
-- only publishes: nothing can be asked of it, a subscriber that connects
-- late hears nothing of what came before, and the node drops what a slow
-- subscriber does not read, a thousand messages behind by default. The
-- counter says that messages were lost, and not which
-- ("Haskoin.Indexer.Node.Sequence"). Nothing is authenticated: it is for
-- a node on the same machine.
--
-- == Why no library
--
-- ZeroMQ has a library in C, and a Haskell package that binds it: a
-- library of the system that every user would have to install. A
-- subscriber needs little of it: a greeting, one command, a subscription
-- for each topic, and frames to read (ZMTP 3.0,
-- <https://rfc.zeromq.org/spec/23/>). That is written here, on the
-- sockets of the package @network@. The code is a copy of
-- @Haskoin.Store.NodeZmq@ of haskoin-store, decision 7 of
-- @architecture.md@: a library shared by both would tie the releases of
-- the two packages for about 200 lines.
module Haskoin.Indexer.Node.Zmq
  ( -- * Where a node publishes
    ZmqAddress (..),
    parseZmqAddress,
    reachableAddress,
    describeZmqAddress,

    -- * Subscribing
    ZmqMessage (..),
    ZmqError (..),
    subscribe,

    -- * The bytes of the protocol
    greeting,
    frame,
    command,
  )
where

import Control.Exception (Exception, bracket, bracketOnError, throwIO)
import Control.Monad (forM_, forever, unless, when)
import Data.Bits (shiftL, shiftR, testBit, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as C
import Data.Word (Word32, Word64)
import Network.Socket (AddrInfo (..), Family (AF_UNIX), SockAddr (SockAddrUnix), Socket, SocketType (Stream), close, connect, defaultHints, defaultProtocol, getAddrInfo, socket)
import Network.Socket.ByteString (recv, sendAll)
import Text.Read (readMaybe)

-- | Where a node publishes.
data ZmqAddress
  = -- | a host and a port (@tcp:\/\/127.0.0.1:28332@)
    ZmqTcp !String !Int
  | -- | a Unix socket (@ipc:\/\/\/run\/bitcoind\/zmq.sock@)
    ZmqUnix !FilePath
  deriving (Eq, Show)

-- | An address as Bitcoin Core writes it in its options, or the reason
-- that it is not one.
parseZmqAddress :: String -> Either String ZmqAddress
parseZmqAddress text
  | Just rest <- after "tcp://" = tcp rest
  | Just path <- after "ipc://", not (null path) = Right (ZmqUnix path)
  | otherwise = Left ("not an address of ZeroMQ, such as tcp://127.0.0.1:28332: " <> text)
  where
    after prefix
      | take (length prefix) text == prefix = Just (drop (length prefix) text)
      | otherwise = Nothing
    tcp rest = case break (== ':') (reverse rest) of
      (port, ':' : host)
        | Just number <- readMaybe (reverse port),
          number > 0,
          number < (65536 :: Int),
          not (null host) ->
            Right (ZmqTcp (unbracket (reverse host)) number)
      _ -> Left ("no host and port in the address of ZeroMQ: " <> text)
    unbracket host = case host of
      '[' : more | not (null more), last more == ']' -> init more
      _ -> host

-- | The address to connect to, for an address that the node binds: a
-- node that listens on every address of the machine (@*@, @0.0.0.0@ or
-- @::@) is reached on the address of the machine itself.
reachableAddress :: ZmqAddress -> ZmqAddress
reachableAddress = \case
  ZmqTcp host port
    | host `elem` ["*", "0.0.0.0"] -> ZmqTcp "127.0.0.1" port
    | host == "::" -> ZmqTcp "::1" port
  address -> address

-- | An address as Bitcoin Core writes it.
describeZmqAddress :: ZmqAddress -> String
describeZmqAddress = \case
  ZmqTcp host port
    | ':' `elem` host -> "tcp://[" <> host <> "]:" <> show port
    | otherwise -> "tcp://" <> host <> ":" <> show port
  ZmqUnix path -> "ipc://" <> path

-- | A message that a node published.
data ZmqMessage = ZmqMessage
  { topic :: !ByteString,
    body :: !ByteString,
    -- | the counter of the messages of the topic, 0 for a message that
    -- has none
    counter :: !Word32
  }
  deriving (Eq, Show)

-- | Why a subscription ended.
data ZmqError
  = -- | the node closed the connection
    ZmqClosed
  | -- | what answered does not speak ZMTP 3 without encryption, or sent
    -- what cannot be read
    ZmqProtocol !String
  deriving (Eq, Show)

instance Exception ZmqError

-- | Subscribes to topics at an address, tells when the subscription is
-- sent, and gives each message to an action, in the order of the node,
-- until the connection ends: with a t'ZmqError', or the error of the
-- system when the address cannot be reached.
--
-- The action runs in the thread that reads the socket: a slow one makes
-- the node drop messages.
subscribe :: ZmqAddress -> [ByteString] -> IO () -> (ZmqMessage -> IO ()) -> IO a
subscribe address topics ready deliver = bracket (dial address) close $ \sock -> do
  sendAll sock greeting
  theirs <- exactly sock 64
  unless (BS.take 1 theirs == "\xff" && BS.index theirs 9 == 0x7f) $
    throwIO (ZmqProtocol "the greeting is not one of ZMTP")
  when (BS.index theirs 10 < 3) $
    throwIO (ZmqProtocol ("ZMTP " <> show (BS.index theirs 10) <> ", older than 3"))
  unless (BS.takeWhile (/= 0) (BS.take 20 (BS.drop 12 theirs)) == "NULL") $
    throwIO (ZmqProtocol "the socket asks for a mechanism of security")
  sendAll sock (frame True False (command "READY" [("Socket-Type", "SUB")]))
  readFrame sock >>= \case
    (True, _, name) | BS.take 6 name == "\x05READY" -> pure ()
    (True, _, name) -> throwIO (ZmqProtocol ("the socket answered " <> C.unpack (BS.take 40 name)))
    _ -> throwIO (ZmqProtocol "no READY from the socket")
  forM_ topics $ \topic -> sendAll sock (frame False False (BS.cons 1 topic))
  ready
  forever $
    readMessage sock >>= \case
      [topic, body, counter] | BS.length counter == 4 -> deliver ZmqMessage {topic, body, counter = littleEndian counter}
      [topic, body] -> deliver ZmqMessage {topic, body, counter = 0}
      _ -> pure ()
  where
    littleEndian = BS.foldr (\byte number -> number `shiftL` 8 .|. fromIntegral byte) 0

-- | The greeting of ZMTP 3.0 of a subscriber: the signature, version 3.0,
-- the mechanism NULL, no encryption, and padding: 64 bytes.
greeting :: ByteString
greeting = BS.concat ["\xff\0\0\0\0\0\0\0\x01\x7f", "\x03\x00", "NULL" <> BS.replicate 16 0, "\0", BS.replicate 31 0]

-- | The body of a command: its name, and each property as its name and
-- its value, each with its length.
command :: ByteString -> [(ByteString, ByteString)] -> ByteString
command name properties = BS.concat (BS.singleton (fromIntegral (BS.length name)) : name : concatMap property properties)
  where
    property (key, value) = [BS.singleton (fromIntegral (BS.length key)), key, word32 (BS.length value), value]
    word32 size = BS.pack [fromIntegral (size `shiftR` shift) | shift <- [24, 16, 8, 0]]

-- | A frame: a command or a part of a message, with whether more parts
-- follow, and its bytes, with a short size up to 255 bytes and a long
-- one above.
frame :: Bool -> Bool -> ByteString -> ByteString
frame isCommand more payload
  | size < 256 = BS.concat [BS.singleton flags, BS.singleton (fromIntegral size), payload]
  | otherwise = BS.concat [BS.singleton (flags .|. 2), word64 (fromIntegral size), payload]
  where
    size = BS.length payload
    flags = (if isCommand then 4 else 0) .|. (if more then 1 else 0)
    word64 :: Word64 -> ByteString
    word64 number = BS.pack [fromIntegral (number `shiftR` shift) | shift <- [56, 48, 40, 32, 24, 16, 8, 0]]

-- | A frame from the socket: whether it is a command, whether more parts
-- follow, and its bytes.
readFrame :: Socket -> IO (Bool, Bool, ByteString)
readFrame sock = do
  flags <- BS.head <$> exactly sock 1
  size <-
    if testBit flags 1
      then BS.foldl' (\number byte -> number `shiftL` 8 .|. fromIntegral byte) (0 :: Word64) <$> exactly sock 8
      else fromIntegral . BS.head <$> exactly sock 1
  when (size > maxFrame) $ throwIO (ZmqProtocol ("a frame of " <> show size <> " bytes"))
  payload <- exactly sock (fromIntegral size)
  pure (testBit flags 2, flags .&. 1 == 1, payload)

-- | The largest frame read: a block of 4 MB with room to spare. The
-- channel @sequence@ sends 41 bytes at most.
maxFrame :: Word64
maxFrame = 64000000

-- | The parts of the next message, without the commands between them.
readMessage :: Socket -> IO [ByteString]
readMessage sock = go []
  where
    go parts = do
      (isCommand, more, payload) <- readFrame sock
      case (isCommand, more) of
        (True, _) -> go parts
        (False, True) -> go (payload : parts)
        (False, False) -> pure (reverse (payload : parts))

-- | So many bytes from the socket, or 'ZmqClosed'.
exactly :: Socket -> Int -> IO ByteString
exactly sock = go []
  where
    go got 0 = pure (BS.concat (reverse got))
    go got size = do
      chunk <- recv sock (min size 65536)
      when (BS.null chunk) (throwIO ZmqClosed)
      go (chunk : got) (size - BS.length chunk)

-- | A connected socket at an address.
dial :: ZmqAddress -> IO Socket
dial = \case
  ZmqUnix path -> bracketOnError (socket AF_UNIX Stream defaultProtocol) close $ \sock -> do
    connect sock (SockAddrUnix path)
    pure sock
  ZmqTcp host port ->
    getAddrInfo (Just defaultHints {addrSocketType = Stream}) (Just host) (Just (show port)) >>= \case
      info : _ -> bracketOnError (socket info.addrFamily info.addrSocketType info.addrProtocol) close $ \sock -> do
        connect sock info.addrAddress
        pure sock
      [] -> throwIO (ZmqProtocol ("no address for " <> host))
