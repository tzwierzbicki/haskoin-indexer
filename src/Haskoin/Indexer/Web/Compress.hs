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
-- 'compressed' is the middleware of haskoin-store, @compressing@ of
-- the module @Warpy.Compression@ of the package warpy-server, at its
-- default settings, around the routes ("Haskoin.Indexer.Web.Application"),
-- which the program adds. The rules below, but the first, are the
-- store's: the header of @Warpy.Compression@ gives each with its reason
-- and its measures. The commit of that package that @stack.yaml@ links
-- sizes the buffers of the middleware for the body and keeps its
-- compressors from one answer to the next (@docs\/design\/http.md@, "The
-- buffers and the compressors of the middleware").
--
-- * __The loopback.__ A client on this machine ('onThisMachine') gets
--   the answers of the routes as they are, headers and all, whatever it
--   asks: it never reaches the middleware. So does a proxy on
--   this machine in front of the indexer, which may compress on its own
--   side. This rule is the indexer's own: haskoin-store compresses for
--   every client.
-- * __The coding.__ zstd for a client that weighs zstd as much as gzip
--   or more in its @Accept-Encoding@, gzip (or @x-gzip@) for one that
--   reads only gzip or weighs it more, by the weights of RFC 9110, with
--   @*@ and @identity@; nothing for a client that names neither, or no
--   @Accept-Encoding@. haskoin-wallet, which asks for gzip, gets gzip.
-- * __Which answers.__ An answer of JSON of 860 bytes or more, with a
--   status that has a body. A shorter answer fits in one packet as it is.
--   All the answers of the routes are JSON. A @HEAD@ gets the headers of
--   the answer to a @GET@, as from haskoin-store ('compressed'). The
--   indexer's own gzip began at 1 KiB, where its measures had put the
--   gain above the cost; the gzip of the middleware costs a quarter of
--   that one on a small answer (7.6 microseconds of a core for the 1,194
--   bytes of @\/health@, where it took 35), so from 860 bytes the answers
--   still shrink about 2 times for less than the indexer paid at 1 KiB.
-- * __Said.__ Every answer of JSON to a client of another machine says
--   @Vary: Accept-Encoding@, compressed or not, so that a cache between
--   the two keeps the answers of each kind of client apart.
-- * __The levels.__ Level 1 of zstd and level 1 of gzip, the levels of
--   haskoin-store: its answers and these have the same bytes. Level 1 of
--   zstd makes answers smaller than gzip does, in less time: the page of
--   the 200,000 transactions of an address of testnet4, 23.2 MB, is 9.0
--   MB in gzip after 114 ms of a core, and 7.1 MB in zstd after 28 ms.
-- * __As it is sent.__ The route encodes its answer whole, in the turn
--   of its question; compression then runs as Warp sends the answer, a
--   piece at a time, outside the turn, as the sending does. The plain
--   answer is in memory once, as without compression, with the state of
--   one compressor beside it: the page above, collected every 8 pieces
--   sent, never held more than its 22.2 MiB of plain JSON. Compression
--   overlaps the link, and stops when the client leaves.
--
-- The middleware is reused rather than written again: the rules of the
-- store are then those of the indexer by construction, with no second
-- copy to keep in step. Its package brings the Haskell package @zstd@,
-- which compiles its own copy of the C library: nothing to install.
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

import Network.HTTP.Types (hAcceptEncoding, hVary, methodGet, methodHead)
import Network.Socket (SockAddr (..), hostAddress6ToTuple, hostAddressToTuple)
import Network.Wai (Middleware, mapResponseHeaders)
import Network.Wai.Internal (Request (..))
import Warpy.Compression (compressing, defaultCompression)

-- | The answers of the routes, compressed with zstd or gzip for a client
-- that asks for it and is not on this machine: see the head of the
-- module.
--
-- A client on this machine goes straight to the routes, before the
-- middleware reads a header: its path costs what it cost before there
-- was compression. The middleware's own way to leave a request alone,
-- @exempt@, would take it through the middleware first.
--
-- A request without @Accept-Encoding@ gets the answer as it is, with
-- @Vary: Accept-Encoding@, without the middleware: what the middleware
-- answers it for every answer of the routes, which are JSON, with a
-- status that has a body and no coding of their own. Through the
-- middleware, such a client got 2 % fewer answers of @\/health@ a second
-- (113,000 in place of 115,500 on 4 cores), for the 420 more bytes that
-- the middleware allocated an answer. An answer of another kind would get
-- a @Vary@ that the middleware leaves out, which costs a cache at most a
-- second copy of it.
--
-- Each case takes all three arguments, so that the path of a request
-- makes no closure of its own: written with two, as a function that
-- gives the middleware's, the wrapper allocated 280 bytes an answer,
-- beside the 690 of the middleware.
--
-- A @HEAD@ is shown to the middleware as a @GET@, while the routes get
-- the request as it came: the answer then has the headers of the answer
-- to a @GET@, its coding included, as RFC 9110 asks and as
-- haskoin-store answers, since its handling of HEAD requests runs outside
-- the middleware. Warp sends no body for a @HEAD@, so nothing is
-- compressed. Shown as it is, a @HEAD@ would get its answer without
-- @Content-Encoding@ and @Vary@.
compressed :: Middleware
compressed app request respond
  | onThisMachine (remoteHost request) = app request respond
  | all ((/= hAcceptEncoding) . fst) (requestHeaders request) = app request (respond . mapResponseHeaders varied)
  | requestMethod request == methodHead = storeCompression (\_ -> app request) request {requestMethod = methodGet} respond
  | otherwise = storeCompression app request respond
  where
    varied = (<> [(hVary, "Accept-Encoding")])

-- | The middleware of haskoin-store, at its default settings.
storeCompression :: Middleware
storeCompression = case compressing defaultCompression of
  Right middleware -> middleware
  -- The settings are the default levels, which are in their ranges
  Left why -> error ("the settings of the compression: " <> show why)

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
