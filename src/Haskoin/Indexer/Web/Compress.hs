{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Web.Compress
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Compresses with zstd or gzip the answers of a client that asks for it
-- and is not on this machine, as haskoin-store compresses them.
--
-- == The problem
--
-- haskoin-wallet asks every question with @Accept-Encoding: gzip@, as
-- http-client does by default, and haskoin-store compresses its answers
-- for it: with zstd for a client that reads zstd, else with gzip. With
-- gzip, the JSON of an answer of 1 KiB or more shrinks 1.7 to 10 times,
-- and the answers of the sync of a wallet 2.8 times: the hashes in hex the
-- least, the repeated names, addresses and scripts the most. On a network,
-- fewer bytes arrive sooner: an answer of 16 to 64 KiB, compression and
-- decompression included, arrives in 10 ms instead of 34 at 10 Mbit\/s,
-- and in 1.2 ms instead of 3.4 at 100 Mbit\/s. But compression costs
-- processor time, which the server takes from the other answers. And the
-- indexer is made to run beside the user's node, where haskoin-wallet
-- asks through the loopback of the machine: there the bytes cost nothing,
-- and compression would only cost.
--
-- == The design
--
-- 'compressed' is a middleware around the routes
-- ("Haskoin.Indexer.Web.Application"), which the program adds. Which
-- answers it compresses, and with which coding, are the rules of
-- haskoin-store: its middleware, @compressing@ of the module
-- @Warpy.Compression@ of the package warpy-server, answers a client that
-- reads zstd, and the functions of that module that hold the rules
-- ('chooseCoding', 'compressible', 'smallestCompressed') decide for the
-- others. The header of the module gives each rule with its reason. The
-- gzip is the indexer's own, since zlib took as long as the answer.
--
-- * __The loopback.__ A client on this machine ('onThisMachine') gets
--   the answers of the routes as they are, headers and all, whatever it
--   asks. So does a proxy on this machine in front of the indexer, which
--   may compress on its own side. This rule is the indexer's own:
--   haskoin-store compresses for every client.
-- * __The coding.__ zstd for a client that weighs zstd as much as gzip
--   or more in its @Accept-Encoding@, gzip (or @x-gzip@) for one that
--   reads only gzip or weighs it more, by the weights of RFC 9110, with
--   @*@ and @identity@; nothing for a client that names neither, or no
--   @Accept-Encoding@. haskoin-wallet, which asks for gzip, gets gzip.
-- * __Which answers.__ An answer of JSON of 860 bytes or more, with a
--   status that has a body. A shorter answer fits in one packet as it is.
--   All the answers of the routes are JSON. A @HEAD@ gets the headers of
--   the answer to a @GET@, as from haskoin-store, but the length.
-- * __Said.__ Every answer of JSON to a client of another machine says
--   @Vary: Accept-Encoding@, compressed or not, so that a cache between
--   the two keeps the answers of each kind of client apart.
-- * __The coders.__ gzip is made by a kernel of the indexer
--   ("Haskoin.Indexer.Kernel.Gzip"), in a sixth of the time of zlib at
--   level 1 and 12 % smaller on the answers of a sync: its bytes are not
--   those of haskoin-store, and open to the same JSON. zstd is that of
--   the middleware, at level 1: to call its library otherwise gained
--   nothing (@docs\/design\/http.md@, "The gzip of the indexer").
-- * __As it is sent.__ The route encodes its answer whole, in the turn of
--   its question; compression runs after the turn. In gzip, an answer of
--   up to 1 MiB is compressed whole, in some 1 ms, and sent with its
--   @Content-Length@. A longer one, and every one in zstd, is compressed
--   as Warp sends it, a piece at a time: its plain bytes are freed as they
--   go, its compressed bytes are never held, compression overlaps the
--   link, and it stops when the client leaves.
--
-- None of this is an option of the program: a client that cannot read
-- a coding does not ask for it, and a client on this machine gains
-- nothing from it.
module Haskoin.Indexer.Web.Compress
  ( -- * The middleware
    compressed,

    -- * The rule of the indexer
    onThisMachine,
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (Builder, byteString)
import Data.ByteString.Builder.Extra (defaultChunkSize, toLazyByteStringWith, untrimmedStrategy)
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef)
import Haskoin.Indexer.Kernel.Gzip (gzipped, withEncoder)
import Network.HTTP.Types (ResponseHeaders, hAcceptEncoding, hContentEncoding, hContentLength, hContentType, hVary, methodGet, methodHead)
import Network.Socket (SockAddr (..), hostAddress6ToTuple, hostAddressToTuple)
import Network.Wai (Middleware, Response, mapResponseHeaders, responseLBS, responseStream)
import Network.Wai.Internal (Request (..), Response (..))
import Warpy.Compression (Coding (..), chooseCoding, compressible, compressing, defaultCompression, smallestCompressed)

-- | The answers of the routes, compressed with zstd or gzip for a client
-- that asks for it and is not on this machine: see the head of the
-- module.
--
-- A client on this machine goes straight to the routes, before a header
-- is read: its path costs what it cost before there was compression.
-- Each case takes all three arguments, so that the path of a request
-- makes no closure of its own.
--
-- A client that reads neither coding gets every answer with
-- @Vary: Accept-Encoding@, which is right for JSON, and the routes make
-- nothing else.
--
-- A @HEAD@ is shown to the middleware of zstd as a @GET@, while the routes
-- get the request as it came: the answer then has the headers of the
-- answer to a @GET@, its coding included, as RFC 9110 asks and as
-- haskoin-store answers. Warp sends no body for a @HEAD@, so nothing is
-- compressed.
compressed :: Middleware
compressed app request respond
  | onThisMachine (remoteHost request) = app request respond
  | otherwise = case chooseCoding [value | (name, value) <- requestHeaders request, name == hAcceptEncoding] of
      Nothing -> app request (respond . mapResponseHeaders varied)
      Just Zstd -> storeCompression (\_ -> app request) request {requestMethod = if isHead then methodGet else requestMethod request} respond
      Just Gzip -> app request $ \answer -> inGzip isHead answer >>= respond
  where
    isHead = requestMethod request == methodHead

-- | The middleware of haskoin-store, at its default settings.
storeCompression :: Middleware
storeCompression = case compressing defaultCompression of
  Right middleware -> middleware
  -- The settings are the default levels, which are in their ranges
  Left why -> error ("the settings of the compression: " <> show why)

-- | An answer in gzip, or as it is when it is short; the headers alone for
-- a @HEAD@, without the length, which only the compression would tell.
-- What is not JSON made by a builder is left alone, as the middleware of
-- haskoin-store leaves it; the routes make none.
inGzip :: Bool -> Response -> IO Response
inGzip isHead answer = case answer of
  ResponseBuilder status headers body
    | maybe False compressible (lookup hContentType headers) -> gzipOf status headers (piecesOf body)
  _ -> pure answer
  where
    gzipOf status headers pieces
      | size < smallestCompressed = pure (mapResponseHeaders varied answer)
      | isHead = pure (responseStream status (coded Nothing) (\_ _ -> pure ()))
      | size <= longestWhole = do
          made <- newIORef []
          withEncoder $ \encoder -> gzipped encoder (\piece -> modifyIORef' made (piece :)) pieces
          body <- L.fromChunks . reverse <$> readIORef made
          pure (responseLBS status (coded (Just (L.length body))) body)
      | otherwise = do
          -- The stream takes the pieces from a reference and leaves it
          -- empty, so that those sent can be collected, whatever holds
          -- the response
          held <- newIORef pieces
          pure . responseStream status (coded Nothing) $ \write _ -> do
            body <- atomicModifyIORef' held ([],)
            withEncoder $ \encoder -> gzipped encoder (write . byteString) body
      where
        size = sum (map BS.length pieces)
        -- The length of the plain body is no longer true
        coded stated =
          (hContentEncoding, "gzip")
            : varied ([header | header@(name, _) <- headers, name /= hContentLength] <> [(hContentLength, C.pack (show n)) | Just n <- [stated]])

-- | The longest body that is compressed whole before its first byte is
-- sent, in plain bytes: 1 MiB, which takes a core some 1 ms, and
-- shrinks to some 400 kB. In a longer one, the wait for the first byte
-- and the memory of both forms would grow with the body.
longestWhole :: Int
longestWhole = 1048576

-- | The bytes of a body in pieces, which are those that the route encoded,
-- not copied, when they are longer than a few kilobytes.
piecesOf :: Builder -> [ByteString]
piecesOf = L.toChunks . toLazyByteStringWith (untrimmedStrategy 2048 defaultChunkSize) L.empty

-- | The headers with what the answer depends on. The routes set no @Vary@
-- of their own.
varied :: ResponseHeaders -> ResponseHeaders
varied = (<> [(hVary, "Accept-Encoding")])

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
