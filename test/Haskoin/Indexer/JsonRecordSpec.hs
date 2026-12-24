{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The JSON that the indexer writes and reads, compared with a record of
-- it: the exact bytes of the answers, of the errors and of the requests to
-- the node (@test\/data\/json\/written.txt@), and what the indexer makes of
-- the answers of the node and of the lines of a wallet export, or that it
-- refuses them (@test\/data\/json\/read.txt@). The record holds what the
-- code did when it was made, mistakes included.
--
-- == The files
--
-- One case a line, its parts between tabs: in @written.txt@ a group, the
-- name of the case and the bytes written; in @read.txt@ a reader, the
-- document and the result. The files are plain ASCII: @%@ and two digits
-- of hex stand for @%@ itself and for each byte that ASCII does not print.
-- A result is the value as Haskell shows it, or @refused@: the wording of
-- a refusal is recorded only where the user reads it, for the export of a
-- wallet, and for an error that the node words.
--
-- The document of a reader of one call to the node is the result in the
-- node's answer, and the test writes the rest of the answer around it; the
-- readers whose name ends in @-answer@ take the whole body.
--
-- The last cases have no file: an answer that comes in pieces reads as the
-- same bytes in one.
--
-- == To make them again
--
-- Delete the two files, and run this module twice, on the computer that
-- holds the source tree (@haskell-dev test JsonRecord@). The first run
-- writes each missing file from the code of now, and fails to say so; the
-- second compares. Read the difference in git: it is a change of what the
-- indexer writes or accepts.
--
-- The values and the documents are written here, and no generator makes
-- them, so another version of a library of tests changes none.
module Haskoin.Indexer.JsonRecordSpec (spec) where

import Control.Exception (Handler (..), catches)
import Control.Monad (forM, forM_, unless)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Builder (Builder, toLazyByteString, word8, word8HexFixed)
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.ByteString.Short (fromShort)
import Data.Bytewise (encode)
import Data.Bytewise.Json (Value, eitherDecodeStrict)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isPrefixOf)
import Data.Maybe (fromJust, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8, encodeUtf8)
import Data.Word (Word32, Word64)
import Haskoin.Address (Address, addrToText, scriptToAddressBS)
import Haskoin.Block.Common (BlockHeader (..), headerHash)
import Haskoin.Indexer.Files.Blocks (BlockEntry (..))
import Haskoin.Indexer.Hex (blockHash, hex, txHash)
import Haskoin.Indexer.Node.BlockFiles (Place (..))
import Haskoin.Indexer.Settled.Blocks (ChainBlock (..))
import Haskoin.Indexer.Layers.Mempool (Member (..))
import Haskoin.Indexer.Managed.Sync qualified as Sync
import Haskoin.Indexer.MempoolTxs (Pooled (..), spend)
import Haskoin.Indexer.Node.Rest (chainInfoOf)
import Haskoin.Indexer.Node.Rpc (Rpc, RpcAddress (..), RpcFailure (..), answerOf, answersOf, newRpc)
import Haskoin.Indexer.Node.Rpc qualified as Rpc
import Haskoin.Indexer.Wallet.Descriptor (descriptorText)
import Haskoin.Indexer.Wallet.Descriptor.Refusal (refusalText)
import Haskoin.Indexer.Wallet.Export (recordDescriptor)
import Haskoin.Indexer.Wallet.Follow.Chain (Halt (..), OffChain (..), chainFacts, namedHashes, nodeUptime)
import Haskoin.Indexer.Wallet.Follow.Course (ChainFacts (..), Uptime (..), chainFactsOf)
import Haskoin.Indexer.Wallet.Node.Calls (chainValidation, nodeBlocks, nodeLogPath, pruneTo, setNetworkActive)
import Haskoin.Indexer.Wallet.Node.Calls qualified as Calls
import Haskoin.Indexer.Wallet.Node.Claim (PruneRight (..))
import Haskoin.Indexer.Wallet.Node.Kind (NodeBlocks (..), Pruning (..))
import Haskoin.Indexer.Wallet.TestKeys (bip84Zpub, mainPkhKey, mainWpkhKey, testPkhKey)
import Haskoin.Indexer.Web.Answers (Answers (..), Publication (..))
import Haskoin.Indexer.Web.Application (busyResponse, errorResponse)
import Haskoin.Indexer.Web.Json
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Indexer.WebCalls (Reply (..), get, post, serve)
import Haskoin.Network.Constants (KnownNetwork, SomeNetwork (..), allNets, bch, btc, btcTest4)
import Haskoin.Network.Data (Net (..), Network)
import Haskoin.Script.CashToken (NFToken (..), TokenAmount (..), TokenCapability (..), TokenData (..), encodeTokenPrefix, maxTokenAmount)
import Haskoin.Store.Api.Errors (ApiError (..))
import Haskoin.Store.Data (Balance (..), BlockRef (..), BlocksHealth (..), Check (..), Detail (..), Except (..), FleetHealth (..), Health (..), MempoolHealth (..), NodeHealth (..), PreparationHealth (..), PriceHealth (..), PriceService (..), ServiceHealth (..), Spender (..), StoreInput (..), StoreOutput (..), Transaction (..), TxRef (..), Unspent (..))
import Haskoin.Transaction.Common (LockTime (..), OutPoint (..), Satoshi (..), Sequence (..), TxHash (..))
import Haskoin.Util (eitherToMaybe, encodeHex)
import Network.HTTP.Types (status200)
import Network.Wai (responseLBS, strictRequestBody)
import Network.Wai.Handler.Warp (testWithApplication)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath (takeDirectory)
import Test.Hspec

-- | The bytes that an encoder of the package writes.
written :: Builder -> ByteString
written = L.toStrict . toLazyByteString

-- | A tree of JSON from its text: the data of the check of wallet mode.
tree :: ByteString -> Value
tree = either error id . eitherDecodeStrict

-- | The one reader of the package that takes a tree and that no function
-- from bytes reaches: the facts of the node's chain, from the whole answer
-- to @getblockchaininfo@.
readChainFacts :: ByteString -> Either String ChainFacts
readChainFacts body = first show (answerOf (L.fromStrict body)) >>= chainFactsOf

-- | What the readers of an answer make of its pieces, as one call and as a
-- batch of two.
readPieces :: [ByteString] -> (String, String)
readPieces pieces = (shown (answerOf (L.fromChunks pieces)), shown (answersOf 2 (L.fromChunks pieces)))

spec :: Spec
spec = do
  recorded "test/data/json/written.txt" writtenGroups
  recorded "test/data/json/read.txt" readGroups
  describe "an answer of the node that comes in pieces" $ do
    it "reads as in one piece, cut in two at any byte, and in pieces of one byte" $
      take 1 [(document, cut) | document <- answerDocuments <> batches <> map answerWith stringTokens, let whole = readPieces [document], cut <- cuts document, readPieces cut /= whole] `shouldBe` []
    it "gives each id of a mempool whose list is longer than a read of the socket" $ do
      let ids = [T.justifyRight 64 '0' (T.pack (show number)) | number <- [1 :: Int .. 5000]]
      read' <- withNode $ \node -> ask node [answerWith (listed (B.intercalate "," (map quoted ids)))] Rpc.mempoolIds
      (read' == Right (map txHash ids)) `shouldBe` True
  where
    cuts document = map B.singleton (B.unpack document) : [[B.take size document, B.drop size document] | size <- [1 .. B.length document - 1]]

-- * The record

-- | The cases of a file, by group: what makes the lines of a group, each
-- without the name of the group.
type Groups = [(ByteString, IO [[ByteString]])]

-- | Compares each group with its lines of the file; writes a file that is
-- missing.
recorded :: FilePath -> Groups -> Spec
recorded path groups =
  describe path . beforeAll load $ do
    forM_ groups $ \(name, make) ->
      it ("has the cases of " <> C.unpack name <> ", as the code gives them now") $ \lines' -> do
        now <- made name make
        let kept = filter (inGroup name) lines'
        now `shouldSatisfy` (not . null)
        -- The first difference only: a change of an encoder changes most
        -- lines of its group
        take 1 [(old, new) | (old, new) <- zip kept now, old /= new] `shouldBe` []
        length now `shouldBe` length kept
    it "has no other case" $ \lines' ->
      take 1 (filter (\line -> not (any ((`inGroup` line) . fst) groups)) lines') `shouldBe` []
  where
    load = do
      there <- doesFileExist path
      unless there $ do
        createDirectoryIfMissing True (takeDirectory path)
        B.writeFile path . C.unlines . concat =<< mapM (uncurry made) groups
        expectationFailure (path <> " was missing, and is written now from the code: run the module again.")
      mapMaybe withoutDatabase . C.lines <$> B.readFile path
    made name make = map (C.intercalate "\t" . (name :) . map escaped) <$> make
    inGroup name line = C.takeWhile (/= '\t') line == name

-- | A line of the record without the check @database@, which haskoin-client
-- no longer has and the indexer never made: no line for the cases of that
-- check alone, and the case of every type with that check cut out.
withoutDatabase :: ByteString -> Maybe ByteString
withoutDatabase line
  | "health\tdatabase " `B.isPrefixOf` line = Nothing
  | "health\tof every type\t" `B.isPrefixOf` line = Just (start <> snd (B.breakSubstring "{\"type\":\"fleet\"" from))
  | otherwise = Just line
  where
    (start, from) = B.breakSubstring "{\"type\":\"database\"" line

-- | Bytes in the ASCII of the files.
escaped :: ByteString -> ByteString
escaped = written . foldMap one . B.unpack
  where
    one byte
      | byte < 32 || byte > 126 || byte == 37 = "%" <> word8HexFixed byte
      | otherwise = word8 byte

-- * What is written

writtenGroups :: Groups
writtenGroups =
  [ ("block", pure (blockCases btc <> blockCases bch)),
    ("transactions", pure (transactionCases btc <> transactionCases bch)),
    ("balances", pure (concat [balanceCases network | SomeNetwork network <- allNets])),
    ("unspents", pure (unspentCases btc <> unspentCases bch)),
    ("address-transactions", pure txRefCases),
    ("raw-transactions", pure rawCases),
    ("health", pure healthCases),
    ("error", errorCases),
    ("publish", publishCases),
    ("request", requestCases)
  ]

-- | A case of a builder: its name, and its bytes.
wrote :: String -> Builder -> [ByteString]
wrote name json = [C.pack name, written json]

-- | A value of a list for each number: the list again after its end. Lists
-- of different lengths give each value beside several of the others.
at :: [a] -> Int -> a
at values number = values !! (number `mod` length values)

-- | An empty list, a list of the first two values, and each value alone.
listCases :: String -> ([a] -> Builder) -> [a] -> [[ByteString]]
listCases name json values =
  wrote (name <> " none") (json [])
    : wrote (name <> " first two") (json (take 2 values))
    : [wrote (name <> " " <> show number) (json [value]) | (number, value) <- zip [1 :: Int ..] values]

blockCases :: Network n -> [[ByteString]]
blockCases network =
  wrote (network.name <> " one") (blockJson network (blockAt 1)) : listCases network.name (blocksJson network) (map blockAt [0 .. 4])

transactionCases :: (KnownNetwork n) => Network n -> [[ByteString]]
transactionCases network = listCases network.name (transactionsJson network) (map transactionAt [0 .. 5])

balanceCases :: forall n. (KnownNetwork n) => Network n -> [[ByteString]]
balanceCases network = [wrote (network.name <> " none") (balancesJson []), wrote (network.name <> " all") (balancesJson [(addrToText address, balance number address) | (number, address) <- zip [0 ..] addresses])]
  where
    addresses = [address | Just address <- map addressOf allScripts] :: [Address n]
    balance number address =
      Balance
        { address,
          confirmed = satoshisAt number,
          unconfirmed = satoshisAt (number + 1),
          utxo = at words64 (number + 2),
          txs = at words64 (number + 3),
          received = satoshisAt (number + 4)
        }

unspentCases :: (KnownNetwork n) => Network n -> [[ByteString]]
unspentCases network = listCases network.name (unspentsJson network) (zipWith unspent [0 ..] allScripts)
  where
    unspent number script = Unspent {block = refAt number, outpoint = OutPoint (txidAt number) (at words32 number), value = satoshisAt number, script, address = addressOf script}

txRefCases :: [[ByteString]]
txRefCases = listCases "any" txRefsJson refs <> [wrote "long" (txRefsJson (take 20 (cycle refs)))]
  where
    refs = [TxRef {block = refAt number, txid = txidAt number} | number <- [0 .. 5]]

rawCases :: [[ByteString]]
rawCases = listCases "any" rawTxsJson [B.empty, B.pack [0 .. 255], fromShort spend.member.raw] <> [wrote "long" (rawTxsJson (replicate 200 "\0"))]

blockAt :: Int -> ChainBlock
blockAt number =
  ChainBlock
    { height = at words32 number,
      hash = headerHash header,
      entry =
        BlockEntry
          { header,
            block = Place 0 8 (fromIntegral (at words32 (number + 1))),
            undo = Nothing,
            firstTx = 0,
            txCount = 1,
            outputCount = 1,
            inputCount = 1,
            firstOutput = 0,
            fees = (satoshisAt (number + 1)).get,
            outputValue = 0,
            minted = 0,
            weight = at words32 (number + 3),
            work = at [0, 2, 2 ^ (64 :: Int), 2 ^ (256 :: Int) - 1, 0x10ffe2ee18a7d360fab5] number
          },
      ids = B.concat (map (encode . txidAt) [1 .. at [0, 1, 2, 40, 3] number]),
      outputs = (satoshisAt number).get,
      subsidy = (satoshisAt (number + 2)).get
    }
  where
    header =
      BlockHeader
        { version = at words32 (number + 1),
          prev = blockHash (at hashes (number + 1)),
          merkle = (txidAt (number + 2)).get,
          timestamp = at words32 (number + 2),
          bits = at words32 (number + 3),
          nonce = at words32 (number + 4)
        }

-- | A transaction: number 1 is a coinbase, and number 0 has no input and
-- no output.
transactionAt :: (KnownNetwork n) => Int -> Transaction n
transactionAt number =
  Transaction
    { block = refAt number,
      version = at words32 number,
      locktime = LockTime (at words32 (number + 2)),
      inputs = case number of
        0 -> []
        1 -> [StoreCoinbase {outpoint = OutPoint (txidAt 0) maxBound, sequence = Sequence maxBound, script = hex "02f000", witness = [B.replicate 32 0]}]
        _ -> map input [number .. 2 * number],
      outputs = map output [3 * number + 1 .. 5 * number],
      deleted = odd number,
      rbf = number `mod` 3 == 0,
      timestamp = at words64 number,
      txid = txidAt number,
      size = at words32 (number + 1),
      weight = at words32 (number + 3),
      fee = satoshisAt number
    }
  where
    input n =
      let pkscript = at allScripts n
       in StoreInput
            { outpoint = OutPoint (txidAt n) (at words32 n),
              sequence = Sequence (at words32 (n + 1)),
              script = at [B.empty, "\0", hex "483045022100ff"] n,
              pkscript,
              value = satoshisAt n,
              witness = at [[], [B.empty], [hex "3044", B.empty, hex "02ff"], replicate 20 "\1"] n,
              address = addressOf pkscript
            }
    output n =
      let script = at allScripts n
       in StoreOutput {value = satoshisAt n, script, spender = at [Nothing, Just (Spender (txidAt n) (at words32 n))] n, address = addressOf script}

addressOf :: (KnownNetwork n) => ByteString -> Maybe (Address n)
addressOf = eitherToMaybe . scriptToAddressBS

-- | A script of each kind: to a key hash, to a script hash of 20 bytes and
-- of 32, to a witness key hash, to a witness script hash, to a taproot
-- key, to the shortest witness program of version 16, to the anchor, to a
-- public key, @OP_RETURN@, none, bytes that are no script, and a payment
-- to a key hash behind each kind of token prefix, the last one not valid.
allScripts :: [ByteString]
allScripts =
  [ toKeyHash,
    hex "a91476a04053bda0a88bda5177b86a15c3b29f55987387",
    hex "aa204ae81572f06e1b88fd5ced7a1a000945432e83e1551e6f721ee9c00b8cc3326087",
    hex "001476a04053bda0a88bda5177b86a15c3b29f559873",
    hex "00204ae81572f06e1b88fd5ced7a1a000945432e83e1551e6f721ee9c00b8cc33260",
    hex "512079be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798",
    hex "6002751e",
    hex "51024e73",
    hex "210279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798ac",
    hex "6a0161",
    B.empty,
    hex "ff00"
  ]
    <> map
      behind
      [ TokenData {category, amount = TokenAmount 1, nft = Nothing},
        TokenData {category, amount = maxTokenAmount, nft = Nothing},
        TokenData {category, amount = TokenAmount 0, nft = Just NFToken {capability = NoCapability, commitment = B.empty}},
        TokenData {category, amount = TokenAmount 0, nft = Just NFToken {capability = MutableCapability, commitment = B.replicate 40 171}},
        TokenData {category, amount = TokenAmount 252, nft = Just NFToken {capability = MintingCapability, commitment = "\0"}}
      ]
    <> ["\xef" <> B.replicate 32 1 <> "\0" <> toKeyHash]
  where
    toKeyHash = hex "76a91476a04053bda0a88bda5177b86a15c3b29f55987388ac"
    category = txHash (at hashes 2)
    behind tokens = fromJust (encodeTokenPrefix tokens) <> toKeyHash

hashes :: [Text]
hashes =
  [ T.replicate 64 "0",
    "00000000007f9660157aa4ac09e83f1b9fec467a33876eda758a9a70fef0bb1b",
    "d27861eb8815ea7ab1aaf5760090a1300ad4720c583773ae3beb5d16046b93d1",
    T.replicate 64 "f"
  ]

txidAt :: Int -> TxHash
txidAt = txHash . at hashes

refAt :: Int -> BlockRef
refAt = at [BlockRef 0 0, BlockRef maxBound maxBound, MemRef 0, MemRef maxBound, BlockRef 167583 3]

satoshisAt :: Int -> Satoshi
satoshisAt = Satoshi . at words64

words32 :: [Word32]
words32 = [0, 1, 99, 100, 1750149400, 2147483648, maxBound]

-- | The numbers at the bounds of 53 bits and of 63, of all the coins of
-- Bitcoin, and the largest.
words64 :: [Word64]
words64 = [0, 9, 10, 4294967296, 2100000000000000, 9007199254740993, 9223372036854775808, maxBound]

-- | Texts that JSON escapes, or may.
texts :: [Text]
texts =
  [ "",
    "The indexer follows its node.",
    "a \"quote\", a \\, a / and </script>",
    T.pack ['\0' .. '\31'],
    "\DEL\x80\x9f",
    "\xe9 \x20ac \x2028\x2029 \xfeff \xffff",
    "\x1f600 \x10ffff"
  ]

-- | A check of each type, with each of its fields at each of its values.
healthCases :: [[ByteString]]
healthCases =
  [wrote ("text " <> show number) (healthJson Health {text, checks = []}) | (number, text) <- zip [1 :: Int ..] texts]
    <> [wrote (name <> " " <> show number) (healthJson Health {text = "", checks = [Check {status = at [minBound .. maxBound] number, text = at texts number, detail = detail number}]}) | (name, count, detail) <- details, number <- [1 .. count]]
    <> [wrote "of every type" (healthJson Health {text = "All of them.", checks = [Check {status = minBound, text = "", detail = detail 1} | (_, _, detail) <- details]})]
  where
    details :: [(String, Int, Int -> Detail)]
    details =
      [ ("service", 8, \n -> ServiceDetail ServiceHealth {version = at ["0.1.0", at texts n] n, net = at ["btc", at texts (n + 1)] n, time = at [0, 1750149400, 951782400, 4102444799, 253402300800, maxBound] n}),
        ("preparation", 14, \n -> PreparationDetail PreparationHealth {phase = at [minBound .. maxBound] n, rpc = even n, synced = n `mod` 3 == 0, headers = at (Nothing : map Just words32) n, blocks = at (Nothing : map Just words32) (n + 1), index = at (Nothing : map Just words32) (n + 2), step = at (Nothing : map Just texts) n, problem = at (Nothing : map Just texts) (n + 1), rebuild = at (Nothing : map Just texts) (n + 2)}),
        ("node", 8, \n -> NodeDetail NodeHealth {rpc = n /= 1, zmq = n /= 2, synced = n /= 3, stop = at (Nothing : map Just texts) (n `div` 4), checking = at [Nothing, Just (0, 0), Just (15, 21), Just (minBound, maxBound)] n, reorganising = n == 5}),
        ("blocks", 8, \n -> BlocksDetail BlocksHealth {headers = at [Nothing, Just 0, Just 14, Just maxBound] n, blocks = at [14, 0, maxBound] n, maxLag = at words32 n, age = at [0, minBound, maxBound, 600, -1] n, maxAge = at [Nothing, Just 0, Just 7200, Just maxBound] (n + 1)}),
        ("mempool", 8, \n -> MempoolDetail MempoolHealth {synced = n /= 1, primed = n /= 2, restoring = n == 3, dirty = n == 4, known = at words32 n, held = at words32 (n + 1), pending = at words32 (n + 2), maxPending = at words32 (n + 3), age = at [0, minBound, maxBound, 600] n, maxAge = at [1800, minBound, maxBound] n}),
        ("wallet", length walletData, OtherDetail "wallet" . tree . at walletData),
        ("other", length texts, \n -> OtherDetail (at texts n) (tree "{}")),
        -- The checks that the indexer never makes: its encoder has them
        ("fleet", 4, \n -> FleetDetail FleetHealth {rebuilding = n == 1, keeper = n == 2, conflict = n == 3, behind = n == 4}),
        ("prices", 6, \n -> PricesDetail PriceHealth {ticker = at prices n, history = at prices (n + 1)})
      ]
    prices = [PriceNotAsked, PriceUp 0, PriceUp maxBound, PriceUp minBound, PriceDown Nothing, PriceDown (Just 1750149400)]
    -- The data of the check of wallet mode as Haskoin.Indexer.Wallet.Web.Published
    -- makes it, and values with keys in no order
    walletData =
      [ "{\"refused-addresses\":0,\"height\":null,\"first-sync\":null}",
        "{\"refused-addresses\":1,\"height\":14,\"first-sync\":{\"node-height\":20,\"height\":14}}",
        "{\"refused-addresses\":9223372036854775807,\"height\":4294967295,\"first-sync\":{\"node-height\":-9223372036854775808,\"height\":0}}",
        "{\"b\":[],\"a\":{},\"B\":[true,false,null,[\"\\u0001\",{\"z\":1,\"\":2}]],\"ab\":\"\\ud83d\\ude00\",\"\\u00e9\":0,\"\\\"\":\"\\\"\"}"
      ]

-- | The status, the headers and the body of a reply.
replied :: Reply -> ByteString
replied reply = C.pack (show reply.status <> " " <> show reply.headers <> " ") <> L.toStrict reply.body

errorCases :: IO [[ByteString]]
errorCases =
  forM (("busyResponse", busyResponse) : [(show e, errorResponse e) | e <- errors]) $ \(name, response) -> do
    reply <- get (\_ respond -> respond response) "/"
    pure [C.pack name, replied reply]
  where
    errors =
      map ApiExcept ([ThingNotFound, ServerError, BadRequest, ServerTimeout, RequestTooLarge, BehindFleet, TxIndexConflict [], TxIndexConflict [txidAt 1, txidAt 2]] <> concat [[UserError (T.unpack text), StringError (T.unpack text), KeyExposure (T.unpack text)] | text <- texts])
        <> [ServerBusy Nothing, ServerBusy (Just 0), ServerBusy (Just maxBound), WalletFailed, MethodNotAllowed [], MethodNotAllowed ["GET"], MethodNotAllowed ["GET", "POST"]]

-- | The replies to a transaction to publish.
publishCases :: IO [[ByteString]]
publishCases =
  forM ([InBlock, Published, NoNode "the node is away"] <> map Refused texts) $ \publication -> do
    app <- serve defaultLimits (answering publication)
    reply <- post app "/transactions" "text/plain" (L.fromStrict (encodeUtf8 (encodeHex (fromShort spend.member.raw))))
    pure [C.pack (show publication), replied reply]
  where
    answering :: Publication -> Answers 'BtcRegTest
    answering publication =
      Answers
        { bestBlock = unasked,
          blocksAtHeights = const unasked,
          latestBlocks = unasked,
          blockTransactions = unasked,
          transactions = unasked,
          rawTransactions = unasked,
          balances = unasked,
          addressTxs = const unasked,
          unspents = const unasked,
          startOf = unasked,
          health = fail "the reply asked for the health",
          publish = \_ -> pure (Right publication)
        }
    unasked _ = fail "the reply asked for data"

-- | The bodies of the requests to the node, one case for each body: a
-- question may send several.
requestCases :: IO [[ByteString]]
requestCases = withNode $ \node ->
  concat
    <$> sequence
      [ sent node "bestBlockHash" [] Rpc.bestBlockHash,
        sent node "mempoolLoaded" [] Rpc.mempoolLoaded,
        sent node "mempoolSnapshot" [] Rpc.mempoolSnapshot,
        sent node "mempoolIds" [] Rpc.mempoolIds,
        sent node "mempoolEntries of none" [] (`Rpc.mempoolEntries` []),
        sent node "mempoolEntries of 1" [] (`Rpc.mempoolEntries` [txidAt 1]),
        sent node "mempoolEntries of 2" [] (`Rpc.mempoolEntries` [txidAt 1, txidAt 2]),
        sent node "mempoolEntriesFirst of 1" [answerWith "{\"time\":1}"] (`Rpc.mempoolEntriesFirst` [txidAt 1]),
        sent node "mempoolEntriesFirst of 2" [batchOf ["{\"time\":1}", "{\"time\":2}"]] (`Rpc.mempoolEntriesFirst` [txidAt 1, txidAt 2]),
        sent node "sendTransaction" [] (`Rpc.sendTransaction` spend.tx),
        sent node "nodeFacts" [] Rpc.nodeFacts,
        sent node "zmqNotifications" [] Rpc.zmqNotifications,
        sent node "nodeVersion" [] Rpc.nodeVersion,
        sent node "readiness" [] Sync.readiness,
        sent node "chainState" [] Sync.chainState,
        sent node "wallet nodeBlocks" [] nodeBlocks,
        sent node "wallet nodeFacts" [] Calls.nodeFacts,
        sent node "wallet chainValidation" [] chainValidation,
        sent node "wallet nodeLogPath" [] nodeLogPath,
        sent node "wallet setNetworkActive on" [] (`setNetworkActive` True),
        sent node "wallet setNetworkActive off" [] (`setNetworkActive` False),
        sent node "wallet pruneTo 0" [] (\rpc -> pruneTo IndexersNode rpc 0),
        sent node "wallet pruneTo 4294967295" [answerWith "4294967295"] (\rpc -> pruneTo IndexersNode rpc maxBound),
        sent node "wallet nodeUptime" [] nodeUptime,
        sent node "wallet chainFacts" [] chainFacts,
        sent node "wallet namedHashes of the best height" [] (`namesOf` [167583]),
        sent node "wallet namedHashes of 3" [] (`namesOf` [2, 1, 0])
      ]
  where
    sent node name answers question = do
      _ <- ask node answers question
      bodies <- readIORef node.asked
      pure [[name, body] | body <- bodies]

-- * What is read

-- | A reader: its name, the documents, and what it makes of one.
data Reader = Reader
  { name :: ByteString,
    documents :: [ByteString],
    outcome :: Node -> ByteString -> IO String
  }

readGroups :: Groups
readGroups = [(reader.name, withNode (\node -> forM reader.documents (\document -> (\result -> [document, encodeUtf8 (T.pack result)]) <$> reader.outcome node document))) | reader <- readers]

readers :: [Reader]
readers =
  [ Reader "rest-chain-info" (objects chainInfoFields <> edges [("blocks", "5"), ("bestblockhash", hashText), ("pruned", "false")] <> pruneFlags) (\_ -> pure . either (const "refused") show . chainInfoOf),
    Reader "rpc-answer" answerDocuments (body Rpc.mempoolLoaded),
    Reader "rpc-batch-answer" batches (body (`Rpc.mempoolEntries` [txidAt 1])),
    Reader "best-block-hash" (hashText : hashOthers) (result Rpc.bestBlockHash),
    Reader "mempool-loaded" (objects [Field "loaded" "false" "true" ("true" : boolOthers)]) (result Rpc.mempoolLoaded),
    Reader "mempool-snapshot" (objects [Field "txids" ("[" <> hashText <> "]") "[]" listOthers, Field "mempool_sequence" "7" "8" numberOthers]) (result Rpc.mempoolSnapshot),
    Reader "mempool-ids" (("[" <> hashText <> "," <> quoted (at hashes 2) <> "]") : listOthers <> map listed hashOthers) (result Rpc.mempoolIds),
    Reader "mempool-entry" ([batchOf [raw, entry] | (raw, entry) <- map ("\"00ff\"",) (objects [Field "time" "1750150000" "5" numberOthers]) <> map (,"{\"time\":5}") rawOthers] <> failing "\"00ff\"" "{\"time\":5}") (body (`Rpc.mempoolEntries` [txidAt 1])),
    Reader "mempool-entry-first" ["{\"time\":5}", "{\"time\":null}", "{}", "5", "null"] (\node document -> shown <$> ask node [batchOf [document, "{\"time\":6}"], batchOf ["\"00\"", "\"01\""]] (`Rpc.mempoolEntriesFirst` [txidAt 1, txidAt 2])),
    Reader "send-transaction-answer" sends (body (`Rpc.sendTransaction` spend.tx)),
    Reader "node-facts-answer" (map (\count -> batchOf [count, chainInfo]) ("8" : numberOthers) <> map (\info -> batchOf ["8", info]) (objects [Field "headers" "900" "901" numberOthers, Field "initialblockdownload" "true" "false" boolOthers] <> map expiring upgrades) <> failing "8" chainInfo) (body Rpc.nodeFacts),
    Reader "zmq-notifications" (map listed (objects [Field "type" "\"pubsequence\"" "\"pubhashtx\"" textOthers, Field "address" "\"tcp://127.0.0.1:28332\"" "\"ipc:///run/node\"" textOthers]) <> ["[]", "{}", "null", "[null]"]) (result Rpc.zmqNotifications),
    Reader "node-version" (objects [Field "version" "320100" "29020000" numberOthers, Field "subversion" "\"/Satoshi:32.1.0/\"" "\"/Bitcoin Cash Node:29.2.0(EB32.0)/\"" textOthers]) (result Rpc.nodeVersion),
    Reader "readiness-answer" (map answerWith ["{}", "null", "5"] <> map failedWith errorObjects <> ["", "{}", "[]"]) (\node document -> show <$> ask node [document] Sync.readiness),
    Reader "chain-state" (objects [Field "blocks" "5" "6" numberOthers, Field "headers" "9" "10" numberOthers, Field "verificationprogress" "0.9987782082053168" "1" (numberOthers <> ["\"+inf\"", "\"-inf\"", "\"inf\"", "\"Infinity\"", "\"NaN\"", "1e-7", "0.1", "0.30000000000000004", "5e-324", "1e-400"]), Field "initialblockdownload" "true" "false" boolOthers]) (result Sync.chainState),
    Reader "wallet-node-blocks" (objects blocksFields <> [unspaced (("automatic_pruning", automatic) : ("pruneheight", height) : plain (take 2 blocksFields) <> [("pruned", "false")]) | (automatic, height) <- [("null", "null"), ("5", "\"x\"")]]) (result nodeBlocks),
    Reader "wallet-node-chain-answer" (map (\hash -> batchOf [hash, chain "\"btc\""]) (hashText : hashOthers) <> map (batchOf . (\name -> [hashText, chain name])) ("\"regtest\"" : textOthers) <> failing hashText (chain "\"btc\"")) (body Calls.nodeFacts),
    Reader "wallet-chain-validation" (map (\one -> "{\"chainstates\":" <> one <> "}") ("[]" : "{}" : "null" : "[null]" : "[{\"validated\":true},{\"validated\":true}]" : map listed (objects [Field "validated" "true" "false" boolOthers])) <> ["{}", "null"]) (result chainValidation),
    Reader "wallet-chain-validation-answer" (map failedWith errorObjects) (body chainValidation),
    Reader "wallet-log-path" (objects [Field "logpath" "\"/home/node/debug.log\"" "\"debug.log\"" textOthers]) (result nodeLogPath),
    Reader "wallet-network-answer" (map answerWith ["true", "false", "null", "5"] <> map failedWith errorObjects) (body (`setNetworkActive` True)),
    Reader "wallet-prune-answer" (map answerWith ["100", "null", "\"x\""] <> map failedWith (errorObjects <> ["{\"code\":-1,\"message\":\"Blockchain is too short for pruning.\"}", "{\"code\":-8,\"message\":\"Blockchain is shorter than the attempted prune height.\"}"])) (\node document -> pruned <$> ask node [document, answerWith (unspaced (plain blocksFields))] (\rpc -> pruneTo IndexersNode rpc 100)),
    Reader "wallet-chain-facts" (objects ([field {others = []} | field <- few] <> [Field "bestblockhash" hashText (quoted (at hashes 2)) hashOthers, Field "chainwork" "\"0000000000000000000000000000000000000000000010ffe2ee18a7d360fab5\"" "\"02\"" (textOthers <> ["\"FF\"", "\"0x10\"", "\" 10\"", "\"10 \"", "\"-1\"", "\"g\"", "16"])]) <> prunedChains) (\_ document -> pure (either (const "refused") show (readChainFacts (answerWith document)))),
    Reader "wallet-facts-answer" (batchOf [chainNow, "3600"] : batchOf [chainNow, "null"] : batchOf ["null", "3600"] : failing chainNow "3600") (\node document -> either said (\(facts, uptime) -> show (facts, uptime.seconds)) <$> ask node [document] chainFacts),
    Reader "wallet-named-hashes-answer" (map (\hash -> batchOf [hash, hashText]) (quoted (at hashes 2) : hashOthers) <> map (\hash -> batchOf [quoted (at hashes 2), hash]) (quoted (at hashes 3) : hashOthers) <> [batchOf [hashText], "[]", "null"] <> failing (quoted (at hashes 2)) hashText) (\node document -> ask node [document] (`namesOf` [5])),
    -- The exponents of a billion are left out: the double comes from a
    -- number of a billion digits
    Reader "wallet-uptime" ("3600" : filter (\number -> not (any (`B.isSuffixOf` number) ["e1000000000", "e-1000000000"])) numberOthers <> ["0.5", "1e-3"]) (\node document -> either (const "refused") (\uptime -> show uptime.seconds) <$> ask node [answerWith document] nodeUptime),
    exportReader btc (exportLines <> exportKeys [] <> exportKeys [named btc]),
    exportReader bch (exportKeys [named bch]),
    exportReader btcTest4 (exportKeys [named btcTest4])
  ]
  where
    result question node document = shown <$> ask node [answerWith document] question
    body question node document = shown <$> ask node [document] question
    pruned = \case
      Calls.CallFailed failure -> shown (Left failure :: Either RpcFailure ())
      other -> show other
    pruneFlags = [unspaced [("blocks", "5"), ("bestblockhash", hashText), ("pruned", flag), ("pruneheight", height)] | flag <- ["true", "false"], height <- ["null", "0", "3", "\"3\""]]
    chainInfo = "{\"headers\":900,\"initialblockdownload\":false}"
    chain name = unspaced (("chain", name) : plain few)
    few = take 2 blocksFields <> [Field "pruned" "false" "true" []]
    chainNow = unspaced (plain few <> newest)
    newest = [("bestblockhash", hashText), ("chainwork", "\"02\"")]
    -- The chain of a node that prunes, with each value of what says how,
    -- and without it
    prunedChains =
      [ unspaced (plain (take 2 blocksFields) <> [("pruned", "true")] <> how <> newest)
      | how <-
          [[("automatic_pruning", automatic), ("pruneheight", "101")] | automatic <- "false" : "true" : boolOthers]
            <> [[("automatic_pruning", "false"), ("pruneheight", height)] | height <- numberOthers]
            <> [[("automatic_pruning", "true"), ("pruneheight", "101"), ("prune_target_size", size)] | size <- ["576716800", "null", "\"x\""]]
            <> [[("automatic_pruning", "false")], [("pruneheight", "101")]]
      ]
    -- A failure of the node in its words, and any other without them
    said why = if "The node answered with error" `isPrefixOf` why then why else "refused"
    expiring upgrade = "{\"headers\":900,\"initialblockdownload\":false,\"upgrade_status\":" <> upgrade <> "}"
    upgrades = ["null", "5", "[]"] <> objects [Field "software_expiration_time" "1810641600" "5" numberOthers]

-- | The hashes that a node names at some heights and at its best one,
-- 167583, or what the follower makes of an answer that does not name them.
namesOf :: Rpc -> [Int] -> IO String
namesOf rpc heights =
  (show <$> namedHashes rpc facts heights)
    `catches` [ Handler (\(OffChain disagreement) -> pure ("off the chain: " <> show disagreement)),
                Handler $ \case
                  Retry _ -> pure "retry"
                  Lasting _ -> pure "lasting"
                  Restarted -> pure "restarted"
              ]
  where
    facts = ChainFacts {blocks = NodeBlocks {height = 167583, size = 13789787187, pruning = KeepsAll}, best = blockHash (at hashes 1), work = 2}

-- | The lines of the export of a wallet: the wording of a refusal reaches
-- the user.
exportReader :: Network n -> [ByteString] -> Reader
exportReader network documents =
  Reader
    { name = "export-" <> C.pack network.name,
      -- A line comes as a text
      documents = filter B.isValidUtf8 documents,
      outcome = \_ line ->
        pure $ case recordDescriptor network (decodeUtf8 line) of
          Left refusal -> "refused: " <> T.unpack (refusalText refusal)
          Right Nothing -> "left"
          Right (Just descriptor) -> T.unpack (descriptorText network descriptor)
    }

exportLines :: [ByteString]
exportLines =
  objects
    [ Field "type" "\"xpub\"" "\"address\"" textOthers,
      Field "network" "\"btc\"" "\"other\"" textOthers,
      Field "ref" (quoted mainWpkhKey) (quoted bip84Zpub) textOthers,
      Field "origin" "\"wpkh([0d434833/84'/0'/0'])\"" "\"pkh([0d434833/44h/0h/1h])\"" textOthers
    ]
    <> edges [("type", "\"address\"")]
    <> ["{\"type\":\"address\",\"network\":5}"]
    <> [unspaced [("type", "\"xpub\""), ("ref", ref)] | ref <- stringTokens]
    -- Lines with several faults, and faults in lines that are left: the
    -- fields come in the opposite order to the one that decides
    <> [ unspaced (concat [origin, ref, network, kind])
       | kind <- none "type" ["\"xpub\"", "\"address\"", "5"],
         network <- none "network" ["\"btc\"", "\"other\"", "7"],
         ref <- none "ref" [quoted mainWpkhKey, "5"],
         origin <- none "origin" ["\"wpkh([0d434833/84'/0'/0'])\"", "[]"]
       ]
  where
    none name values = [] : [[(name, value)] | value <- values]

-- | A key that says the type of its addresses, a key of mainnet that does
-- not, and one of the test networks, with an origin or none, and with
-- other fields.
exportKeys :: [(ByteString, ByteString)] -> [ByteString]
exportKeys others =
  [ unspaced ([("type", "\"xpub\"")] <> others <> [("ref", quoted key)] <> origin)
  | key <- [bip84Zpub, mainPkhKey, testPkhKey],
    origin <- [] : [[("origin", quoted text)] | text <- ["pkh([0d434833/44h/0h/0h])", "wpkh([0d434833/84h/0h/0h])", "tr([0d434833/86h/0h/0h])", "pkh"]]
  ]

-- | The field of a line with the name of its network.
named :: Network n -> (ByteString, ByteString)
named network = ("network", quoted (T.pack network.name))

-- | A result, a failure of the node, or a refusal without its wording,
-- which only the log has.
shown :: (Show a) => Either RpcFailure a -> String
shown = \case
  Left (Unreadable _) -> "refused"
  Left failure -> show failure
  Right value -> show value

-- * A node

-- | A node that answers what a test gives it, whatever it is asked.
data Node = Node
  { rpc :: Rpc,
    -- | the bodies of its next answers; an empty one after them
    answers :: IORef [ByteString],
    -- | the bodies of the requests since the last question, in their order
    asked :: IORef [ByteString]
  }

withNode :: (Node -> IO a) -> IO a
withNode action = do
  answers <- newIORef []
  asked <- newIORef []
  let application request respond = do
        question <- L.toStrict <$> strictRequestBody request
        atomicModifyIORef' asked (\earlier -> (earlier <> [question], ()))
        answer <- atomicModifyIORef' answers (\case [] -> ([], B.empty); next : rest -> (rest, next))
        respond (responseLBS status200 [("Content-Type", "application/json")] (L.fromStrict answer))
  testWithApplication (pure application) $ \port -> do
    rpc <- newRpc RpcAddress {host = "127.0.0.1", port, user = Just ("user", "password")} "/no-cookie"
    action Node {rpc, answers, asked}

-- | Puts a question to the node, which gives these answers.
ask :: Node -> [ByteString] -> (Rpc -> IO a) -> IO a
ask node answers question = do
  writeIORef node.answers answers
  writeIORef node.asked []
  question node.rpc

-- | The answer of the node to one call, with a result, or with an error.
answerWith, failedWith :: ByteString -> ByteString
answerWith result = "{\"result\":" <> result <> ",\"error\":null,\"id\":0}"
failedWith failure = "{\"result\":null,\"error\":" <> failure <> ",\"id\":0}"

-- | The answer of the node to a batch, with these results.
batchOf :: [ByteString] -> ByteString
batchOf = batchWith . map Right

-- | The answer of the node to a batch, each call with its error or its
-- result.
batchWith :: [Either ByteString ByteString] -> ByteString
batchWith answers = listed (C.intercalate "," [unspaced [("result", either (const "null") id answer), ("error", either id (const "null") answer), ("id", C.pack (show number))] | (number, answer) <- zip [0 :: Int ..] answers])

-- | The answers to a batch of two calls that have these results, when the
-- first fails, the second, or both: a node that loads, one past its date of
-- expiry, one that does not have what it is asked, and an error with no
-- message.
failing :: ByteString -> ByteString -> [ByteString]
failing one two = concat [[batchWith [Left failure, Right two], batchWith [Right one, Left failure]] | failure <- failures] <> [batchWith [Left first', Left second] | (first', second) <- zip failures (drop 1 failures)]
  where
    failures = ["{\"code\":-28,\"message\":\"Loading block index\\u2026\"}", "{\"code\":-100,\"message\":\"RPC is disabled.\"}", "{\"code\":-5,\"message\":\"No.\"}", "{\"code\":-5}"]

-- * Documents

-- | A field of an object: its name, its value and another good one, and
-- values that may be good or not, each as JSON.
data Field = Field
  { name :: ByteString,
    value :: ByteString,
    second :: ByteString,
    others :: [ByteString]
  }

-- | The fields with their values.
plain :: [Field] -> [(ByteString, ByteString)]
plain fields = [(field.name, field.value) | field <- fields]

-- | The object of some fields, without white space.
unspaced :: [(ByteString, ByteString)] -> ByteString
unspaced members = "{" <> C.intercalate "," ["\"" <> name <> "\":" <> value | (name, value) <- members] <> "}"

-- | Objects of some fields: whole, in another order, with white space,
-- with fields that nobody reads, with the names escaped; then, for each
-- field, without it, with it twice, under a name in capitals, and with
-- each of its other values. And values that are no object.
objects :: [Field] -> [ByteString]
objects fields =
  [ unspaced members,
    unspaced (reverse members),
    " \t\r\n{ " <> C.intercalate " ,\n" ["\"" <> name <> "\"\t:\r\n" <> value | (name, value) <- members] <> " } ",
    unspaced ([("unknown", "{\"a\":[1,{\"b\":null}],\"a\":2}")] <> members <> [("", "\"\"")]),
    unspaced [(escapedName name, value) | (name, value) <- members]
  ]
    <> concat
      [ [ with (const []),
          with (\(name, value) -> [(name, value), (name, field.second)]),
          with (\(name, value) -> [(name, field.second), (name, value)]),
          with (\(name, value) -> [(name, value), (name, "null")]),
          with (\(name, value) -> [(C.map capital name, value)])
        ]
          <> [with (\(name, _) -> [(name, other)]) | other <- field.others]
      | (number, field) <- zip [0 ..] fields,
        let with change = unspaced (concat [if place == number then change member else [member] | (place, member) <- zip [0 :: Int ..] members])
      ]
    <> ["{}", "[]", "[" <> unspaced members <> "]", "null", "5", "\"x\""]
  where
    members = plain fields
    escapedName name = "\\u00" <> written (word8HexFixed (B.head name)) <> B.tail name
    capital c = if c >= 'a' && c <= 'z' then toEnum (fromEnum c - 32) else c

-- | The texts that are no JSON, or that are only at the edge of it, made
-- from the object of some fields: as the whole document, in a field that
-- nobody reads, deeper inside one, and as the name of one.
edges :: [(ByteString, ByteString)] -> [ByteString]
edges members =
  [base <> end | end <- [" ", "\n\n", "\t\r\n", "x", " {}", ",", "}", "\0", "\f", "\xa0", " // no"]]
    <> [start <> base | start <- ["\xef\xbb\xbf", "\v", "\0", ","]]
    <> [B.take (B.length base * part `div` 8) base | part <- [0 .. 7]]
    <> [B.init base, " ", C.map (\c -> if c == '"' then '\'' else c) base, B.init base <> ",}", "{," <> B.tail base]
    <> [unspaced (("unknown", token) : members) | token <- numberTokens <> stringTokens <> ["tru", "True", "nul", "[1,]", "[,1]", "[1 2]", "[", "{\"a\"}", "{\"a\":}", "{a:1}", "{\"a\":1,}", "{1:1}", C.replicate 400 '[' <> C.replicate 400 ']'] <> [inside | token <- stringTokens, inside <- ["{\"a\":[" <> token <> "]}", "{\"a\":{" <> token <> ":0}}"]] <> ["{\"a\":[" <> token <> "]}" | token <- ["01", "tru", "[1,]"]]]
    <> ["{" <> token <> ":0," <> B.tail base | token <- stringTokens]
  where
    base = unspaced members

-- | Numbers of JSON, and texts that are none.
numberTokens :: [ByteString]
numberTokens = ["-0", "1E400", "1e+2", "1E-2", "0e0", "01", "-01", "1.", ".5", "+1", "-", "1e", "1e+", "0x10", "NaN", "Infinity", "1_000"]

-- | Strings of JSON, and texts that are none: every escape, a character
-- outside 16 bits as two escapes and as itself, halves of one, escapes
-- that JSON does not have, a control character, and bytes that are not
-- UTF-8.
stringTokens :: [ByteString]
stringTokens = map (\inside -> "\"" <> inside <> "\"") ["\\\"\\\\\\/\\b\\f\\n\\r\\t", "\\u00e9\\u00E9", "\xc3\xa9\x7f", "\\ud83d\\ude00", "\xf0\x9f\x98\x80", "\\ud83d", "\\ude00", "\\ude00\\ud83d", "\\ud83dx", "\\u0000", "\\x41", "\\u12", "\\u12g4", "\\U0041", "\\", "\n", "\0", "\xff", "\xc0\x80", "\xed\xa0\x80"] <> ["\"open"]

numberOthers, boolOthers, textOthers, hashOthers, listOthers, rawOthers :: [ByteString]
numberOthers = ["null", "true", "\"5\"", "[]", "0", "-0", "-1", "1.0", "10e-1", "1e3", "1.5", "4294967295", "4294967296", "9223372036854775807", "9223372036854775808", "18446744073709551615", "18446744073709551616", "1E400", "1e1000000000", "1.5e1", "0.0", "1e10", "1e19", "1e20", "0e1000000000", "1e-1000000000", "1000000000000000000000e-20", "-9223372036854775808", "-9223372036854775809"]
boolOthers = ["null", "0", "1", "\"true\"", "[]"]
textOthers = ["null", "5", "true", "[\"a\"]", "\"\"", "\"\\u00e9\\\"\\ud83d\\ude00\""]
hashOthers = ["null", "5", "[]", "\"\""] <> map quoted [T.toUpper hash, T.drop 1 hash, T.drop 2 hash, hash <> "0", hash <> "00", "g" <> T.drop 1 hash, " " <> hash, hash <> " ", "0x" <> hash, "0x" <> T.drop 2 hash] <> ["\"\\u0030" <> B.drop 2 hashText]
  where
    hash = at hashes 1
listOthers = ["[]", "null", "{}", "\"\"", "[null]", "[[]]", "[5]"]
rawOthers = ["null", "5", "[]", "\"\"", "\"DEADbeef\"", "\"abc\"", "\"zz\"", "\"00 \"", "\"\\u0030\\u0030\""]

quoted :: Text -> ByteString
quoted text = "\"" <> encodeUtf8 text <> "\""

listed :: ByteString -> ByteString
listed one = "[" <> one <> "]"

hashText :: ByteString
hashText = quoted (at hashes 1)

chainInfoFields, blocksFields, envelope :: [Field]
chainInfoFields =
  [ Field "blocks" "167583" "5" numberOthers,
    Field "bestblockhash" hashText (quoted (at hashes 2)) hashOthers,
    Field "pruned" "true" "false" boolOthers,
    Field "pruneheight" "1000" "3" numberOthers
  ]
blocksFields =
  [ Field "blocks" "167583" "5" numberOthers,
    Field "size_on_disk" "13789787187" "5" numberOthers,
    Field "pruned" "true" "false" boolOthers,
    Field "automatic_pruning" "false" "true" boolOthers,
    Field "pruneheight" "101" "3" numberOthers
  ]
envelope =
  [ Field "result" "{}" "{\"loaded\":false}" [],
    Field "error" "null" "{\"code\":-5,\"message\":\"No.\"}" (["false", "0", "\"\"", "[]"] <> errorObjects),
    Field "id" "0" "1" ["null", "\"w\"", "7"]
  ]

-- | The answers to one call.
answerDocuments :: [ByteString]
answerDocuments = objects envelope <> edges (plain envelope) <> envelopes

-- | The errors of a node: good ones, and ones that miss something.
errorObjects :: [ByteString]
errorObjects =
  [ "{\"code\":-28,\"message\":\"Loading block index\\u2026\"}",
    "{\"code\":-32601,\"message\":\"Method not found\"}",
    "{\"message\":\"No.\",\"data\":[],\"code\":-3.2e4}",
    "{\"code\":9223372036854775807,\"message\":\"\\ud83d\\ude00\\\"\"}",
    "{\"code\":9223372036854775808,\"message\":\"\"}",
    "{\"code\":1.5,\"message\":\"\"}",
    "{\"code\":1E400,\"message\":\"\"}",
    "{\"code\":\"-5\",\"message\":\"\"}",
    "{\"code\":-5,\"message\":null}",
    "{\"code\":-5}",
    "{\"message\":\"No.\"}",
    "{}"
  ]

-- | Answers with a version of JSON-RPC, and with a result beside an error.
envelopes :: [ByteString]
envelopes =
  [ "{\"jsonrpc\":\"2.0\",\"result\":{},\"id\":0}",
    "{\"result\":{},\"error\":{\"code\":-5,\"message\":\"No.\"},\"id\":0}",
    "{\"error\":{\"code\":-5,\"message\":\"No.\"}}",
    "[" <> answerWith "{}" <> "]"
  ]

-- | The answers to a batch of two calls.
batches :: [ByteString]
batches =
  map
    (\members -> "[" <> C.intercalate "," members <> "]")
    ( [ [raw "0", entry "1"],
        [entry "1", raw "0"],
        [raw "0"],
        [raw "0", entry "1", entry "2"],
        [raw "0", raw "0"],
        [raw "1", entry "2"],
        [raw "0", unspaced [("result", "{\"time\":5}"), ("error", "null")]],
        [raw "0", failedOne "{\"code\":-5,\"message\":\"No.\"}"],
        [raw "0", failedOne "{\"code\":-5}"],
        [raw "0", failedOne "false"],
        [raw "0", unspaced [("result", "{\"time\":5}"), ("id", "1")]],
        [raw "0", unspaced [("error", "null"), ("id", "1")]],
        [raw "0", unspaced [("result", "null"), ("error", "null"), ("id", "1")]],
        [raw "0", "null"],
        []
      ]
        <> [[raw "0", entry other] | other <- ["null", "\"1\"", "1.0", "10e-1", "1.5", "-1", "1E400", "9223372036854775808", "0.1e1", "1e20", "18446744073709551617"]]
    )
    <> [raw "0", "{}", "null", "", "[" <> raw "0" <> "," <> entry "1", "[" <> raw "0" <> "," <> entry "1" <> "] ]"]
  where
    raw number = unspaced [("result", "\"00ff\""), ("error", "null"), ("id", number)]
    entry number = unspaced [("result", "{\"time\":5}"), ("error", "null"), ("id", number)]
    failedOne failure = unspaced [("result", "null"), ("error", failure), ("id", "1")]

-- | The answers to a transaction to publish.
sends :: [ByteString]
sends =
  map answerWith ["\"3794f1da98497324ee279ef6330cf1fff15ae1d05f9e5bc0a7222012cabeea75\"", "null", "5", "[]"]
    <> map
      failedWith
      ( [ "{\"code\":-27,\"message\":\"Transaction outputs already in utxo set\"}",
          "{\"code\":-26,\"message\":\"txn-already-known (code 18)\"}",
          "{\"code\":-26,\"message\":\"txn-already-in-mempool\"}",
          "{\"code\":-26,\"message\":\"min relay fee not met, 0 < 110\"}",
          "{\"code\":-25,\"message\":\"bad-txns-inputs-missingorspent\"}",
          "{\"code\":-100,\"message\":\"RPC is disabled.\"}"
        ]
          <> errorObjects
          <> [unspaced [("code", "-26"), ("message", token)] | token <- stringTokens]
      )
