{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Node.Rpc
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The calls that the indexer makes to the JSON-RPC of its node
-- (@docs\/design\/mempool-and-node.md@, "The mempool and the node").
--
-- == What it asks
--
-- * @getbestblockhash@: the best block, which the follower brings the
--   tip layer to.
-- * @getrawmempool false true@: the ids of the mempool, with the sequence
--   of the next change, when the mempool is read whole. Bitcoin Cash Node
--   refuses the second parameter and has no sequence: @getrawmempool@
--   alone gives it the ids.
-- * @getmempoolinfo@: whether the node has loaded the mempool that it
--   kept on its drive, before its list is taken for its whole mempool.
-- * @getrawtransaction@ and @getmempoolentry@: a transaction of the
--   mempool and the time that it entered it, several in one request; for
--   Bitcoin Cash Node, the entries first ('mempoolEntriesFirst').
-- * @sendrawtransaction@: a transaction to publish.
-- * @getconnectioncount@ and @getblockchaininfo@: the peers of the node
--   and its best header, for @\/health@, and the date when a release of
--   Bitcoin Cash Node expires.
-- * @getzmqnotifications@: where the node publishes its ZeroMQ
--   notifications, so that the user gives no second address.
-- * @getnetworkinfo@: the version of the node, which the indexer checks
--   ("Haskoin.Indexer.Node.Version").
--
-- == The design
--
-- Each request goes on a connection of its own (@Connection: close@), as
-- haskoin-store sends them: the node closes a connection that waits more
-- than 30 s, and a request on one that it closed would fail. A request
-- costs a connection on the machine, a fraction of a millisecond.
--
-- The node is reached on its address, with the user and the password of
-- the address when it has them, or else with the cookie that the node
-- writes in its data folder at each start: the cookie is read again for
-- each request, so a node that starts again is reached with its new one.
--
-- What is pure, the bodies of the requests and the reading of the
-- answers, is apart from the requests themselves ('callsBody',
-- 'answerOf', 'answersOf'), and tested on answers of a regtest node.
module Haskoin.Indexer.Node.Rpc
  ( -- * Where the node answers
    RpcAddress (..),
    Credentials (..),
    parseRpcAddress,
    describeRpcAddress,

    -- * Requests
    Rpc,
    newRpc,
    rpcAddress,
    withRunBy,
    rpcRunBy,
    walletRpc,
    RpcFailure (..),
    describeRpcFailure,
    expired,
    loading,
    call,
    callMany,

    -- * The calls of the indexer
    bestBlockHash,
    mempoolLoaded,
    Snapshot (..),
    mempoolSnapshot,
    mempoolIds,
    mempoolEntries,
    mempoolEntriesFirst,
    Sent (..),
    sendTransaction,
    sentOf,
    nodeSaid,
    NodeFacts (..),
    nodeFacts,
    zmqNotifications,
    nodeVersion,

    -- * Pure parts
    callsBody,
    answerOf,
    answersOf,
    cookieCredentials,
    versionOf,
    expiryOf,
  )
where

import Control.Exception (displayException, fromException, try)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.Bytewise.Json (FromJSON (..), Parser, Value (..), eitherDecode, object, parseEither, withObject, (.!=), (.:), (.:?), (.=))
import Data.Bytewise.Json qualified as Json
import Data.List (isPrefixOf, sortOn)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32, Word64)
import GHC.IO.Exception (IOException (..))
import Haskoin.Block.Common (BlockHash, BlockHeight)
import Haskoin.Indexer.Audience (RunBy (..))
import Haskoin.Indexer.Node.Version (NodeVersion (..))
import Haskoin.Transaction.Common (Tx, TxHash, encodeTx, txHashToHex)
import Haskoin.Util (decodeHex, encodeHex)
import Network.HTTP.Client (HttpException (..), HttpExceptionContent (..), Manager, Request (..), RequestBody (..), Response (..), applyBasicAuth, defaultManagerSettings, defaultRequest, httpLbs, managerResponseTimeout, newManager, responseTimeoutMicro)
import Network.HTTP.Types (statusCode)
import Text.Read (readMaybe)

-- | Where the RPC of the node answers.
data RpcAddress = RpcAddress
  { host :: !String,
    port :: !Int,
    -- | the user and the password of the address, or 'Nothing' for the
    -- cookie of the node
    user :: !(Maybe (String, String))
  }
  deriving (Eq, Show)

-- | How the indexer proves itself to the node.
data Credentials
  = -- | the cookie file that the node writes at each start
    Cookie !FilePath
  | -- | a user and a password
    Password !String !String
  deriving (Eq, Show)

-- | An address of the RPC as haskoin-store takes it
-- (@http:\/\/USER:PASSWORD\@HOST:PORT@), with the port of a network when
-- it gives none, or the reason that it is none, which repeats the address
-- without its password.
parseRpcAddress :: Int -> String -> Either String RpcAddress
parseRpcAddress defaultPort text = case stripPrefix "http://" text of
  Nothing -> Left ("the address of the RPC must start with http://: " <> hidePassword text)
  Just rest -> do
    let place = takeWhile (/= '/') rest
        (user, hostPort) = case break (== '@') (reverse place) of
          (after, '@' : before) -> (Just (reverse before), reverse after)
          _ -> (Nothing, place)
        (host, port) = case break (== ':') (reverse hostPort) of
          (digits, ':' : name) | Just number <- readMaybe (reverse digits) -> (unbracket (reverse name), Just number)
          _ -> (unbracket hostPort, Nothing)
    credentials <- traverse userPassword user
    if null host
      then Left ("no host in the address of the RPC: " <> hidePassword text)
      else case port of
        Just number | number <= 0 || number >= 65536 -> Left ("not a port in the address of the RPC: " <> hidePassword text)
        _ -> Right RpcAddress {host, port = maybe defaultPort id port, user = credentials}
  where
    stripPrefix prefix value = if take (length prefix) value == prefix then Just (drop (length prefix) value) else Nothing
    userPassword pair = case break (== ':') pair of
      (name, ':' : password) -> Right (name, password)
      _ -> Left ("the address of the RPC names a user without a password: " <> takeWhile (/= '@') text)
    unbracket name = case name of
      '[' : more | not (null more), last more == ']' -> init more
      _ -> name

-- | An address as the user wrote it, with @...@ in the place of its
-- password, so that a message that repeats it does not print it.
hidePassword :: String -> String
hidePassword text = scheme <> hidden <> path
  where
    (scheme, remainder) = splitScheme "" text
    splitScheme seen rest = case rest of
      _ | "://" `isPrefixOf` rest -> (reverse seen <> "://", drop 3 rest)
      c : more -> splitScheme (c : seen) more
      [] -> ("", text)
    (place, path) = break (== '/') remainder
    hidden = case break (== '@') (reverse place) of
      (host, '@' : credentials) | (name, ':' : _) <- break (== ':') (reverse credentials) -> name <> ":...@" <> reverse host
      _ -> place

-- | An address of the RPC, without its password.
describeRpcAddress :: RpcAddress -> String
describeRpcAddress address = "http://" <> maybe "" (\(name, _) -> name <> ":...@") address.user <> hostName <> ":" <> show address.port
  where
    hostName = if ':' `elem` address.host then "[" <> address.host <> "]" else address.host

-- | The RPC of a node: where it answers, how to prove oneself to it, and
-- the connections of the requests.
data Rpc = Rpc
  { address :: !RpcAddress,
    credentials :: !Credentials,
    manager :: !Manager,
    -- | the path of the requests: @\/@, or that of a wallet of the node
    -- ('walletRpc')
    path :: !ByteString,
    -- | who runs the node, which decides the remedy of its failures
    -- ('describeRpcFailure') and of the sentences about the node
    runBy :: !RunBy
  }

-- | The RPC of a node at an address, with the cookie file of its data
-- folder when the address has no user: a node of the user's, until
-- 'withRunBy' says otherwise.
newRpc :: RpcAddress -> FilePath -> IO Rpc
newRpc address cookie = do
  -- 60 s: a request of a thousand transactions on a node that checks a
  -- block takes seconds, and a node that hangs is given up
  manager <- newManager defaultManagerSettings {managerResponseTimeout = responseTimeoutMicro 60000000}
  pure Rpc {address, credentials = maybe (Cookie cookie) (uncurry Password) address.user, manager, path = "/", runBy = RunByUser}

-- | Where the RPC answers.
rpcAddress :: Rpc -> RpcAddress
rpcAddress rpc = rpc.address

-- | The RPC of a node that another runs: the RPC of the node that the
-- indexer runs, with the reader of its sentences.
withRunBy :: RunBy -> Rpc -> Rpc
withRunBy runBy rpc = Rpc {address = rpc.address, credentials = rpc.credentials, manager = rpc.manager, path = rpc.path, runBy}

-- | Who runs the node behind the RPC.
rpcRunBy :: Rpc -> RunBy
rpcRunBy rpc = rpc.runBy

-- | The RPC of one wallet of the node, by its name: its calls go to the
-- path @\/wallet\/NAME@, as a node that has several wallets loaded asks
-- for a call of a wallet. The indexer calls no wallet; a trial of
-- @bench\/trials@ pays and spends with the wallets of its node.
walletRpc :: Text -> Rpc -> Rpc
walletRpc name rpc = Rpc {address = rpc.address, credentials = rpc.credentials, manager = rpc.manager, path = "/wallet/" <> C.pack (T.unpack name), runBy = rpc.runBy}

-- | Why a request gave no answer.
data RpcFailure
  = -- | the node cannot be reached, with the reason of the system
    Unreachable !String
  | -- | the cookie file cannot be read, with the reason
    NoCookie !FilePath !String
  | -- | the node refused the user and the password, or the cookie
    Unauthorised
  | -- | the answer is not one of the RPC, with what is wrong
    Unreadable !String
  | -- | the node answered the call with an error: its code and message
    NodeError !Int !Text
  deriving (Eq, Show)

-- | A sentence that says why a request to the RPC gave no answer. The
-- remedies of the credentials name @--node-rpc@ for a node of the user's
-- ('rpcRunBy'); the node that the indexer runs writes its cookie, and no
-- one gives its RPC.
describeRpcFailure :: Rpc -> RpcFailure -> String
describeRpcFailure rpc = \case
  Unreachable why -> "The RPC of the node at " <> describeRpcAddress address <> " cannot be reached: " <> why <> "."
  NoCookie path why -> "The cookie file of the node, " <> path <> ", cannot be read: " <> why <> ". The node writes it when it starts" <> ownRemedy ", unless its bitcoin.conf sets rpcpassword: then give --node-rpc http://USER:PASSWORD@HOST:PORT." "."
  Unauthorised -> "The RPC of the node at " <> describeRpcAddress address <> " refused the credentials of the indexer: " <> ownRemedy "check the user and the password of --node-rpc, or that the cookie file is the node's." "the cookie file is not the node's."
  Unreadable why -> "The RPC at " <> describeRpcAddress address <> " gave an answer that the indexer cannot read: " <> why <> "."
  NodeError code message -> "The node answered with error " <> show code <> ": " <> T.unpack message <> "."
  where
    address = rpc.address
    -- The user who runs the node gives its RPC; the node that the indexer
    -- runs has no password and no option of its RPC, for either reader.
    ownRemedy :: String -> String -> String
    ownRemedy theirs indexers = case rpc.runBy of
      RunByUser -> theirs
      RunByIndexer _ -> indexers

-- | Whether a failure says that the node is a release of Bitcoin Cash
-- Node past its date of expiry: it then refuses every call but @stop@,
-- with error −100 (@RPC_DISABLED@), until it is updated or started with
-- @expire=0@.
expired :: RpcFailure -> Bool
expired = \case
  NodeError (-100) _ -> True
  _ -> False

-- | Whether a failure says that the node is still loading, at its start:
-- error −28 (@RPC_IN_WARMUP@), which Bitcoin Core and Bitcoin Cash Node
-- give to every call until they have read their block index and their
-- chain.
loading :: RpcFailure -> Bool
loading = \case
  NodeError (-28) _ -> True
  _ -> False

-- | The body of a request of calls, each a method and its parameters,
-- numbered from 0 by their order: one call, or several in a batch.
callsBody :: [(Text, [Value])] -> L.ByteString
callsBody = \case
  [one] -> Json.encode (callObject (0 :: Int, one))
  several -> Json.encode (map callObject (zip [0 :: Int ..] several))
  where
    callObject (number, (method, params)) = object ["jsonrpc" .= ("1.0" :: Text), "id" .= number, "method" .= method, "params" .= params]

-- | The result of a call, or its error, from the answer of the node.
answerOf :: L.ByteString -> Either RpcFailure Value
answerOf body = either (Left . Unreadable) id (eitherDecode body >>= parseEither callAnswer)

-- | The results of a batch of so many calls, in their order, each with
-- its error, from the answer of the node. One call is sent alone
-- ('callsBody'), and its answer is one object.
answersOf :: Int -> L.ByteString -> Either RpcFailure [Either RpcFailure Value]
answersOf 1 body = either (Left . Unreadable) (Right . pure) (eitherDecode body >>= parseEither callAnswer)
answersOf count body = do
  answers <- either (Left . Unreadable) Right (eitherDecode body >>= parseEither (mapM numbered))
  let ordered = sortOn fst answers
  if map fst ordered == [0 .. count - 1]
    then Right (map snd ordered)
    else Left (Unreadable ("the answer has " <> show (length answers) <> " results for " <> show count <> " calls"))
  where
    numbered :: Value -> Parser (Int, Either RpcFailure Value)
    numbered = withObject "answer" $ \answer -> (,) <$> answer .: "id" <*> callAnswer (Object answer)

-- | A result, or the error of the call, from an answer to one call.
callAnswer :: Value -> Parser (Either RpcFailure Value)
callAnswer = withObject "answer" $ \answer ->
  answer .: "error" >>= \case
    Null -> Right <$> answer .: "result"
    failure -> Left <$> withObject "error" (\e -> NodeError <$> e .: "code" <*> e .: "message") failure

-- | The user and the password of the content of a cookie file.
cookieCredentials :: ByteString -> Maybe (String, String)
cookieCredentials content = case C.break (== ':') (C.strip content) of
  (name, password) | not (C.null name), Just (':', rest) <- C.uncons password, not (C.null rest) -> Just (C.unpack name, C.unpack rest)
  _ -> Nothing

-- | One call, or the failure of its request.
call :: Rpc -> Text -> [Value] -> IO (Either RpcFailure Value)
call rpc method params = (>>= answerOf) <$> post rpc (callsBody [(method, params)])

-- | Several calls in one request, in their order, each with its error, or
-- the failure of the request.
callMany :: Rpc -> [(Text, [Value])] -> IO (Either RpcFailure [Either RpcFailure Value])
callMany _ [] = pure (Right [])
callMany rpc calls = (>>= answersOf (length calls)) <$> post rpc (callsBody calls)

-- | The body of the answer to a request, or why there is none. An answer
-- of the node with an error of a call comes with the status 500 or 404,
-- and its body says the error.
post :: Rpc -> L.ByteString -> IO (Either RpcFailure L.ByteString)
post rpc body = do
  credentials <- case rpc.credentials of
    Password name password -> pure (Right (name, password))
    Cookie path -> either (\(e :: IOException) -> Left (NoCookie path (displayException e))) (maybe (Left (NoCookie path "it does not hold a user and a password")) Right . cookieCredentials) <$> try (C.readFile path)
  case credentials of
    Left failure -> pure (Left failure)
    Right (name, password) -> do
      let request =
            applyBasicAuth (C.pack name) (C.pack password) $
              defaultRequest
                { method = "POST",
                  host = C.pack rpc.address.host,
                  port = rpc.address.port,
                  path = rpc.path,
                  requestHeaders = [("Content-Type", "application/json"), ("Connection", "close")],
                  requestBody = RequestBodyLBS body
                }
      try (httpLbs request rpc.manager) >>= \case
        Left (e :: HttpException) -> pure (Left (Unreachable (reasonOf e)))
        Right response
          | statusCode (responseStatus response) == 401 -> pure (Left Unauthorised)
          | otherwise -> pure (Right (responseBody response))

-- | The reason that a request failed, in the words of the system, such
-- as "Connection refused".
reasonOf :: HttpException -> String
reasonOf = \case
  HttpExceptionRequest _ (ConnectionFailure e) -> maybe (displayException e) (\(io :: IOException) -> io.ioe_description) (fromException e)
  HttpExceptionRequest _ ResponseTimeout -> "it gave no answer within 60 s"
  HttpExceptionRequest _ ConnectionTimeout -> "the connection timed out"
  HttpExceptionRequest _ content -> takeWhile (/= '\n') (show content)
  InvalidUrlException url why -> url <> ": " <> why

-- | The value of a result, or the failure of a result that is not one.
resultOf :: (Value -> Parser a) -> Either RpcFailure Value -> Either RpcFailure a
resultOf parser = (>>= either (Left . Unreadable) Right . parseEither parser)

-- | The hash of the best block of the node.
bestBlockHash :: Rpc -> IO (Either RpcFailure BlockHash)
bestBlockHash rpc = resultOf parseJSON <$> call rpc "getbestblockhash" []

-- | Whether the node has loaded the mempool that it kept on its drive
-- (@loaded@ of @getmempoolinfo@). After its start, a node answers its
-- RPC while it still loads @mempool.dat@, for up to some minutes on
-- mainnet: the list of its mempool is then only the part loaded so far,
-- and no later answer or message says that it was not whole. An answer
-- that does not say counts as loaded.
mempoolLoaded :: Rpc -> IO (Either RpcFailure Bool)
mempoolLoaded rpc = resultOf (withObject "mempool" (\info -> info .:? "loaded" .!= True)) <$> call rpc "getmempoolinfo" []

-- | The mempool of the node, as @getrawmempool false true@ lists it.
data Snapshot = Snapshot
  { txids :: ![TxHash],
    -- | the sequence of the next change of the mempool: every change
    -- below it is in the list
    sequence :: !Word64
  }
  deriving (Eq, Show)

-- | The ids of the mempool of the node, and the sequence of its next
-- change.
mempoolSnapshot :: Rpc -> IO (Either RpcFailure Snapshot)
mempoolSnapshot rpc = resultOf snapshot <$> call rpc "getrawmempool" [Bool False, Bool True]
  where
    snapshot = withObject "mempool" $ \listed -> Snapshot <$> listed .: "txids" <*> listed .: "mempool_sequence"

-- | Transactions of the mempool of the node, in the order of their ids,
-- each with the second that it entered the mempool, in one request: a
-- transaction that the mempool of the node no longer has gives
-- 'Nothing'.
mempoolEntries :: Rpc -> [TxHash] -> IO (Either RpcFailure [Maybe (ByteString, Word64)])
mempoolEntries rpc txids = fmap pairs <$> callMany rpc (concat [[("getrawtransaction", [hexId txid]), ("getmempoolentry", [hexId txid])] | txid <- txids])
  where
    pairs = \case
      raw : entry : rest -> ((,) <$> rawOf raw <*> timeOf entry) : pairs rest
      _ -> []

-- | The ids of the mempool of the node, as @getrawmempool@ lists them
-- with no parameter: with no sequence, which Bitcoin Cash Node does not
-- have.
mempoolIds :: Rpc -> IO (Either RpcFailure [TxHash])
mempoolIds rpc = resultOf parseJSON <$> call rpc "getrawmempool" []

-- | 'mempoolEntries', asked in two requests: the entries of all the
-- transactions, and then the bytes of those that the mempool has.
--
-- Bitcoin Cash Node answers @getrawtransaction@ of a transaction of a
-- block, with no index of transactions, by reading that whole block from
-- its files, under its main lock (@GetTransaction@ of its
-- @validation.cpp@): a block of 32 MB for each id. Most ids that the node
-- announces and the mempool of the indexer does not have are those of a
-- block that it has just connected: the first request leaves them out,
-- for the price of a lookup in the node's mempool each. A transaction
-- that a block confirms between the two requests is still read from its
-- block.
mempoolEntriesFirst :: Rpc -> [TxHash] -> IO (Either RpcFailure [Maybe (ByteString, Word64)])
mempoolEntriesFirst rpc txids =
  callMany rpc [("getmempoolentry", [hexId txid]) | txid <- txids] >>= \case
    Left failure -> pure (Left failure)
    Right entries -> do
      let times = map timeOf entries
      fmap (joined times . map rawOf) <$> callMany rpc [("getrawtransaction", [hexId txid]) | (txid, Just _) <- zip txids times]
  where
    -- Each time with the next bytes, for the transactions that have one
    joined (Just time : times) (raw : raws) = ((,time) <$> raw) : joined times raws
    joined (Nothing : times) raws = Nothing : joined times raws
    joined _ _ = []

-- | A transaction id as a parameter of a call.
hexId :: TxHash -> Value
hexId = String . txHashToHex

-- | The bytes of a transaction, from the answer to @getrawtransaction@.
rawOf :: Either RpcFailure Value -> Maybe ByteString
rawOf = either (const Nothing) Just . resultOf (\value -> parseJSON value >>= maybe (fail "not hex") pure . decodeHex)

-- | The second that a transaction entered the mempool, from the answer to
-- @getmempoolentry@.
timeOf :: Either RpcFailure Value -> Maybe Word64
timeOf = either (const Nothing) Just . resultOf (withObject "entry" (.: "time"))

-- | What the node did with a transaction to publish.
data Sent
  = -- | it took it into its mempool, or had it there already
    Taken
  | -- | it has it in a block of its chain already
    InChain
  | -- | it refused it, with its reason
    Declined !Text
  deriving (Eq, Show)

-- | Hands a transaction to the node (@sendrawtransaction@).
sendTransaction :: Rpc -> Tx n -> IO (Either RpcFailure Sent)
sendTransaction rpc tx = sentOf <$> call rpc "sendrawtransaction" [String (encodeHex (encodeTx tx))]

-- | What the node did with a transaction, from its answer. A node that
-- still loads ('loading') or that is past its date of expiry ('expired')
-- did not look at the transaction: it could not be asked, as a node that
-- does not answer. Any other error of the node is what it said of the
-- transaction ('nodeSaid').
sentOf :: Either RpcFailure Value -> Either RpcFailure Sent
sentOf = \case
  Right _ -> Right Taken
  Left failure | loading failure || expired failure -> Left failure
  Left (NodeError code why) -> Right (nodeSaid code why)
  Left failure -> Left failure

-- | What an error of the node to @sendrawtransaction@ says of the
-- transaction, by its code first.
--
-- * −27 (@RPC_VERIFY_ALREADY_IN_CHAIN@ of Bitcoin Cash Node,
--   @RPC_VERIFY_ALREADY_IN_UTXO_SET@ of Bitcoin Core): an output of the
--   transaction is unspent in the node's chain, so a block holds it.
--   Both nodes give this code in that one case of the call.
-- * −26 (@RPC_VERIFY_REJECTED@), a refusal of the mempool, whose message
--   starts with its reason: @txn-already-known@ says the same as −27
--   (the outputs are in the chain's coins), and @txn-already-in-mempool@
--   that the mempool has the transaction. Both nodes check the chain and
--   the mempool before the mempool judges, so neither reason comes in
--   practice; they are read for what they mean all the same.
-- * Anything else is a refusal, in the node's words.
--
-- haskoin-store reads the words alone: any message with "already" is a
-- success. The code is read here because a message is free text, which
-- the two nodes already word differently for the same fact, and a new
-- refusal that says "already" would become a success.
nodeSaid :: Int -> Text -> Sent
nodeSaid code why
  | code == -27 = InChain
  | code == -26 && reason == "txn-already-known" = InChain
  | code == -26 && reason == "txn-already-in-mempool" = Taken
  | otherwise = Declined why
  where
    -- Bitcoin Core writes the reason, then ", " and details; Bitcoin
    -- Cash Node the reason, then " (code N)"
    reason = T.takeWhile (`notElem` [' ', ',']) why

-- | What @\/health@ says of the node, and the log of wallet mode while
-- the node downloads the chain.
data NodeFacts = NodeFacts
  { -- | its peers
    connections :: !Word32,
    -- | the height of its best header
    headers :: !BlockHeight,
    -- | whether it says that its first download goes on
    -- (@initialblockdownload@)
    initial :: !Bool
  }
  deriving (Eq, Show)

-- | The peers and the best header of the node, in one request, with the
-- second that its release expires when it gives one ('expiryOf').
nodeFacts :: Rpc -> IO (Either RpcFailure (NodeFacts, Maybe Word64))
nodeFacts rpc =
  callMany rpc [("getconnectioncount", []), ("getblockchaininfo", [])] >>= \case
    Left failure -> pure (Left failure)
    Right [count, info] -> pure ((,) <$> (NodeFacts <$> resultOf parseJSON count <*> resultOf (withObject "info" (.: "headers")) info <*> resultOf (withObject "info" (.: "initialblockdownload")) info) <*> (expiryOf <$> info))
    Right _ -> pure (Left (Unreadable "two calls gave another count of results"))

-- | The second, since 1970, at which a release of Bitcoin Cash Node
-- expires, from its answer to @getblockchaininfo@
-- (@upgrade_status.software_expiration_time@): after it, the node refuses
-- every call ('expired'). 'Nothing' from Bitcoin Core, which has no such
-- date, and from a node started with @expire=0@.
expiryOf :: Value -> Maybe Word64
expiryOf = either (const Nothing) id . parseEither (withObject "info" (\info -> info .:? "upgrade_status" >>= maybe (pure Nothing) (withObject "upgrade" (.:? "software_expiration_time"))))

-- | The notifications that the node publishes over ZeroMQ, each its type,
-- such as @pubsequence@, and its address as the node names it.
zmqNotifications :: Rpc -> IO (Either RpcFailure [(Text, String)])
zmqNotifications rpc = resultOf channels <$> call rpc "getzmqnotifications" []
  where
    channels value = parseJSON value >>= mapM (withObject "notification" (\one -> (,) <$> one .: "type" <*> one .: "address"))

-- | The version of the node (@getnetworkinfo@).
nodeVersion :: Rpc -> IO (Either RpcFailure NodeVersion)
nodeVersion rpc = versionOf <$> call rpc "getnetworkinfo" []

-- | The version of the node, from its answer to @getnetworkinfo@.
versionOf :: Either RpcFailure Value -> Either RpcFailure NodeVersion
versionOf = resultOf (withObject "network" (\info -> NodeVersion <$> info .: "version" <*> info .: "subversion"))
