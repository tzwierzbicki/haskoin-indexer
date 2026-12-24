{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The compression of the answers, against the rules of haskoin-store:
-- which coding a client gets for its @Accept-Encoding@ (the cases of the
-- tests of haskoin-store and of warpy-server), which answers are
-- compressed, their headers and bytes, and the rule of the indexer alone,
-- which clients are on this machine; then what the routes of the regtest
-- index answer through the middleware to a client of another machine
-- and to one on the loopback.
module Haskoin.Indexer.Web.CompressSpec (spec) where

import Codec.Compression.GZip qualified as GZip
import Codec.Compression.Zstd.Lazy qualified as Zstd
import Control.Concurrent.Async (mapConcurrently)
import Control.Exception (throwIO)
import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as L
import Data.ByteString.Lazy.Char8 qualified as LC
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Int (Int64)
import Data.Maybe (isJust)
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.RegtestIndex
import Haskoin.Indexer.Web.Compress (compressed, onThisMachine)
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Indexer.WebCalls
import Haskoin.Network.Data (Net (..))
import Network.HTTP.Types (ResponseHeaders, status200)
import Network.Socket (SockAddr (..), tupleToHostAddress, tupleToHostAddress6)
import Network.Wai (Application, Response, defaultRequest, responseHeaders, responseLBS, responseToStream)
import Network.Wai.Internal (Request (remoteHost, requestHeaders, requestMethod), ResponseReceived (..))
import Test.Hspec

spec :: Spec
spec = do
  codingSpec
  answerSpec
  headerSpec
  machineSpec
  aroundAll withRegtestIndex routeSpec

codingSpec :: Spec
codingSpec = describe "the coding of an answer of 2,000 bytes of JSON for each Accept-Encoding" $
  forM_ codings $ \(said, offered, coding) ->
    it (said <> ": " <> show offered <> " gives " <> maybe "the answer as it is" show coding) $ do
      reply <- callFrom aClient (compressed (json 2000)) "GET" "/" [("Accept-Encoding", value) | value <- offered] ""
      header "Content-Encoding" reply `shouldBe` coding
  where
    codings :: [(String, [ByteString], Maybe ByteString)]
    codings =
      [ ("haskoin-wallet, which asks as http-client does", ["gzip"], Just "gzip"),
        ("no Accept-Encoding", [], Nothing),
        ("an empty Accept-Encoding", [""], Nothing),
        ("zstd alone", ["zstd"], Just "zstd"),
        ("both: zstd, whatever the order", ["gzip, zstd"], Just "zstd"),
        ("both, the other order", ["zstd, gzip"], Just "zstd"),
        ("Chrome", ["gzip, deflate, br, zstd"], Just "zstd"),
        ("curl --compressed without zstd", ["deflate, gzip"], Just "gzip"),
        ("two headers", ["gzip", "zstd"], Just "zstd"),
        ("a higher weight for gzip", ["zstd;q=0.5, gzip;q=0.8"], Just "gzip"),
        ("equal weights: zstd", ["zstd;q=0.8, gzip;q=0.8"], Just "zstd"),
        ("the lowest weight that is not 0", ["zstd;q=0.001"], Just "zstd"),
        ("zstd refused", ["zstd;q=0, gzip"], Just "gzip"),
        ("gzip refused", ["gzip;q=0"], Nothing),
        ("q=0.000 refuses", ["gzip;q=0.000"], Nothing),
        ("q=1.000 is 1", ["gzip;q=1.000"], Just "gzip"),
        ("a star", ["*"], Just "zstd"),
        ("a star refused", ["*;q=0"], Nothing),
        ("a star but zstd", ["*, zstd;q=0"], Just "gzip"),
        ("a star weighs less than gzip", ["deflate, gzip;q=1.0, *;q=0.5"], Just "gzip"),
        ("the example of RFC 9110", ["gzip;q=1.0, identity; q=0.5, *;q=0"], Just "gzip"),
        ("identity preferred", ["gzip;q=0.5, identity"], Nothing),
        ("identity less preferred", ["gzip, identity;q=0.5"], Just "gzip"),
        ("identity alone", ["identity"], Nothing),
        ("unknown codings", ["br, deflate, compress"], Nothing),
        ("x-gzip is gzip", ["x-gzip"], Just "gzip"),
        ("names in capitals", ["GZIP"], Just "gzip"),
        ("Q in capitals", ["Zstd;Q=0"], Nothing),
        ("a weight above 1 is ignored", ["gzip;q=2"], Nothing),
        ("four decimals are ignored", ["gzip;q=0.0001"], Nothing),
        ("1.001 is ignored", ["gzip;q=1.001"], Nothing),
        ("a weight that is no number is ignored", ["gzip;q=abc, zstd;q=0.1"], Just "zstd"),
        ("empty entries", [" , gzip ,, "], Just "gzip"),
        ("a refusal is never overruled", ["zstd, zstd;q=0"], Nothing),
        ("spaces and tabs", ["zstd ;\tq=0.2 ,gzip; q=0.1"], Just "zstd"),
        ("a name that holds gzip is not gzip", ["gzipped"], Nothing)
      ]

answerSpec :: Spec
answerSpec = describe "which answers are compressed" $ do
  it "leaves an answer of 859 bytes plain" $ do
    reply <- askZstd (json 859)
    (header "Content-Encoding" reply, L.length reply.body) `shouldBe` (Nothing, 859)
  it "compresses an answer of 860 bytes" $ do
    reply <- askZstd (json 860)
    (header "Content-Encoding" reply, L.length (Zstd.decompress reply.body)) `shouldBe` (Just "zstd", 860)
  it "leaves plain an answer whose type is not text, such as application/octet-stream" $ do
    reply <- askZstd (answering [("Content-Type", "application/octet-stream")] 2000)
    header "Content-Encoding" reply `shouldBe` Nothing
  it "compresses 1,000 bytes of the letter a with zstd at level 1 into the bytes of zstd -1 --no-check" $ do
    reply <- askZstd (json 1000)
    reply.body `shouldBe` L.fromStrict (hex "28b52ffd00484d00001061610100e32b8005")
  forM_ [("gzip", GZip.decompress), ("zstd", Zstd.decompress)] $ \(coding, open) -> do
    let ask app = callFrom aClient (compressed app) "GET" "/" [("Accept-Encoding", coding)] ""
        named what = show coding <> ": " <> what
    it (named "an answer of 3,000,000 bytes opens to its bytes") $ do
      reply <- ask (answerOf (numbers 3000000))
      open reply.body == numbers 3000000 `shouldBe` True
    it (named "an answer that a client left in the middle leaves nothing of itself in the next one") $ do
      first <- ask (answerOf (numbers 200000))
      askedBy coding (answerOf (numbers 3000000)) sentToOneWhoLeaves `shouldThrow` anyIOException
      next <- ask (answerOf (numbers 200000))
      next `shouldBe` first
    it (named "answers compressed at the same time do not mix") $ do
      let sizes = [900, 70000 .. 2000000]
      replies <- mapConcurrently (ask . answerOf . numbers) sizes
      [(L.length body, body == numbers size) | (size, reply) <- zip sizes replies, let body = open reply.body] `shouldBe` [(size, True) | size <- sizes]

  it "says the length of an answer of 1 MiB in gzip, and none of a longer one, which is compressed as it is sent" $ do
    let lengthSaid size = askedBy "gzip" (answerOf (numbers size)) (pure . isJust . lookup "Content-Length" . responseHeaders)
    -- 'callFrom' compares it with the length of the body in every test here
    ((,) <$> lengthSaid 1048576 <*> lengthSaid 1048577) `shouldReturn` (True, False)

headerSpec :: Spec
headerSpec = describe "the headers of an answer to a client of another machine" $ do
  it "says the coding of a compressed answer, and that it depends on Accept-Encoding, and does not say the length of the plain one" $ do
    reply <- askZstd (answering [("Content-Type", "application/json"), ("Content-Length", "2000")] 2000)
    -- 'callFrom' fails on a length that is not that of the body, and
    -- leaves it out
    reply.headers `shouldBe` [("Content-Encoding", "zstd"), ("Content-Type", "application/json"), ("Vary", "Accept-Encoding")]
  it "says that a plain answer of JSON depends on Accept-Encoding, for a client that asks no coding" $ do
    reply <- callFrom aClient (compressed (json 2000)) "GET" "/" [] ""
    reply.headers `shouldBe` [("Content-Type", "application/json"), ("Vary", "Accept-Encoding")]
  it "says that a plain answer of JSON depends on Accept-Encoding, for a client that names only codings that the server does not send" $ do
    reply <- callFrom aClient (compressed (json 2000)) "GET" "/" [("Accept-Encoding", "br, deflate")] ""
    reply.headers `shouldBe` [("Content-Type", "application/json"), ("Vary", "Accept-Encoding")]
  it "says that a plain answer too small to compress depends on Accept-Encoding" $ do
    reply <- askZstd (json 100)
    reply.headers `shouldBe` [("Content-Type", "application/json"), ("Vary", "Accept-Encoding")]

  it "gives a HEAD the headers of the answer to a GET, its coding included, but its length, as haskoin-store does" $ do
    reply <- callFrom aClient (compressed (json 2000)) "HEAD" "/" [("Accept-Encoding", "zstd")] ""
    reply.headers `shouldBe` [("Content-Encoding", "zstd"), ("Content-Type", "application/json"), ("Vary", "Accept-Encoding")]
  it "hands a HEAD to the routes as a HEAD" $ do
    let methodOf request respond = respond (responseLBS status200 [("Content-Type", "text/plain")] (L.fromStrict (requestMethod request)))
    reply <- callFrom aClient (compressed methodOf) "HEAD" "/" [("Accept-Encoding", "zstd")] ""
    reply.body `shouldBe` "HEAD"

machineSpec :: Spec
machineSpec = describe "a client on this machine" $ do
  it "is on this machine at 127.0.0.1" $
    onThisMachine (SockAddrInet 40000 (tupleToHostAddress (127, 0, 0, 1))) `shouldBe` True
  it "is on this machine at any address of 127.0.0.0/8" $
    onThisMachine (SockAddrInet 40000 (tupleToHostAddress (127, 1, 2, 3))) `shouldBe` True
  it "is on this machine at ::1" $
    onThisMachine (SockAddrInet6 40000 0 (tupleToHostAddress6 (0, 0, 0, 0, 0, 0, 0, 1)) 0) `shouldBe` True
  it "is on this machine at 127.0.0.1 written as an IPv6 address, ::ffff:127.0.0.1" $
    onThisMachine (SockAddrInet6 40000 0 (tupleToHostAddress6 (0, 0, 0, 0, 0, 0xffff, 0x7f00, 1)) 0) `shouldBe` True
  it "is on this machine through a socket of the file system" $
    onThisMachine (SockAddrUnix "/run/indexer.sock") `shouldBe` True
  it "is not on this machine at an address of a local network" $
    onThisMachine (SockAddrInet 40000 (tupleToHostAddress (192, 168, 1, 110))) `shouldBe` False
  it "is not on this machine at 128.0.0.1, past 127.0.0.0/8" $
    onThisMachine (SockAddrInet 40000 (tupleToHostAddress (128, 0, 0, 1))) `shouldBe` False
  it "is not on this machine at ::ffff:192.168.1.110" $
    onThisMachine (SockAddrInet6 40000 0 (tupleToHostAddress6 (0, 0, 0, 0, 0, 0xffff, 0xc0a8, 0x016e)) 0) `shouldBe` False
  it "is not on this machine at a public IPv6 address" $
    onThisMachine (SockAddrInet6 40000 0 (tupleToHostAddress6 (0x2a02, 0x1210, 0, 0, 0, 0, 0, 1)) 0) `shouldBe` False

routeSpec :: SpecWith (Regtest 'BtcRegTest)
routeSpec = describe "the answers of the routes" $ do
  it "gives a client of another machine that asks for zstd the answer in zstd, which opens to the bytes of the routes" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    plain <- callFrom aClient app "GET" history [] ""
    packed <- callFrom aClient (compressed app) "GET" history [("Accept-Encoding", "zstd")] ""
    (header "Content-Encoding" packed, header "Vary" packed, Zstd.decompress packed.body) `shouldBe` (Just "zstd", Just "Accept-Encoding", plain.body)
  it "gives haskoin-wallet, which asks for gzip, the answer in gzip, which opens to the bytes of the routes" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    plain <- callFrom aClient app "GET" history [] ""
    packed <- callFrom aClient (compressed app) "GET" history [("Accept-Encoding", "gzip")] ""
    (header "Content-Encoding" packed, header "Vary" packed, GZip.decompress packed.body) `shouldBe` (Just "gzip", Just "Accept-Encoding", plain.body)
  it "gives a client of another machine that asks no coding the plain answer, and says that it depends on Accept-Encoding" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    plain <- callFrom aClient app "GET" history [] ""
    reply <- callFrom aClient (compressed app) "GET" history [] ""
    reply `shouldBe` varied plain
  it "gives a client of another machine the plain answer of /block/best, too small to compress" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    plain <- callFrom aClient app "GET" "/block/best?notx=true" [] ""
    reply <- callFrom aClient (compressed app) "GET" "/block/best?notx=true" [("Accept-Encoding", "zstd")] ""
    reply `shouldBe` varied plain
  it "gives a client on the loopback that asks for zstd the answer of the routes unchanged, headers and all" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    plain <- callFrom loopback app "GET" history [] ""
    callFrom loopback (compressed app) "GET" history [("Accept-Encoding", "zstd, gzip")] "" `shouldReturn` plain
  where
    -- The 260 transactions of the address of most transactions of the
    -- regtest chain, each as its id, height and position in chain.json:
    -- 29,523 bytes of JSON, well above the 860 that are compressed
    history = "/address/mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx/transactions?limit=0"

-- | The reply of the middleware to a client of another machine that
-- reads zstd.
askZstd :: Application -> IO Reply
askZstd app = callFrom aClient (compressed app) "GET" "/" [("Accept-Encoding", "zstd")] ""

-- | An application that answers so many bytes of the letter a as JSON.
json :: Int -> Application
json = answering [("Content-Type", "application/json")]

-- | An application that answers so many bytes of the letter a, with
-- headers.
answering :: ResponseHeaders -> Int -> Application
answering headers n _ respond = respond (responseLBS status200 headers (L.replicate (fromIntegral n) 97))

-- | What a function makes of the response of the middleware to a client of
-- another machine that reads a coding.
askedBy :: ByteString -> Application -> (Response -> IO a) -> IO a
askedBy coding app use = do
  given <- newIORef Nothing
  _ <- compressed app defaultRequest {remoteHost = aClient, requestHeaders = [("Accept-Encoding", coding)]} $ \response ->
    ResponseReceived <$ (use response >>= writeIORef given . Just)
  maybe (fail "the application did not reply") pure =<< readIORef given

-- | Sends a response to a client that leaves at the first bytes.
sentToOneWhoLeaves :: Response -> IO ()
sentToOneWhoLeaves response = withBody (\body -> body (\_ -> throwIO (userError "the client left")) (pure ()))
  where
    (_, _, withBody) = responseToStream response

-- | An application that answers a body as JSON.
answerOf :: L.ByteString -> Application
answerOf body _ respond = respond (responseLBS status200 [("Content-Type", "application/json")] body)

-- | So many bytes of the numbers 1, 2, 3 and so on, with commas.
numbers :: Int64 -> L.ByteString
numbers size = L.take size (LC.intercalate "," (map (LC.pack . show) [1 :: Int ..]))

-- | A reply with the header that says that it depends on Accept-Encoding.
varied :: Reply -> Reply
varied plain = Reply plain.status (plain.headers <> [("Vary", "Accept-Encoding")]) plain.body

-- | A client of another machine, on a local network.
aClient :: SockAddr
aClient = SockAddrInet 40000 (tupleToHostAddress (192, 168, 1, 110))

-- | A client on this machine.
loopback :: SockAddr
loopback = SockAddrInet 40000 (tupleToHostAddress (127, 0, 0, 1))
