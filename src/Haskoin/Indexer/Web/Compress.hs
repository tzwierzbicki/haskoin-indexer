{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Web.Compress
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Compresses with gzip the answers of a client that asks for it and is
-- not on this machine.
--
-- == The problem
--
-- haskoin-wallet asks every question with @Accept-Encoding: gzip@, as
-- http-client does by default, and haskoin-store compresses its answers
-- for it. With gzip, the JSON of an answer of 1 KiB or more shrinks 1.7
-- to 10 times, and the answers of the sync of a wallet 2.8 times: the
-- hashes in hex the least, the repeated names, addresses and scripts the
-- most. On a network, fewer bytes arrive sooner: an answer of 16 to 64
-- KiB, compression and decompression included, arrives in 10 ms instead
-- of 34 at 10 Mbit\/s, and in 1.2 ms instead of 3.4 at 100 Mbit\/s. But
-- compression costs processor time, which the server takes from the
-- other answers: at the fastest level, 385 microseconds an answer of the
-- sync of a wallet on average, and 0.11 s for a page of 200,000
-- transactions of 23 MB. And the indexer is made to run beside the
-- user's node, where haskoin-wallet asks through the loopback of the
-- machine: there the bytes cost nothing, and compression would only
-- cost.
--
-- == The design
--
-- 'compressed' is a middleware of WAI around the routes
-- ("Haskoin.Indexer.Web.Application"), which the program adds:
--
-- * __The loopback.__ A client on this machine ('onThisMachine') gets
--   the answers of the routes as they are, headers and all, whatever it
--   asks. So does a proxy on this machine in front of the indexer, which
--   may compress on its own side.
-- * __Asked.__ A client of another machine that asks for gzip
--   ('asksGzip') gets each answer of 'smallestCompressed' bytes or more
--   in gzip. A smaller answer stays plain: it shrinks 1.3 to 2 times
--   only, its compression costs 14 to 26 microseconds of the server,
--   one to two times a whole answer of @\/health@, and it arrives
--   sooner only on a link slower than 22 to 146 Mbit\/s, by 0.35 ms at
--   most at 10 Mbit\/s. From 1 KiB on, it arrives sooner on a link up to
--   236 Mbit\/s, and from 16 KiB up to 700 to 1,500 Mbit\/s. Of the
--   answers of the sync of a wallet, those under 1 KiB are 63 % of the
--   answers and 0.25 % of the bytes. @\/health@, 978 bytes, stays plain.
-- * __Said.__ Every answer to a client of another machine says @Vary:
--   Accept-Encoding@, compressed or not, so that a cache between the
--   two keeps the answers of each kind of client apart.
-- * __The level.__ 'level' 1 of zlib, the one of haskoin-store, whose
--   answers in gzip have the same bytes. On the answers of the sync,
--   level 3 took 10 % more processor time for 1 % fewer bytes, and
--   level 6 2.2 times as much for 7 % fewer: level 6 arrives sooner than
--   level 1 only on a link slower than some 30 Mbit\/s, and its time is
--   taken from the answers of every other client.
-- * __As it is sent.__ The route encodes its answer whole, in the turn
--   of its question; compression then runs as Warp sends the answer, a
--   piece at a time, outside the turn, as the sending does. The plain
--   answer is in memory once, as without compression, with a piece of
--   the compressed one beside it; compression overlaps the link, and
--   stops when the client leaves. Compressed whole in the turn, the
--   answer would wait for its last byte before its first left, and the
--   plain and the compressed copy would be in memory together.
--
-- None of this is an option of the program: a client that cannot read
-- gzip does not ask for it, and a client on this machine gains nothing
-- from it. The package @zlib@ was a dependency already, for the archive
-- of Bitcoin Core: compression needs no other.
module Haskoin.Indexer.Web.Compress
  ( -- * The middleware
    compressed,

    -- * The rules
    asksGzip,
    onThisMachine,
    smallestCompressed,
    level,
  )
where

import Codec.Compression.GZip qualified as GZip
import Data.ByteString (ByteString)
import Data.ByteString.Builder (toLazyByteString)
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.Char (toLower)
import Data.Int (Int64)
import Network.HTTP.Types (RequestHeaders, hAcceptEncoding, hContentEncoding, hContentLength, hVary)
import Network.Socket (SockAddr (..), hostAddress6ToTuple, hostAddressToTuple)
import Network.Wai (Middleware, Response, mapResponseHeaders, remoteHost, requestHeaders, responseLBS)
import Network.Wai.Internal (Response (..))

-- | The answers of the routes, compressed with gzip for a client that
-- asks for it and is not on this machine: see the head of the module.
compressed :: Middleware
compressed app request respond
  | onThisMachine (remoteHost request) = app request respond
  | asksGzip (requestHeaders request) = app request (respond . varied . gzipped)
  | otherwise = app request (respond . varied)

-- | Says that the answer depends on what the client said it reads, so
-- that a cache between the client and the server does not give an
-- answer in gzip to a client that cannot read it.
varied :: Response -> Response
varied = mapResponseHeaders (<> [(hVary, "Accept-Encoding")])

-- | An answer of 'smallestCompressed' bytes or more, compressed as Warp
-- sends it. An answer with a length or a coding already is left alone:
-- the routes give neither, and either would be wrong once compressed.
gzipped :: Response -> Response
gzipped response = case response of
  ResponseBuilder status headers builder
    | all ((`notElem` [hContentEncoding, hContentLength]) . fst) headers,
      body <- toLazyByteString builder,
      L.compareLength body smallestCompressed /= LT ->
        responseLBS status ((hContentEncoding, "gzip") : headers) (GZip.compressWith settings body)
  _ -> response
  where
    settings = GZip.defaultCompressParams {GZip.compressLevel = GZip.compressionLevel level}

-- | The fewest bytes of an answer that is compressed, 1 KiB: below it,
-- compression costs more time than it saves on most links (see the head
-- of the module).
smallestCompressed :: Int64
smallestCompressed = 1024

-- | The level of zlib, 1: the fastest, and the one of haskoin-store (see
-- the head of the module).
level :: Int
level = 1

-- | Whether the headers of a request say that its client reads gzip: an
-- @Accept-Encoding@ that names @gzip@, or its old name @x-gzip@, or else
-- @*@, with a weight that is not 0.
asksGzip :: RequestHeaders -> Bool
asksGzip headers = case [accepted | (coding, accepted) <- codings, coding `elem` ["gzip", "x-gzip"]] of
  accepted : _ -> accepted
  [] -> lookup "*" codings == Just True
  where
    codings = [codingOf item | (name, value) <- headers, name == hAcceptEncoding, item <- C.split ',' value]

-- | A coding of an @Accept-Encoding@, in small letters, and whether its
-- weight, @q@, is not 0.
codingOf :: ByteString -> (ByteString, Bool)
codingOf item = case map trim (C.split ';' item) of
  name : parameters -> (C.map toLower name, not (any refused parameters))
  [] -> ("", False)
  where
    refused parameter = case C.stripPrefix "q=" (C.map toLower parameter) of
      Just weight -> C.all (`elem` ("0." :: String)) weight
      Nothing -> False
    trim = C.dropWhile blank . C.dropWhileEnd blank
    blank = (`elem` (" \t" :: String))

-- | Whether a client connects through the loopback of this machine:
-- 127.0.0.0\/8, @::1@, the first as an IPv6 address, or a socket of the
-- file system.
onThisMachine :: SockAddr -> Bool
onThisMachine = \case
  SockAddrInet _ host -> let (first, _, _, _) = hostAddressToTuple host in first == 127
  SockAddrInet6 _ _ host _ -> case hostAddress6ToTuple host of
    (0, 0, 0, 0, 0, 0, 0, 1) -> True
    (0, 0, 0, 0, 0, 0xffff, high, _) -> high `div` 256 == 127
    _ -> False
  SockAddrUnix _ -> True
