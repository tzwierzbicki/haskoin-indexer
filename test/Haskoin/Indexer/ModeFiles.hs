-- | The mode files of wallet mode that the specs share, and the widths
-- and generations that a case gives as numbers.
module Haskoin.Indexer.ModeFiles
  ( firstWalletIndex,
    firstWalletFile,
    bits,
    generation,
  )
where

import Data.Maybe (fromJust)
import Haskoin.Indexer.Wallet.Mode.File (Generation, ModeFile, Width, defaultWidth, generationOf, newModeFile, widthOf)
import Haskoin.Network.Constants (btcRegTest)

-- | The wallet index of a first start on regtest, with the width that no
-- option gives.
firstWalletIndex :: ModeFile
firstWalletIndex = newModeFile btcRegTest defaultWidth

-- | The mode file of 'firstWalletIndex', as the drive holds it.
firstWalletFile :: String
firstWalletFile = "haskoin-indexer-wallet 1\nnetwork btcreg\nwidth 56\nlive wallet-1\nend\n"

-- | A width that a case gives, which must be one.
bits :: Int -> Width
bits = fromJust . widthOf

-- | A generation that a case gives, which must be one.
generation :: Int -> Generation
generation = fromJust . generationOf
