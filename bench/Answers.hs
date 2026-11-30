{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The cost of the answers of the settled files, on a complete index
-- and the node's files: each question of the wallet, the load of a
-- wallet, the busiest addresses, and the reads at a place of a large
-- file against the same file mapped in memory.
--
-- > answers BLOCKS INDEX [--cold] [--reads N] MODE ...
--
-- BLOCKS is the blocks folder of a mainnet node, and INDEX the folder of
-- the index. With @--cold@, the pages of every file of the index and of
-- the node that the system holds in memory are dropped before each
-- measure (@posix_fadvise@, which changes no file). @--reads N@ is the
-- count of reads at once of the index, 32 when it is not given.
--
-- The modes:
--
-- * @questions SEED@: the best block, the latest blocks, 100 blocks at
--   random heights, the transactions of the 6 latest blocks, and 100
--   random transactions by id, raw and full, one at a time and all at
--   once.
-- * @wallet COUNT USED SEED@: a wallet of COUNT addresses, of which USED
--   at most were paid in random blocks, 20 times at most, and the others
--   never: the balances by 100,
--   the newest 100 transactions of each used address, the transactions
--   of the ids that they list, and the unspent outputs by 100 addresses.
-- * @address KEY@: the questions about the address of an address key, in
--   hex: its balance, its newest transactions, a page deep in its
--   history, its newest unspent outputs, the largest pages of
--   haskoin-store, 200,000 items, and all its unspent outputs.
-- * @reads pread|mmap COUNT THREADS SEED@: COUNT reads of 4,096 bytes at
--   random places of the address file, by THREADS threads, with @pread@
--   or from the file mapped in memory. The index is not opened.
-- * @show-raw TXID...@: the raw transactions of ids, in hex.
-- * @show-address ADDRESS...@: what the answers say of each address:
--   its balance, its history, its unspent outputs and its transactions.
--   @show-balance ADDRESS...@: the balances alone.
-- * @show-txs TXID...@, @show-random COUNT SEED@, @show-blocks
--   HEIGHT...@: the answers, in the JSON of haskoin-store, one on each
--   line, for a check by code that is not the indexer's: the
--   transactions of the ids, or of random ids, then a line
--   @-- spenders@ and the transactions that spend their outputs; the
--   blocks at the heights without their transactions, then for each a
--   line @-- block HEIGHT@, every transaction of the block, and its
--   spenders after their line.
module Main (main) where

import Control.Concurrent.Async (forConcurrently, forConcurrently_)
import Control.DeepSeq (force)
import Control.Exception (bracket, evaluate)
import Control.Monad (forM, forM_, when)
import Data.Bits (shiftR, xor, (.&.))
import Data.ByteString qualified as BS
import Data.Containers.ListUtils (nubOrd)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.List (sort)
import Data.Serialize (decode, encode)
import Data.Word (Word64)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Ptr (Ptr, castPtr, intPtrToPtr, nullPtr, plusPtr)
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Stats (GCDetails (..), RTSStats (..), getRTSStats)
import System.Mem (performMajorGC)
import Data.Aeson qualified as A
import Haskoin.Address (Address (..), addrToText, scriptToAddressBS, textToAddr)
import Haskoin.Util (encodeHex)
import Control.Monad.Trans.Class (lift)
import Haskoin.Block.Common (BlockHeight, headerHash)
import Haskoin.Indexer.Answers
import Haskoin.Indexer.Files.Address.Lookup (newest, historyNumbers)
import Haskoin.Indexer.Files.Blocks (blockAt)
import Haskoin.Indexer.Files.Manifest (Manifest (..))
import Haskoin.Indexer.Node.BlockFiles (File (..))
import Haskoin.Indexer.Node.BlocksFolder (openBlocksFolder)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), addressKey)
import Haskoin.Indexer.Settled.Addresses (findRecord)
import Haskoin.Indexer.Settled.Blocks (wholeBlock)
import Haskoin.Indexer.Settled.Index
import Haskoin.Indexer.Settled.Txs (SettledTx (..), readTx)
import Haskoin.Network.Constants (btc)
import Haskoin.Store.Data (Balance (..), BlockData (..), BlockRef (..), Spender (..), StoreOutput (..), Transaction (..), TxRef (..))
import Haskoin.Util.Marshal (marshalJSON)
import Data.ByteString.Lazy.Char8 qualified as BL
import Data.Text qualified as T
import Haskoin.Transaction.Common (Tx (..), TxHash, TxOut (..), hexToTxHash)
import Measure (line, statusBytes, timed)
import Data.ByteString.Short (toShort)
import Numeric (readHex)
import System.Directory (listDirectory)
import System.Environment (getArgs)
import System.Exit (die)
import System.FilePath ((</>))
import System.Posix.Fcntl (Advice (AdviceDontNeed), fileAdvise)
import System.Posix.Files (fileSize, getFdStatus)
import System.Posix.IO (OpenMode (ReadOnly), closeFd, defaultFileFlags, openFd)
import System.Posix.Types (COff (..), Fd (..))
import Text.Printf (printf)

main :: IO ()
main = do
  arguments <- getArgs
  case options arguments of
    Just (blocks, folder, run) -> case run.mode of
      ["reads", way, count, threads, seed] -> do
        when run.cold (dropPages blocks folder)
        placeReads folder way (read count) (read threads) (read seed)
      _ -> do
        node <- openBlocksFolder btc blocks
        let settings = Settings {folder, readsAtOnce = run.atOnce}
        when run.cold (dropPages blocks folder)
        start <- getMonotonicTimeNSec
        opened <- withIndex settings node $ \index -> do
          end <- getMonotonicTimeNSec
          printf "time to open the index: %.0f ms\n" (fromIntegral (end - start) / 1e6 :: Double)
          performMajorGC
          live <- (.gc.gcdetails_live_bytes) <$> getRTSStats
          peak <- (.max_live_bytes) <$> getRTSStats
          rss <- statusBytes "VmRSS"
          line "memory of the open index: live data (bytes)" live
          line "memory of the open index: largest live data while it opened (bytes)" peak
          line "memory of the open index: resident (bytes)" rss
          let cold = when run.cold (dropPages blocks folder)
          case run.mode of
            ["questions", seed] -> questions cold index (read seed)
            ["wallet", count, used, seed] -> wallet cold index (read count) (read used) (read seed)
            ["address", key] -> address cold index key
            "show-txs" : ids -> showTxs index =<< maybe (die "an id is 64 hex digits") pure (mapM (hexToTxHash . T.pack) ids)
            ["show-random", count, seed] -> showTxs index =<< randomTxids index (randoms (read seed)) (read count)
            "show-blocks" : heights -> showBlocks index (map read heights)
            "show-raw" : ids -> showRaw index =<< maybe (die "an id is 64 hex digits") pure (mapM (hexToTxHash . T.pack) ids)
            "show-address" : names -> mapM_ (showAddress index) =<< addressesOf names
            "show-balance" : names -> mapM_ (\balance -> BL.putStr (marshalJSON btc balance) >> putStrLn "") =<< orDie . balances index =<< addressesOf names
            _ -> die usage
          line "largest resident memory (bytes)" =<< statusBytes "VmHWM"
        either (die . describeOpenFailure) pure opened
    Nothing -> die usage
  where
    addressesOf names = maybe (die "an address of mainnet") pure (mapM (textToAddr btc . T.pack) names)
    usage = "answers BLOCKS INDEX [--cold] [--reads N] (questions SEED | wallet COUNT USED SEED | address KEY | reads pread|mmap COUNT THREADS SEED)"

-- | What the command line asks.
data Run = Run {cold :: Bool, atOnce :: Int, mode :: [String]}

-- | The folders and the run of a command line.
options :: [String] -> Maybe (FilePath, FilePath, Run)
options (blocks : folder : rest) = (blocks,folder,) <$> go Run {cold = False, atOnce = 32, mode = []} rest
  where
    go run = \case
      "--cold" : more -> go run {cold = True} more
      "--reads" : n : more -> go run {atOnce = read n} more
      mode -> Just run {mode}
options _ = Nothing

-- | Drops the pages of the files of the index and of the node that the
-- system holds in memory. Each file is opened to read, and nothing is
-- written.
dropPages :: FilePath -> FilePath -> IO ()
dropPages blocks folder = do
  node <- filter (\name -> take 3 name `elem` ["blk", "rev"]) <$> listDirectory blocks
  index <- listDirectory folder
  forM_ (map (blocks </>) node <> map (folder </>) index) $ \path ->
    bracket (openFd path ReadOnly defaultFileFlags) closeFd (\fd -> fileAdvise fd 0 0 AdviceDontNeed)

-- | Prints the time of an action in milliseconds, and gives its result.
measured :: IO () -> String -> IO a -> IO a
measured cold name action = do
  cold
  (result, time) <- timed action
  largest <- statusBytes "VmHWM"
  printf "%s: %.1f ms (largest resident memory so far: %d MB)\n" name (time * 1000) (largest `div` 1000000)
  pure result

-- | The result of a lookup, or the end of the program with its failure.
orDie :: IO (Either Failure a) -> IO a
orDie action = action >>= either (die . describeFailure) pure

-- | Numbers that look random, the same for a seed: SplitMix64.
randoms :: Word64 -> [Word64]
randoms = drop 1 . map mix . iterate (+ 0x9e3779b97f4a7c15)
  where
    mix z0 =
      let z1 = (z0 `xor` (z0 `shiftR` 30)) * 0xbf58476d1ce4e5b9
          z2 = (z1 `xor` (z1 `shiftR` 27)) * 0x94d049bb133111eb
       in z2 `xor` (z2 `shiftR` 31)

-- | The questions of a sync, each measured.
questions :: IO () -> Index -> Word64 -> IO ()
questions cold index seed = do
  let top = index.manifest.height
      heights = [fromIntegral (r `mod` fromIntegral top) | r <- take 100 (randoms seed)]
  _ <- measured cold "best block" (orDie (bestBlock index CoinbaseOnly))
  _ <- measured cold "latest 100 blocks" (orDie (latestBlocks index CoinbaseOnly))
  _ <- measured cold "100 blocks at random heights" (orDie (blocksAtHeights index CoinbaseOnly heights))
  _ <- measured cold "a block at a random height, with every id" (orDie (blocksAtHeights index EveryTx (take 1 heights)))
  latest <- orDie (latestBlocks index CoinbaseOnly)
  forM_ (take 6 latest) $ \block ->
    measured cold (printf "transactions of block %d" (block.height :: BlockHeight)) (orDie (blockTransactions index (blockHashOf block.header)))
  ids <- randomTxids index (randoms (seed + 1)) 100
  timesOf cold "raw transaction, one at a time" ids (\txid -> orDie (rawTransactions index [txid]))
  _ <- measured cold "100 raw transactions at once" (orDie (rawTransactions index ids))
  timesOf cold "full transaction, one at a time" ids (\txid -> orDie (transactions index [txid]))
  _ <- measured cold "100 full transactions at once" (orDie (transactions index ids))
  pure ()
  where
    blockHashOf = headerHash

-- | The median, the 99th centile and the largest of the times of an
-- action on each item, one at a time.
timesOf :: IO () -> String -> [a] -> (a -> IO b) -> IO ()
timesOf cold name items action = do
  times <- forM items $ \item -> cold >> snd <$> timed (action item)
  let sorted = sort times
      at rank = 1000 * sorted !! min (length sorted - 1) rank
  printf "%s: median %.2f ms, 99th centile %.2f ms, largest %.2f ms\n" name (at (length sorted `div` 2)) (at (length sorted * 99 `div` 100)) (at (length sorted - 1))

-- | The ids of random settled transactions.
randomTxids :: Index -> [Word64] -> Int -> IO [TxHash]
randomTxids index numbers count =
  orDie . runLookup $ forM (take count numbers) $ \number ->
    (.txid) <$> readTx index TxsFile (fromIntegral (number `mod` fromIntegral index.manifest.txCount))

-- | The load of a wallet that syncs: see the head of the module.
wallet :: IO () -> Index -> Int -> Int -> Word64 -> IO ()
wallet cold index count used seed = do
  paid <- paidAddresses index (randoms seed) used
  line "largest resident memory after the choice of the addresses (bytes)" =<< statusBytes "VmHWM"
  let unused = [WitnessPubKeyAddress (either error id (decode (BS.pack (take 20 (bytesOf r))))) | r <- take (count - length paid) (randoms (seed + 1))]
      addresses = interleave paid unused
  printf "wallet: %d addresses, %d of them paid\n" (length addresses) (length paid)
  _ <- measured cold "balances, by 100 addresses" (forM (chunks 100 addresses) (orDie . balances index))
  refs <- measured cold "newest 100 transactions of each paid address, 100 addresses at once" $
    concat <$> forM (chunks 100 paid) (\group -> concat <$> forConcurrently group (\one -> orDie (addressTxs index one Limits {limit = 100, offset = 0, start = Nothing})))
  let txids = take 1000 (nubOrd (map (.txid) refs))
  printf "transactions listed: %d, of which %d asked whole\n" (length refs) (length txids)
  _ <- measured cold "those transactions whole, by 100" (forM (chunks 100 txids) (orDie . transactions index))
  outputs <- measured cold "unspent outputs, by 100 addresses" (concat <$> forM (chunks 100 addresses) (\group -> orDie (unspents index group Limits {limit = 0, offset = 0, start = Nothing})))
  line "unspent outputs" (length outputs)
  where
    bytesOf r = [fromIntegral (r `shiftR` (8 * (i `mod` 8)) .&. 0xff) `xor` fromIntegral i | i <- [0 .. 31 :: Int]]
    interleave (a : as) bs = a : take 9 bs <> interleave as (drop 9 bs)
    interleave [] bs = bs

-- | Lists of so many items, the last one shorter.
chunks :: Int -> [a] -> [[a]]
chunks size = \case
  [] -> []
  items -> take size items : chunks size (drop size items)

-- | Addresses that outputs of random blocks pay, with 20 transactions at
-- most, as the addresses of a wallet have: an output picked at random
-- pays a busy address more often than not, and such an address is
-- measured by itself ('address').
paidAddresses :: Index -> [Word64] -> Int -> IO [Address]
paidAddresses index numbers count = do
  candidates <-
    fmap (nubOrd . concat) . orDie . runLookup $
      forM (take count numbers) $ \number -> do
        let height = fromIntegral (number `mod` fromIntegral index.manifest.height)
        case blockAt index.blocks height of
          Nothing -> pure []
          Just entry -> do
            txs <- wholeBlock index height entry
            -- Forced here, or each block stays in memory until the end
            lift (evaluate (force (take 10 [found | tx <- drop 1 txs, output <- take 1 tx.tx.outputs, Right found <- [scriptToAddressBS btc output.script]])))
  found <- orDie (balances index candidates)
  pure (take count [one | (one, balance) <- zip candidates found, balance.txs <= 20])

-- | Prints a transaction of the answers in JSON, on a line.
printTx :: Transaction -> IO ()
printTx tx = BL.putStr (marshalJSON btc tx) >> putStrLn ""

-- | Prints the transactions of ids, then those that spend their outputs.
showTxs :: Index -> [TxHash] -> IO ()
showTxs index ids = do
  txs <- orDie (transactions index ids)
  mapM_ printTx txs
  printSpenders index txs

-- | Prints the transactions that spend the outputs of transactions, each
-- once.
printSpenders :: Index -> [Transaction] -> IO ()
printSpenders index txs = do
  putStrLn "-- spenders"
  mapM_ printTx =<< orDie (transactions index (nubOrd [spender.txid | tx <- txs, output <- tx.outputs, Just spender <- [output.spender]]))

-- | Prints the blocks at heights without their transactions, then every
-- transaction of each block and the transactions that spend their
-- outputs.
showBlocks :: Index -> [BlockHeight] -> IO ()
showBlocks index heights = do
  blocks <- orDie (blocksAtHeights index CoinbaseOnly heights)
  forM_ blocks $ \block -> BL.putStr (marshalJSON btc block) >> putStrLn ""
  forM_ blocks $ \block -> do
    printf "-- block %d\n" block.height
    txs <- maybe (die "a block has no transactions") pure =<< orDie (blockTransactions index (headerHash block.header))
    mapM_ printTx txs
    printSpenders index txs

-- | Prints the raw transactions of ids in hex, one on each line.
showRaw :: Index -> [TxHash] -> IO ()
showRaw index ids = mapM_ (putStrLn . T.unpack . encodeHex . encode) =<< orDie (rawTransactions index ids)

-- | Prints what the answers say of an address: a line @-- address@ with
-- its name, its balance, its whole history after a line @-- txs@, its
-- unspent outputs after @-- unspent@, and the transactions of its
-- history after @-- full@.
showAddress :: Index -> Address -> IO ()
showAddress index one = do
  printf "-- address %s\n" (maybe "" T.unpack (addrToText btc one))
  mapM_ (\balance -> BL.putStr (marshalJSON btc balance) >> putStrLn "") =<< orDie (balances index [one])
  putStrLn "-- txs"
  refs <- orDie (addressTxs index one Limits {limit = 0, offset = 0, start = Nothing})
  mapM_ (\ref -> BL.putStr (A.encode ref) >> putStrLn "") refs
  putStrLn "-- unspent"
  mapM_ (\unspent -> BL.putStr (marshalJSON btc unspent) >> putStrLn "") =<< orDie (unspents index [one] Limits {limit = 0, offset = 0, start = Nothing})
  putStrLn "-- full"
  mapM_ printTx =<< orDie (transactions index (map (.txid) refs))

-- | The questions about the address of a key.
address :: IO () -> Index -> String -> IO ()
address cold index hex = do
  key <- maybe (die "a key is 24 hex digits") pure (keyFromHex hex)
  one <- orDie (runLookup (addressOf index key))
  printf "address: %s\n" (show one)
  [found] <- measured cold "balance" (orDie (balances index [one]))
  printf "transactions %d, unspent outputs %d\n" found.txs found.utxo
  let page limit offset start = Limits {limit, offset, start}
  newestTxs <- measured cold "newest 100 transactions" (orDie (addressTxs index one (page 100 0 Nothing)))
  _ <- measured cold "100 transactions after 50,000" (orDie (addressTxs index one (page 100 50000 Nothing)))
  let middle = case reverse newestTxs of
        oldest : _ -> oldest.block
        [] -> error "no transaction"
  _ <- measured cold "100 transactions from a block of the history" (orDie (addressTxs index one (page 100 0 (Just (AtBlock (heightOf middle `div` 2))))))
  _ <- measured cold "newest 100 unspent outputs" (orDie (unspents index [one] (page 100 0 Nothing)))
  _ <- measured cold "newest 10,000 unspent outputs" (orDie (unspents index [one] (page 10000 0 Nothing)))
  -- The largest pages that haskoin-store gives: 200,000 items
  refs <- measured cold "newest 200,000 transactions" (orDie (addressTxs index one (page 200000 0 Nothing)))
  line "transactions given" (length refs)
  _ <- measured cold "newest 200,000 unspent outputs" (orDie (unspents index [one] (page 200000 0 Nothing)))
  outputs <- measured cold "all unspent outputs" (orDie (unspents index [one] (page 0 0 Nothing)))
  line "unspent outputs given" (length outputs)
  where
    heightOf block = block.height

-- | An address key from its 24 hex digits.
keyFromHex :: String -> Maybe AddressKey
keyFromHex hex
  | length hex == 24 = AddressKey . toShort . BS.pack <$> mapM byte (pairs hex)
  | otherwise = Nothing
  where
    pairs (a : b : rest) = [a, b] : pairs rest
    pairs _ = []
    byte digits = case readHex digits of
      [(value, "")] -> Just value
      _ -> Nothing

-- | The address of a key, from an output that its record names.
addressOf :: Index -> AddressKey -> Lookup Address
addressOf index key = do
  found <- maybe (defect AddressFile "the file has no such key") pure =<< findRecord index key
  -- The newest transactions of the history: the newest ones can spend
  -- from the address and not pay it
  numbers <- orDefect AddressFile =<< lift (historyNumbers index.addresses.file found (newest 100))
  txs <- mapM (readTx index AddressFile) numbers
  case [one | tx <- txs, output <- tx.tx.outputs, addressKey btc output.script == Just key, Right one <- [scriptToAddressBS btc output.script]] of
    one : _ -> pure one
    [] -> defect AddressFile "no output of the newest 100 transactions pays the key"

-- | Reads of 4,096 bytes at random places of the address file, with
-- @pread@ or from the file mapped in memory: their time, and the
-- median, the 99th centile and the largest time of one read.
placeReads :: FilePath -> String -> Int -> Int -> Word64 -> IO ()
placeReads folder way count threads seed =
  bracket (openFd (folder </> "addresses") ReadOnly defaultFileFlags) closeFd $ \fd -> do
    size <- fromIntegral . fileSize <$> getFdStatus fd
    let places = [fromIntegral (r `mod` fromIntegral (size `div` 4096 - 1)) * 4096 | r <- take count (randoms seed)]
        shares = [[place | (i, place) <- zip [0 :: Int ..] places, i `mod` threads == thread] | thread <- [0 .. threads - 1]]
    readAt <- case way of
      "pread" -> do
        let file = positionedFile (folder </> "addresses") size fd
        pure (\place -> file.range place 4096)
      "mmap" -> do
        base <- mapFile fd size
        pure (\place -> BS.packCStringLen (castPtr (base `plusPtr` place), 4096))
      _ -> die "a way is pread or mmap"
    times <- newIORef []
    (_, total) <- timed . forConcurrently_ shares $ \share ->
      forM_ share $ \place -> do
        start <- getMonotonicTimeNSec
        bytes <- readAt place
        end <- BS.length bytes `seq` getMonotonicTimeNSec
        atomicModifyIORef' times (\earlier -> (fromIntegral (end - start) / 1e6 : earlier, ()))
    sorted <- sort <$> readIORef times
    let at rank = sorted !! min (length sorted - 1) rank :: Double
    printf "%s, %d reads by %d threads: %.2f s, %.0f reads a second; one read: median %.3f ms, 99th centile %.3f ms, largest %.3f ms\n" way count threads total (fromIntegral count / total) (at (count `div` 2)) (at (count * 99 `div` 100)) (at (count - 1))

-- | The call of the C library that maps a file in memory.
foreign import ccall unsafe "mmap"
  c_mmap :: Ptr () -> CSize -> CInt -> CInt -> CInt -> COff -> IO (Ptr ())

-- | The whole of a file, mapped to be read, and never unmapped: the
-- program ends after its measure.
mapFile :: Fd -> Int -> IO (Ptr a)
mapFile (Fd descriptor) size = do
  -- PROT_READ is 1, MAP_SHARED is 1
  base <- c_mmap nullPtr (fromIntegral size) 1 1 descriptor 0
  when (base == intPtrToPtr (-1)) (die "mmap failed")
  pure (base `plusPtr` 0)
