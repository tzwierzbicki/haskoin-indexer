{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Requests to the routes of the indexer, made and answered in memory:
-- no socket and no server. A test makes the application with the
-- answers and the bounds that it wants ('serve', 'serveLayers',
-- 'serveFollower'), asks it a request ('call', 'get', 'post', or
-- 'callFrom' a client at an address), and reads the status, the headers
-- and the bytes of the body ('Reply'). The answers are those of regtest,
-- of an indexer with no node ('withoutNode') unless the test gives one.
--
-- The package @wai-extra@, whose @Network.Wai.Test@ does the same, is not
-- among the packages that the build may use.
module Haskoin.Indexer.WebCalls
  ( Reply (..),
    withoutNode,
    serve,
    serveLayers,
    serveLayersOn,
    serveFollower,
    serveLogged,
    serveSource,
    call,
    callFrom,
    get,
    post,
    header,
    fieldOf,
  )
where

import Control.Monad (unless)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Builder (toLazyByteString)
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as L
import Data.Bytewise.Json (Value (..), decode, parseMaybe, (.:))
import Data.CaseInsensitive qualified as CI
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.Text (Text)
import Haskoin.Indexer.Follow (Follower)
import Haskoin.Indexer.Layers (Layers)
import Haskoin.Indexer.Web.Answers (Answers, NodeAnswers, Source, fixedSource, followedSource, layerAnswers, noNode)
import Haskoin.Indexer.Web.Application (application)
import Haskoin.Indexer.Web.Gate (newGate, turnsOn)
import Haskoin.Indexer.Web.Health (defaultHealthLimits)
import Haskoin.Indexer.Web.Limits (WebLimits)
import Haskoin.Network.Constants (KnownNetwork, btcRegTest)
import Haskoin.Network.Data (Net (..), Network)
import Network.HTTP.Types (Method, RequestHeaders, ResponseHeaders, decodePathSegments, parseQuery, statusCode)
import Network.Socket (SockAddr)
import Network.Wai (Application, RequestBodyLength (..), defaultRequest, responseToStream, setRequestBodyChunks)
import Network.Wai.Internal (Request (..), ResponseReceived (..))

-- | What an application answered.
data Reply = Reply
  { status :: Int,
    headers :: ResponseHeaders,
    body :: L.ByteString
  }
  deriving (Eq, Show)

-- | The routes, with bounds and answers, and a log that nobody reads.
serve :: WebLimits -> Answers 'BtcRegTest -> IO Application
serve limits answers = fst <$> serveLogged limits answers

-- | What the answers of the version 0.1.0 of an indexer of regtest ask of
-- a node, when it has none, with the bounds of @\/health@ of
-- haskoin-store.
withoutNode :: NodeAnswers 'BtcRegTest
withoutNode = noNode defaultHealthLimits btcRegTest "0.1.0"

-- | The routes of layers that do not change, with bounds, without a node.
serveLayers :: WebLimits -> Layers 'BtcRegTest -> IO Application
serveLayers limits layers = serve limits (layerAnswers withoutNode layers)

-- | 'serveLayers' for an indexer of a network: the addresses of the
-- requests and of the answers are those of the network.
serveLayersOn :: (KnownNetwork n) => Network n -> WebLimits -> Layers n -> IO Application
serveLayersOn network limits layers = fst <$> serveSource limits (fixedSource network (layerAnswers (noNode defaultHealthLimits network "0.1.0") layers))

-- | The routes of the layers of a follower, with bounds, without a node:
-- each request takes the layers of now.
serveFollower :: WebLimits -> Follower 'BtcRegTest -> IO Application
serveFollower limits follower = fmap fst . serveSource limits =<< followedSource btcRegTest withoutNode follower

-- | The routes, with bounds and answers, and what reads the lines of
-- their log so far.
serveLogged :: WebLimits -> Answers 'BtcRegTest -> IO (Application, IO [String])
serveLogged limits answers = serveSource limits (fixedSource btcRegTest answers)

-- | The routes, with bounds and where the answers come from, and what
-- reads the lines of their log so far.
serveSource :: (KnownNetwork n) => WebLimits -> Source n -> IO (Application, IO [String])
serveSource limits source = do
  logged <- newIORef []
  gate <- newGate (turnsOn 4)
  pure (application (\line -> atomicModifyIORef' logged (\ls -> (ls <> [line], ()))) limits gate source, readIORef logged)

-- | The reply of an application to a request: a method, a target (a path
-- and its query, as a client writes them), headers and a body. The
-- client's address is the one of WAI's @defaultRequest@, 0.0.0.0, which
-- is not on the loopback.
call :: Application -> Method -> ByteString -> RequestHeaders -> L.ByteString -> IO Reply
call = callFrom (remoteHost defaultRequest)

-- | The reply of an application to a request of a client at an address:
-- see 'call'.
callFrom :: SockAddr -> Application -> Method -> ByteString -> RequestHeaders -> L.ByteString -> IO Reply
callFrom client app method target headers body = do
  chunks <- newIORef (L.toChunks body)
  let (path, query) = B.break (== 63) target
      next = atomicModifyIORef' chunks (\case [] -> ([], B.empty); chunk : rest -> (rest, chunk))
      request =
        setRequestBodyChunks
          next
          defaultRequest
            { requestMethod = method,
              rawPathInfo = path,
              rawQueryString = query,
              pathInfo = decodePathSegments path,
              queryString = parseQuery query,
              requestHeaders = headers,
              remoteHost = client,
              requestBodyLength = KnownLength (fromIntegral (L.length body))
            }
  replied <- newIORef Nothing
  _ <- app request $ \response -> do
    let (status, responseHeaders, withBody) = responseToStream response
    built <- newIORef mempty
    withBody (\streaming -> streaming (\part -> modifyIORef' built (<> part)) (pure ()))
    bytes <- toLazyByteString <$> readIORef built
    -- The server states the length of its body: check it, then leave it out.
    let isLength (name, _) = name == "Content-Length"
        lengths = [value | (name, value) <- responseHeaders, name == "Content-Length"]
        expected = BC.pack (show (L.length bytes))
    unless (all (== expected) lengths) $
      fail ("Content-Length " <> show lengths <> " is not the body length " <> show expected)
    writeIORef replied (Just (Reply (statusCode status) (filter (not . isLength) responseHeaders) bytes))
    pure ResponseReceived
  maybe (fail "the application did not reply") pure =<< readIORef replied

-- | The reply to @GET@ of a target.
get :: Application -> ByteString -> IO Reply
get app target = call app "GET" target [] ""

-- | The reply to @POST@ of a target with a body of a type.
post :: Application -> ByteString -> ByteString -> L.ByteString -> IO Reply
post app target kind = call app "POST" target [("Content-Type", kind)]

-- | A header of a reply, by its name.
header :: ByteString -> Reply -> Maybe ByteString
header name reply = lookup (CI.mk name) reply.headers

-- | The value of a field in each object of a JSON list, in its order, or
-- in the one object of a body that is no list: the heights, or the
-- subsidies, of the blocks of an answer. 'Nothing' for a body that is
-- not JSON, or when an item has no such field.
fieldOf :: Text -> L.ByteString -> Maybe [Value]
fieldOf name body =
  decode body >>= \case
    Array items -> traverse field items
    one -> (: []) <$> field one
  where
    field = \case
      Object object -> parseMaybe (.: name) object
      _ -> Nothing
