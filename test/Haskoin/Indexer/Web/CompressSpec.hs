{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The compression of the answers: which requests ask for gzip, which
-- clients are on this machine, and what the routes of the regtest index
-- answer through the middleware to a client of another machine and to
-- one on the loopback, with gzip asked and not, for an answer large
-- enough and one too small.
module Haskoin.Indexer.Web.CompressSpec (spec) where

import Codec.Compression.GZip qualified as GZip
import Data.ByteString.Lazy qualified as L
import Haskoin.Indexer.RegtestIndex
import Haskoin.Indexer.Web.Compress (asksGzip, compressed, onThisMachine)
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Indexer.WebCalls
import Network.HTTP.Types (status200)
import Network.Socket (SockAddr (..), tupleToHostAddress, tupleToHostAddress6)
import Network.Wai (responseLBS)
import Test.Hspec

spec :: Spec
spec = do
  askSpec
  machineSpec
  sizeSpec
  aroundAll withRegtestIndex routeSpec

askSpec :: Spec
askSpec = describe "a request that asks for gzip" $ do
  it "asks for gzip with Accept-Encoding: gzip, as haskoin-wallet sends it" $
    asksGzip [("Accept-Encoding", "gzip")] `shouldBe` True
  it "asks for gzip among other codings, with weights and spaces" $
    asksGzip [("Accept-Encoding", "deflate, gzip;q=0.5, br")] `shouldBe` True
  it "asks for gzip by its old name x-gzip" $
    asksGzip [("Accept-Encoding", "x-gzip")] `shouldBe` True
  it "asks for gzip whatever the case of its letters" $
    asksGzip [("Accept-Encoding", "GZip")] `shouldBe` True
  it "asks for gzip with * when it does not name gzip" $
    asksGzip [("Accept-Encoding", "*")] `shouldBe` True
  it "asks for gzip in a second Accept-Encoding header" $
    asksGzip [("Accept-Encoding", "br"), ("Accept-Encoding", "gzip")] `shouldBe` True
  it "does not ask for gzip without Accept-Encoding" $
    asksGzip [] `shouldBe` False
  it "does not ask for gzip with other codings only" $
    asksGzip [("Accept-Encoding", "deflate, br, zstd")] `shouldBe` False
  it "refuses gzip with a weight of 0" $
    asksGzip [("Accept-Encoding", "gzip;q=0")] `shouldBe` False
  it "refuses gzip with a weight of 0.000 and spaces" $
    asksGzip [("Accept-Encoding", "br, gzip ; q=0.000")] `shouldBe` False
  it "refuses gzip named with a weight of 0, even with *" $
    asksGzip [("Accept-Encoding", "*, gzip;q=0")] `shouldBe` False
  it "does not take gzip from the name of another coding that holds it" $
    asksGzip [("Accept-Encoding", "gzipped")] `shouldBe` False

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

sizeSpec :: Spec
sizeSpec = describe "the size of an answer" $ do
  it "leaves an answer of 1,023 bytes plain" $ do
    reply <- askGzip (answering 1023)
    (header "Content-Encoding" reply, L.length reply.body) `shouldBe` (Nothing, 1023)
  it "compresses an answer of 1,024 bytes" $ do
    reply <- askGzip (answering 1024)
    (header "Content-Encoding" reply, L.length (GZip.decompress reply.body)) `shouldBe` (Just "gzip", 1024)
  it "leaves alone an answer that has a length already, whatever its size" $ do
    let app _ respond = respond (responseLBS status200 [("Content-Length", "2000")] (L.replicate 2000 97))
    reply <- askGzip app
    (header "Content-Encoding" reply, header "Content-Length" reply) `shouldBe` (Nothing, Just "2000")
  where
    askGzip app = callFrom aClient (compressed app) "GET" "/" [("Accept-Encoding", "gzip")] ""
    -- An answer of so many bytes of the letter a
    answering n _ respond = respond (responseLBS status200 [("Content-Type", "application/json")] (L.replicate n 97))

routeSpec :: SpecWith Regtest
routeSpec = describe "the answers of the routes" $ do
  it "gives a client of another machine that asks for gzip the answer compressed, which opens to the bytes of the routes" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    plain <- callFrom aClient app "GET" history [] ""
    packed <- callFrom aClient (compressed app) "GET" history [("Accept-Encoding", "gzip")] ""
    (header "Content-Encoding" packed, header "Vary" packed, GZip.decompress packed.body) `shouldBe` (Just "gzip", Just "Accept-Encoding", plain.body)
  it "gives a client of another machine that does not ask for gzip the plain answer, and says that it depends on Accept-Encoding" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    plain <- callFrom aClient app "GET" history [] ""
    reply <- callFrom aClient (compressed app) "GET" history [] ""
    reply `shouldBe` varied plain
  it "gives a client of another machine the plain answer of /block/best, too small to compress" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    plain <- callFrom aClient app "GET" "/block/best?notx=true" [] ""
    reply <- callFrom aClient (compressed app) "GET" "/block/best?notx=true" [("Accept-Encoding", "gzip")] ""
    reply `shouldBe` varied plain
  it "gives a client on the loopback that asks for gzip the answer of the routes unchanged, headers and all" $ \regtest -> do
    app <- serveLayers defaultLimits regtest.layers
    plain <- callFrom loopback app "GET" history [] ""
    callFrom loopback (compressed app) "GET" history [("Accept-Encoding", "gzip")] "" `shouldReturn` plain
  where
    -- The 260 transactions of the address of most transactions of the
    -- regtest chain, each as its id, height and position in chain.json:
    -- 29,523 bytes of JSON, well above the 1,024 that are compressed
    history = "/address/mqxifWtrBAqDkQv2eh1jaPCKcqnLapRtGx/transactions?limit=0"

-- | A reply with the header that says that it depends on Accept-Encoding.
varied :: Reply -> Reply
varied plain = Reply plain.status (plain.headers <> [("Vary", "Accept-Encoding")]) plain.body

-- | A client of another machine, on a local network.
aClient :: SockAddr
aClient = SockAddrInet 40000 (tupleToHostAddress (192, 168, 1, 110))

-- | A client on this machine.
loopback :: SockAddr
loopback = SockAddrInet 40000 (tupleToHostAddress (127, 0, 0, 1))
