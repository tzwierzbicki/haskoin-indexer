{-# LANGUAGE CPP #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE NoFieldSelectors #-}

-- |
-- Module      : Haskoin.Indexer.Run.Connections
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- Warp on a socket of the program, with a cheaper send.
--
-- Before each send, Warp 3.4.21 and later look at a transaction of STM
-- and ask the system with @poll@ whether the socket has room, so that the
-- time limit of a slow client reaches a send on Windows too. That is one
-- call of the system more for each answer, and for each 32 kB of a large
-- one: the report of @\/health@ gave 5 % fewer answers a second with 64
-- clients. On the systems that the indexer runs on, a plain send needs
-- neither: it never blocks, and when the socket has no room, its thread
-- waits for the runtime, where the time limit and the stop of the server
-- reach it.
--
-- The rest is Warp's own: this is its @runSettingsSocket@ and its
-- @socketConnection@, with the one function replaced. They come from
-- @Network.Wai.Handler.Warp.Internal@, which may change in any release:
-- when the send of Warp costs no more, @runSettingsSocket@ takes the
-- place of this module. Warp 3.4.17, which the flake builds with, has none
-- of those functions and sends plainly already.
module Haskoin.Indexer.Run.Connections (serveOnSocket) where

#if MIN_VERSION_warp(3,4,18)
import Control.Exception (catch, throwIO)
import Data.Bifunctor (first)
import GHC.IO.Exception (IOErrorType (..), IOException (..))
import Network.Socket (Socket)
import Network.Socket qualified as Socket
import Network.Socket.ByteString (sendAll)
import Network.Wai (Application)
import Network.Wai.Handler.Warp qualified as Warp
import Network.Wai.Handler.Warp.Internal (Connection (..), Listener (..))
import Network.Wai.Handler.Warp.Internal qualified as Internal
#else
import Network.Socket (Socket)
import Network.Wai (Application)
import Network.Wai.Handler.Warp qualified as Warp
#endif

-- | Serves an application on a socket that listens, as
-- @runSettingsSocket@ of Warp does: until the shutdown handler of the
-- settings closes it, and the connections then have the time limit of the
-- settings to end.
serveOnSocket :: Warp.Settings -> Socket -> Application -> IO ()
#if MIN_VERSION_warp(3,4,18)
serveOnSocket settings socket app = do
  listener <- Internal.makeListener settings socket
  -- The connections must see the stop of the server that the loop tells
  (_, shared) <- Internal.makeServerState settings
  Internal.runSettingsConnectionMakerSecureWith shared listener (first plain <$> accepted shared listener) app
  where
    plain connection = pure (connection, Internal.TCP)

-- | The next connection, with the options that Warp gives it, or the end
-- of the loop when the server stops.
accepted :: Warp.Settings -> Listener -> IO (Connection, Socket.SockAddr)
accepted settings listener = do
  (client, address) <- maybe (throwIO Internal.AcceptStopped) pure =<< listener.acceptOrStop
  Socket.withFdSocket client Socket.setCloseOnExecIfNeeded
  -- A socket that is not of TCP has no such option
  Socket.setSocketOption client Socket.NoDelay 1 `catch` \(_ :: IOException) -> pure ()
  connection <- Internal.socketConnection settings client
  pure (connection {connSendAll = send client}, address)
  where
    -- A client that is gone ends its connection with no line in the log
    send client bytes =
      sendAll client bytes `catch` \(e :: IOException) ->
        if e.ioe_type == ResourceVanished then throwIO Warp.ConnectionClosedByPeer else throwIO e
#else
serveOnSocket = Warp.runSettingsSocket
#endif
