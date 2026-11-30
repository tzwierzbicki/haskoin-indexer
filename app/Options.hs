{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | The command line of the indexer: one command, with its options.
--
-- The options are few, and named as those of haskoin-store where they
-- mean the same: @--net@, @--dir@, @--host@ and @--port@ (decision 6 of
-- @architecture.md@). The defaults keep the server to this machine.
module Options
  ( Options (..),
    readOptions,
    blocksPath,
    sizeBytes,
  )
where

import Data.Char (isDigit)
import Data.List (intercalate)
import Data.Version (showVersion)
import Haskoin.Network.Constants (btc, btcRegTest, btcTest4)
import Haskoin.Network.Data (Network (..))
import Options.Applicative
import Paths_haskoin_indexer (version)
import System.FilePath ((</>))
import Text.Read (readMaybe)

-- | What the command line asks.
data Options = Options
  { -- | the network of the node
    network :: !Network,
    -- | the data folder of the node, or its @-blocksdir@
    node :: !(Maybe FilePath),
    -- | the folder of the index
    index :: !(Maybe FilePath),
    -- | the folder of the temporary files of the first build
    temporary :: !(Maybe FilePath),
    -- | the address that the server listens on
    host :: !String,
    -- | the port that the server listens on
    port :: !Int,
    -- | the bytes of memory that the whole program may use in the first
    -- build
    buildMemory :: !(Maybe Int),
    -- | the cores that answer questions
    cores :: !Int
  }

-- | The options of the command line, or the help, the version or an
-- error, which end the program.
readOptions :: IO Options
readOptions = execParser (info (parser <**> helper <**> versionOption) about)
  where
    versionOption = simpleVersioner ("haskoin-indexer " <> showVersion version)
    about =
      fullDesc
        <> header "haskoin-indexer - answers haskoin-wallet from the files of a Bitcoin Core node"
        <> progDesc "Builds an index of the blocks of a Bitcoin Core node on this machine, then answers haskoin-wallet as haskoin-store does."
        <> footer
          "The index is made from the block and undo files of the node, which \
          \must not be pruned. The first start builds it, and a start after \
          \that opens it. For now the indexer serves the blocks of its first \
          \build, which end 100 blocks below the best block of the node: it \
          \does not follow the chain, has no mempool and cannot publish a \
          \transaction. Its /health says so, and haskoin-wallet does not sync \
          \with it yet."

-- | The parser of the options.
parser :: Parser Options
parser =
  Options
    <$> option
      (eitherReader (\name -> maybe (Left ("The network must be " <> names <> ".")) Right (networkNamed name)))
      ( long "net"
          <> metavar "NAME"
          <> value btc
          <> showDefaultWith (.name)
          <> help ("the network of the node: " <> names)
      )
    <*> optional (strOption (long "node" <> metavar "DIR" <> help "the data folder of the node, or its -blocksdir (default: ~/.bitcoin)"))
    <*> optional (strOption (long "dir" <> metavar "DIR" <> help "the folder of the index (default: ~/.haskoin-indexer/NAME)"))
    <*> optional (strOption (long "temp" <> metavar "DIR" <> help "the folder of the temporary files of the first build (default: the folder of the index)"))
    <*> strOption (long "host" <> metavar "ADDRESS" <> value "127.0.0.1" <> showDefault <> help "the address to listen on: * for every address of the machine")
    <*> option (positive "port") (long "port" <> metavar "PORT" <> value 3000 <> showDefault <> help "the port to listen on")
    <*> optional (option (eitherReader size) (long "build-memory" <> metavar "SIZE" <> help "the memory that the first build may use, in bytes, or in MiB or GiB with M or G (default: half of the memory available)"))
    <*> option (positive "count of cores") (long "cores" <> metavar "N" <> value 4 <> showDefault <> help "the cores that answer questions, at most those of the machine")
  where
    names = intercalate ", " (map (.name) (init networks)) <> " or " <> (last networks).name
    size = maybe (Left "The size must be a number of bytes, or of MiB or GiB with M or G, such as 512M or 8G.") Right . sizeBytes
    positive what = eitherReader $ \text -> case readMaybe text of
      Just n | n > 0 -> Right n
      _ -> Left ("The " <> what <> " must be a whole number above 0.")

-- | The networks of Bitcoin Core, by the names of haskoin-store. The
-- testnet3 of Bitcoin Core is left out: haskoin-core gives it up for
-- testnet4.
networks :: [Network]
networks = [btc, btcTest4, btcRegTest]

-- | A network by its name.
networkNamed :: String -> Maybe Network
networkNamed name = case filter (\network -> network.name == name) networks of
  network : _ -> Just network
  [] -> Nothing

-- | The folder of the block files of a node of a network, from its data
-- folder or its @-blocksdir@, as Bitcoin Core places it.
blocksPath :: Network -> FilePath -> FilePath
blocksPath network folder = folder </> subfolder </> "blocks"
  where
    subfolder
      | network == btcTest4 = "testnet4"
      | network == btcRegTest = "regtest"
      | otherwise = ""

-- | A size in bytes, or in MiB or GiB with the suffix M or G.
sizeBytes :: String -> Maybe Int
sizeBytes size = case span isDigit size of
  ("", _) -> Nothing
  (digits, suffix) -> (*) <$> readMaybe digits <*> lookup suffix [("", 1), ("M", 2 ^ (20 :: Int)), ("G", 2 ^ (30 :: Int))]
