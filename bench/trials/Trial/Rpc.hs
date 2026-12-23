{-# LANGUAGE OverloadedStrings #-}

-- | The calls of the RPC of a regtest node of a trial, on the indexer's own
-- client ("Haskoin.Indexer.Node.Rpc"), and the parts of its answers.
--
-- A trial needs every call to succeed: a refusal ends the run, with the
-- method and the node's reason ('callNode'), as the Python trial's
-- exception did. The few calls whose refusal is an answer (is a
-- transaction in the mempool?) use 'Haskoin.Indexer.Node.Rpc.call'.
module Trial.Rpc
  ( -- * The end of a run
    TrialFailure (..),
    quit,
    firstOf,

    -- * Calls
    nodeAt,
    callNode,
    attempt,

    -- * Parts of an answer
    field,
    maybeField,
    text,
    integer,
    items,
    satoshisOf,
    coins,
    shown,

    -- * The store's user of the RPC
    storeUser,
    storePassword,
    rpcAuth,
  )
where

import Control.Exception (Exception, throwIO)
import Crypto.Hash.Algorithms (SHA256)
import Crypto.MAC.HMAC (HMAC, hmac, hmacGetDigest)
import Data.Bifunctor (first)
import Data.ByteString.Char8 qualified as C
import Data.Bytewise.Json (Value (..), floatingOrInteger, parseMaybe, (.:))
import Data.Text (Text)
import Data.Text qualified as T
import Haskoin.Indexer.Node.Rpc (Rpc, RpcAddress (..), call, describeRpcFailure, newRpc)
import System.FilePath ((</>))
import Text.Printf (printf)

-- | Why a run ends before its end, in a sentence: the trial prints it and
-- ends with the code 1, as the Python trial's @sys.exit@ did.
newtype TrialFailure = TrialFailure String
  deriving (Show)

instance Exception TrialFailure

-- | Ends the run with a sentence.
quit :: String -> IO a
quit = throwIO . TrialFailure

-- | The first of a list, or the end of the run with a sentence that says
-- what was missing.
firstOf :: String -> [a] -> IO a
firstOf missing = \case
  x : _ -> pure x
  [] -> quit missing

-- | The RPC of a node of the trial on a port of the loopback, with the
-- cookie of its data folder.
nodeAt :: Int -> FilePath -> IO Rpc
nodeAt port folder = newRpc RpcAddress {host = "127.0.0.1", port, user = Nothing} (folder </> "regtest" </> ".cookie")

-- | A call that must succeed, and its result.
callNode :: Rpc -> Text -> [Value] -> IO Value
callNode rpc method params = attempt rpc method params >>= either quit pure

-- | A call whose refusal is an answer: its result, or the method and the
-- node's reason.
attempt :: Rpc -> Text -> [Value] -> IO (Either String Value)
attempt rpc method params = first refused <$> call rpc method params
  where
    refused failure = T.unpack method <> ": " <> describeRpcFailure rpc failure

-- | The value of a key of an object, or the end of the run.
field :: Text -> Value -> Value
field key value = maybe (error ("no " <> T.unpack key <> " in " <> take 300 (show value))) id (maybeField key value)

-- | The value of a key of an object, if it has one.
maybeField :: Text -> Value -> Maybe Value
maybeField key = \case
  Object object -> parseMaybe (.: key) object
  _ -> Nothing

-- | A text of an answer.
text :: Value -> Text
text = \case
  String t -> t
  other -> error ("not a text: " <> take 300 (show other))

-- | A whole number of an answer.
integer :: Value -> Integer
integer = \case
  Number n | Right whole <- (floatingOrInteger n :: Either Double Integer) -> whole
  other -> error ("not a whole number: " <> take 300 (show other))

-- | The items of a list of an answer.
items :: Value -> [Value]
items = \case
  Array array -> array
  other -> error ("not a list: " <> take 300 (show other))

-- | An amount of the node, in coins, as satoshis: the client reads it as
-- an exact decimal.
satoshisOf :: Value -> Integer
satoshisOf = \case
  Number n -> either round id (floatingOrInteger (n * 100000000) :: Either Double Integer)
  other -> error ("not an amount: " <> take 300 (show other))

-- | An amount for the RPC of the node, which takes 8 decimals at most, as
-- a text: it refuses a float.
coins :: Integer -> Value
coins satoshis = String (T.pack (printf "%d.%08d" (satoshis `div` 100000000) (satoshis `mod` 100000000)))

-- | A value as text, in the messages of a run: a number, a height.
shown :: (Show a) => a -> Text
shown = T.pack . show

-- | The user of the RPC that haskoin-store is given: it takes no cookie.
storeUser, storePassword :: String
storeUser = "compare"
storePassword = "compare-store"

-- | The line @-rpcauth@ of haskoin-store's user, as @share\/rpcauth@ of
-- Bitcoin Core makes it. The node still writes its cookie, which the
-- indexer and the trial read.
rpcAuth :: String
rpcAuth = storeUser <> ":" <> salt <> "$" <> show (hmacGetDigest digest)
  where
    salt = "0123456789abcdef0123456789abcdef"
    digest = hmac (C.pack salt) (C.pack storePassword) :: HMAC SHA256
