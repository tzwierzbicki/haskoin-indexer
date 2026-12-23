{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Web.Application
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The routes of haskoin-store that haskoin-wallet asks, as one
-- application of WAI, given the answers.
--
-- == The problem
--
-- The answers ("Haskoin.Indexer.Web.Answers") are functions of the
-- library. A client asks them over HTTP, and reads the JSON and the
-- errors of haskoin-store. Many clients may ask at once, and some
-- questions cost seconds of reads.
--
-- == The design
--
-- 'application' reads a request, finds its question
-- ("Haskoin.Indexer.Web.Routes"), asks the answers of one state of the
-- chain, and encodes the answer in the JSON of haskoin-store
-- ("Haskoin.Indexer.Web.Json").
-- It holds no state of its own besides the turns of the t'Gate', and
-- takes the answers from a t'Source', so that a test runs it on a
-- request that it makes, with no socket, and on answers of its own, and
-- the program runs it under Warp on the answers of the follower.
--
-- What it adds to the routes:
--
-- * __Turns.__ A question runs in a turn of the t'Gate'
--   ("Haskoin.Indexer.Web.Gate"): at most 'atOnce' questions are
--   admitted, and one that finds no room within 'wait' is refused with
--   429, as haskoin-store refuses it when it is full. Of those admitted,
--   a question about many items waits for one of a few turns to run. A
--   question keeps its turn, and its state of the chain, until its
--   answer is read and encoded whole; only the bytes wait for the client
--   outside them. A huge question runs in its turn on a thread of its
--   own, so that the light questions of the core of its connection do
--   not wait behind it. A health check takes no turn: it
--   reads nothing. A request that is wrong is refused before it asks for
--   a turn, where Haskoin Store 3 admits it first: under load, the store
--   may answer it 429 and the indexer 400.
-- * __A bound on each body.__ A form is read up to the bytes that its
--   items may take ('formBytes'), and a transaction to publish up to
--   twice the longest transaction in hex, as in haskoin-store. More is
--   refused with 413. Another body is not read, as in Haskoin Store: no
--   route reads it.
-- * __The errors of Haskoin Store 3.__ A refusal is the 'ApiError' of
--   haskoin-core, written by its encoder ('encodeError'), so that its
--   status and body are those of the store by construction; the headers
--   that the server of the store adds, @Allow@ and @Retry-After@, are
--   added here ('errorResponse').
-- * __Failures stay in the log.__ An answer that ends with a
--   'Failure', or with any other error, is a server error for the
--   client, which says nothing of the files of the machine; the log
--   gets the request and what went wrong. A 'Refusal' is the one failure
--   that the client reads: an index that holds a part of the chain
--   refuses a question that it cannot answer exactly, with 400 and the
--   reason, as haskoin-store answers an error of the user. The log gets
--   no line of it: the request names what the client asks, such as its
--   addresses (@failureResponse@).
--
-- The program compresses the answers around this application, for a
-- client of another machine that asks for gzip
-- ("Haskoin.Indexer.Web.Compress"). The header of haskoin-store that
-- opens every answer to the pages of any web site
-- (@Access-Control-Allow-Origin: *@) is left out: the server listens to
-- this machine by default, and a page in a browser has no business
-- reading what a wallet asks. Neither server answers the question that a
-- browser asks before such a page sends some requests (@OPTIONS@): it
-- gets the 405 of any method that the path does not take, or 404.
module Haskoin.Indexer.Web.Application
  ( -- * The application
    application,

    -- * Responses
    errorResponse,
    busyResponse,
  )
where

import Control.Exception (SomeAsyncException, SomeException, catch, evaluate, fromException, throwIO)
import Control.Monad ((<=<))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Builder (Builder)
import Data.ByteString.Builder.Extra (defaultChunkSize, toLazyByteStringWith, untrimmedStrategy)
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.Bytewise.Json (ToJSON (..), encodingToLazyByteString, fromEncoding)
import Data.Bytewise.Json qualified as Json
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Haskoin.Indexer.Answers (Limits (..))
import Haskoin.Indexer.Settled.Index (Failure (..), describeFailure)
import Haskoin.Indexer.Web.Answers (Answers (..), Publication (..), Report (..), Source (..), reported, sourceHealth, withAnswers)
import Haskoin.Indexer.Web.Gate (Gate, inTurn, weightOf)
import Haskoin.Indexer.Web.Json (balancesJson, blockJson, blocksJson, rawTxsJson, transactionsJson, txRefsJson, unspentsJson)
import Haskoin.Indexer.Web.Limits (WebLimits (..), formBytes)
import Haskoin.Indexer.Web.Routes (Paging (..), Question (..), RouteTable, askedOf, isForm, isPublish, question, routeTable)
import Haskoin.Network.Constants (KnownNetwork)
import Haskoin.Network.Data (Net (..), Network)
import Haskoin.Store.Api.Errors (ApiError (..), encodeError)
import Haskoin.Store.Data (Except (..), TxId (..))
import Haskoin.Transaction.Builder (maxTxSize)
import Haskoin.Transaction.Common (txHash, txHashToHex)
import Network.HTTP.Types (ResponseHeaders, Status, hContentLength, hContentType, status200, status202, status503)
import Network.Wai (Application, RequestBodyLength (..), Response, getRequestBodyChunk, rawPathInfo, rawQueryString, requestBodyLength, requestMethod, responseLBS)
import Network.Wai qualified as Wai

-- | The routes, given a log, the bounds and where the answers come from:
-- see the head of the module. The log takes one line for each request
-- that went wrong on the side of the server.
--
-- The table of the routes is built once, when the application is made
-- with its source, and every request of the server reads that one table.
application :: (KnownNetwork n) => (String -> IO ()) -> WebLimits -> Gate -> Source n -> Application
application logLine limits gate source = table `seq` answer table logLine limits gate source
  where
    table = routeTable

-- | 'application' with its table of routes. It is specialised to the two
-- main networks, so that the encoders of their answers ("Haskoin.Indexer.Web.Json")
-- run with no dictionary of the network; the others take the general code.
answer :: (KnownNetwork n) => RouteTable n -> (String -> IO ()) -> WebLimits -> Gate -> Source n -> Application
{-# SPECIALIZE answer :: RouteTable 'Btc -> (String -> IO ()) -> WebLimits -> Gate -> Source 'Btc -> Application #-}
{-# SPECIALIZE answer :: RouteTable 'Bch -> (String -> IO ()) -> WebLimits -> Gate -> Source 'Bch -> Application #-}
answer table logLine limits gate source request respond =
  received >>= \case
    Nothing -> respond (refusal RequestTooLarge)
    Just body -> case question table source.network limits (askedOf request body) of
      Left wrong -> respond (errorResponse wrong)
      Right Health -> sourceHealth source >>= respond . healthResponse
      Right asked ->
        inTurn limits gate (weightOf asked) (safely (either failureResponse Right <$> withAnswers source (\answers -> reply source.network answers asked))) >>= \case
          Nothing -> respond busyResponse
          Just (Right (response, note)) -> mapM_ (logLine . ((described <> ": ") <>)) note >> respond response
          Just (Left why) -> logLine (described <> ": " <> why) >> respond (refusal ServerError)
  where
    -- the body that a route reads, and no other, as Haskoin Store
    received
      | isPublish request = readBody (publishBytes source.network) request
      | isForm request = readBody (formBytes limits) request
      | otherwise = pure (Just B.empty)
    described = C.unpack (requestMethod request <> " " <> rawPathInfo request <> rawQueryString request)
    safely action =
      action `catch` \(e :: SomeException) -> case fromException e of
        Just (async :: SomeAsyncException) -> throwIO async
        Nothing -> pure (Left (show e))

-- | The response to a question that ended with a failure, as 'reply'
-- gives one, or what goes wrong for the log: see the head of the module.
failureResponse :: Failure -> Either String (Response, Maybe String)
failureResponse = \case
  Refusal why -> Right (refusal (UserError why), Nothing)
  failure -> Left (describeFailure failure)

-- | The most bytes of the body of a transaction to publish: twice the
-- longest transaction, in hex, and some room for white space, as
-- @maxPublishBody@ of haskoin-store.
publishBytes :: (KnownNetwork n) => Network n -> Int
publishBytes network = 2 * maxTxSize network + 4096

-- | The body of a request, or 'Nothing' when it is longer than a bound:
-- by the length that the client gives, or as soon as more was read.
readBody :: Int -> Wai.Request -> IO (Maybe ByteString)
readBody most request = case requestBodyLength request of
  KnownLength n | n > fromIntegral most -> pure Nothing
  _ -> go 0 []
  where
    go size chunks = do
      chunk <- getRequestBodyChunk request
      next size chunks chunk
    next size chunks chunk
      | B.null chunk = pure (Just (B.concat (reverse chunks)))
      | size + B.length chunk > most = pure Nothing
      | otherwise = go (size + B.length chunk) (chunk : chunks)

-- | The response to a question, from answers of a network, with a line
-- for the log when the question went wrong for a reason that is not a
-- failure of the files.
reply :: (KnownNetwork n) => Network n -> Answers n -> Question n -> IO (Either Failure (Response, Maybe String))
reply network answers = \case
  BestBlock txs -> traverse (ok . blockJson network) =<< answers.bestBlock txs
  BlocksAtHeights txs heights -> traverse (ok . blocksJson network) =<< answers.blocksAtHeights txs heights
  LatestBlocks txs -> traverse (ok . blocksJson network) =<< answers.latestBlocks txs
  BlockTransactions hash -> traverse (maybe (pure (refusal ThingNotFound, Nothing)) (ok . transactionsJson network)) =<< answers.blockTransactions hash
  Transactions txids -> traverse (ok . transactionsJson network) =<< answers.transactions txids
  RawTransactions txids -> traverse (ok . rawTxsJson) =<< answers.rawTransactions txids
  Balances addresses -> traverse (ok . balancesJson) =<< answers.balances addresses
  AddressTxs address paging -> withLimits paging (traverse (ok . txRefsJson) <=< answers.addressTxs address)
  Unspents addresses paging -> withLimits paging (traverse (ok . unspentsJson network) <=< answers.unspents addresses)
  Publish tx -> traverse (published tx) =<< answers.publish tx
  Health -> Right . (,Nothing) . healthResponse . reported <$> answers.health
  where
    -- The answers of haskoin-store with a node to hand transactions to
    published tx = \case
      InBlock -> ok (fromEncoding (toEncoding (TxId (txHash tx))))
      Published -> pure (jsonResponse status202 [] (encodingToLazyByteString (Json.pairs ("txid" Json..= txHash tx <> "message" Json..= ("A full node took the transaction." :: T.Text)))), Nothing)
      Refused why -> pure (refusal (UserError ("A node refused the transaction: " <> T.unpack why)), Nothing)
      NoNode why -> pure (refusal ServerError, Just ("cannot publish transaction " <> T.unpack (txHashToHex (txHash tx)) <> ": " <> why))
    -- The answer is encoded whole here, in the turn of its question and
    -- on its state of the chain: the encoding costs as much as the reads,
    -- and an error in it is a failure of the question. Encoded later, as
    -- Warp sends the body, it would take no turn, fail with no line in
    -- the log, and could read what the files of a state that a fold
    -- replaced no longer give.
    ok json = do
      let body = rendered json
      _ <- evaluate (L.length body)
      pure (jsonResponse status200 [] body, Nothing)
    withLimits paging answerFrom =
      maybe (pure (Right Nothing)) answers.startOf paging.start >>= \case
        Left failure -> pure (Left failure)
        Right start -> answerFrom Limits {limit = paging.limit, offset = paging.offset, start}

-- | An error of the API of Haskoin Store 3: the status and the body of
-- its encoder in haskoin-core, and the headers that the server of the
-- store adds. @Allow@ comes first, as the store sends it; @Retry-After@
-- comes with a full server (429).
errorResponse :: ApiError -> Response
errorResponse e = responseLBS status (allow <> ((hContentType, "application/json") : headers) <> retry) (encodingToLazyByteString body)
  where
    (status, headers, body) = encodeError e
    allow = case e of
      MethodNotAllowed methods -> [("Allow", encodeUtf8 (T.intercalate ", " methods))]
      _ -> []
    retry = case e of
      ServerBusy (Just seconds) -> [("Retry-After", C.pack (show seconds))]
      _ -> []

-- | An error of haskoin-store, with the status that it decides.
refusal :: Except -> Response
refusal = errorResponse . ApiExcept

-- | What a full server answers, as haskoin-store: come back in a second.
busyResponse :: Response
busyResponse = errorResponse (ServerBusy (Just 1))

-- | The answer of @\/health@, as Haskoin Store 3 (@getHealth@ of
-- @Haskoin.Store.Api.Health@): the report in the JSON of haskoin-core,
-- written by 'Haskoin.Indexer.Web.Json.healthJson', with 200 when no
-- check fails and 503 when one does, so that a load balancer reads the
-- status and a person the body; with a 503, the time to ask again; and on
-- every answer @Cache-Control: no-store@, since a report that a cache
-- kept would tell of the indexer as it was.
healthResponse :: Report -> Response
healthResponse report
  | report.ok = jsonResponse status200 [noStore] report.json
  | otherwise = jsonResponse status503 [noStore, ("Retry-After", "5")] report.json
  where
    noStore = ("Cache-Control", "no-store")

-- | The bytes of an answer. The first buffer is of 2 kB, under the size
-- (some 3.2 kB) from which the garbage collector takes a buffer of pinned
-- memory under the lock of its storage manager, as the 4 kB of
-- 'Data.ByteString.Builder.toLazyByteString' are; the next ones are of 32 kB. The buffers are not
-- trimmed: the body lives only until it is sent.
rendered :: Builder -> L.ByteString
rendered = toLazyByteStringWith (untrimmedStrategy 2048 defaultChunkSize) L.empty

-- | A response in JSON.
jsonResponse :: Status -> ResponseHeaders -> L.ByteString -> Response
jsonResponse status headers body = responseLBS status ((hContentType, "application/json") : (hContentLength, C.pack (show (L.length body))) : headers) body
