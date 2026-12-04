-- |
-- Module      : Haskoin.Indexer.Managed.Answer
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- What the user answers to a question of yes or no.
--
-- == The problem
--
-- The indexer asks two questions before it runs a node of its own:
-- whether to run one on a machine that may have a node already
-- ("Haskoin.Indexer.Managed.Choice"), and whether to download Bitcoin
-- Core ("Haskoin.Indexer.Managed.Fetch"). Each says, in the usual way,
-- what the Enter key alone means: @[y\/N]@ for a no, @[Y\/n]@ for a yes.
--
-- == The design
--
-- One function for each of the two. In both, only @y@ and @yes@ are a
-- yes, in any case, and what the indexer does not understand is a no: a
-- slip of the finger starts nothing and downloads nothing, and the user
-- starts the indexer again. The two differ on the empty answer alone.
module Haskoin.Indexer.Managed.Answer
  ( saysYes,
    saysYesOrNothing,
  )
where

import Data.Char (isSpace, toLower)

-- | Whether an answer to a question with @[y\/N]@ is a yes: @y@ or
-- @yes@, in any case. Anything else is a no, the empty answer too.
saysYes :: String -> Bool
saysYes answer = said answer `elem` ["y", "yes"]

-- | Whether an answer to a question with @[Y\/n]@ is a yes: the empty
-- answer, @y@ or @yes@, in any case. Anything else is a no.
saysYesOrNothing :: String -> Bool
saysYesOrNothing answer = said answer `elem` ["", "y", "yes"]

-- | An answer without its spaces, in small letters.
said :: String -> String
said = map toLower . filter (not . isSpace)
