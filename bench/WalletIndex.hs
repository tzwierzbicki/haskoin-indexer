{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The costs of the wallet index of wallet mode
-- ("Haskoin.Indexer.Wallet.Index"), on keys and blocks made here: a tool
-- of the developers. It prints one fact a line, as @name: value@.
--
-- > wallet-index window CHAINS FOLDER
-- > wallet-index derive CORES [CAPABILITIES]
-- > wallet-index lookup CHAINS
-- > wallet-index match COUNT
-- > wallet-index block WATCHED FOLDER
-- > wallet-index block-one WATCHED FOLDER
-- > wallet-index fold RECORDS CHANGED FOLDER
-- > wallet-index tip NETWORK BYTES OUTPUTS SIGNATURE BLOCKS FOLDER
--
-- @window@ builds the window of CHAINS chains of 100,001 keys each: the
-- bytes of its arrays, the live bytes of the heap that it holds, and the
-- bytes of its files in FOLDER, which must be empty.
--
-- @derive@ derives the first window of a chain of an extended public key,
-- 100,000 keys, on CORES cores at once: the time. With CAPABILITIES, it
-- first sets the capabilities of the runtime to that number, as wallet
-- mode does with @--cores@ on a runtime started with @-N@.
--
-- @lookup@ looks up the keys of 10 million outputs in a window of CHAINS
-- chains: half of them watched, half not, each kind apart: the time and
-- the bytes allocated for each lookup. A watched key costs the
-- comparison of its script too, with scripts that cost no derivation.
--
-- @match@ derives the window of a chain of an extended public key, then
-- asks it about COUNT outputs that pay addresses of the chain, as the
-- outputs of a block and as scripts: the time of a match, with the
-- derivation of the script of the address that it costs.
--
-- @block@ connects a block of 3,000 transactions of 2 inputs and 2
-- outputs, about the size of a block of Bitcoin, to a wallet of 2 chains
-- of 100,001 keys, whose WATCHED outputs pay a watched key: the time and
-- the bytes allocated by the connection, the bytes of the key sets that
-- the tip layer keeps of it, and the largest resident memory. With
-- @block@ the watched outputs pay the indexes 0, 1, 2 and on of the
-- receiving chain, which moves its @u@ and grows the window; with
-- @block-one@ they all pay index 0, which grows nothing.
--
-- @fold@ folds 144 blocks into a store that holds RECORDS transactions
-- of 1,000 watched addresses already, CHANGED of the 144 blocks paying a
-- watched address: the time of the fold and the bytes it writes.
--
-- @tip@ connects BLOCKS blocks of about BYTES bytes each to a wallet of 2
-- chains of 100,000 keys, on NETWORK (@btc@ or @bch@), with the tip layer
-- of the program (100 blocks kept, folds of 144), which keeps them all
-- when BLOCKS is 243 or less. Each transaction spends one coin, with an
-- input script of SIGNATURE bytes, and pays OUTPUTS addresses, each its
-- own, that no chain watches; the transactions are the same in every
-- block, but the coinbase. Then a use of index 999 makes 1,000 keys
-- enter the window, which are looked for in every block of the layer.
-- It prints the bytes of the key sets of the layer, the live bytes of the
-- heap, the resident memory (anonymous, of files, and the largest), the
-- time of a connection, and the time of the growth: what the tip layer
-- costs in blocks at the limits of a network.
module Main (main) where

import Control.Exception (evaluate)
import Control.Monad (foldM, forM_, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Map.Strict qualified as Map
import Data.Serialize (putWord32be, putWord64be, runPut)
import Data.Text qualified as T
import Data.Vector.Storable qualified as VS
import Data.Word (Word8)
import GHC.Conc (getAllocationCounter, setNumCapabilities)
import GHC.Stats (GCDetails (..), RTSStats (..), getRTSStats)
import Haskoin.Crypto.Hash (sha256)
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds, addressKinds)
import Haskoin.Indexer.Scan.AddressKey (AddressKey, scriptKey)
import Haskoin.Indexer.Wallet.Derive (addressKeys, chainScript)
import Haskoin.Indexer.Wallet.Descriptor (Chain, Descriptor (..), parseDescriptor)
import Haskoin.Indexer.Wallet.Index
import Haskoin.Indexer.Wallet.MadeChain
import Haskoin.Indexer.Wallet.KeyTable (packKeys, tableCount)
import Haskoin.Indexer.Wallet.Rest.Block (BlockOutput (..), CheckedBlock (..))
import Haskoin.Indexer.Wallet.Seen.Coder (defaultWidth)
import Haskoin.Indexer.Wallet.Store (storeFolder, storeHeight, storeWalletIds)
import Haskoin.Indexer.Wallet.Store.Small (appendKeys)
import Haskoin.Indexer.Wallet.Tip (TipBlock (..))
import Haskoin.Indexer.Wallet.Window
import Haskoin.Network.Constants (bch, btc)
import Haskoin.Network.Data (Network)
import Haskoin.Transaction.Common (OutPoint (..), Tx (..), TxIn (..), TxOut (..), txHash)
import Measure (line, seconds, statusBytes, timed)
import Data.Serialize (encode)
import System.Directory (getDirectoryContents)
import System.Environment (getArgs)
import System.Exit (die)
import System.FilePath ((</>))
import System.Mem (performMajorGC)
import System.Posix.Files (fileSize, getFileStatus)
import Text.Read (readMaybe)

main :: IO ()
main =
  getArgs >>= \case
    ["window", chains, folder] | Just n <- readMaybe chains -> windowCost n folder
    ["derive", cores] | Just n <- readMaybe cores -> deriveCost n
    ["derive", cores, capabilities] | Just n <- readMaybe cores, Just c <- readMaybe capabilities -> setNumCapabilities c >> deriveCost n
    ["lookup", chains] | Just n <- readMaybe chains -> lookupCost n
    ["match", count] | Just n <- readMaybe count -> matchCost n
    ["block", watched, folder] | Just n <- readMaybe watched -> blockCost True n folder
    ["block-one", watched, folder] | Just n <- readMaybe watched -> blockCost False n folder
    ["fold", records, changed, folder] | Just r <- readMaybe records, Just c <- readMaybe changed -> foldCost r c folder
    ["tip", network, bytes, outputs, signature, blocks, folder]
      | Just net <- lookup network [("btc", btc), ("bch", bch)],
        Just b <- readMaybe bytes,
        Just o <- readMaybe outputs,
        Just s <- readMaybe signature,
        Just n <- readMaybe blocks ->
          tipCost net b o s n folder
    _ -> die "wallet-index window CHAINS FOLDER | derive CORES [CAPABILITIES] | lookup CHAINS | match COUNT | block WATCHED FOLDER | block-one WATCHED FOLDER | fold RECORDS CHANGED FOLDER | tip NETWORK BYTES OUTPUTS SIGNATURE BLOCKS FOLDER"

-- | The script of a chain and an index with no key of an account behind
-- it: a pay to public key hash of the first 20 bytes of a SHA-256.
syntheticScript :: Int -> Int -> ByteString
syntheticScript chain index = BS.concat [BS.pack [0x76, 0xa9, 0x14], BS.take 20 (encode (sha256 (runPut (putWord32be (fromIntegral chain) >> putWord64be (fromIntegral index))))), BS.pack [0x88, 0xac]]

-- | The key of 'syntheticScript'.
syntheticKey :: Int -> Int -> AddressKey
syntheticKey chain index = scriptKey (syntheticScript chain index)

-- | A window of chains of 100,001 synthetic keys each.
windowOf :: Int -> Window
windowOf chains =
  newWindow windowSettings [ChainStart {source = source n, scripts = Just . syntheticScript n, used = 0, keys = packKeys (map snd (source n 0 100001))} | n <- [0 .. chains - 1]]
  where
    source chain from count = [(i, syntheticKey chain i) | i <- [from .. from + count - 1]]

-- | The live bytes of the heap after a major collection.
liveBytes :: IO Int
liveBytes = performMajorGC >> (\stats -> fromIntegral (gcdetails_live_bytes (gc stats))) <$> getRTSStats

windowCost :: Int -> FilePath -> IO ()
windowCost chains folder = do
  before <- liveBytes
  window <- evaluate (windowOf chains)
  _ <- evaluate (isWatched window (syntheticKey 0 0))
  after <- liveBytes
  line "chains" chains
  line "keys" (tableCount (windowTable window))
  line "array bytes" (windowBytes window)
  line "live heap bytes held" (after - before)
  forM_ [0 .. chains - 1] $ \n -> appendKeys folder n 0 (packKeys (map snd (chainKeys window n)))
  names <- filter (`notElem` [".", ".."]) <$> getDirectoryContents folder
  sizes <- mapM (\name -> fromIntegral . fileSize <$> getFileStatus (folder </> name)) names
  line "drive bytes" (sum sizes :: Int)
  _ <- evaluate (isWatched window (syntheticKey 0 1))
  pure ()

-- | The receiving chain of an account of an extended public key, on
-- Bitcoin.
accountChain :: IO Chain
accountChain = do
  descriptor <- either (die . show) pure (parseDescriptor btc (T.pack "pkh(xpub6DXtddSPcqiwFhHFBzGcff2cj6atTq1TkjcNcXqMYYeSjDjHDAyZYWSWzHyCmm5wL73gtEtgSiuvucthV2LuUVZzot2dWPoJZDBdtDMJ4DJ/<0;1>/*)"))
  case descriptor.chains of
    first : _ -> pure first
    [] -> die "no chain"

-- | The keys of a chain, as a window asks for them.
chainSource :: Chain -> KeySource
chainSource chain from count = [(fromIntegral i, key) | (i, key) <- addressKeys btc chain (fromIntegral from) (fromIntegral (from + count - 1))]

-- | A chain of the test names of a prefix ("Haskoin.Indexer.Wallet.MadeChain"),
-- with a label.
namedChain :: AddressKinds -> ByteString -> String -> ChainSetting
namedChain kinds label prefix =
  ChainSetting
    { label,
      source = \from count -> [(i, keyOfName kinds (prefix <> show i)) | i <- [from .. from + count - 1]],
      scripts = \i -> Just (scriptOf (prefix <> show i))
    }

deriveCost :: Int -> IO ()
deriveCost cores = do
  chain <- accountChain
  (keys, time) <- timed (deriveKeys cores (chainSource chain) 0 100000)
  line "cores" cores
  line "keys" (BS.length keys `div` 12)
  seconds "seconds" time
  printf' "microseconds of the cores a key" (time * fromIntegral cores / 100000 * 1e6)
  where
    printf' name value = putStrLn (name <> ": " <> show (fromIntegral (round (value * 10) :: Int) / 10 :: Double))

lookupCost :: Int -> IO ()
lookupCost chains = do
  window <- evaluate (windowOf chains)
  -- The scripts of the indexes of chain 0, where the outputs say
  scripts <- evaluate (BS.concat [syntheticScript 0 i | i <- [0 .. 100000]])
  let count = 10000000
      -- Watched keys: indexes of chain 0; not watched: keys of chain 999
      outputsOf chain = VS.generate count (\i -> BlockOutput {value = 0, key = Just (syntheticKey chain (i `mod` 100001)), tokens = False, scriptAt = 25 * (i `mod` 100001), scriptSize = 25})
  forM_ [("hit", 0), ("miss", 999)] $ \(name, chain) -> do
    outputs <- evaluate (outputsOf chain)
    let bytes = VS.unsafeCast outputs :: VS.Vector Word8
        countWatched = go 0 0
          where
            go :: Int -> Int -> Int
            go !i !found
              | i >= count = found
              | otherwise = go (i + 1) (if watchedOutput window scripts bytes i then found + 1 else found)
    start <- getAllocationCounter
    (found, time) <- timed (evaluate countWatched)
    end <- getAllocationCounter
    line (name <> " watched") found
    putStrLn (name <> " nanoseconds a lookup: " <> show (fromIntegral (round (time / fromIntegral count * 1e10) :: Int) / 10 :: Double))
    line (name <> " bytes allocated a lookup") ((start - end) `div` fromIntegral count)

matchCost :: Int -> IO ()
matchCost count = do
  chain <- accountChain
  let kinds = addressKinds btc
  keys <- deriveKeys 4 (chainSource chain) 0 100001
  window <- evaluate (newWindow windowSettings [ChainStart {source = chainSource chain, scripts = chainScript chain . fromIntegral, used = 0, keys}])
  -- The scripts of indexes spread over the window, derived before the
  -- time starts, one after the other in one array, and outputs that pay
  -- them
  let indexes = [(97 * n) `mod` 100001 | n <- [0 .. count - 1]]
  paid <- evaluate (map (maybe (error "no script") id . chainScript chain . fromIntegral) indexes)
  let scripts = BS.concat paid
      outputs = VS.fromList [BlockOutput {value = 0, key = Just (scriptKey script), tokens = False, scriptAt = at, scriptSize = BS.length script} | (at, script) <- zip (scanl (+) 0 (map BS.length paid)) paid]
      bytes = VS.unsafeCast outputs :: VS.Vector Word8
  _ <- evaluate (BS.length scripts + VS.length bytes)
  (fromBlock, blockTime) <- timed (evaluate (length (filter (watchedOutput window scripts bytes) [0 .. count - 1])))
  (fromScripts, scriptTime) <- timed (evaluate (length (filter (isWatchedScript kinds window) paid)))
  line "matches" count
  line "outputs of a block that pay the wallet" fromBlock
  line "scripts that pay the wallet" fromScripts
  printf' "microseconds a match of an output of a block" (blockTime / fromIntegral count * 1e6)
  printf' "microseconds a match of a script" (scriptTime / fromIntegral count * 1e6)
  where
    printf' name value = putStrLn (name <> ": " <> show (fromIntegral (round (value * 10) :: Int) / 10 :: Double))

blockCost :: Bool -> Int -> FilePath -> IO ()
blockCost spread watched folder = do
  let kinds = addressKinds btc
      settings = walletSettings kinds
      chains = [namedChain kinds "receiving" "w", namedChain kinds "change" "v"]
      -- 6,000 coins to spend, outside the block
      funding = [(OutPoint {hash = txHash (coinbaseOf n 7 "x" 5000000000), index = 0}, TxOut {value = 5000000000, script = scriptOf ("x" <> show n)}) | n <- [0 .. 5999]]
      txs = coinbaseOf 0 0 "x" 5000000000 : [spending [fst (funding !! (2 * t)), fst (funding !! (2 * t + 1))] [(payee t 0, 4000000000), (payee t 1, 5999990000)] | t <- [0 .. 2999]]
      payee t o
        | 2 * t + o >= watched = "x" <> show (2 * t + o)
        | spread = "w" <> show (2 * t + o)
        | otherwise = "w0"
  wallet <- openWallet settings defaultWidth folder chains quietHooks >>= either die pure
  -- The block is checked whole before the connection is timed: its
  -- fields are strict
  checked <- evaluate (madeBlock kinds (Map.fromList funding) genesisPrev 0 txs).checked
  allocBefore <- getAllocationCounter
  (connected, connectTime) <- timed (connectBlock quietHooks (\_ -> pure (Left "no read again")) wallet checked >>= either die pure)
  allocAfter <- getAllocationCounter
  line "transactions" (length txs)
  line "block bytes" (BS.length checked.bytes)
  line "watched outputs" watched
  putStrLn ("milliseconds to connect: " <> show (fromIntegral (round (connectTime * 1e4) :: Int) / 10 :: Double))
  line "bytes allocated by the connection" (allocBefore - allocAfter)
  line "records" (sum [length block.records | block <- walletTip connected])
  line "bytes of the key sets of the block" (sum [BS.length block.outputKeys + BS.length block.spentKeys | block <- walletTip connected])
  peak <- statusBytes "VmHWM"
  line "largest resident bytes" peak

foldCost :: Int -> Int -> FilePath -> IO ()
foldCost records changed folder = do
  let kinds = addressKinds btc
      settings = (walletSettings kinds) {keep = 0, foldSize = 144, journalKeep = Newest 288}
      chains = [namedChain kinds "receiving" "w"]
      -- The first fold: one block of so many transactions to 1,000
      -- addresses, spending coins outside the chain
      funding = [(OutPoint {hash = txHash (coinbaseOf n 7 "x" 5000000000), index = 0}, TxOut {value = 5000000000, script = scriptOf "x"}) | n <- [0 .. records - 1]]
      big = coinbaseOf 0 0 "x" 5000000000 : [spending [fst (funding !! t)] [("w" <> show (t `mod` 1000), 4999990000)] | t <- [0 .. records - 1]]
      firstFold = big : [[coinbaseOf h 0 "x" 5000000000] | h <- [1 .. 143]]
      secondFold = [[coinbaseOf h 0 (if h - 144 < changed then "w" <> show (h - 144) else "x") 5000000000] | h <- [144 .. 287]]
      made = madeChain kinds (Map.fromList funding) genesisPrev 0 0 (firstFold <> secondFold)
  wallet <- openWallet settings defaultWidth folder chains quietHooks >>= either die pure
  connect <- foldM (\w one -> connectBlock quietHooks (\_ -> pure (Left "no read again")) w one.checked >>= either die pure) wallet (take 144 made)
  (first, _) <- foldTip quietHooks (newestHeight connect) connect >>= either die pure
  ready <- foldM (\w one -> connectBlock quietHooks (\_ -> pure (Left "no read again")) w one.checked >>= either die pure) first (drop 144 made)
  written <- writtenBytes
  ((second, _), time) <- timed (foldTip quietHooks (newestHeight ready) ready >>= either die pure)
  written' <- writtenBytes
  line "records before the fold" records
  line "changed blocks" changed
  line "folded height" (storeHeight (walletStore second))
  putStrLn ("milliseconds of the fold: " <> show (fromIntegral (round (time * 1e4) :: Int) / 10 :: Double))
  line "bytes written by the fold" (written' - written)
  line "wallet ids" (tableCount (storeWalletIds (walletStore second)))
  when (storeFolder (walletStore second) /= folder) (die "another folder")
  where
    writtenBytes = do
      content <- readFile "/proc/self/io"
      case [value | ["wchar:", value] <- map words (lines content)] of
        value : _ | Just bytes <- readMaybe value -> pure (bytes :: Int)
        _ -> die "/proc/self/io has no wchar"

-- | The mode @tip@: see the head of the module.
tipCost :: Network -> Int -> Int -> Int -> Int -> FilePath -> IO ()
tipCost network bytes outputs signature blocks folder = do
  let kinds = addressKinds network
      settings = walletSettings kinds
      chains = [namedChain kinds "receiving" "w", namedChain kinds "change" "v"]
      -- A transaction: its version and lock time, its input (outpoint,
      -- script and sequence), the counts, and its outputs of 34 bytes
      size = 8 + 40 + signature + 1 + 34 * outputs + 4
      count = max 1 ((bytes - 200) `div` size)
      coin t = OutPoint {hash = txHash (coinbaseOf t 7 "x" 5000000000), index = 0}
      spendable = Map.fromList [(coin t, TxOut {value = 5000000000, script = scriptOf ("x" <> show t)}) | t <- [0 .. count - 1]]
      body =
        [ Tx
            { version = 2,
              inputs = [TxIn {outpoint = coin t, script = BS.replicate signature 0x51, sequence = maxBound}],
              outputs = [TxOut {value = 1000, script = scriptOf ("p" <> show t <> "." <> show o)} | o <- [0 .. outputs - 1]],
              witness = [],
              locktime = 0
            }
        | t <- [0 .. count - 1]
        ]
      noReread _ = pure (Left "no read again")
      connect (prev, wallet, time) height = do
        made <- evaluate (madeBlock kinds spendable prev (fromIntegral height) (coinbaseOf height 0 "x" 5000000000 : body))
        checked <- evaluate made.checked
        when (height == 0) $ do
          line "block bytes" (BS.length checked.bytes)
          line "outputs of a block" (VS.length checked.outputs)
          line "spent outputs of a block" (VS.length checked.inputs)
        (connected, spent) <- timed (connectBlock quietHooks noReread wallet checked >>= either die pure)
        pure (made.hash, connected, time + spent)
  _ <- evaluate (Map.size spendable + sum [length tx.outputs | tx <- body])
  made <- liveBytes
  line "live heap bytes with the transactions made" made
  wallet <- openWallet settings defaultWidth folder chains quietHooks >>= either die pure
  (_, full, connectTime) <- foldM connect (genesisPrev, wallet, 0) [0 .. blocks - 1]
  let tip = walletTip full
  line "blocks in the tip layer" (length tip)
  line "bytes of the key sets of the tip layer" (sum [BS.length block.outputKeys + BS.length block.spentKeys | block <- tip])
  live <- liveBytes
  line "live heap bytes" live
  forM_ [("resident anonymous bytes", "RssAnon"), ("resident file bytes", "RssFile"), ("largest resident bytes", "VmHWM")] $ \(name, field) ->
    statusBytes field >>= line name
  tenths "milliseconds to connect a block" (connectTime / fromIntegral blocks * 1e3)
  (grown, growTime) <- timed (useKeys quietHooks noReread full [keyOfName kinds "w999"] >>= either die pure)
  line "keys that entered the window" (chainEnd (walletWindow grown) 0 - chainEnd (walletWindow full) 0)
  tenths "milliseconds of the growth" (growTime * 1e3)
  closeWallet grown
  where
    tenths name value = putStrLn (name <> ": " <> show (fromIntegral (round (value * 10) :: Int) / 10 :: Double))
