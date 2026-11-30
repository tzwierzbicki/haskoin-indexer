{-# LANGUAGE OverloadedStrings #-}

-- | The addresses of ZeroMQ that a node names, and the bytes of ZMTP 3.0
-- that the subscriber sends (<https://rfc.zeromq.org/spec/23/>).
module Haskoin.Indexer.Node.ZmqSpec (spec) where

import Data.ByteString qualified as BS
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.Node.Zmq
import Test.Hspec

spec :: Spec
spec = do
  addressSpec
  bytesSpec

addressSpec :: Spec
addressSpec = describe "an address of ZeroMQ" $ do
  it "reads a host and a port" $
    parseZmqAddress "tcp://127.0.0.1:28332" `shouldBe` Right (ZmqTcp "127.0.0.1" 28332)
  it "reads a host of IPv6 in brackets" $
    parseZmqAddress "tcp://[::1]:28332" `shouldBe` Right (ZmqTcp "::1" 28332)
  it "reads a Unix socket" $
    parseZmqAddress "ipc:///run/bitcoind/zmq.sock" `shouldBe` Right (ZmqUnix "/run/bitcoind/zmq.sock")
  it "refuses an address with no port" $
    parseZmqAddress "tcp://127.0.0.1" `shouldBe` Left "no host and port in the address of ZeroMQ: tcp://127.0.0.1"
  it "refuses another scheme" $
    parseZmqAddress "udp://127.0.0.1:28332" `shouldBe` Left "not an address of ZeroMQ, such as tcp://127.0.0.1:28332: udp://127.0.0.1:28332"
  it "is reached on the machine itself when the node binds every address of IPv4" $
    reachableAddress (ZmqTcp "0.0.0.0" 28332) `shouldBe` ZmqTcp "127.0.0.1" 28332
  it "is reached on the machine itself when the node binds every address with a star" $
    reachableAddress (ZmqTcp "*" 28332) `shouldBe` ZmqTcp "127.0.0.1" 28332
  it "is reached on the machine itself when the node binds every address of IPv6" $
    reachableAddress (ZmqTcp "::" 28332) `shouldBe` ZmqTcp "::1" 28332
  it "is reached where it is when the node binds one address" $
    reachableAddress (ZmqTcp "192.168.1.5" 28332) `shouldBe` ZmqTcp "192.168.1.5" 28332
  it "is written as Bitcoin Core writes it, with IPv6 in brackets" $
    map describeZmqAddress [ZmqTcp "127.0.0.1" 28332, ZmqTcp "::1" 28332, ZmqUnix "/run/zmq.sock"]
      `shouldBe` ["tcp://127.0.0.1:28332", "tcp://[::1]:28332", "ipc:///run/zmq.sock"]

bytesSpec :: Spec
bytesSpec = describe "the bytes of ZMTP" $ do
  it "greet as version 3.0 with the mechanism NULL, in 64 bytes" $
    -- the signature ff, 8 bytes of padding, 7f; 3 and 0; NULL and 16 zeros;
    -- not a server; 31 zeros
    greeting `shouldBe` hex ("ff00000000000000017f" <> "0300" <> "4e554c4c" <> "00000000000000000000000000000000" <> "00" <> "00000000000000000000000000000000000000000000000000000000000000")
  it "make a command READY of a subscriber" $
    -- 5 READY, 11 Socket-Type, a value of 3 bytes: SUB
    command "READY" [("Socket-Type", "SUB")] `shouldBe` hex "0552454144590b536f636b65742d5479706500000003535542"
  it "frame a command of up to 255 bytes with a short size" $
    -- the flag of a command, 4; size 3
    frame True False "abc" `shouldBe` hex "0403616263"
  it "frame a part with more to follow with the flag 1" $
    frame False True "abc" `shouldBe` hex "0103616263"
  it "frame a part of 256 bytes with a long size of 8 bytes" $
    -- the flag of a long size, 2; size 256 = 0x100
    BS.take 9 (frame False False (BS.replicate 256 0)) `shouldBe` hex "020000000000000100"
