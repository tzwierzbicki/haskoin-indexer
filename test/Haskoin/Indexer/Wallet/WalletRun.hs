{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | A wallet index of wallet mode, driven as its follower drives it: a
-- block connects, then the folds that are due run, each followed by the
-- merges of the seen set that it made due; or the newest block
-- disconnects. For the specs of the wallet index, on blocks of the
-- regtest fixtures or made in the test.
module Haskoin.Indexer.Wallet.WalletRun
  ( -- * Chains of keys
    namedChain,
    forcedChain,
    listedChain,

    -- * Settings
    smallSettings,

    -- * Steps
    Step (..),
    openedWallet,
    stepWallet,
    stepWalletTo,
    stepsOf,
    foldWhileDue,
    stepUnmerged,
    sourceOf,
    orFail,
    Stop (..),

    -- * What a wallet holds
    walletRecords,
    storeContents,
    smallContents,
  )
where

import Control.Exception (Exception)
import Control.Monad (foldM)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Short qualified as SBS
import Data.List (isPrefixOf, isSuffixOf, sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Serialize (putWord32be, putWord64be, runPut)
import Data.Vector qualified as V
import Haskoin.Block.Common (BlockHash)
import Haskoin.Indexer.Files.Blocks qualified as Blocks
import Haskoin.Indexer.Kernel.ScanRecords (AddressKinds)
import Haskoin.Indexer.Scan.AddressKey (AddressKey (..), scriptKey)
import Haskoin.Indexer.Wallet.Index
import Haskoin.Indexer.Wallet.MadeChain (keyOfName, scriptOf)
import Haskoin.Indexer.Wallet.Rest.Block (CheckedBlock)
import Haskoin.Indexer.Wallet.Seen.Coder (defaultWidth)
import Haskoin.Indexer.Wallet.Record (Record)
import Haskoin.Indexer.Wallet.Store (allRecords, storeFiles, storeFolder, storeManifest)
import Haskoin.Indexer.Wallet.Tip (TipBlock (..))
import Haskoin.Indexer.Wallet.Store.Manifest (StoreManifest (..))
import Haskoin.Indexer.Wallet.Window (WindowSettings (..))
import System.Directory (listDirectory)
import System.FilePath ((</>))

-- | A chain whose address at index i is the one of the name of a prefix
-- and i: @w0@, @w1@...
namedChain :: AddressKinds -> String -> ChainSetting
namedChain kinds prefix =
  ChainSetting
    { label = BC.pack prefix,
      source = \from count -> [(i, keyOfName kinds (prefix <> show i)) | i <- [from .. from + count - 1]],
      scripts = \i -> Just (scriptOf (prefix <> show i))
    }

-- | 'namedChain', but with keys forced by hand: the key at each index of
-- a list is the key of another name, while the script of the index stays
-- its own. For a key of a watched address that a stranger's script has,
-- which no hash can make, and for two addresses of the chain that share a
-- key.
forcedChain :: AddressKinds -> String -> [(Int, String)] -> ChainSetting
forcedChain kinds prefix forced = ChainSetting {label = named.label, source = \from count -> [(i, maybe key (keyOfName kinds) (lookup i forced)) | (i, key) <- named.source from count], scripts = named.scripts}
  where
    named = namedChain kinds prefix

-- | A chain with a label whose scripts are given, in their order, and
-- keys that no script has past them: it stands for the public key of an
-- account, for addresses that do not come from one.
listedChain :: ByteString -> [ByteString] -> ChainSetting
listedChain label listed = ChainSetting {label, source = \from count -> [(i, keyAt i) | i <- [from .. from + count - 1]], scripts = (given V.!?)}
  where
    given = V.fromList listed
    keyAt i = maybe (filler i) scriptKey (given V.!? i)
    -- 0xee four times, then the index: 12 bytes that no SHA-256 of a
    -- script starts with, in practice
    filler i = AddressKey (SBS.toShort (runPut (putWord32be 0xeeeeeeee >> putWord64be (fromIntegral i))))

-- | Settings small enough for cases worked by hand: a lookahead of 3,
-- a step of 3 and a growth of 1, a tip layer of 3 blocks after a fold
-- of 3, or of 6 while the newest block is more than 10 blocks below the
-- node's best block, and a journal of the 7 newest blocks, which the
-- node keeps.
smallSettings :: AddressKinds -> WalletSettings
smallSettings kinds = (walletSettings kinds) {window = WindowSettings {lookahead = 3, gap = 3, growth = 1}, keep = 3, foldSize = 3, farFoldSize = 6, farBehind = 10, journalKeep = Newest 7, cores = 1}

-- | What the node does next.
data Step
  = Connect CheckedBlock
  | Disconnect

-- | A wallet in a folder, with chains, with the seen set of the default
-- width.
openedWallet :: WalletSettings -> FilePath -> [ChainSetting] -> Hooks -> IO Wallet
openedWallet settings folder chains hooks = openWallet settings defaultWidth folder chains hooks >>= orFail

-- | The wallet after a step: after a block, the folds that are due, with
-- that block as the node's best block, so the index is never far behind.
stepWallet :: Hooks -> BlockSource -> Wallet -> Step -> IO Wallet
stepWallet hooks source wallet = stepWalletTo (newestHeight wallet + 1) hooks source wallet

-- | 'stepWallet' in a read up to the node's best block at a height: the
-- folds are those of an index far behind it, when the block is far below.
stepWalletTo :: Int -> Hooks -> BlockSource -> Wallet -> Step -> IO Wallet
stepWalletTo best hooks source wallet = \case
  Connect block -> connectBlock hooks source wallet block >>= orFail >>= foldWhileDue hooks best
  Disconnect -> disconnectBlock hooks wallet >>= orFail

-- | The wallet after steps, one after the other.
stepsOf :: Hooks -> BlockSource -> Wallet -> [Step] -> IO Wallet
stepsOf hooks source = foldM (stepWallet hooks source)

-- | Folds while a fold is due, given the height of the node's best block,
-- each followed by the drop of its ids from the recent ids and the merges
-- of the seen set.
foldWhileDue :: Hooks -> Int -> Wallet -> IO Wallet
foldWhileDue hooks best wallet
  | not (foldDue best wallet) = pure wallet
  | otherwise = do
      (merged, failed) <- foldOnce hooks best wallet >>= mergeSeenSteps hooks
      orFail (maybe (Right merged) Left failed) >>= foldWhileDue hooks best

-- | The fold that is due, given the height of the node's best block,
-- followed by the drop of its ids from the recent ids: no merge.
foldOnce :: Hooks -> Int -> Wallet -> IO Wallet
foldOnce hooks best wallet = do
  (folded, ids) <- foldTip hooks best wallet >>= orFail
  forgetFolded hooks ids folded

-- | A block that connects, then the folds that are due with that block as
-- the node's best block, and no merge of the seen set: the merges that
-- the folds make due wait, for a test of a step written apart.
stepUnmerged :: Hooks -> BlockSource -> Wallet -> CheckedBlock -> IO Wallet
stepUnmerged hooks source wallet block = do
  connected <- connectBlock hooks source wallet block >>= orFail
  let best = newestHeight connected
      folds w = if foldDue best w then foldOnce hooks best w >>= folds else pure w
  folds connected

-- | Every record of a wallet: of its store by number, then of its tip
-- layer, oldest block first.
walletRecords :: Wallet -> IO [Record]
walletRecords wallet = do
  stored <- allRecords (walletStore wallet) >>= orFail
  pure (stored <> concatMap (\block -> block.records) (walletTip wallet))

-- | The blocks of a map, by hash: the reads again of 'enterKeys'.
sourceOf :: Map BlockHash CheckedBlock -> BlockSource
sourceOf blocks hash = pure (maybe (Left "no such block") Right (Map.lookup hash blocks))

-- | The value of a step, or the failure of the test with its reason.
orFail :: Either String a -> IO a
orFail = either fail pure

-- | Thrown at the point of a write where a run stops, as a kill would
-- stop it there.
data Stop = Stop
  deriving (Eq, Show)

instance Exception Stop

-- | The files of the store of a wallet, but its manifest and its seen
-- set, by kind (@txids@ for @txids-12.dat@), with the bytes that the
-- manifest counts: two stores that hold the same blocks have the same.
-- An undo leaves lines past the counts in the files that grow, for the
-- readers of the wallet before it.
storeContents :: Wallet -> IO [(String, ByteString)]
storeContents wallet = do
  let store = walletStore wallet
      m = storeManifest store
      counted name = case name of
        "blocks.dat" -> BS.take (m.blocks * Blocks.entrySize)
        "records.dat" -> BS.take m.recordsEnd
        "records-keys.dat" -> BS.take m.keysEnd
        _ -> id
  mapM (\name -> (kindOf name,) . counted name <$> BS.readFile (storeFolder store </> name)) (drop 1 (storeFiles m))
  where
    kindOf name = takeWhile (\c -> c /= '-' || "records-keys" `isPrefixOf` name) name

-- | The files of a wallet that are not of its store: its window, the
-- keys of its chains and its unknown addresses, with their bytes.
smallContents :: Wallet -> IO [(String, ByteString)]
smallContents wallet = do
  let folder = storeFolder (walletStore wallet)
  names <- sort . filter (\name -> name `elem` ["window", "unknown"] || ("window-" `isPrefixOf` name && ".dat" `isSuffixOf` name)) <$> listDirectory folder
  mapM (\name -> (name,) <$> BS.readFile (folder </> name)) names
