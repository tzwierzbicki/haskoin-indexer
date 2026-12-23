{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The cost of the answers of the settled files, on a complete index
-- and the node's files, alone or with the tip layer joined: each question
-- of the wallet, the load of a wallet, the busiest addresses, and the
-- reads at a place of a large file against the same file mapped in
-- memory.
--
-- > answers BLOCKS INDEX [--network NAME] [--cold] [--reads N] [--follow [--best HASH] [--join]] MODE ...
--
-- BLOCKS is the blocks folder of a node, and INDEX the folder of the index.
-- The node is one of mainnet, or of the network that @--network@ names by
-- the names of haskoin-store, such as @btctest4@: the modes @show-*@ print
-- its addresses. With @--cold@, the pages of every file of the index and of
-- the node that the system holds in memory are dropped before each measure
-- (@posix_fadvise@, which changes no file). @--reads N@ is the count of
-- reads at once of the index, 32 when it is not given. With @--follow@, the
-- follower of the chain ("Haskoin.Indexer.Follow") opens the index and
-- makes the tip layer of the blocks of the node's files above it, and the
-- questions take its layers. @--best HASH@ names its best block, which is
-- the one with the most work without it. With @--join@, the follower also
-- joins the base and recent files of the index into a new base
-- ('joinBeside'), and the mode runs once before the join, again and again
-- while the join runs, and once after it: the cost of the answers while a
-- join reads and writes the drive. A follower can fold and join, and so
-- write the index: give it a copy.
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
--   history, its newest unspent outputs and a page of them from the same
--   depth, the largest pages of
--   haskoin-store, 200,000 items, and all its unspent outputs.
-- * @time ROUNDS QUESTION@: one question asked ROUNDS times, with the
--   median and the largest time, alone in its run, so that @+RTS -s@
--   gives the memory of this question and of the open index: @history
--   KEY LIMIT@, the newest LIMIT transactions of the address of a key;
--   @unspent KEY LIMIT [HEIGHT]@, its newest LIMIT unspent outputs, or
--   its LIMIT newest at or below a height; @block
--   HEIGHT@, the block at a height with every id; @full TXID@, a
--   transaction in full, with the spender of each output.
-- * @gate CLIENTS RUNS COUNT SEED tx|tx100@: COUNT questions, each about
--   other random transactions, one (@tx@) or 100 (@tx100@) in full,
--   asked by CLIENTS clients at once through the gate of the server
--   ("Haskoin.Indexer.Web.Gate"), in which RUNS heavy questions run at
--   once, weighed as the server weighs them (one transaction is light):
--   the answers a second, and the median and the 99th centile of their
--   times. The cost of the bound on the questions that run, on a drive
--   that the reads wait for: with @--cold@, the pages are dropped once,
--   after the transactions are picked, and each question reads places
--   that no question read before it.
-- * @reads pread|mmap COUNT THREADS SEED@: COUNT reads of 4,096 bytes at
--   random places of the address file, by THREADS threads, with @pread@
--   or from the file mapped in memory. The index is not opened.
-- * @show-wallet COUNT USED SEED@: the addresses of the wallet of
--   @wallet@, one on each line, a paid one followed by @paid@.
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

import Control.Concurrent.Async (forConcurrently, forConcurrently_, poll, withAsync)
import Control.DeepSeq (force)
import Control.Exception (bracket, evaluate)
import Control.Monad (forM, forM_, when)
import Control.Monad.Trans.Class (lift)
import Data.Bits (shiftR, xor, (.&.))
import Data.ByteString qualified as BS
import Data.ByteString.Lazy.Char8 qualified as BL
import Data.ByteString.Short (toShort)
import Data.Bytewise (decode)
import Data.Bytewise.Json qualified as Json
import Data.Containers.ListUtils (nubOrd)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.List (sort)
import Data.Text qualified as T
import Data.Vector qualified as V
import Data.Vector.Unboxed qualified as VU
import Data.Vector.Unboxed.Mutable qualified as MV
import Data.Word (Word64)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Ptr (Ptr, castPtr, intPtrToPtr, nullPtr, plusPtr)
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Stats (GCDetails (..), RTSStats (..), getRTSStats)
import Haskoin.Address (Address (..), addrToText, scriptToAddressBS, textToAddr)
import Haskoin.Block.Common (BlockHash, BlockHeight, headerHash, hexToBlockHash)
import Haskoin.Crypto.Hash (Hash160)
import Haskoin.Indexer.Answers
import Haskoin.Indexer.Files.Address.Lookup (historyNumbers, newest)
import Haskoin.Indexer.Files.Blocks (blockAt)
import Haskoin.Indexer.Files.Manifest (Manifest (..))
import Haskoin.Indexer.Follow (FollowSettings (..), Follower, describeFollowFailure, followSettings, joinBeside, withFollower, withLayers)
import Haskoin.Indexer.Layers (Layers (..), confirmed, settledLayers)
import Haskoin.Indexer.Networks (networkNamed)
import Haskoin.Indexer.Node.BlockFiles (File (..))
import Haskoin.Indexer.Node.BlocksFolder (openBlocksFolder)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), addressKey)
import Haskoin.Indexer.Settled.Addresses (Records (..), findRecords)
import Haskoin.Indexer.Settled.Blocks (wholeBlock)
import Haskoin.Indexer.Settled.Confirmed (Confirmed (..))
import Haskoin.Indexer.Settled.Index
import Haskoin.Indexer.Settled.Txs (SettledTx (..), readTx)
import Haskoin.Indexer.Web.Gate (inTurn, newGate, weightOf)
import Haskoin.Indexer.Web.Limits (defaultLimits)
import Haskoin.Indexer.Web.Routes (Question (..))
import Haskoin.Network.Constants (KnownNetwork, SomeNetwork (..), btc, onChain, withNetwork)
import Haskoin.Network.Data (Network)
import Haskoin.Store.Data (Balance (..), BlockData (..), BlockRef (..), Spender (..), StoreOutput (..), Transaction (..), TxRef (..), Unspent (..))
import Haskoin.Transaction.Common (Tx (..), TxHash, TxOut (..), hexToTxHash)
import Haskoin.Util (encodeHex)
import Measure (line, statusBytes, timed)
import Numeric (readHex)
import System.Directory (listDirectory)
import System.Environment (getArgs)
import System.Exit (die)
import System.FilePath ((</>))
import System.Mem (performMajorGC)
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
      -- The network of the options is opened here, once: the index and the questions are typed by it
      _ -> withNetwork run.net (measureOn blocks folder run)
    Nothing -> die usage

-- | How to call the program.
usage :: String
usage = "answers BLOCKS INDEX [--network NAME] [--cold] [--reads N] [--follow [--best HASH] [--join]] (questions SEED | wallet COUNT USED SEED | address KEY | time ROUNDS (history KEY LIMIT | unspent KEY LIMIT [HEIGHT] | block HEIGHT | full TXID) | gate CLIENTS RUNS COUNT SEED tx|tx100 | reads pread|mmap COUNT THREADS SEED)"

-- | Opens the index of a network and runs the measures of the mode, or shows what the mode asks.
measureOn :: forall n. (KnownNetwork n) => FilePath -> FilePath -> Run -> Network n -> IO ()
measureOn blocks folder run net = do
  node <- openBlocksFolder net blocks
  let settings = Settings {folder, readsAtOnce = run.atOnce}
  when run.cold (dropPages blocks folder)
  start <- getMonotonicTimeNSec
  -- With the follower, the layers of its start: a question takes
  -- them as a request of the program would
  let opening action
        | run.follow && run.join = either (die . describeFollowFailure) pure =<< withFollower (followSettings settings) {joinAt = 1} node run.named (\follower -> duringJoin follower action)
        | run.follow = either (die . describeFollowFailure) pure =<< withFollower (followSettings settings) node run.named (\follower -> withLayers follower action)
        | otherwise = either (die . describeOpenFailure) pure =<< withIndex settings node (action . settledLayers)
  opening $ \layers -> do
    end <- getMonotonicTimeNSec
    printf "time to open the index%s: %.0f ms\n" (if run.follow then " and to make the tip layer" else "" :: String) (fromIntegral (end - start) / 1e6 :: Double)
    performMajorGC
    live <- (.gc.gcdetails_live_bytes) <$> getRTSStats
    peak <- (.max_live_bytes) <$> getRTSStats
    rss <- statusBytes "VmRSS"
    line "memory of the open index: live data (bytes)" live
    line "memory of the open index: largest live data while it opened (bytes)" peak
    line "memory of the open index: resident (bytes)" rss
    let cold = when run.cold (dropPages blocks folder)
        addressesOf :: [String] -> IO [Address n]
        addressesOf names = maybe (die ("an address of " <> net.name)) pure (mapM (textToAddr . T.pack) names)
    case run.mode of
      ["questions", seed] -> questions cold layers (read seed)
      ["wallet", count, used, seed] -> wallet cold net layers (read count) (read used) (read seed)
      ["address", key] -> address cold net layers key
      "time" : rounds : question -> timeQuestion cold net layers (read rounds) question
      ["gate", clients, runs, count, seed, kind] -> gateLoad cold layers (read clients) (read runs) (read count) (read seed) kind
      "show-txs" : ids -> showTxs layers =<< maybe (die "an id is 64 hex digits") pure (mapM (hexToTxHash . T.pack) ids)
      ["show-random", count, seed] -> showTxs layers =<< randomTxids layers (randoms (read seed)) (read count)
      "show-blocks" : heights -> showBlocks layers (map read heights)
      "show-raw" : ids -> showRaw layers =<< maybe (die "an id is 64 hex digits") pure (mapM (hexToTxHash . T.pack) ids)
      "show-address" : names -> mapM_ (showAddress layers) =<< addressesOf names
      ["show-wallet", count, used, seed] -> showWallet net layers (read count) (read used) (read seed)
      "show-balance" : names -> mapM_ (\balance -> BL.putStr (Json.encode balance) >> putStrLn "") =<< orDie . balances layers =<< addressesOf names
      _ -> die usage
    line "largest resident memory (bytes)" =<< statusBytes "VmHWM"

-- | Runs the measures of a mode on the layers of a follower before a
-- join, again and again while the join runs, and once after it.
duringJoin :: Follower n -> (Layers n -> IO ()) -> IO ()
duringJoin follower measures = do
  putStrLn "-- before the join"
  withLayers follower measures
  start <- getMonotonicTimeNSec
  let since = (\now -> fromIntegral (now - start) / 1e9 :: Double) <$> getMonotonicTimeNSec
  withAsync (joinBeside follower) $ \joining -> do
    let rounds :: Int -> IO ()
        rounds count = do
          printf "-- during the join: round %d, %.0f s after its start\n" count =<< since
          withLayers follower measures
          poll joining >>= \case
            Nothing -> rounds (count + 1)
            Just joined -> do
              ended <- since
              printf "-- the join ended %.0f s after its start: %s\n" ended (either show (either describeFollowFailure show) joined)
    rounds 1
  putStrLn "-- after the join"
  withLayers follower measures

-- | What the command line asks.
data Run = Run {net :: SomeNetwork, cold :: Bool, atOnce :: Int, follow :: Bool, join :: Bool, named :: Maybe BlockHash, mode :: [String]}

-- | The folders and the run of a command line.
options :: [String] -> Maybe (FilePath, FilePath, Run)
options (blocks : folder : rest) = (blocks,folder,) <$> go Run {net = SomeNetwork btc, cold = False, atOnce = 32, follow = False, join = False, named = Nothing, mode = []} rest
  where
    go run = \case
      "--network" : name : more -> networkNamed name >>= \net -> go run {net} more
      "--cold" : more -> go run {cold = True} more
      "--reads" : n : more -> go run {atOnce = read n} more
      "--follow" : more -> go run {follow = True} more
      "--join" : more -> go run {join = True} more
      "--best" : hash : more -> hexToBlockHash (T.pack hash) >>= \found -> go run {named = Just found} more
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
questions :: (KnownNetwork n) => IO () -> Layers n -> Word64 -> IO ()
questions cold layers seed = do
  let top = (confirmed layers).best
      heights = [fromIntegral (r `mod` fromIntegral top) | r <- take 100 (randoms seed)]
  _ <- measured cold "best block" (orDie (bestBlock layers CoinbaseOnly))
  _ <- measured cold "latest 100 blocks" (orDie (latestBlocks layers CoinbaseOnly))
  _ <- measured cold "100 blocks at random heights" (orDie (blocksAtHeights layers CoinbaseOnly heights))
  _ <- measured cold "a block at a random height, with every id" (orDie (blocksAtHeights layers EveryTx (take 1 heights)))
  latest <- orDie (latestBlocks layers CoinbaseOnly)
  forM_ (take 6 latest) $ \block ->
    measured cold (printf "transactions of block %d" (block.height :: BlockHeight)) (orDie (blockTransactions layers (blockHashOf block.header)))
  ids <- randomTxids layers (randoms (seed + 1)) 100
  timesOf cold "raw transaction, one at a time" ids (\txid -> orDie (rawTransactions layers [txid]))
  _ <- measured cold "100 raw transactions at once" (orDie (rawTransactions layers ids))
  timesOf cold "full transaction, one at a time" ids (\txid -> orDie (transactions layers [txid]))
  _ <- measured cold "100 full transactions at once" (orDie (transactions layers ids))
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
randomTxids :: (KnownNetwork n) => Layers n -> [Word64] -> Int -> IO [TxHash]
randomTxids layers numbers count =
  orDie . runLookup $ forM (take count numbers) $ \number ->
    (.txid) <$> readTx (confirmed layers) TxsFile (fromIntegral (number `mod` fromIntegral (confirmed layers).txCount))

-- | The load of a wallet that syncs: see the head of the module.
wallet :: (KnownNetwork n) => IO () -> Network n -> Layers n -> Int -> Int -> Word64 -> IO ()
wallet cold net layers count used seed = do
  (paid, addresses) <- walletAddresses net layers count used seed
  line "largest resident memory after the choice of the addresses (bytes)" =<< statusBytes "VmHWM"
  printf "wallet: %d addresses, %d of them paid\n" (length addresses) (length paid)
  _ <- measured cold "balances, by 100 addresses" (forM (chunks 100 addresses) (orDie . balances layers))
  refs <-
    measured cold "newest 100 transactions of each paid address, 100 addresses at once" $
      concat <$> forM (chunks 100 paid) (\group -> concat <$> forConcurrently group (\one -> orDie (addressTxs layers one Limits {limit = 100, offset = 0, start = Nothing})))
  let txids = take 1000 (nubOrd (map (.txid) refs))
  printf "transactions listed: %d, of which %d asked whole\n" (length refs) (length txids)
  _ <- measured cold "those transactions whole, by 100" (forM (chunks 100 txids) (orDie . transactions layers))
  outputs <- measured cold "unspent outputs, by 100 addresses" (concat <$> forM (chunks 100 addresses) (\group -> orDie (unspents layers group Limits {limit = 0, offset = 0, start = Nothing})))
  line "unspent outputs" (length outputs)

-- | The addresses of the wallet of a mode @wallet@: those that were paid,
-- and all of them, the paid ones each followed by 9 that never were.
walletAddresses :: (KnownNetwork n) => Network n -> Layers n -> Int -> Int -> Word64 -> IO ([Address n], [Address n])
walletAddresses net layers count used seed = do
  paid <- paidAddresses layers (randoms seed) used
  let unused = [unpaidAddress net (either error id (decode (BS.pack (take 20 (bytesOf r))))) | r <- take (count - length paid) (randoms (seed + 1))]
  pure (paid, interleave paid unused)
  where
    bytesOf r = [fromIntegral (r `shiftR` (8 * (i `mod` 8)) .&. 0xff) `xor` fromIntegral i | i <- [0 .. 31 :: Int]]
    interleave (a : as) bs = a : take 9 bs <> interleave as (drop 9 bs)
    interleave [] bs = bs

-- | An address of a hash that nothing paid, so that the index is asked for
-- a key that it does not hold: of a witness key on a chain of Bitcoin, as
-- before, and of a key on a chain of Bitcoin Cash, which has no witness
-- address.
unpaidAddress :: (KnownNetwork n) => Network n -> Hash160 -> Address n
unpaidAddress net hash = onChain net (WitnessPubKeyAddress hash) (PubKeyAddress hash)

-- | The addresses of the wallet of a mode @wallet@, one on each line, a
-- paid one with @paid@ after it: for a load of the same wallet over
-- HTTP (@bench\/http_load.py@).
showWallet :: (KnownNetwork n) => Network n -> Layers n -> Int -> Int -> Word64 -> IO ()
showWallet net layers count used seed = do
  (paid, addresses) <- walletAddresses net layers count used seed
  forM_ addresses $ \one -> putStrLn (T.unpack (addrToText one) <> (if one `elem` paid then " paid" else ""))

-- | Lists of so many items, the last one shorter.
chunks :: Int -> [a] -> [[a]]
chunks size = \case
  [] -> []
  items -> take size items : chunks size (drop size items)

-- | Addresses that outputs of random blocks pay, with 20 transactions at
-- most, as the addresses of a wallet have: an output picked at random
-- pays a busy address more often than not, and such an address is
-- measured by itself ('address').
paidAddresses :: (KnownNetwork n) => Layers n -> [Word64] -> Int -> IO [Address n]
paidAddresses layers numbers count = do
  candidates <-
    fmap (nubOrd . concat) . orDie . runLookup $
      forM (take count numbers) $ \number -> do
        let index = layers.settled
            height = fromIntegral (number `mod` fromIntegral index.manifest.height)
        case blockAt index.blocks height of
          Nothing -> pure []
          Just entry -> do
            txs <- wholeBlock index height entry
            -- Forced here, or each block stays in memory until the end
            lift (evaluate (force (take 10 [found | tx <- drop 1 txs, output <- take 1 tx.tx.outputs, Right found <- [scriptToAddressBS output.script]])))
  found <- orDie (balances layers candidates)
  pure (take count [one | (one, balance) <- zip candidates found, balance.txs <= 20])

-- | Prints a transaction of the answers in JSON, on a line.
printTx :: (KnownNetwork n) => Transaction n -> IO ()
printTx tx = BL.putStr (Json.encode tx) >> putStrLn ""

-- | Prints the transactions of ids, then those that spend their outputs.
showTxs :: (KnownNetwork n) => Layers n -> [TxHash] -> IO ()
showTxs layers ids = do
  txs <- orDie (transactions layers ids)
  mapM_ (printTx) txs
  printSpenders layers txs

-- | Prints the transactions that spend the outputs of transactions, each
-- once.
printSpenders :: (KnownNetwork n) => Layers n -> [Transaction n] -> IO ()
printSpenders layers txs = do
  putStrLn "-- spenders"
  mapM_ (printTx) =<< orDie (transactions layers (nubOrd [spender.txid | tx <- txs, output <- tx.outputs, Just spender <- [output.spender]]))

-- | Prints the blocks at heights without their transactions, then every
-- transaction of each block and the transactions that spend their
-- outputs.
showBlocks :: (KnownNetwork n) => Layers n -> [BlockHeight] -> IO ()
showBlocks layers heights = do
  blocks <- orDie (blocksAtHeights layers CoinbaseOnly heights)
  forM_ blocks $ \block -> BL.putStr (Json.encode block) >> putStrLn ""
  forM_ blocks $ \block -> do
    printf "-- block %d\n" block.height
    txs <- maybe (die "a block has no transactions") pure =<< orDie (blockTransactions layers (headerHash block.header))
    mapM_ (printTx) txs
    printSpenders layers txs

-- | Prints the raw transactions of ids in hex, one on each line.
showRaw :: Layers n -> [TxHash] -> IO ()
showRaw layers ids = mapM_ (putStrLn . T.unpack . encodeHex) =<< orDie (rawTransactions layers ids)

-- | Prints what the answers say of an address: a line @-- address@ with
-- its name, its balance, its whole history after a line @-- txs@, its
-- unspent outputs after @-- unspent@, and the transactions of its
-- history after @-- full@.
showAddress :: (KnownNetwork n) => Layers n -> Address n -> IO ()
showAddress layers one = do
  printf "-- address %s\n" (T.unpack (addrToText one))
  mapM_ (\balance -> BL.putStr (Json.encode balance) >> putStrLn "") =<< orDie (balances layers [one])
  putStrLn "-- txs"
  refs <- orDie (addressTxs layers one Limits {limit = 0, offset = 0, start = Nothing})
  mapM_ (\ref -> BL.putStr (Json.encode ref) >> putStrLn "") refs
  putStrLn "-- unspent"
  mapM_ (\unspent -> BL.putStr (Json.encode unspent) >> putStrLn "") =<< orDie (unspents layers [one] Limits {limit = 0, offset = 0, start = Nothing})
  putStrLn "-- full"
  mapM_ (printTx) =<< orDie (transactions layers (map (.txid) refs))

-- | The questions about the address of a key.
address :: (KnownNetwork n) => IO () -> Network n -> Layers n -> String -> IO ()
address cold net layers hex = do
  key <- maybe (die "a key is 24 hex digits") pure (keyFromHex hex)
  one <- orDie (runLookup (addressOf net layers key))
  printf "address: %s\n" (show one)
  [found] <- measured cold "balance" (orDie (balances layers [one]))
  printf "transactions %d, unspent outputs %d\n" found.txs found.utxo
  let page limit offset start = Limits {limit, offset, start}
  newestTxs <- measured cold "newest 100 transactions" (orDie (addressTxs layers one (page 100 0 Nothing)))
  _ <- measured cold "100 transactions after 50,000" (orDie (addressTxs layers one (page 100 50000 Nothing)))
  let middle = case reverse newestTxs of
        oldest : _ -> oldest.block
        [] -> error "no transaction"
  _ <- measured cold "100 transactions from a block of the history" (orDie (addressTxs layers one (page 100 0 (Just (AtBlock (heightOf middle `div` 2))))))
  _ <- measured cold "newest 100 unspent outputs" (orDie (unspents layers [one] (page 100 0 Nothing)))
  _ <- measured cold "100 unspent outputs from the same block of the history" (orDie (unspents layers [one] (page 100 0 (Just (AtBlock (heightOf middle `div` 2))))))
  _ <- measured cold "newest 10,000 unspent outputs" (orDie (unspents layers [one] (page 10000 0 Nothing)))
  -- The largest pages that haskoin-store gives: 200,000 items
  refs <- measured cold "newest 200,000 transactions" (orDie (addressTxs layers one (page 200000 0 Nothing)))
  line "transactions given" (length refs)
  _ <- measured cold "newest 200,000 unspent outputs" (orDie (unspents layers [one] (page 200000 0 Nothing)))
  outputs <- measured cold "all unspent outputs" (orDie (unspents layers [one] (page 0 0 Nothing)))
  line "unspent outputs given" (length outputs)
  where
    heightOf block = block.height

-- | Questions asked by many clients at once through the gate of the
-- server: see the head of the module.
gateLoad :: forall n. (KnownNetwork n) => IO () -> Layers n -> Int -> Int -> Int -> Word64 -> String -> IO ()
gateLoad cold layers clients runs count seed kind = do
  size <- case kind of
    "tx" -> pure 1
    "tx100" -> pure 100
    _ -> die "a question of the mode gate is tx or tx100"
  ids <- V.fromList <$> randomTxids layers (randoms seed) (count * size)
  cold
  gate <- newGate runs
  next <- newIORef (0 :: Int)
  times <- MV.replicate count (-1)
  let client = do
        rank <- atomicModifyIORef' next (\taken -> (taken + 1, taken))
        when (rank < count) $ do
          let asked = V.toList (V.slice (rank * size) size ids)
          -- weighed as the server weighs it
          (answer, time) <- timed (inTurn defaultLimits gate (weightOf (Transactions asked :: Question n)) (evaluate . force =<< orDie (transactions layers asked)))
          -- A refused question keeps the time -1
          mapM_ (\_ -> MV.write times rank time) answer
          client
  (_, elapsed) <- timed (forConcurrently_ [1 .. clients] (const client))
  answered <- sort . filter (>= 0) . VU.toList <$> VU.freeze times
  when (null answered) (die (show count <> " questions refused"))
  let at rank = 1000 * answered !! min (length answered - 1) rank
  printf "gate: %d clients, %d run at once, %d questions of %d transactions: %.0f answers a second, median %.2f ms, 99th centile %.2f ms, %d refused\n" clients runs count size (fromIntegral (length answered) / elapsed) (at (length answered `div` 2)) (at (length answered * 99 `div` 100)) (count - length answered)

-- | One question asked again and again: see the head of the module.
timeQuestion :: (KnownNetwork n) => IO () -> Network n -> Layers n -> Int -> [String] -> IO ()
timeQuestion cold net layers rounds question = do
  let again :: String -> IO b -> IO ()
      again name action = timesOf cold name (replicate rounds ()) (const action)
      page limit = Limits {limit, offset = 0, start = Nothing}
      addressOfKey hex = do
        key <- maybe (die "a key is 24 hex digits") pure (keyFromHex hex)
        orDie (runLookup (addressOf net layers key))
  case question of
    ["history", hex, limit] -> do
      one <- addressOfKey hex
      again ("newest " <> limit <> " transactions") (orDie (addressTxs layers one (page (read limit))) >>= evaluate . force . length)
    ["unspent", hex, limit] -> do
      one <- addressOfKey hex
      again ("newest " <> limit <> " unspent outputs") (orDie (unspents layers [one] (page (read limit))) >>= evaluate . force . length)
    ["unspent", hex, limit, height] -> do
      one <- addressOfKey hex
      let from = Limits {limit = read limit, offset = 0, start = Just (AtBlock (read height))}
          heights = map (\output -> case output.block of BlockRef {height = at} -> at; MemRef _ -> 0)
      -- Which outputs the page holds, so that a start can be chosen
      given <- heights <$> orDie (unspents layers [one] from)
      printf "%d outputs, at heights %s\n" (length given) (if null given then "-" else show (maximum given) <> " to " <> show (minimum given))
      again (limit <> " unspent outputs from height " <> height) (orDie (unspents layers [one] from) >>= evaluate . force . length)
    ["block", height] -> again ("block " <> height <> " with every id") (orDie (blocksAtHeights layers EveryTx [read height]) >>= evaluate . force . map (length . (.txs)))
    ["full", hex] -> do
      txid <- maybe (die "an id is 64 hex digits") pure (hexToTxHash (T.pack hex))
      again "the transaction in full" (orDie (transactions layers [txid]) >>= evaluate . force . map (length . (.outputs)))
    _ -> die "a question is history KEY LIMIT, unspent KEY LIMIT [HEIGHT], block HEIGHT or full TXID"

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
addressOf :: (KnownNetwork n) => Network n -> Layers n -> AddressKey -> Lookup (Address n)
addressOf net layers key = do
  let index = layers.settled
  found <- maybe (defect AddressFile "the base file has no such key") pure . (\records -> records.base) =<< findRecords index key
  -- The newest transactions of the history: the newest ones can spend
  -- from the address and not pay it
  numbers <- orDefect AddressFile =<< lift (historyNumbers index.addresses.base.file found (newest 100))
  txs <- mapM (readTx (confirmed layers) AddressFile) numbers
  case [one | tx <- txs, output <- tx.tx.outputs, addressKey net output.script == Just key, Right one <- [scriptToAddressBS output.script]] of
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
