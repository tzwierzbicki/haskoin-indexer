{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The pure parts of the RPC of the node: the addresses that the option
-- @--node-rpc@ takes, the cookie, the bodies of the requests, and the
-- answers, written as Bitcoin Core 32.1 answers on regtest, and as
-- Bitcoin Cash Node 29.2.0 answers where they differ.
module Haskoin.Indexer.Node.RpcSpec (spec) where

import Data.Bytewise.Json (Value (..))
import Data.Text (Text)
import Haskoin.Indexer.Audience (Audience (..), RunBy (..))
import Haskoin.Indexer.Node.Rpc
import Haskoin.Indexer.Node.Version (NodeVersion (..))
import Test.Hspec

spec :: Spec
spec = do
  addressSpec
  cookieSpec
  bodySpec
  answerSpec
  sentSpec
  versionSpec
  expirySpec

addressSpec :: Spec
addressSpec = describe "an address of the RPC" $ do
  it "takes the port of the network when it names none" $
    parseRpcAddress 18443 "http://127.0.0.1" `shouldBe` Right RpcAddress {host = "127.0.0.1", port = 18443, user = Nothing}
  it "takes the port that it names" $
    parseRpcAddress 18443 "http://127.0.0.1:39201" `shouldBe` Right RpcAddress {host = "127.0.0.1", port = 39201, user = Nothing}
  it "takes the user and the password that it names" $
    parseRpcAddress 8332 "http://alice:secret@node.local:8332" `shouldBe` Right RpcAddress {host = "node.local", port = 8332, user = Just ("alice", "secret")}
  it "takes a password with a colon, the user ending at the first one" $
    parseRpcAddress 8332 "http://alice:se:cret@node.local" `shouldBe` Right RpcAddress {host = "node.local", port = 8332, user = Just ("alice", "se:cret")}
  it "takes an address of IPv6 in brackets" $
    parseRpcAddress 8332 "http://[::1]:8332" `shouldBe` Right RpcAddress {host = "::1", port = 8332, user = Nothing}
  it "refuses another scheme than http" $
    parseRpcAddress 8332 "https://127.0.0.1" `shouldBe` Left "the address of the RPC must start with http://: https://127.0.0.1"
  it "refuses a user without a password, and does not repeat the host" $
    parseRpcAddress 8332 "http://alice@127.0.0.1" `shouldBe` Left "the address of the RPC names a user without a password: http://alice"
  it "refuses a port above 65535, and repeats the address without its password" $
    parseRpcAddress 8332 "http://alice:secret@127.0.0.1:65536" `shouldBe` Left "not a port in the address of the RPC: http://alice:...@127.0.0.1:65536"
  it "refuses another scheme than http without repeating the password" $
    parseRpcAddress 8332 "https://alice:secret@node.local" `shouldBe` Left "the address of the RPC must start with http://: https://alice:...@node.local"
  it "refuses a port above 65535" $
    parseRpcAddress 8332 "http://127.0.0.1:65536" `shouldBe` Left "not a port in the address of the RPC: http://127.0.0.1:65536"
  it "refuses an address with no host" $
    parseRpcAddress 8332 "http://:8332" `shouldBe` Left "no host in the address of the RPC: http://:8332"
  it "is described without its password" $
    describeRpcAddress RpcAddress {host = "node.local", port = 8332, user = Just ("alice", "secret")} `shouldBe` "http://alice:...@node.local:8332"
  it "is described with an address of IPv6 in brackets" $
    describeRpcAddress RpcAddress {host = "::1", port = 8332, user = Nothing} `shouldBe` "http://[::1]:8332"

cookieSpec :: Spec
cookieSpec = describe "a cookie file" $ do
  it "gives its user and its password" $
    cookieCredentials "__cookie__:5c2b8f3a0d" `shouldBe` Just ("__cookie__", "5c2b8f3a0d")
  it "gives them without the end of the line of a file written by hand" $
    cookieCredentials "__cookie__:5c2b8f3a0d\n" `shouldBe` Just ("__cookie__", "5c2b8f3a0d")
  it "gives nothing without a password" $
    cookieCredentials "__cookie__" `shouldBe` Nothing
  it "names the option of the program that gives a password when the cookie of a node of the user's cannot be read" $ do
    rpc <- newRpc RpcAddress {host = "127.0.0.1", port = 18443, user = Nothing} "/data/node/regtest/.cookie"
    describeRpcFailure rpc (NoCookie "/data/node/regtest/.cookie" "does not exist")
      `shouldBe` "The cookie file of the node, /data/node/regtest/.cookie, cannot be read: does not exist. The node writes it when it starts, unless its bitcoin.conf sets rpcpassword: then give --node-rpc http://USER:PASSWORD@HOST:PORT."
  it "names no option when the cookie of the node that the indexer runs cannot be read, since no one gives the RPC of that node" $ do
    rpc <- withRunBy (RunByIndexer ProgramUser) <$> newRpc RpcAddress {host = "127.0.0.1", port = 18443, user = Nothing} "/data/node/regtest/.cookie"
    describeRpcFailure rpc (NoCookie "/data/node/regtest/.cookie" "does not exist")
      `shouldBe` "The cookie file of the node, /data/node/regtest/.cookie, cannot be read: does not exist. The node writes it when it starts."
  it "names no option when it cannot be read, for a program that embeds the indexer, whose node writes it" $ do
    rpc <- withRunBy (RunByIndexer EmbeddingUser) <$> newRpc RpcAddress {host = "127.0.0.1", port = 18443, user = Nothing} "/data/node/regtest/.cookie"
    describeRpcFailure rpc (NoCookie "/data/node/regtest/.cookie" "does not exist")
      `shouldBe` "The cookie file of the node, /data/node/regtest/.cookie, cannot be read: does not exist. The node writes it when it starts."
  it "names the option of the program that gives the credentials when a node of the user's refuses them" $ do
    rpc <- newRpc RpcAddress {host = "127.0.0.1", port = 18443, user = Nothing} "/data/node/regtest/.cookie"
    describeRpcFailure rpc Unauthorised
      `shouldBe` "The RPC of the node at http://127.0.0.1:18443 refused the credentials of the indexer: check the user and the password of --node-rpc, or that the cookie file is the node's."
  it "names no option when the node that the indexer runs refuses its cookie, since no one gives the RPC of that node" $ do
    rpc <- withRunBy (RunByIndexer ProgramUser) <$> newRpc RpcAddress {host = "127.0.0.1", port = 18443, user = Nothing} "/data/node/regtest/.cookie"
    describeRpcFailure rpc Unauthorised
      `shouldBe` "The RPC of the node at http://127.0.0.1:18443 refused the credentials of the indexer: the cookie file is not the node's."
  it "names no option when the node refuses it, for a program that embeds the indexer" $ do
    rpc <- withRunBy (RunByIndexer EmbeddingUser) <$> newRpc RpcAddress {host = "127.0.0.1", port = 18443, user = Nothing} "/data/node/regtest/.cookie"
    describeRpcFailure rpc Unauthorised
      `shouldBe` "The RPC of the node at http://127.0.0.1:18443 refused the credentials of the indexer: the cookie file is not the node's."

bodySpec :: Spec
bodySpec = describe "the body of a request" $ do
  it "is one call of JSON-RPC 1.0, numbered 0" $
    callsBody [("getbestblockhash", [])] `shouldBe` "{\"id\":0,\"jsonrpc\":\"1.0\",\"method\":\"getbestblockhash\",\"params\":[]}"
  it "is a batch for several calls, numbered in their order" $
    callsBody [("getconnectioncount", []), ("getrawmempool", [Bool False, Bool True])]
      `shouldBe` "[{\"id\":0,\"jsonrpc\":\"1.0\",\"method\":\"getconnectioncount\",\"params\":[]},{\"id\":1,\"jsonrpc\":\"1.0\",\"method\":\"getrawmempool\",\"params\":[false,true]}]"

answerSpec :: Spec
answerSpec = describe "an answer of the node" $ do
  it "gives the result of a call" $
    answerOf "{\"result\":2,\"error\":null,\"id\":0}" `shouldBe` Right (Number 2)
  it "gives the error of a call, with its code and message" $
    answerOf "{\"result\":null,\"error\":{\"code\":-5,\"message\":\"Transaction not in mempool\"},\"id\":0}"
      `shouldBe` Left (NodeError (-5) "Transaction not in mempool")
  it "says that a body that is not JSON is no answer of the RPC" $
    -- The words of the reason are those of the JSON parser
    (case answerOf "Work queue depth exceeded" of Left (Unreadable _) -> True; _ -> False) `shouldBe` True
  it "gives the results of a batch in the order of the calls, whatever the order of the answers" $
    answersOf 2 "[{\"result\":\"b\",\"error\":null,\"id\":1},{\"result\":\"a\",\"error\":null,\"id\":0}]"
      `shouldBe` Right [Right (String "a"), Right (String "b")]
  it "gives the error of each call of a batch beside the others" $
    answersOf 2 "[{\"result\":\"a\",\"error\":null,\"id\":0},{\"result\":null,\"error\":{\"code\":-5,\"message\":\"Transaction not in mempool\"},\"id\":1}]"
      `shouldBe` Right [Right (String "a"), Left (NodeError (-5) "Transaction not in mempool")]
  it "gives the result of a batch of one call, which is sent and answered alone" $
    answersOf 1 "{\"result\":\"a\",\"error\":null,\"id\":0}" `shouldBe` Right [Right (String "a")]
  it "gives the error of a batch of one call beside no other" $
    answersOf 1 "{\"result\":null,\"error\":{\"code\":-5,\"message\":\"Transaction not in mempool\"},\"id\":0}"
      `shouldBe` Right [Left (NodeError (-5) "Transaction not in mempool")]
  it "refuses a batch whose answers are not one for each call" $
    answersOf 2 "[{\"result\":\"a\",\"error\":null,\"id\":0}]" `shouldBe` Left (Unreadable "the answer has 1 results for 2 calls")

sentSpec :: Spec
sentSpec = describe "what the node did with a transaction to publish" $ do
  it "took it when it gave its id" $
    sentOf (Right (String "3794f1da98497324ee279ef6330cf1fff15ae1d05f9e5bc0a7222012cabeea75")) `shouldBe` Right Taken
  -- The errors below are those that Bitcoin Cash Node 29.2.0 and Bitcoin
  -- Core 32.1 gave on regtest to a transaction sent again after a block
  -- took it, and the reasons of their mempools (validation.cpp)
  it "has it in a block when Bitcoin Cash Node says error -27, that it is already in its chain" $
    sentOf (Left (NodeError (-27) "transaction already in block chain")) `shouldBe` Right InChain
  it "has it in a block when Bitcoin Core says error -27, that its outputs are already unspent in its chain" $
    sentOf (Left (NodeError (-27) "Transaction outputs already in utxo set")) `shouldBe` Right InChain
  it "has it in a block when its mempool refuses it as known already, whose outputs are in the chain" $
    sentOf (Left (NodeError (-26) "txn-already-known (code 18)")) `shouldBe` Right InChain
  it "took it when its mempool refuses it as one that it has already" $
    sentOf (Left (NodeError (-26) "txn-already-in-mempool")) `shouldBe` Right Taken
  it "refused it when its mempool gives another reason with the word already" $
    -- No release gives this reason: a later one could
    sentOf (Left (NodeError (-26) "txn-already-spent (code 18)")) `shouldBe` Right (Declined "txn-already-spent (code 18)")
  it "refused it when another error than -26 and -27 has the words of a transaction in the chain" $
    sentOf (Left (NodeError (-25) "transaction already in block chain")) `shouldBe` Right (Declined "transaction already in block chain")
  it "refused it when the confirmed transaction is sent again after its outputs were all spent" $
    -- Bitcoin Core 32.1 on regtest; Bitcoin Cash Node says "Missing inputs"
    sentOf (Left (NodeError (-25) "bad-txns-inputs-missingorspent")) `shouldBe` Right (Declined "bad-txns-inputs-missingorspent")
  it "refused it with the message of its error" $
    sentOf (Left (NodeError (-26) "min relay fee not met, 0 < 110")) `shouldBe` Right (Declined "min relay fee not met, 0 < 110")
  it "could not be asked when its RPC cannot be reached" $
    sentOf (Left (Unreachable "Connection refused")) `shouldBe` Left (Unreachable "Connection refused")
  it "could not be asked when the node is past its date of expiry, though the node answers with an error" $
    sentOf (Left (NodeError (-100) expiredMessage)) `shouldBe` Left (NodeError (-100) expiredMessage)
  it "could not be asked when the node still loads, though the node answers with an error: it did not refuse the transaction" $
    -- Error -28 (RPC_IN_WARMUP), with the message of Bitcoin Core at its
    -- start
    sentOf (Left (NodeError (-28) "Loading block index…")) `shouldBe` Left (NodeError (-28) "Loading block index…")

versionSpec :: Spec
versionSpec =
  describe "the version of the node" $
    it "is the number and the user agent of its answer to getnetworkinfo" $
      -- Fields of the answer of the testnet4 node of Bitcoin Core 32.1.0
      versionOf (answerOf "{\"result\":{\"version\":320100,\"subversion\":\"/Satoshi:32.1.0/\",\"protocolversion\":70017,\"connections\":11},\"error\":null,\"id\":0}")
        `shouldBe` Right NodeVersion {number = 320100, agent = "/Satoshi:32.1.0/"}

expirySpec :: Spec
expirySpec = describe "the expiry of a release of Bitcoin Cash Node" $ do
  it "is the second of software_expiration_time in the node's answer to getblockchaininfo" $
    -- The upgrade_status of a mainnet node of Bitcoin Cash Node 29.2.0:
    -- 1810382400 is 2027-05-15 at 12:00 UTC
    expiryOf <$> answerOf "{\"result\":{\"chain\":\"main\",\"headers\":930000,\"upgrade_status\":{\"name\":\"May 2027 Upgrade (mainnet)\",\"mempool_activated\":false,\"mempool_activation_mtp\":1810382400,\"block_preactivation_height\":null,\"block_preactivation_hash\":null,\"block_postactivation_height\":null,\"block_postactivation_hash\":null,\"software_expiration_time\":1810382400}},\"error\":null,\"id\":0}"
      `shouldBe` Right (Just 1810382400)
  it "is none when the build of the node does not expire" $
    expiryOf <$> answerOf "{\"result\":{\"chain\":\"main\",\"headers\":930000,\"upgrade_status\":{\"name\":\"May 2027 Upgrade (mainnet)\",\"software_expiration_time\":null}},\"error\":null,\"id\":0}"
      `shouldBe` Right Nothing
  it "is none for Bitcoin Core, whose answer has no upgrade_status" $
    expiryOf <$> answerOf "{\"result\":{\"chain\":\"main\",\"headers\":930000,\"warnings\":[]},\"error\":null,\"id\":0}"
      `shouldBe` Right Nothing
  it "makes the node refuse every call with the error -100" $
    expired (NodeError (-100) expiredMessage) `shouldBe` True
  it "is not the error -28 of a node that is still loading" $
    expired (NodeError (-28) "Loading block index...") `shouldBe` False

-- | The message of Bitcoin Cash Node 29.2.0 for each call after its date
-- of expiry (@src\/software_outdated.cpp@ of its sources).
expiredMessage :: Text
expiredMessage = "RPC is disabled. This version of Bitcoin Cash Node is old and may be out of consensus with the network. It is recommended that you upgrade. To proceed without upgrading, and re-enable the RPC interface, restart the node with the configuration option expire=0."
