{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Web.Routes
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Which question a request asks: its route, and its parameters parsed
-- and bounded. Everything here is pure; "Haskoin.Indexer.Web.Application"
-- reads the request and answers the question.
--
-- == The problem
--
-- haskoin-wallet talks to its server through the routes of haskoin-store,
-- and reads its errors as haskoin-store words them (decision 1 of
-- @architecture.md@). So a request must find the same route, and a
-- request that is wrong must get the same error, as from haskoin-store:
-- the same status and the same JSON.
--
-- == How haskoin-store reads a request
--
-- This module follows @Haskoin.Store.Web.Router@ and the parsing of
-- @Haskoin.Store.Web@, step for step:
--
-- * The parameters are those of the query, then those of a form in the
--   body, when the request says that its body is one
--   (@application\/x-www-form-urlencoded@). The first of a name counts.
-- * The routes are tried in their order. A route takes a request of its
--   method whose path matches its own, empty segments left out. A route
--   that takes none of a parameter of the request is passed over; when
--   no route takes the request, the parameters of the first route passed
--   over are named in the error. A segment of the path that does not
--   parse passes to the next route, and a request that no route takes is
--   not found.
-- * A value of a parameter is cut at its commas and parsed by the
--   instance of @Param@ of haskoin-store-data. Each parameter is parsed in
--   the order of the route, and the first one that is wrong is named in
--   the error.
-- * A limit of 0 is the most items that a list may have, and no limit is
--   100; an offset above the most is refused.
--
-- The routes are those of the table "What the wallet asks" of
-- @architecture.md@, which haskoin-wallet asks: the others are not
-- found. One more, @\/block\/HASH@, answers nothing but is passed over
-- as in haskoin-store, for the error of an unknown parameter. Each also exists under @HEAD@, as in haskoin-store, and the
-- routes that take a list exist under @POST@, with the list in a form.
--
-- == Where the indexer reads more strictly
--
-- * A request names at most as many items as its answer may hold: 5,000
--   ids of transactions, which the answer holds whole, and 200,000
--   addresses or heights, or 5,000 heights with the ids of the
--   transactions of each block. haskoin-store has no such bound: a form of a million
--   addresses is read whole.
-- * A number of a parameter is compared with its bound before it is cut
--   to 32 bits. haskoin-store cuts it first, so that a limit of 2^32 is
--   no limit and an offset of 2^32 is no offset, and a height of 2^32 is
--   the height 0. Here the first is the most, the second is refused, and
--   the third has no block.
module Haskoin.Indexer.Web.Routes
  ( -- * Questions
    Question (..),
    Paging (..),

    -- * Requests
    Asked (..),
    askedOf,
    question,
    isPublish,

    -- * Parts
    decodeTxBody,
  )
where

import Control.Monad (when)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C
import Data.Char (isSpace)
import Data.List (nub)
import Data.Maybe (fromMaybe)
import Data.Proxy (Proxy (..))
import Data.Serialize.Get (isEmpty, runGet)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8Lenient)
import Data.Word (Word32)
import Haskoin.Address (Address)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Answers (TxList (..))
import Haskoin.Indexer.Web.Limits (WebLimits (..))
import Haskoin.Network.Data (Network, getNetworkTx)
import Haskoin.Store.Data (Except (..))
import Haskoin.Store.WebCommon (HeightsParam (..), LimitParam (..), NoTx (..), OffsetParam (..), Param (..), StartParam)
import Haskoin.Transaction.Common (Tx, TxHash)
import Haskoin.Util (decodeHex)
import Network.HTTP.Types (Method, methodGet, methodHead, methodPost, parseQueryText, queryToQueryText)
import Network.Wai qualified as Wai
import Numeric.Natural (Natural)

-- | What a request asks, its parameters parsed and bounded.
data Question
  = -- | @GET \/block\/best@
    BestBlock !TxList
  | -- | @GET \/block\/heights@
    BlocksAtHeights !TxList ![BlockHeight]
  | -- | @GET \/block\/latest@
    LatestBlocks !TxList
  | -- | @GET \/transactions\/block\/HASH@
    BlockTransactions !BlockHash
  | -- | @GET \/transactions@
    Transactions ![TxHash]
  | -- | @GET \/transactions\/raw@
    RawTransactions ![TxHash]
  | -- | @GET \/address\/balances@
    Balances ![Address]
  | -- | @GET \/address\/ADDRESS\/transactions@
    AddressTxs !Address !Paging
  | -- | @GET \/address\/unspent@
    Unspents ![Address] !Paging
  | -- | @GET \/health@
    Health
  | -- | @POST \/transactions@
    Publish !Tx
  deriving (Eq, Show)

-- | The part of a list that a request wants. The start stays as the
-- request gives it: only the answers can say where a hash is.
data Paging = Paging
  { -- | the most items, never 0
    limit :: !Word32,
    -- | the items to leave out after the start
    offset :: !Word32,
    -- | where the list starts, or 'Nothing' for its newest item
    start :: !(Maybe StartParam)
  }
  deriving (Eq, Show)

-- | What the routes read of a request.
data Asked = Asked
  { method :: !Method,
    -- | the segments of the path, the empty ones left out
    path :: ![Text],
    -- | the parameters of the query, then those of a form in the body
    params :: ![(Text, Text)],
    -- | the body, which a transaction to publish is in
    body :: !ByteString
  }
  deriving (Eq, Show)

-- | What the routes read of a request of WAI and its body, which the
-- caller read and bounded. A parameter with no value has the value "".
askedOf :: Wai.Request -> ByteString -> Asked
askedOf request body =
  Asked
    { method = Wai.requestMethod request,
      path = filter (not . T.null) (Wai.pathInfo request),
      params = [(name, fromMaybe "" value) | (name, value) <- queryToQueryText (Wai.queryString request) <> form],
      body
    }
  where
    form
      | lookup "Content-Type" (Wai.requestHeaders request) == Just "application/x-www-form-urlencoded" = parseQueryText body
      | otherwise = []

-- | Whether a request publishes a transaction, whose body may be longer
-- than a form ("Haskoin.Indexer.Web.Application").
isPublish :: Wai.Request -> Bool
isPublish request = Wai.requestMethod request == methodPost && filter (not . T.null) (Wai.pathInfo request) == ["transactions"]

-- | The question of a request, or the error that haskoin-store answers
-- it with: see the head of the module.
question :: Network -> WebLimits -> Asked -> Either Except Question
question network limits asked = go Nothing routes
  where
    method = if asked.method == methodHead then methodGet else asked.method
    go unknown [] = Left (maybe ThingNotFound unknownError unknown)
    go unknown (r : rest)
      | r.method == method,
        Just captures <- match r.pattern asked.path =
          case nub [name | (name, _) <- asked.params, name `notElem` r.accepts] of
            [] -> fromMaybe (go unknown rest) (r.parse (Parsing network limits captures asked.params asked.body))
            names -> go (Just (fromMaybe names unknown)) rest
      | otherwise = go unknown rest
    unknownError names = UserError ("Unknown parameter: " <> T.unpack (T.intercalate ", " names))

-- | A route: its method, its path, the parameters that it takes, and how
-- it reads them. 'Nothing' passes the request to the next route.
data Route = Route
  { method :: !Method,
    pattern :: ![Segment],
    accepts :: ![Text],
    parse :: Parsing -> Maybe (Either Except Question)
  }

-- | A segment of the path of a route: a word, or a part of the request
-- that the route reads.
data Segment = Word !Text | Capture !Text

-- | What a route reads a request with.
data Parsing = Parsing
  { network :: !Network,
    limits :: !WebLimits,
    captures :: ![(Text, Text)],
    params :: ![(Text, Text)],
    body :: !ByteString
  }

-- | The routes. Those that take a list also exist under @POST@.
routes :: [Route]
routes =
  concat
    [ get "/block/best" ["notx"] (\p -> Just (BestBlock <$> txList p)),
      -- @\/block\/HASH@, which the wallet does not ask, answers nothing. It
      -- stays for its parameters: it comes before @\/block\/heights@ in
      -- haskoin-store, so an unknown parameter there names @heights@ too.
      get "/block/:block" ["notx"] (const Nothing),
      get "/block/latest" ["notx"] (\p -> Just (LatestBlocks <$> txList p)),
      withPost (get "/block/heights" ["heights", "notx"] (Just . blockHeights)),
      get "/transactions/block/:block" [] (\p -> Right . BlockTransactions <$> capture p "block"),
      get "/transactions" ["txids"] (\p -> Just (Transactions <$> boundedList p (.maxFullItems))),
      withPost (get "/transactions/raw" ["txids"] (\p -> Just (RawTransactions <$> boundedList p (.maxFullItems)))),
      withPost (get "/address/balances" ["addresses"] (\p -> Just (Balances <$> boundedList p (.maxItems)))),
      get "/address/:address/transactions" paging (\p -> (\address -> AddressTxs address <$> pagingOf p) <$> capture p "address"),
      withPost (get "/address/unspent" ("addresses" : paging) (\p -> Just (Unspents <$> boundedList p (.maxItems) <*> pagingOf p))),
      get "/health" [] (const (Just (Right Health))),
      [route methodPost "/transactions" [] (Just . publish)]
    ]
  where
    paging = ["limit", "offset", "height"]
    get path accepts parse = [route methodGet path accepts parse]
    withPost = concatMap (\r -> [r, Route methodPost r.pattern r.accepts r.parse])
    publish p = either (const (Left (UserError "Failed to parse request body"))) (Right . Publish) (decodeTxBody p.network p.body)

-- | A route of a method and a path, written as in haskoin-store: a
-- segment that starts with a colon is a capture.
route :: Method -> Text -> [Text] -> (Parsing -> Maybe (Either Except Question)) -> Route
route method path accepts parse = Route {method, pattern = map segment (filter (not . T.null) (T.splitOn "/" path)), accepts, parse}
  where
    segment s = maybe (Word s) Capture (T.stripPrefix ":" s)

-- | Whether a request wants the ids of the transactions of each block
-- (@notx@).
txList :: Parsing -> Either Except TxList
txList p = maybe EveryTx (\(NoTx noTx) -> if noTx then CoinbaseOnly else EveryTx) <$> optional p

-- | The blocks at heights. A height of more than 32 bits has no block.
-- The heights are bounded as short items without the ids of the
-- transactions, and as full items with them.
blockHeights :: Parsing -> Either Except Question
blockHeights p = do
  HeightsParam heights <- required p
  list <- txList p
  bounded "heights" (if list == CoinbaseOnly then p.limits.maxItems else p.limits.maxFullItems) heights
  pure (BlocksAtHeights list [fromIntegral h | h <- heights, h <= fromIntegral (maxBound :: BlockHeight)])

-- | A list that a request must give, bounded by a bound of the limits.
boundedList :: forall a. (Param [a]) => Parsing -> (WebLimits -> Word32) -> Either Except [a]
boundedList p bound = do
  items <- required p
  items <$ bounded (proxyLabel (Proxy :: Proxy [a])) (bound p.limits) items

-- | The parts of a path that match a pattern, by name, or 'Nothing'.
match :: [Segment] -> [Text] -> Maybe [(Text, Text)]
match [] [] = Just []
match (Word word : pattern) (segment : path) | word == segment = match pattern path
match (Capture name : pattern) (segment : path) = ((name, segment) :) <$> match pattern path
match _ _ = Nothing

-- | A part of the path, parsed, or 'Nothing' to pass the request to the
-- next route.
capture :: (Param a) => Parsing -> Text -> Maybe a
capture p name = lookup name p.captures >>= parseParam p.network . T.splitOn ","

-- | A parameter that a request may leave out, by its name in
-- haskoin-store-data.
optional :: forall a. (Param a) => Parsing -> Either Except (Maybe a)
optional p = case lookup label p.params of
  Nothing -> Right Nothing
  Just value -> maybe (Left (invalid label value)) (Right . Just) (parseParam p.network (T.splitOn "," value))
  where
    label = proxyLabel (Proxy :: Proxy a)

-- | A parameter that a request must give.
required :: forall a. (Param a) => Parsing -> Either Except a
required p = maybe (Left (UserError ("Missing parameter " <> T.unpack label))) Right =<< optional p
  where
    label = proxyLabel (Proxy :: Proxy a)

-- | The error of haskoin-store for a value that does not parse.
invalid :: Text -> Text -> Except
invalid name value = UserError (T.unpack ("Invalid value for parameter " <> name <> ": " <> value))

-- | Refuses a list of a parameter that has more items than a bound,
-- which 0 lifts. haskoin-store has no such bound: a form of a million
-- addresses is read whole, and a million reads follow.
bounded :: Text -> Word32 -> [a] -> Either Except ()
bounded name bound items =
  when (bound > 0 && count > fromIntegral bound) $
    Left (UserError (T.unpack ("Too many values for parameter " <> name <> ": ") <> show count <> " > " <> show bound))
  where
    count = length items

-- | The limit, the offset and the start of a list, as @parseLimits@ and
-- @validateLimit@ of haskoin-store read them: no limit is the default
-- limit, a limit of 0 or above the most is the most, and an offset above
-- the most is refused.
pagingOf :: Parsing -> Either Except Paging
pagingOf p = do
  limit <- optional p
  OffsetParam offset <- fromMaybe (OffsetParam 0) <$> optional p
  when (limits.maxOffset > 0 && offset > fromIntegral limits.maxOffset) $
    Left (UserError ("offset exceeded: " <> show offset <> " > " <> show limits.maxOffset))
  start <- optional p
  pure Paging {limit = limitOf limit, offset = fromIntegral offset, start}
  where
    limits = p.limits
    limitOf :: Maybe LimitParam -> Word32
    limitOf = fromIntegral . capped . maybe (fromIntegral limits.defaultItems) (\(LimitParam l) -> l)
    capped :: Natural -> Natural
    capped wanted
      | limits.maxItems == 0 = wanted
      | wanted == 0 = fromIntegral limits.maxItems
      | otherwise = min wanted (fromIntegral limits.maxItems)

-- | A transaction from the body of @POST \/transactions@, as
-- @decodeTxBody@ of haskoin-store reads it: hex, with white space
-- anywhere, that holds one transaction in the format of the network and
-- nothing after it.
decodeTxBody :: Network -> ByteString -> Either String Tx
decodeTxBody network body = do
  bytes <- maybe (Left "not hex") Right (decodeHex (decodeUtf8Lenient (C.filter (not . isSpace) body)))
  runGet whole bytes
  where
    whole = do
      tx <- getNetworkTx network
      done <- isEmpty
      if done then pure tx else fail "Trailing bytes after transaction"
