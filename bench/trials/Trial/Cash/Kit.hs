{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

-- | The keys, the kinds of output and the signed transactions of the chain
-- of Bitcoin Cash of a trial, which is also the chain of the test data
-- (@test\/data\/bch-regtest@, made by "Trial.Cash.TestData").
--
-- The private keys are hashes of fixed texts, so each run makes the same
-- scripts, and the same chain. The miner derives each
-- public key, address and hash, and signs: the trial holds no elliptic
-- curve code. Its wallet learns each key (@importprivkey@) only to give
-- its public key back.
module Trial.Cash.Kit
  ( Key (..),
    Lock (..),
    anyone,
    Coin (..),
    total,
    Kit (..),
    newKit,
    nextKey,
    pkh,
    shMultisig,
    pay,
    payWith,
    ordered,
    TxShape (..),
    plainShape,
  )
where

import Control.Monad (replicateM, unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.Bytewise.Json (Value (..), object, toRealFloat, (.=))
import Data.Bytewise.Json.KeyMap qualified as KeyMap
import Data.IORef (IORef, atomicModifyIORef', newIORef)
import Data.List (nub, sort)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32)
import Haskoin.Address.Base58 (encodeBase58Check)
import Haskoin.Indexer.Node.Rpc (Rpc)
import Haskoin.Script.CashToken (TokenData)
import Haskoin.Transaction.Common
  ( LockTime (..),
    OutPoint (..),
    Satoshi (..),
    Sequence (..),
    Tx (..),
    TxIn (..),
    TxOut (..),
  )
import Haskoin.Transaction.Common qualified as Tx
import Haskoin.Util (decodeHex, encodeHex)
import Trial.Cash.Tx
import Trial.Rpc (callNode, coins, field, firstOf, items, maybeField, quit, text)

-- | A key of the kit: its private key in WIF, and its public key.
data Key = Key
  { wif :: !Text,
    pubkey :: !ByteString
  }

-- | One kind of locking script, with what it takes to spend it.
data Lock = Lock
  { kind :: !Text,
    script :: !ByteString,
    -- | the private keys that sign, in WIF
    keys :: ![Text],
    redeem :: !(Maybe ByteString),
    -- | the input script of a script that anyone can spend
    unlock :: !ByteString,
    -- | the address, for the miner to pay a block from its mempool
    address :: !(Maybe Text)
  }

-- | A lock of a kind and a script that anyone spends with no input script.
anyone :: Text -> ByteString -> Lock
anyone kind script = Lock {kind, script, keys = [], redeem = Nothing, unlock = "", address = Nothing}

-- | An output that the chain can spend.
data Coin = Coin
  { txid :: !Text,
    vout :: !Word32,
    amount :: !Integer,
    lock :: !Lock,
    token :: !(Maybe TokenData)
  }

-- | The amount of coins.
total :: [Coin] -> Integer
total = sum . map (.amount)

-- | The keys and the kinds of output of the chain.
data Kit = Kit
  { node :: !Rpc,
    made :: !(IORef Int),
    pkhA :: !Lock,
    pkhB :: !Lock,
    pkhLong :: !Lock,
    shMulti :: !Lock,
    sh32Multi :: !Lock,
    pkEven :: !Lock,
    pkOdd :: !Lock,
    pkLongEven :: !Lock,
    pkLongOdd :: !Lock,
    multisig :: !Lock,
    multisigLong :: !Lock,
    opTrueLock :: !Lock,
    empty :: !Lock,
    dropTrue :: !Lock,
    wpkhForm :: !Lock,
    wshForm :: !Lock,
    trForm :: !Lock,
    badPrefixShort :: !Lock,
    badPrefixAlone :: !Lock,
    -- | one coinbase pays each of these, at heights 1 to 13 in this order
    coinbaseKinds :: ![Lock],
    -- | the other coinbases pay these in turn
    usualKinds :: ![Lock]
  }

-- | The kit of the chain on the miner, its keys made in the order of the
-- generator of the test data.
newKit :: Rpc -> IO Kit
newKit node = do
  made <- newIORef 0
  let key = nextKey' node made
  a <- key True Nothing
  b <- key True Nothing
  evenKey <- key True (Just False)
  oddKey <- key True (Just True)
  longEven <- key False (Just False)
  longOdd <- key False (Just True)
  three <- replicateM 3 (key True Nothing)
  longFour <- (\x y -> [longEven, longOdd, x, y]) <$> key False Nothing <*> key False Nothing
  let witnessLike = sha256Bytes "haskoin-indexer: a program of the form of a witness"
  pkhA <- pkh node "p2pkh" a
  pkhB <- pkh node "p2pkh" b
  pkhLong <- pkh node "p2pkh of an uncompressed key" longEven
  shMulti <- shMultisig node "p2sh, 2-of-3 multisig" 2 three False
  sh32Multi <- shMultisig node "p2sh32, 2-of-3 multisig" 2 three True
  let pk kind k = (anyone kind (push k.pubkey <> opChecksig)) {keys = [k.wif]}
      bare kind needed ks = (anyone kind (multisigScript needed (map (.pubkey) ks))) {keys = map (.wif) (take needed ks)}
      pkEven = pk "p2pk, compressed key 02" evenKey
      pkOdd = pk "p2pk, compressed key 03" oddKey
      pkLongEven = pk "p2pk, uncompressed key, y even" longEven
      pkLongOdd = pk "p2pk, uncompressed key, y odd" longOdd
      multisig = bare "bare 1-of-2 multisig, 71 bytes" 1 (take 2 three)
      multisigLong = bare "bare 1-of-4 multisig of uncompressed keys, 267 bytes" 1 longFour
      opTrueLock = anyone "OP_TRUE, 1 byte" opTrue
      empty = (anyone "empty script" "") {unlock = opTrue}
  pure
    Kit
      { node,
        made,
        pkhA,
        pkhB,
        pkhLong,
        shMulti,
        sh32Multi,
        pkEven,
        pkOdd,
        pkLongEven,
        pkLongOdd,
        multisig,
        multisigLong,
        opTrueLock,
        empty,
        -- Spendable with no input script, and long enough that a
        -- transaction of one input and one such output has the 65 bytes
        -- that the node asks
        dropTrue = anyone "push of 4 bytes, OP_DROP, OP_TRUE" (push "hski" <> opDrop <> opTrue),
        wpkhForm = anyone "OP_0 and 20 bytes: the form of P2WPKH" ("\x00" <> push (B.take 20 witnessLike)),
        wshForm = anyone "OP_0 and 32 bytes: the form of P2WSH" ("\x00" <> push witnessLike),
        trForm = anyone "OP_1 and 32 bytes: the form of P2TR" (opTrue <> push witnessLike),
        -- 0xef that starts no valid token prefix: allowed in an output
        -- only before CashTokens
        badPrefixShort = anyone "0xef then 00: a token prefix cut short" "\xef\x00",
        badPrefixAlone = anyone "0xef alone" "\xef",
        coinbaseKinds = [pkhA, pkhLong, shMulti, pkEven, pkOdd, pkLongEven, pkLongOdd, multisig, opTrueLock, multisigLong, empty, sh32Multi, pkhB],
        usualKinds = [pkhA, pkhB, shMulti, pkEven]
      }

-- | The next key of the kit, compressed: a key of the mempool stages.
nextKey :: Kit -> IO Key
nextKey kit = nextKey' kit.node kit.made True Nothing

-- | The next key, or the next one whose public key has the parity asked.
nextKey' :: Rpc -> IORef Int -> Bool -> Maybe Bool -> IO Key
nextKey' node made compressed parity = do
  n <- atomicModifyIORef' made (\m -> (m + 1, m))
  let label = "key " <> T.pack (show n)
      secret = sha256Bytes ("haskoin-indexer bch regtest key " <> C.pack (show n))
      wif = encodeBase58Check ("\xef" <> secret <> (if compressed then "\x01" else ""))
  _ <- callNode node "importprivkey" [String wif, String label, Bool False]
  labelled <- callNode node "getaddressesbylabel" [String label]
  address <- case labelled of
    Object addresses | [one] <- KeyMap.keys addresses -> pure one
    other -> quit ("the node gave no one address of a key: " <> show other)
  pubkey <- fromMaybe (error "no public key") . decodeHex . text . field "pubkey" <$> callNode node "getaddressinfo" [String address]
  when (B.length pubkey /= (if compressed then 33 else 65)) $ quit "the node gave a public key of another form"
  let isOdd = if compressed then B.take 1 pubkey == "\x03" else maybe False (odd . snd) (B.unsnoc pubkey)
  if maybe True (== isOdd) parity then pure Key {wif, pubkey} else nextKey' node made compressed parity

-- | A lock of an address that the node names, signed with these keys.
withAddress :: Rpc -> Text -> Text -> [Key] -> Maybe ByteString -> IO Lock
withAddress node kind address keys redeem = do
  script <- fromMaybe (error "no script") . decodeHex . text . field "scriptPubKey" <$> callNode node "validateaddress" [String address]
  pure Lock {kind, script, keys = map (.wif) keys, redeem, unlock = "", address = Just address}

-- | A pay-to-public-key-hash lock of a key.
pkh :: Rpc -> Text -> Key -> IO Lock
pkh node kind key = do
  decoded <- callNode node "decodescript" [String (encodeHex (push key.pubkey <> opChecksig))]
  address <- firstOf "the node gave no address of a key" (items (field "addresses" decoded))
  withAddress node kind (text address) [key] Nothing

-- | A pay-to-script-hash lock of a multisig of so many keys needed of
-- these, of 20 bytes or of 32 (P2SH32).
shMultisig :: Rpc -> Text -> Int -> [Key] -> Bool -> IO Lock
shMultisig node kind needed keys p2sh32 = do
  let redeem = multisigScript needed (map (.pubkey) keys)
  decoded <- callNode node "decodescript" [String (encodeHex redeem)]
  withAddress node kind (text (field (if p2sh32 then "p2sh_32" else "p2sh") decoded)) (take needed keys) (Just redeem)

-- | The version, lock time and sequence of a transaction.
data TxShape = TxShape
  { version :: !Word32,
    locktime :: !Word32,
    sequence :: !Word32
  }

-- | Version 2, no lock time, the final sequence.
plainShape :: TxShape
plainShape = TxShape {version = 2, locktime = 0, sequence = 0xffffffff}

-- | A signed transaction of version 2 that spends coins to outputs, each
-- an amount, a lock and maybe tokens, and its outputs as coins. The fee is
-- what is left over.
pay :: Kit -> [Coin] -> [(Integer, Lock, Maybe TokenData)] -> IO (CashTx, [Coin])
pay kit = payWith kit plainShape

-- | A transaction that spends coins to outputs, with the first lock time
-- that puts its id where a test asks among the others of its block.
ordered :: Kit -> [Coin] -> [(Integer, Lock, Maybe TokenData)] -> (CashTx -> Bool) -> IO (CashTx, [Coin])
ordered kit spent outputs wanted = go 0
  where
    go locktime
      | locktime >= 1000 = quit "no lock time gives the order asked"
      | otherwise = do
          made <- payWith kit TxShape {version = 2, locktime, sequence = 0xffffffff} spent outputs
          if wanted (fst made) then pure made else go (locktime + 1)

-- | 'pay', of a shape.
payWith :: Kit -> TxShape -> [Coin] -> [(Integer, Lock, Maybe TokenData)] -> IO (CashTx, [Coin])
payWith kit shape spent outputs = do
  when (total spent < sum [a | (a, _, _) <- outputs]) $ quit "the outputs are worth more than the inputs"
  let inputs = [TxIn {outpoint = outPointOf c, script = "", sequence = Sequence shape.sequence} | c <- spent]
      fields =
        [ TxOut {value = Satoshi (fromInteger a), script = maybe "" tokenPrefix token <> lock.script}
        | (a, lock, token) <- outputs
        ]
      locktime = LockTime shape.locktime
  tx <- signed kit Tx {version = shape.version, inputs, outputs = fields, witness = [], locktime} spent
  let made = [Coin {txid = txid tx, vout = n, amount = a, lock, token} | (n, (a, lock, token)) <- zip [0 ..] outputs]
  pure (tx, made)

-- | The outpoint of a coin.
outPointOf :: Coin -> OutPoint
outPointOf c = OutPoint {hash = fromMaybe (error "not a txid") (Tx.hexToTxHash c.txid), index = c.vout}

-- | A transaction signed by the miner with the keys of the coins that it
-- spends; a coin of no key gets the input script of its lock.
signed :: Kit -> CashTx -> [Coin] -> IO CashTx
signed kit tx spent = do
  let keys = sort (nub (concatMap (.lock.keys) spent))
      keyless = [(c.txid, c.vout) | c <- spent, null c.lock.keys]
  signedTx <-
    if null keys
      then pure tx
      else do
        result <- callNode kit.node "signrawtransactionwithkey" [String (txHex tx), Array (map String keys), Array [spentJson c | c <- spent, not (null c.lock.keys)]]
        let failures = [e | e <- maybe [] items (maybeField "errors" result), (text (field "txid" e), fromInteger (integerOf (field "vout" e))) `notElem` keyless]
        unless (null failures) $ quit ("the node could not sign: " <> show failures)
        pure (parseTx (fromMaybe (error "no hex") (decodeHex (text (field "hex" result)))))
  let unlocked i c = if null c.lock.keys then TxIn {outpoint = i.outpoint, script = c.lock.unlock, sequence = i.sequence} else i
  pure Tx {version = signedTx.version, inputs = zipWith unlocked signedTx.inputs spent, outputs = signedTx.outputs, witness = [], locktime = signedTx.locktime}
  where
    integerOf = \case
      Number n -> round (toRealFloat n :: Double) :: Integer
      _ -> -1

-- | What @signrawtransactionwithkey@ must know of a spent output.
spentJson :: Coin -> Value
spentJson c =
  object $
    ["txid" .= c.txid, "vout" .= c.vout, "amount" .= coins c.amount, "scriptPubKey" .= encodeHex c.lock.script]
      <> ["redeemScript" .= encodeHex r | Just r <- [c.lock.redeem]]
      <> ["tokenData" .= tokenJson t | Just t <- [c.token]]
