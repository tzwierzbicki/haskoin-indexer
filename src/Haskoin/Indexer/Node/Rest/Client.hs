{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Node.Rest.Client
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The client of the REST interface of a node: HTTP\/1.1 GET requests on a
-- connection that stays open from one request to the next, with binary
-- answers ("Haskoin.Indexer.Node.Rest" says what it asks).
--
-- == The problem
--
-- An index that reads every block through REST asks a node three times
-- for each of a million blocks: the hash of a height, the block, and the
-- outputs that the block spends. A connection for each request, as
-- "Haskoin.Indexer.Node.Rpc" opens for its calls, would cost three million
-- connections. And a block is up to 4 MB on Bitcoin and 32 MB or more on
-- Bitcoin Cash: an answer read in pieces and then joined is in memory twice.
--
-- == The design
--
-- A t'Connection' holds one socket, which it opens at its first request and
-- keeps open, so that the requests that follow go on it. Bitcoin Core and
-- Bitcoin Cash Node close a connection that waits more than 30 s for a
-- request (their option @-rpcservertimeout@). A request that finds its
-- connection closed before any byte of the answer came is sent again, once,
-- on a new connection: a GET asks for nothing to change, so asking twice is
-- harmless. A connection that the node closes in the middle of an answer
-- is a failure, not a retry, but for an answer that waited for its reader
-- (below).
--
-- The answer is read into one buffer of the size that its @Content-Length@
-- gives, straight from the socket: the bytes of a block are never copied
-- from one buffer to another. The buffer is new for each answer ('get'),
-- or memory that the caller gives ('getInto'): the reader of a range of
-- blocks gives the same memory again and again
-- ("Haskoin.Indexer.Wallet.Rest.Room"). A connection has no buffer of its
-- own, since a block is still in use while its connection reads the next
-- one. A body larger than the largest that the request accepts is refused
-- before any memory is taken for it; the body of an answer that is not
-- 200, the node's words, is taken up to 64 KiB, in memory of its own. Both
-- nodes give every answer with a @Content-Length@; this client refuses an
-- answer in chunks, which they never send.
--
-- Each wait has a bound: for the connection, and for each piece of the
-- answer. A node that holds a request without an answer is given up, and
-- the connection is closed, as after every failure: its state is not
-- known any more.
--
-- 'closeConnection' closes the socket at once. Bitcoin Cash Node, asked to
-- stop, waits for each open connection to close or to pass its 30 s of
-- waiting (measured: its @stop@ took 30.12 s with one connection left open
-- after one GET, and 0.15 s with none). So the indexer closes its
-- connections before it stops a node that it runs.
--
-- == A request sent before the caller computes
--
-- The node needs time for an answer, and a caller that has other work to do
-- can use that time: 'getWhile' sends the request, runs an action of the
-- caller, and then reads the answer. The bound of the answer may come from
-- that action, since the body is read only after it. The outputs that a
-- block spends are asked so, while the block is checked
-- ("Haskoin.Indexer.Wallet.Rest.Range"): that hides 0.8 to 1 ms of the 5 to
-- 7 ms that a reader takes for a late block of Bitcoin
-- (@docs\/design\/wallet\/rest.md@, "Reading through REST").
--
-- It is one call with the action inside, so that threads may share the
-- connection: the next request waits until the action and the answer have
-- ended. Whatever ends the call before the answer is whole, a refusal of the
-- action or a stop, closes the connection.
--
-- The waits of the settings start after the action. The node may give up a
-- connection whose answer nobody takes for 30 s: the action must be short.
--
-- == A request sent ahead
--
-- A reader of a range of blocks has the next block made by the node while it
-- works on the present one, and may read it much later ("Haskoin.Indexer.Wallet.Rest.Range"),
-- so no single call can hold both ends. 'askAhead' sends the request, and the
-- later 'get' or 'getInto' of the same path reads the answer. Two things
-- could go wrong:
--
-- * __The answer of one request taken for the one of another.__ The
--   connection remembers the request whose answer nobody read. Any other
--   request closes the socket first, and goes on a new one. So a caller that
--   changes its mind, or is stopped, needs to do nothing.
-- * __The answer cut because nobody read it.__ What does not fit in the
--   buffers of the system waits in the node, which closes the connection
--   after 30 s. Nothing tells the client why a connection ended, so it asks
--   again, on a new connection, where it reads at once: when that answer is
--   cut too, the reason is another one, and it is the failure that it is
--   for any request. A node that is gone refuses the new connection, which
--   ends the request at once. Only the end of the connection is asked again:
--   a node that sends nothing within the wait is given up, as always.
--
-- Rejected: a clock that tells an answer that waited long from one that was
-- cut early. It would need to know @-rpcservertimeout@ of the node, to save
-- one harmless request.
--
-- == Why no library
--
-- The package links @http-client@ for the RPC. Its @Manager@ keeps
-- connections open too, but it gives an answer as a list of pieces, which
-- must then be joined into a copy, and it has no way to close the
-- connections that it keeps: they close when the collector finds them. A
-- client of GET with @Content-Length@ answers is the few functions below,
-- on the sockets of the package @network@, as "Haskoin.Indexer.Node.Zmq"
-- is.
--
-- A connection serves one request at a time: two threads that share one
-- take turns. A reader that wants several requests at once opens a
-- connection for each.
module Haskoin.Indexer.Node.Rest.Client
  ( -- * Connections
    Connection,
    Settings (..),
    defaultSettings,
    newConnection,
    closeConnection,

    -- * Requests
    get,
    getInto,
    getWhile,
    askAhead,
    Failure (..),
    describeFailure,

    -- * Pure parts
    Head (..),
    readHead,
  )
where

import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Exception (IOException, bracketOnError, mask_, onException, throwIO, try)
import Control.Monad (unless, when)
import Data.Bifunctor (bimap)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.Char (isDigit, toLower)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8Lenient)
import Data.Void (absurd)
import Data.Word (Word8)
import Foreign.ForeignPtr (ForeignPtr, withForeignPtr)
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import GHC.IO.Exception (IOException (..))
import Network.Socket (AddrInfo (..), Socket, SocketOption (NoDelay), SocketType (Stream), close, connect, defaultHints, getAddrInfo, setSocketOption, socket)
import Network.Socket qualified as Socket
import Network.Socket.ByteString (recv, sendAll)
import System.Timeout (timeout)
import Text.Read (readMaybe)

-- | How long a connection waits, and how much it takes.
data Settings = Settings
  { -- | The longest wait, in microseconds: for the connection to open, and
    -- for each piece of an answer.
    wait :: !Int,
    -- | the largest head of an answer, its status line and headers, in
    -- bytes
    largestHead :: !Int
  }
  deriving (Eq, Show)

-- | A wait of 60 s, as for the RPC: a node that checks a large block can
-- hold a request for seconds, and a node that hangs is given up. A head of
-- 16 kB: the nodes send five headers.
defaultSettings :: Settings
defaultSettings = Settings {wait = 60000000, largestHead = 16384}

-- | A connection to the REST interface of a node: its address, and the
-- socket that stays open between two requests, if one is open.
data Connection = Connection
  { host :: !String,
    port :: !Int,
    settings :: !Settings,
    -- | one request at a time
    turn :: !(MVar ()),
    -- | the open socket, written only while the turn is held
    open :: !(IORef (Maybe Socket)),
    -- | the request of 'askAhead' whose answer nobody read yet, on the open
    -- socket
    ahead :: !(IORef (Maybe (ByteString, Sent)))
  }

-- | A connection to a node at a host and a port. It opens at its first
-- request.
newConnection :: Settings -> String -> Int -> IO Connection
newConnection settings host port = Connection host port settings <$> newMVar () <*> newIORef Nothing <*> newIORef Nothing

-- | Closes the socket of the connection, if it is open, once the request
-- that runs ends. A request after it opens a new one.
closeConnection :: Connection -> IO ()
closeConnection connection = withMVar connection.turn (const (dropSocket connection))

-- | Why a request gave no body.
data Failure
  = -- | The node answered 404: it does not have what was asked. With the
    -- node's words, such as @... not available (pruned data)@.
    NotFound !Text
  | -- | The node answered 503: it is starting and still loads its chain,
    -- or more requests wait than it takes. With its words.
    Busy !Text
  | -- | the node answered with another status than 200, 404 and 503, and
    -- its words
    OtherStatus !Int !Text
  | -- | the node cannot be reached, with the reason of the system
    Unreachable !String
  | -- | The connection ended before an answer, also on a new connection,
    -- or broke during it: with the reason.
    Closed !String
  | -- | the connection ended after so many bytes of a body of so many
    Cut !Int !Int
  | -- | the body would have so many bytes, more than the request accepts
    TooLarge !Int
  | -- | nothing came within the wait of the settings
    TimedOut
  | -- | what came is not an answer of HTTP\/1.1 that this client reads,
    -- with what is wrong
    Unreadable !String
  deriving (Eq, Show)

-- | A sentence that says why a request to a node gave no body.
describeFailure :: Failure -> String
describeFailure = \case
  NotFound words' -> "The node does not have it: " <> T.unpack words' <> "."
  Busy words' -> "The node is busy or still starting: " <> T.unpack words' <> "."
  OtherStatus status words' -> "The node answered with status " <> show status <> ": " <> T.unpack words' <> "."
  Unreachable why -> "The REST interface of the node cannot be reached: " <> why <> "."
  Closed why -> "The node closed the connection: " <> why <> "."
  Cut got size -> "The answer of the node ended after " <> show got <> " of its " <> show size <> " bytes."
  TooLarge size -> "The node would send " <> show size <> " bytes, more than the indexer takes."
  TimedOut -> "The node gave no answer in time."
  Unreadable why -> "The answer of the node cannot be read: " <> why <> "."

-- | The largest body of an answer that is not 200, which holds the words
-- of the node: 64 KiB.
largestWords :: Int
largestWords = 65536

-- | The body of the answer to a GET of a path, of at most so many bytes, if
-- its status is 200, or why there is none.
get :: Connection -> Int -> ByteString -> IO (Either Failure ByteString)
get = getInto BI.mallocByteString

-- | 'get' with the body in the memory that an action gives for a count of
-- bytes, pinned. The bytes given are that memory: they change when the
-- caller writes to it again.
getInto :: (Int -> IO (ForeignPtr Word8)) -> Connection -> Int -> ByteString -> IO (Either Failure ByteString)
getInto memory connection largest path =
  either absurd snd <$> getWhile memory connection (const largest) path (pure (Right ()))

-- | 'getInto' with an action of the caller that runs while the node makes
-- the answer: once the request is sent, and before the answer is read. The
-- largest body follows from what the action gives. An action that refuses
-- ('Left') wants no answer any more: the connection is closed, and the
-- refusal is given, also when the request could not be sent. The action
-- must not use the connection.
getWhile ::
  (Int -> IO (ForeignPtr Word8)) ->
  Connection ->
  (made -> Int) ->
  ByteString ->
  IO (Either refusal made) ->
  IO (Either refusal (made, Either Failure ByteString))
getWhile memory connection largest path action =
  inTurn connection $ do
    sent <- send connection request
    action >>= \case
      Left refusal -> Left refusal <$ dropSocket connection
      Right made -> Right . (made,) <$> either (pure . Left) (receive memory connection (largest made) request) sent
  where
    request = requestOf connection path

-- | Sends the GET of a path, and leaves its answer for the next request of
-- the connection, which must be for the same path: see "A request sent
-- ahead" in the head of the module. A request that cannot be sent now is
-- sent, and fails if it must, when its answer is asked.
askAhead :: Connection -> ByteString -> IO ()
askAhead connection path = inTurn connection $ send connection request >>= mapM_ remember
  where
    request = requestOf connection path
    remember Sent {sock} = writeIORef connection.ahead (Just (request, Sent {sock, mayEnd = Anywhere}))

-- | Runs a request once those before it on the connection have ended.
-- Whatever stops it, its socket is in a state that nobody knows: it is
-- closed.
inTurn :: Connection -> IO a -> IO a
inTurn connection = withMVar connection.turn . const . flip onException (dropSocket connection)

-- | The GET of a path, as it is sent.
requestOf :: Connection -> ByteString -> ByteString
requestOf connection path = BS.concat ["GET ", path, " HTTP/1.1\r\nHost: ", C.pack connection.host, ":", C.pack (show connection.port), "\r\n\r\n"]

-- | A request that was sent, and whose answer was not read.
data Sent = Sent
  { sock :: !Socket,
    mayEnd :: !MayEnd
  }

-- | Where the connection of a request may end with no fault of the node:
-- the request is then sent again.
data MayEnd
  = -- | nowhere: the connection is new, and its answer is read at once
    Nowhere
  | -- | before the answer: the node may have closed the connection while it
    -- waited for a request
    BeforeAnswer
  | -- | also within the answer, which waited for its reader ('askAhead')
    Anywhere

-- | Sends a request on the open socket, or on a new one: on a new one too
-- when the answer to another request is still unread. The request that was
-- sent ahead is not sent again.
send :: Connection -> ByteString -> IO (Either Failure Sent)
send connection request =
  ((,) <$> readIORef connection.ahead <*> readIORef connection.open) >>= \case
    (Just (asked, sent), _) | asked == request -> Right sent <$ writeIORef connection.ahead Nothing
    (Nothing, Just sock) ->
      try (sendAll sock request) >>= \case
        Left (_ :: IOException) -> sendAnew connection request
        Right () -> pure (Right Sent {sock, mayEnd = BeforeAnswer})
    _ -> sendAnew connection request

-- | Sends a request on a new socket, in the place of the one that is open.
sendAnew :: Connection -> ByteString -> IO (Either Failure Sent)
sendAnew connection request = do
  dropSocket connection
  openSocket connection >>= \case
    Left failure -> pure (Left failure)
    Right sock ->
      try (sendAll sock request) >>= \case
        Left (_ :: IOException) -> Left unanswered <$ dropSocket connection
        Right () -> pure (Right Sent {sock, mayEnd = Nowhere})

-- | The answer to a request that was sent. When the connection ended where
-- it may ('MayEnd'), the request is sent again, on a new one, where it may
-- not: so once at most.
receive :: (Int -> IO (ForeignPtr Word8)) -> Connection -> Int -> ByteString -> Sent -> IO (Either Failure ByteString)
receive memory connection largest request sent =
  answerFrom memory connection.settings sent.sock largest >>= \case
    Left failure | mayHaveEnded sent.mayEnd failure -> sendAnew connection request >>= either (pure . Left) (receive memory connection largest request)
    -- A failure of the connection closes it; an answer, whatever its
    -- status, leaves it as the answer says
    Left failure -> Left (fromMaybe unanswered failure) <$ dropSocket connection
    Right (keep, status, body) -> do
      unless keep (dropSocket connection)
      pure (bodyOf status body)

-- | Whether a failure to read an answer ('Nothing' for a connection that
-- ended before it) is the end of a connection that may end there.
mayHaveEnded :: MayEnd -> Maybe Failure -> Bool
mayHaveEnded mayEnd failure = case (mayEnd, failure) of
  (Nowhere, _) -> False
  (_, Nothing) -> True
  (Anywhere, Just (Closed _)) -> True
  (Anywhere, Just (Cut _ _)) -> True
  _ -> False

-- | The failure of a request whose new connection the node closed.
unanswered :: Failure
unanswered = Closed "no answer"

-- | The body of an answer with this status, or the failure that the status
-- says.
bodyOf :: Int -> ByteString -> Either Failure ByteString
bodyOf status body = case status of
  200 -> Right body
  404 -> Left (NotFound words')
  503 -> Left (Busy words')
  _ -> Left (OtherStatus status words')
  where
    -- The node's words are a line of text: at most 200 characters of it
    words' = T.take 200 (T.strip (decodeUtf8Lenient body))

-- | Opens the socket of the connection, and keeps it.
openSocket :: Connection -> IO (Either Failure Socket)
openSocket connection = do
  found <- try (getAddrInfo (Just defaultHints {addrSocketType = Stream}) (Just connection.host) (Just (show connection.port)))
  case found of
    Left (e :: IOException) -> pure (Left (Unreachable (reason e)))
    Right [] -> pure (Left (Unreachable ("no address for " <> connection.host)))
    Right (info : _) -> do
      opened <- try $ mask_ $ bracketOnError (socket info.addrFamily info.addrSocketType info.addrProtocol) close $ \sock -> do
        -- Kept before the connection opens, so that a stop of the thread
        -- closes it
        writeIORef connection.open (Just sock)
        timeout connection.settings.wait (connect sock info.addrAddress) >>= \case
          Nothing -> throwIO (userError "the connection timed out")
          Just () -> setSocketOption sock NoDelay 1 >> pure sock
      case opened of
        Left (e :: IOException) -> do
          writeIORef connection.open Nothing
          pure (Left (Unreachable (reason e)))
        Right sock -> pure (Right sock)

-- | Closes the socket of the connection, if one is open, with the answer
-- that nobody read on it.
dropSocket :: Connection -> IO ()
dropSocket connection = mask_ $ do
  readIORef connection.open >>= mapM_ (\sock -> try (close sock) >>= \(_ :: Either IOException ()) -> pure ())
  writeIORef connection.open Nothing
  writeIORef connection.ahead Nothing

-- | The reason of an error of the system, such as "Connection refused".
reason :: IOException -> String
reason e = if null e.ioe_description then show e else e.ioe_description

-- | The answer to the request that was sent on a socket: whether the
-- socket stays open after it, the status and the body; or 'Nothing' when
-- the connection ended before any byte of the answer came, or a failure.
answerFrom :: (Int -> IO (ForeignPtr Word8)) -> Settings -> Socket -> Int -> IO (Either (Maybe Failure) (Bool, Int, ByteString))
answerFrom memory settings sock largest =
  readHeadFrom settings sock >>= \case
    Left failure -> pure (Left failure)
    Right (head', rest) ->
      -- The words of a node that refuses are a line: a request for 32
      -- bytes still takes them whole. They are read when the failure is
      -- told, so they are never in the memory of the caller
      let (into, bound) = if head'.status == 200 then (memory, largest) else (BI.mallocByteString, largestWords)
       in fmap (\body -> (head'.keep, head'.status, body)) <$> readBody into settings sock bound head'.size rest

-- | The head of an answer from the socket, and the bytes after it, which
-- start its body.
readHeadFrom :: Settings -> Socket -> IO (Either (Maybe Failure) (Head, ByteString))
readHeadFrom settings sock = go BS.empty
  where
    go got = case BS.breakSubstring "\r\n\r\n" got of
      (before, after)
        | not (BS.null after) -> pure (bimap (Just . Unreadable) (,BS.drop 4 after) (readHead before))
        | BS.length got > settings.largestHead -> pure (Left (Just (Unreadable ("a head of more than " <> show settings.largestHead <> " bytes"))))
        | otherwise ->
            piece settings sock >>= \case
              -- The connection ended or broke: before the answer, it is
              -- one that the node closed while it waited
              Left Nothing -> pure (Left (if BS.null got then Nothing else Just (Closed "in the head of the answer")))
              Left (Just failure) -> pure (Left (Just failure))
              Right chunk
                | BS.null chunk -> pure (Left (if BS.null got then Nothing else Just (Closed "in the head of the answer")))
                | otherwise -> go (got <> chunk)

-- | The next bytes of the socket, an empty string at its end, or a failure:
-- 'Nothing' for a connection that broke, 'TimedOut' after the wait.
piece :: Settings -> Socket -> IO (Either (Maybe Failure) ByteString)
piece settings sock =
  try (timeout settings.wait (recv sock 16384)) >>= \case
    Left (_ :: IOException) -> pure (Left Nothing)
    Right Nothing -> pure (Left (Just TimedOut))
    Right (Just chunk) -> pure (Right chunk)

-- | The body of so many bytes, of which the first are given, read into
-- one buffer: the memory that an action gives for it.
readBody :: (Int -> IO (ForeignPtr Word8)) -> Settings -> Socket -> Int -> Int -> ByteString -> IO (Either (Maybe Failure) ByteString)
readBody memory settings sock largest size first
  | size > largest = pure (Left (Just (TooLarge size)))
  | BS.length first > size = pure (Left (Just (Unreadable "more bytes than the Content-Length")))
  | otherwise = do
      buffer <- memory size
      withForeignPtr buffer $ \start -> do
        unsafeUseAsCStringLen first $ \(bytes, count) -> copyBytes start (castPtr bytes) count
        fill buffer start (BS.length first)
  where
    fill :: ForeignPtr Word8 -> Ptr Word8 -> Int -> IO (Either (Maybe Failure) ByteString)
    fill buffer start got
      | got >= size = pure (Right (BI.BS buffer size))
      | otherwise =
          try (timeout settings.wait (Socket.recvBuf sock (start `plusPtr` got) (size - got))) >>= \case
            Left (e :: IOException) -> pure (Left (Just (Closed (reason e <> " after " <> show got <> " of " <> show size <> " bytes"))))
            Right Nothing -> pure (Left (Just TimedOut))
            Right (Just 0) -> pure (Left (Just (Cut got size)))
            Right (Just count) -> fill buffer start (got + count)

-- | What the head of an answer says: its status, the size of its body,
-- and whether the connection stays open after it.
data Head = Head
  { status :: !Int,
    size :: !Int,
    keep :: !Bool
  }
  deriving (Eq, Show)

-- | The head of an answer, without the empty line that ends it, or what
-- makes it one that this client does not read: no @Content-Length@, or a
-- body in chunks.
readHead :: ByteString -> Either String Head
readHead bytes = do
  (statusLine, fields) <- case C.lines (C.filter (/= '\r') bytes) of
    first : more -> Right (first, map field more)
    [] -> Left "no status line"
  (version, status) <- case C.words statusLine of
    version : code : _ | C.all isDigit code, C.length code == 3, Just number <- readMaybe (C.unpack code) -> Right (version, number)
    _ -> Left ("not a status line: " <> C.unpack (BS.take 80 statusLine))
  when (version /= "HTTP/1.1" && version /= "HTTP/1.0") $ Left ("not HTTP/1.1: " <> C.unpack (BS.take 20 version))
  when (lookup "transfer-encoding" fields `notElem` [Nothing, Just "identity"]) $ Left "a body in chunks"
  size <- case lookup "content-length" fields of
    Just value | not (C.null value), C.all isDigit value, Just number <- readMaybe (C.unpack value) -> Right number
    Just value -> Left ("not a length: " <> C.unpack (BS.take 20 value))
    Nothing -> Left "no Content-Length"
  -- HTTP/1.1 keeps the connection open unless the answer says close;
  -- HTTP/1.0 closes it unless the answer says keep-alive
  let connectionField = lookup "connection" fields
      keep = if version == "HTTP/1.1" then connectionField /= Just "close" else connectionField == Just "keep-alive"
  pure Head {status, size, keep}
  where
    field line =
      let (name, value) = C.break (== ':') line
       in (C.map toLower (C.strip name), C.map toLower (C.strip (BS.drop 1 value)))
