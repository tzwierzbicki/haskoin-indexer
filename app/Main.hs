-- | The program of the indexer. It has no command yet: it prints its name
-- and its version.
module Main (main) where

import Data.Version (showVersion)
import Paths_haskoin_indexer (version)

main :: IO ()
main = putStrLn ("haskoin-indexer " <> showVersion version)
