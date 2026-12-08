{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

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
--   reads nothing.
-- * __A bound on each body.__ A form is read up to the bytes that its
--   items may take ('formBytes'), and a transaction to publish up to
--   twice the longest transaction in hex, as in haskoin-store. More is
--   refused with 413.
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
-- ("Haskoin.Indexer.Web.Compress"). The headers of haskoin-store that
-- open the answers to the pages of any web site are left out: the server
-- listens to this machine by default, and a page in a browser has no
-- business reading what a wallet asks.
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
import Data.Aeson (ToJSON (..), encode)
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Aeson.Encoding (encodingToLazyByteString, fromEncoding)
import Data.ByteString.Builder (toLazyByteString)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Haskoin.Indexer.Answers (Limits (..))
import Haskoin.Indexer.Settled.Index (Failure (..), describeFailure)
import Haskoin.Indexer.Web.Answers (Answers (..), HealthReport (..), Publication (..), Source (..), plainReport, sourceHealth, withAnswers)
import Haskoin.Indexer.Web.Gate (Gate, inTurn, weightOf)
import Haskoin.Indexer.Web.Json (balancesJson, blockJson, blocksJson, rawTxsJson, transactionsJson, txRefsJson, unspentsJson)
import Haskoin.Indexer.Web.Limits (WebLimits (..), formBytes)
import Haskoin.Indexer.Web.Routes (Paging (..), Question (..), askedOf, isPublish, question)
import Haskoin.Network.Data (Network)
import Haskoin.Store.Data (Except (..), Healthy (..), TxId (..))
import Haskoin.Transaction.Common (txHash, txHashToHex)
import Haskoin.Transaction.Judge (maxTxSize)
import Network.HTTP.Types (ResponseHeaders, Status, hContentType, status200, status202, status413, status429, status500, status503)
import Network.HTTP.Types qualified as Http
import Network.Wai (Application, RequestBodyLength (..), Response, getRequestBodyChunk, rawPathInfo, rawQueryString, requestBodyLength, requestMethod, responseLBS)
import Network.Wai qualified as Wai
import Data.Text qualified as T

-- | The routes, given a log, the bounds and where the answers come from:
-- see the head of the module. The log takes one line for each request
-- that went wrong on the side of the server.
application :: (String -> IO ()) -> WebLimits -> Gate -> Source -> Application
application logLine limits gate source request respond =
  readBody (if isPublish request then publishBytes source.network else formBytes limits) request >>= \case
    Nothing -> respond (errorResponse RequestTooLarge)
    Just body -> case question source.network limits (askedOf request body) of
      Left refusal -> respond (errorResponse refusal)
      Right Health -> sourceHealth source >>= respond . healthResponse
      Right asked ->
        inTurn limits gate (weightOf asked) (safely (either failureResponse Right <$> withAnswers source (\answers -> reply source.network answers asked))) >>= \case
          Nothing -> respond busyResponse
          Just (Right (response, note)) -> mapM_ (logLine . ((described <> ": ") <>)) note >> respond response
          Just (Left why) -> logLine (described <> ": " <> why) >> respond (errorResponse ServerError)
  where
    described = C.unpack (requestMethod request <> " " <> rawPathInfo request <> rawQueryString request)
    safely action =
      action `catch` \(e :: SomeException) -> case fromException e of
        Just (async :: SomeAsyncException) -> throwIO async
        Nothing -> pure (Left (show e))

-- | The response to a question that ended with a failure, as 'reply'
-- gives one, or what goes wrong for the log: see the head of the module.
failureResponse :: Failure -> Either String (Response, Maybe String)
failureResponse = \case
  Refusal why -> Right (errorResponse (UserError why), Nothing)
  failure -> Left (describeFailure failure)

-- | The most bytes of the body of a transaction to publish: twice the
-- longest transaction, in hex, and some room for white space, as
-- @maxPublishBody@ of haskoin-store.
publishBytes :: Network -> Int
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
reply :: Network -> Answers -> Question -> IO (Either Failure (Response, Maybe String))
reply network answers = \case
  BestBlock txs -> traverse (ok . blockJson network) =<< answers.bestBlock txs
  BlocksAtHeights txs heights -> traverse (ok . blocksJson network) =<< answers.blocksAtHeights txs heights
  LatestBlocks txs -> traverse (ok . blocksJson network) =<< answers.latestBlocks txs
  BlockTransactions hash -> traverse (maybe (pure (errorResponse ThingNotFound, Nothing)) (ok . transactionsJson network)) =<< answers.blockTransactions hash
  Transactions txids -> traverse (ok . transactionsJson network) =<< answers.transactions txids
  RawTransactions txids -> traverse (ok . rawTxsJson) =<< answers.rawTransactions txids
  Balances addresses -> traverse (ok . balancesJson network) =<< answers.balances addresses
  AddressTxs address paging -> withLimits paging (traverse (ok . txRefsJson) <=< answers.addressTxs address)
  Unspents addresses paging -> withLimits paging (traverse (ok . unspentsJson network) <=< answers.unspents addresses)
  Publish tx -> traverse (published tx) =<< answers.publish tx
  Health -> Right . (,Nothing) . healthResponse . plainReport <$> answers.health
  where
    -- The answers of haskoin-store with a node to hand transactions to
    published tx = \case
      InBlock -> ok (fromEncoding (toEncoding (TxId (txHash tx))))
      Published -> pure (jsonResponse status202 [] (encodingToLazyByteString (A.pairs ("txid" A..= txHash tx <> "message" A..= ("A full node took the transaction." :: T.Text)))), Nothing)
      Refused why -> pure (errorResponse (UserError ("A node refused the transaction: " <> T.unpack why)), Nothing)
      NoNode why -> pure (errorResponse ServerError, Just ("cannot publish transaction " <> T.unpack (txHashToHex (txHash tx)) <> ": " <> why))
    -- The answer is encoded whole here, in the turn of its question and
    -- on its state of the chain: the encoding costs as much as the reads,
    -- and an error in it is a failure of the question. Encoded later, as
    -- Warp sends the body, it would take no turn, fail with no line in
    -- the log, and could read what the files of a state that a fold
    -- replaced no longer give.
    ok json = do
      let body = toLazyByteString json
      _ <- evaluate (L.length body)
      pure (jsonResponse status200 [] body, Nothing)
    withLimits paging answer =
      maybe (pure (Right Nothing)) answers.startOf paging.start >>= \case
        Left failure -> pure (Left failure)
        Right start -> answer Limits {limit = paging.limit, offset = paging.offset, start}

-- | The error of haskoin-store, in its JSON and with its status.
errorResponse :: Except -> Response
errorResponse refusal = jsonResponse (statusOf refusal) [] (encode refusal)
  where
    statusOf = \case
      ThingNotFound -> Http.status404
      BadRequest -> Http.status400
      UserError _ -> Http.status400
      StringError _ -> Http.status400
      ServerError -> status500
      TxIndexConflict _ -> Http.status409
      ServerTimeout -> status500
      RequestTooLarge -> status413
      BehindFleet -> status503

-- | What a full server answers, as haskoin-store: come back in a second.
busyResponse :: Response
busyResponse = jsonResponse status429 [("Retry-After", "1")] "{\"error\":\"server-busy\"}"

-- | The answer of @\/health@, as haskoin-store: 503 when the report is
-- not well, with a time to come back. The fields of the indexer's own go
-- in the object of the report, beside its fields, which they never
-- replace; with none, the bytes are those of the report.
healthResponse :: HealthReport -> Response
healthResponse report
  | isOK report.check = jsonResponse status200 [] body
  | otherwise = jsonResponse status503 [("Retry-After", "5")] body
  where
    body = case (report.fields, toJSON report.check) of
      (fields@(_ : _), A.Object object) -> encode (A.Object (object <> KeyMap.fromList fields))
      _ -> encode report.check

-- | A response in JSON.
jsonResponse :: Status -> ResponseHeaders -> L.ByteString -> Response
jsonResponse status headers = responseLBS status ((hContentType, "application/json") : headers)
