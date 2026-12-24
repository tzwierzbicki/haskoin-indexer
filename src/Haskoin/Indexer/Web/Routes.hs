{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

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
-- @docs\/design\/decisions.md@). So a request must find the same route, and a
-- request that is wrong must get the same error, as from haskoin-store:
-- the same status and the same JSON.
--
-- == How haskoin-store reads a request
--
-- This module follows the server of Haskoin Store 3 (@warpy-server@, with
-- the settings of @Haskoin.Store.Web@) and the checks of its handlers
-- (@Haskoin.Store.Web.State@), step for step:
--
-- * The parameters are those of the query, then those of a form in the
--   body, when the request says that its body is one
--   (@application\/x-www-form-urlencoded@, in any method). The first of a
--   name counts.
-- * A request goes to the route of its path, empty segments left out,
--   and of its method; @HEAD@ is answered as @GET@, and a route that takes
--   a list also under @POST@. No two routes here have paths that one
--   request can match, so the order of the routes decides nothing but the
--   order of the methods that a 405 lists.
-- * That route refuses each parameter that it does not take, and names
--   them all: @Unknown parameter: foo, bar@. A part of its path that does
--   not parse, such as an address, is answered 404 after that.
-- * A path that has routes of other methods only is answered 405, with
--   the methods of the path in @Allow@ and in the body; another path is
--   not found (404). A path whose part does not parse has no route, so
--   another method there is 404 too.
-- * Each parameter is parsed in the order of the route, as the instance
--   of @Param@ of haskoin-core reads it, each value cut at its commas, and
--   the first one that is wrong is named. Only then are the bounds
--   checked: first the items that a request names
--   (@addresses exceeded: 200001 > 200000@), then the offset
--   (@offset exceeded: 50001 > 50000@).
-- * A limit of 0, or above the most, is the most that a list may have, and
--   no limit is 100.
--
-- The routes are those of the table "What the wallet asks" of
-- @docs\/design\/README.md@, which haskoin-wallet asks: the paths of the others
-- are not found, whatever their method.
--
-- @OPTIONS@ is a method like any other, in both servers: the 405 of a
-- method that the path does not have, or 404.
--
-- == Where the indexer differs on purpose
--
-- * The bounds of the items that a request names are those of the
--   answers: 200,000 addresses, or heights without the ids of the
--   transactions of each block, and 5,000 ids of transactions, or heights
--   with those ids. Haskoin Store refuses more than 5,000 of any, its own
--   bound; the messages are the same, with the bound of each.
module Haskoin.Indexer.Web.Routes
  ( -- * Questions
    Question (..),
    Paging (..),

    -- * Requests
    Asked (..),
    askedOf,
    RouteTable,
    routeTable,
    question,
    isPublish,
    isForm,

    -- * Parts
    decodeTxBody,
  )
where

import Control.Monad (when)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C
import Data.Bytewise (remaining, runGet)
import Data.Char (isSpace)
import Data.List (nub)
import Data.Maybe (fromMaybe, isJust)
import Data.Proxy (Proxy (..))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8Lenient)
import Data.Word (Word32)
import Haskoin.Address (Address)
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Answers (TxList (..))
import Haskoin.Indexer.Web.AddressText (Named (..), readNamed)
import Haskoin.Indexer.Web.Limits (WebLimits (..))
import Haskoin.Network.Constants (KnownNetwork, getNetworkTx)
import Haskoin.Network.Data (Net, Network)
import Haskoin.Store.Api.Errors (ApiError (..))
import Haskoin.Store.Data (Except (..))
import Haskoin.Store.WebCommon (HeightsParam (..), LimitParam (..), LimitsParam (..), NoTx (..), OffsetParam (..), Param (..), StartParam)
import Haskoin.Transaction.Common (Tx, TxHash)
import Haskoin.Util (decodeHex)
import Network.HTTP.Types (Method, methodGet, methodHead, methodPost, parseQueryText, queryToQueryText)
import Network.Wai qualified as Wai
import Numeric.Natural (Natural)

-- | What a request asks, its parameters parsed and bounded.
data Question (n :: Net)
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
    Balances ![Named n]
  | -- | @GET \/address\/ADDRESS\/transactions@
    AddressTxs !(Address n) !Paging
  | -- | @GET \/address\/unspent@
    Unspents ![Address n] !Paging
  | -- | @GET \/health@
    Health
  | -- | @POST \/transactions@
    Publish !(Tx n)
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
    form = if isForm request then parseQueryText body else []

-- | Whether the body of a request is a form of parameters: when its type
-- says so, in any method. The type is compared whole, as Haskoin Store
-- compares it: with a character set, it is no form.
isForm :: Wai.Request -> Bool
isForm request = lookup "Content-Type" (Wai.requestHeaders request) == Just "application/x-www-form-urlencoded"

-- | Whether a request publishes a transaction, whose body may be longer
-- than a form ("Haskoin.Indexer.Web.Application").
isPublish :: Wai.Request -> Bool
isPublish request = Wai.requestMethod request == methodPost && filter (not . T.null) (Wai.pathInfo request) == ["transactions"]

-- | The routes of a network, their paths split into segments: built once
-- for a server ('routeTable'), not for each request.
newtype RouteTable (n :: Net) = RouteTable [Route n]

-- | The routes of the network of the instance, built and split now. The
-- table is evaluated whole before it is returned, so that the server that
-- keeps it shares one table between its requests.
routeTable :: forall n. (KnownNetwork n) => RouteTable n
routeTable = foldr seqRoute (RouteTable table) table
  where
    table = routes :: [Route n]
    seqRoute r rest = foldr seqSegment () r.pattern `seq` rest
    seqSegment (Word w) done = w `seq` done
    seqSegment (Capture c) done = c `seq` done

-- | The question of a request, or the error that Haskoin Store answers
-- it with: see the head of the module.
question :: RouteTable n -> Network n -> WebLimits -> Asked -> Either ApiError (Question n)
question (RouteTable table) network limits asked =
  case [(r, captures) | r <- table, r.method == method, Just captures <- [match r.pattern asked.path]] of
    (r, captures) : _ -> first ApiExcept (ask r (parsing captures))
    [] -> Left (wrongMethod [r | r <- table, Just captures <- [match r.pattern asked.path], isJust (r.parse (parsing captures))])
  where
    method = if asked.method == methodHead then methodGet else asked.method
    parsing captures = Parsing network limits captures asked.params asked.body
    ask r p = case nub [name | (name, _) <- asked.params, name `notElem` r.accepts] of
      [] -> fromMaybe (Left ThingNotFound) (r.parse p)
      names -> Left (UserError ("Unknown parameter: " <> T.unpack (T.intercalate ", " names)))

-- | The error of a request that no route of its method takes, given the
-- routes of its path whose parts parse: 405 with their methods, or not
-- found when there are none.
wrongMethod :: [Route n] -> ApiError
wrongMethod [] = ApiExcept ThingNotFound
wrongMethod onPath = MethodNotAllowed (nub (concatMap methodsOf onPath))
  where
    methodsOf r
      | r.method == methodGet = ["GET", "HEAD"]
      | otherwise = [decodeUtf8Lenient r.method]

-- | A route: its method, its path, the parameters that it takes, and how
-- it reads them. 'Nothing' when a part of the path does not parse: no
-- route of the path takes the request then, whatever its method.
data Route (n :: Net) = Route
  { method :: !Method,
    pattern :: ![Segment],
    accepts :: ![Text],
    parse :: Parsing n -> Maybe (Either Except (Question n))
  }

-- | A segment of the path of a route: a word, or a part of the request
-- that the route reads.
data Segment = Word !Text | Capture !Text

-- | What a route reads a request with.
data Parsing (n :: Net) = Parsing
  { network :: !(Network n),
    limits :: !WebLimits,
    captures :: ![(Text, Text)],
    params :: ![(Text, Text)],
    body :: !ByteString
  }

-- | The routes. Those that take a list also exist under @POST@. The
-- publication comes before the list of @\/transactions@, so that a 405
-- names their methods in the order of Haskoin Store.
routes :: (KnownNetwork n) => [Route n]
routes =
  concat
    [ get "/block/best" ["notx"] (\p -> Just (BestBlock <$> txList p)),
      get "/block/latest" ["notx"] (\p -> Just (LatestBlocks <$> txList p)),
      withPost (get "/block/heights" ["heights", "notx"] (Just . blockHeights)),
      get "/transactions/block/:block" [] (\p -> Right . BlockTransactions <$> capture p "block"),
      [route methodPost "/transactions" [] (Just . publish)],
      get "/transactions" ["txids"] (\p -> Just (Transactions <$> boundedList p (.maxFullItems))),
      withPost (get "/transactions/raw" ["txids"] (\p -> Just (RawTransactions <$> boundedList p (.maxFullItems)))),
      withPost (get "/address/balances" ["addresses"] (\p -> Just (Balances <$> boundedAddresses p))),
      get "/address/:address/transactions" paging (\p -> (\address -> AddressTxs address <$> (pagingOf p =<< pageOf p)) . (.address) <$> (readNamed p.network =<< lookup "address" p.captures)),
      withPost (get "/address/unspent" ("addresses" : paging) (Just . unspents)),
      get "/health" [] (const (Just (Right Health)))
    ]
  where
    paging = ["limit", "offset", "height"]
    get path accepts parse = [route methodGet path accepts parse]
    withPost = concatMap (\r -> [r, Route methodPost r.pattern r.accepts r.parse])
    publish p = either (const (Left (UserError "Failed to parse request body"))) (Right . Publish) (decodeTxBody p.body)

-- | A route of a method and a path, written as in haskoin-store: a
-- segment that starts with a colon is a capture.
route :: Method -> Text -> [Text] -> (Parsing n -> Maybe (Either Except (Question n))) -> Route n
route method path accepts parse = Route {method, pattern = map segment (filter (not . T.null) (T.splitOn "/" path)), accepts, parse}
  where
    segment s = maybe (Word s) Capture (T.stripPrefix ":" s)

-- | Whether a request wants the ids of the transactions of each block
-- (@notx@).
txList :: Parsing n -> Either Except TxList
txList p = maybe EveryTx (\(NoTx noTx) -> if noTx then CoinbaseOnly else EveryTx) <$> optional p

-- | The blocks at heights. A height of more than 32 bits has no block, as
-- in Haskoin Store (@blocksAtHeight@ of its @Web.State@).
-- The heights are bounded as short items without the ids of the
-- transactions, and as full items with them, once both parameters
-- parsed.
blockHeights :: Parsing n -> Either Except (Question n)
blockHeights p = do
  HeightsParam heights <- required p
  list <- txList p
  bounded "heights" (if list == CoinbaseOnly then p.limits.maxItems else p.limits.maxFullItems) heights
  pure (BlocksAtHeights list [fromIntegral h | h <- heights, h <= fromIntegral (maxBound :: BlockHeight)])

-- | The unspent outputs of addresses: every parameter parsed, then the
-- count of the addresses bounded, then the offset, as Haskoin Store
-- checks them.
unspents :: (KnownNetwork n) => Parsing n -> Either Except (Question n)
unspents p = do
  addresses <- addressesOf p
  page <- pageOf p
  bounded "addresses" p.limits.maxItems addresses
  Unspents (map (.address) addresses) <$> pagingOf p page

-- | The addresses that a request must give, each with its text.
addressesOf :: (KnownNetwork n) => Parsing n -> Either Except [Named n]
addressesOf p = requiredAs "addresses" (mapM (readNamed p.network)) p

-- | 'addressesOf', bounded as 'boundedList' bounds a list.
boundedAddresses :: (KnownNetwork n) => Parsing n -> Either Except [Named n]
boundedAddresses p = do
  addresses <- addressesOf p
  addresses <$ bounded "addresses" p.limits.maxItems addresses

-- | A list that a request must give, bounded by a bound of the limits.
boundedList :: forall n a. (Param n [a]) => Parsing n -> (WebLimits -> Word32) -> Either Except [a]
boundedList p bound = do
  items <- required p
  items <$ bounded (proxyLabel p.network (Proxy :: Proxy [a])) (bound p.limits) items

-- | The parts of a path that match a pattern, by name, or 'Nothing'.
match :: [Segment] -> [Text] -> Maybe [(Text, Text)]
match [] [] = Just []
match (Word word : pattern) (segment : path) | word == segment = match pattern path
match (Capture name : pattern) (segment : path) = ((name, segment) :) <$> match pattern path
match _ _ = Nothing

-- | A part of the path, parsed, or 'Nothing' to pass the request to the
-- next route.
capture :: (Param n a) => Parsing n -> Text -> Maybe a
capture p name = lookup name p.captures >>= parseParam p.network . T.splitOn ","

-- | A parameter that a request may leave out, by its name in
-- haskoin-core.
optional :: forall n a. (Param n a) => Parsing n -> Either Except (Maybe a)
optional p = optionalAs (proxyLabel p.network (Proxy :: Proxy a)) (parseParam p.network) p

-- | 'optional' with the name of the parameter and the parser of its parts,
-- which commas separate.
optionalAs :: Text -> ([Text] -> Maybe a) -> Parsing n -> Either Except (Maybe a)
optionalAs label parse p = case lookup label p.params of
  Nothing -> Right Nothing
  Just value -> maybe (Left (invalid label value)) (Right . Just) (parse (T.splitOn "," value))

-- | A parameter that a request must give.
required :: forall n a. (Param n a) => Parsing n -> Either Except a
required p = requiredAs (proxyLabel p.network (Proxy :: Proxy a)) (parseParam p.network) p

-- | 'required' as 'optionalAs' is 'optional'.
requiredAs :: Text -> ([Text] -> Maybe a) -> Parsing n -> Either Except a
requiredAs label parse p = maybe (Left (UserError ("Missing parameter " <> T.unpack label))) Right =<< optionalAs label parse p

-- | The error of haskoin-store for a value that does not parse.
invalid :: Text -> Text -> Except
invalid name value = UserError (T.unpack ("Invalid value for parameter " <> name <> ": " <> value))

-- | Refuses a list of a parameter that has more items than a bound,
-- which 0 lifts, in the words of Haskoin Store (@checkNamed@), which
-- writes its own bound of 5,000 there: @addresses exceeded: 200001 >
-- 200000@. The items are counted as named, repeats included.
bounded :: Text -> Word32 -> [a] -> Either Except ()
bounded name bound items =
  when (bound > 0 && count > fromIntegral bound) $
    Left (UserError (T.unpack name <> " exceeded: " <> show count <> " > " <> show bound))
  where
    count = length items

-- | The parameters of a page, parsed in the order of Haskoin Store:
-- @limit@, @offset@, @height@. No offset is the offset 0.
pageOf :: Parsing n -> Either Except LimitsParam
pageOf p = LimitsParam <$> optional p <*> (fromMaybe (OffsetParam 0) <$> optional p) <*> optional p

-- | The page of a request, as @paramToLimits@ of Haskoin Store reads it
-- once every parameter parsed: no limit is the default limit, a limit of
-- 0 or above the most is the most, and an offset above the most is
-- refused. A number is compared with its bound before it is made a
-- number of 32 bits, so that 2^32 does not wrap to 0.
pagingOf :: Parsing n -> LimitsParam -> Either Except Paging
pagingOf p (LimitsParam limit (OffsetParam offset) start) = do
  when (limits.maxOffset > 0 && offset > fromIntegral limits.maxOffset) $
    Left (UserError ("offset exceeded: " <> show offset <> " > " <> show limits.maxOffset))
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
decodeTxBody :: (KnownNetwork n) => ByteString -> Either String (Tx n)
decodeTxBody body = do
  bytes <- maybe (Left "not hex") Right (decodeHex (decodeUtf8Lenient (C.filter (not . isSpace) body)))
  runGet whole bytes
  where
    whole = do
      tx <- getNetworkTx
      done <- (== 0) <$> remaining
      if done then pure tx else fail "Trailing bytes after transaction"
