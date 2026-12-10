{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- |
-- Module      : Haskoin.Indexer.Wallet.Mode.File
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : POSIX
--
-- The mode file: the file @wallet@ of the folder of an index of wallet
-- mode, which says that the folder holds a wallet index, and holds every
-- state of that index that a start must know.
--
-- == The problem
--
-- The indexer has two modes: the whole index, which a start builds when
-- nothing is said, and wallet mode, which a first start asks for. A
-- later start asks nothing, so the folder must remember its mode, as it
-- remembers its network. It must also hold the few states of wallet mode
-- that outlive a process: the generation of the index that answers,
-- whether the node that the indexer runs still needs @-reindex@ for a new
-- first sync, and whether the indexer turned the node's network off. A
-- start reads them all in one place, before it starts a node.
--
-- == The format
--
-- Text in ASCII, as the manifest of the whole index
-- ("Haskoin.Indexer.Files.Manifest"): a first line with the name of the
-- format and its version, one field on each line, a name and a value
-- with one space between them, and a last line @end@. During a new first
-- sync on the node that the indexer runs, whose network the indexer
-- turned off, for example:
--
-- > haskoin-indexer-wallet 1
-- > network btc
-- > width 64
-- > live wallet-8
-- > reindex started
-- > offline first
-- > end
--
-- The fields, each with its values and what its absence means:
--
-- * @network@: the network of the index, by the name of @--net@.
--   Required.
-- * @width@: the bits of a fingerprint of the seen set of the index:
--   48, 56, 64, 72, 80, 88 or 96, chosen at the first start and held for
--   the life of the index, a t'Width'. Required.
-- * @live@: the folder of the generation that answers, @wallet-N@ with N
--   from 1. Required.
-- * @reindex@: during a new first sync on the node that the indexer
--   runs, which deletes its blocks, whether that node still needs
--   @-reindex@ to download the chain again: @wanted@ from the change that
--   makes the new generation live, @started@ once the node answers after
--   a start with the option. Absent: no such sync, or it has ended. A
--   start gives the option only while the field is @wanted@: a second
--   @-reindex@ would download the chain again from its first block
--   (Bitcoin Core and Bitcoin Cash Node both start over), where a start
--   without it goes on from where the node stopped.
-- * @offline@: @first@ while the indexer has turned off the network of
--   the node that the index follows, to turn it on again at the next
--   start. Absent: the indexer turned no network off. The value names
--   the node of the index, the one node that the indexer acts on.
--
-- == The rules of the frame
--
-- A file that this version cannot read whole is refused with its reason
-- ('ModeFileError'), and never taken for no file: taken for none, it
-- would let a start build a whole index in the folder, or a new wallet
-- index over the old one. So a field that this version does not know is
-- refused, and so is a value outside the set of its field, a field
-- given twice, a missing field that is required, another first line, a
-- line with another form than a name, one space and a value, and a file
-- without its last line @end@: a file cut short at the end of a
-- line would read as one with fewer fields, which may drop the
-- @-reindex@ of a sync or a network that the indexer turned off. A
-- version that adds a
-- field gives its absence the meaning of the state before it: a newer
-- program reads an older file as it is, and an older program refuses a
-- newer file that holds a field it does not know, a state that it cannot
-- handle. So the version in the first line changes only when a field
-- changes its meaning.
--
-- Not the frame of the markers of the first build
-- ("Haskoin.Indexer.Build.Marker"): a marker is binary after its first
-- line, and a marker that does not decode counts as no marker, which is
-- right for a step that can run again, and wrong here.
--
-- This module is pure: the bytes and their meaning. The folder reads and
-- writes the file ("Haskoin.Indexer.Wallet.Mode.Folder").
module Haskoin.Indexer.Wallet.Mode.File
  ( -- * The mode file
    ModeFile (..),
    Reindex (..),
    reindexArguments,
    newModeFile,
    modeFilePath,

    -- * The width of a fingerprint
    Width,
    widthOf,
    widthBits,
    seenWidth,
    defaultWidth,

    -- * The generations of the index
    Generation,
    generationOf,
    generationFolder,
    firstGeneration,
    nextGeneration,
    generationNamed,

    -- * The frame
    renderModeFile,
    parseModeFile,
    ModeFileError (..),
    describeModeFileError,
  )
where

import Control.Monad (foldM, unless, when)
import Data.List (intercalate, stripPrefix)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Haskoin.Indexer.Networks (knownNetworks, networkNamed)
import Haskoin.Indexer.Wallet.Seen.Coder qualified as Coder
import Haskoin.Network.Data (Network (..))
import System.FilePath ((</>))
import Text.Read (readMaybe)

-- | What the mode file says.
data ModeFile = ModeFile
  { network :: !Network,
    width :: !Width,
    -- | the generation that answers
    live :: !Generation,
    -- | whether the node that the indexer runs needs @-reindex@, during a
    -- new first sync
    reindex :: !(Maybe Reindex),
    -- | whether the indexer turned off the network of the node that the
    -- index follows
    offline :: !Bool
  }
  deriving (Eq, Show)

-- | Where the node that the indexer runs stands with @-reindex@, during a
-- new first sync.
data Reindex
  = -- | its next start gives it the option
    ReindexWanted
  | -- | it answered after a start with the option: no start gives it again
    ReindexStarted
  deriving (Eq, Show)

-- | The arguments that a start of the node that the indexer runs adds
-- for the field @reindex@: @-reindex@ only until the node has answered
-- once. A second @-reindex@ would start the download again from the
-- first block; a start without it goes on with the one that runs.
reindexArguments :: Maybe Reindex -> [String]
reindexArguments reindex = ["-reindex" | reindex == Just ReindexWanted]

-- | The mode file of the first start of wallet mode: the first
-- generation, and nothing else.
newModeFile :: Network -> Width -> ModeFile
newModeFile network width =
  ModeFile {network, width, live = firstGeneration, reindex = Nothing, offline = False}

-- | The mode file of a folder: its file @wallet@.
modeFilePath :: FilePath -> FilePath
modeFilePath folder = folder </> "wallet"

-- | The bits of a fingerprint of the seen set: a whole count of bytes,
-- from 6 to 12, so 48 to 96 bits. Below 48, false alarms come too often
-- where the wallet asks; 96 is the whole of the 12 bytes of an address
-- key.
newtype Width = Width Int
  deriving (Eq, Ord, Show)

-- | A width, if it is one of 48, 56, 64, 72, 80, 88 and 96 bits.
widthOf :: Int -> Maybe Width
widthOf bits
  | bits >= 48, bits <= 96, bits `mod` 8 == 0 = Just (Width bits)
  | otherwise = Nothing

-- | The bits of a width.
widthBits :: Width -> Int
widthBits (Width bits) = bits

-- | The width of the seen set ("Haskoin.Indexer.Wallet.Seen.Coder") for a
-- width of the mode file: the same bits. Both take the same seven widths,
-- so the default of the seen set is never used in its place.
seenWidth :: Width -> Coder.Width
seenWidth (Width bits) = fromMaybe Coder.defaultWidth (Coder.widthOfBits bits)

-- | The width when the first start gives none: the default of the seen
-- set, 64 bits ("Haskoin.Indexer.Wallet.Seen.Coder", where its reasons
-- are), so that the two never differ. An index keeps the width of its
-- file: an index made at 56 bits stays at 56 bits.
defaultWidth :: Width
defaultWidth = Width (Coder.widthBits Coder.defaultWidth)

-- | A generation of the index: its folder is @wallet-N@, N from 1.
newtype Generation = Generation Int
  deriving (Eq, Ord, Show)

-- | A generation by its number, if it is 1 or more.
generationOf :: Int -> Maybe Generation
generationOf number
  | number >= 1 = Just (Generation number)
  | otherwise = Nothing

-- | The folder of a generation, in the folder of the index.
generationFolder :: Generation -> FilePath
generationFolder (Generation number) = "wallet-" <> show number

-- | The generation of the first sync.
firstGeneration :: Generation
firstGeneration = Generation 1

-- | The generation after one: the folder of a new first sync.
nextGeneration :: Generation -> Generation
nextGeneration (Generation number) = Generation (number + 1)

-- | The generation of a folder name, @wallet-N@ written as
-- 'generationFolder' writes it, if it is one.
generationNamed :: String -> Maybe Generation
generationNamed value = generationOf =<< decimal =<< stripPrefix "wallet-" value

-- | The first line: the name of the format and its version.
firstLine :: String
firstLine = formatName <> " " <> show version

-- | The name of the format.
formatName :: String
formatName = "haskoin-indexer-wallet"

-- | The version of the format that this indexer reads and writes.
version :: Int
version = 1

-- | The last line.
lastLine :: String
lastLine = "end"

-- | The fields, in the order of the file.
knownFields :: [String]
knownFields = ["network", "width", "live", "reindex", "offline"]

-- | The text of a mode file: its first line, its fields, then its last
-- line.
renderModeFile :: ModeFile -> String
renderModeFile mode = unlines ([firstLine] <> map (\(name, value) -> name <> " " <> value) (fieldLines mode) <> [lastLine])

-- | The fields of a mode file, each a name and a value, in the order of
-- 'knownFields': an optional field only when it differs from its
-- absence.
fieldLines :: ModeFile -> [(String, String)]
fieldLines mode =
  [("network", mode.network.name), ("width", show (widthBits mode.width)), ("live", generationFolder mode.live)]
    <> maybe [] (\state -> [("reindex", reindexValue state)]) mode.reindex
    <> [("offline", offlineValue) | mode.offline]

-- | Why a mode file is refused.
data ModeFileError
  = -- | the file has no byte
    EmptyFile
  | -- | the file does not end with its last line
    CutShort
  | -- | the first line is not the one of a mode file
    NotModeFile !String
  | -- | the first line names another version of the format: this one
    OtherFormatVersion !String
  | -- | a line is not a name and a value
    BadLine !String
  | -- | a field that this version does not know
    UnknownField !String
  | FieldTwice !String
  | MissingField !String
  | -- | a field, and its value, which is not one of its set
    BadValue !String !String
  | -- | the file is there and cannot be read, with the reason of the
    -- system
    Unreadable !String
  deriving (Eq, Show)

-- | The reason of a refusal, as a clause that follows "the file wallet
-- is refused: ".
describeModeFileError :: ModeFileError -> String
describeModeFileError = \case
  EmptyFile -> "it is empty"
  CutShort -> "it is cut short: its last line is not " <> lastLine
  NotModeFile line -> "its first line is \"" <> line <> "\", and not " <> firstLine
  OtherFormatVersion other -> "it is in version " <> other <> " of its format, and this indexer reads version " <> show version <> " only"
  BadLine line -> "its line \"" <> line <> "\" is not a field and its value"
  UnknownField name -> "it has the field " <> name <> ", which this indexer does not know"
  FieldTwice name -> "it has the field " <> name <> " twice"
  MissingField name -> "it has no field " <> name
  BadValue name value -> "its field " <> name <> " is \"" <> value <> "\", where " <> valuesOf name <> " is expected"
  Unreadable why -> "it cannot be read: " <> why
  where
    valuesOf = \case
      "network" -> "the name of a network, " <> oneOf (map (.name) knownNetworks)
      "width" -> oneOf ["48", "56", "64", "72", "80", "88", "96"]
      "reindex" -> oneOf ["wanted", "started"]
      "offline" -> offlineValue
      -- live
      _ -> "wallet- and a number from 1"
    oneOf values = intercalate ", " (init values) <> " or " <> last values

-- | A mode file from its text: see the head of the module for what is
-- refused.
parseModeFile :: String -> Either ModeFileError ModeFile
parseModeFile text = do
  when (null text) (Left EmptyFile)
  unless (last text == '\n') (Left CutShort)
  (first, body) <- case lines text of
    first : body -> Right (first, body)
    [] -> Left EmptyFile
  case stripPrefix (formatName <> " ") first of
    Just other | other /= show version -> Left (OtherFormatVersion other)
    _ -> unless (first == firstLine) (Left (NotModeFile first))
  fields <- case reverse body of
    final : before | final == lastLine -> Right (reverse before)
    _ -> Left CutShort
  values <- foldM addField Map.empty fields
  let optional :: String -> (String -> Maybe a) -> Either ModeFileError (Maybe a)
      optional name parse = traverse (\value -> maybe (Left (BadValue name value)) Right (parse value)) (Map.lookup name values)
      required :: String -> (String -> Maybe a) -> Either ModeFileError a
      required name parse = optional name parse >>= maybe (Left (MissingField name)) Right
  network <- required "network" networkNamed
  width <- required "width" (\value -> widthOf =<< decimal value)
  live <- required "live" generationNamed
  reindex <- optional "reindex" (`lookup` [(reindexValue state, state) | state <- [ReindexWanted, ReindexStarted]])
  offline <- optional "offline" (\value -> if value == offlineValue then Just () else Nothing)
  pure ModeFile {network, width, live, reindex, offline = isJust offline}
  where
    addField seen line = case break (== ' ') line of
      (name, ' ' : value)
        | null name -> Left (BadLine line)
        | name `notElem` knownFields -> Left (UnknownField name)
        | Map.member name seen -> Left (FieldTwice name)
        | otherwise -> Right (Map.insert name value seen)
      _ -> Left (BadLine line)

-- | A number written as 'show' writes it: no sign, no zero in front, no
-- space, so that each value has one text.
decimal :: String -> Maybe Int
decimal text = readMaybe text >>= \n -> if show n == text then Just n else Nothing

-- | The value of the field @reindex@.
reindexValue :: Reindex -> String
reindexValue = \case
  ReindexWanted -> "wanted"
  ReindexStarted -> "started"

-- | The value of the field @offline@: the node of the index, whose
-- network the indexer turned off. The files that the indexer wrote
-- before hold this word, and keep their meaning.
offlineValue :: String
offlineValue = "first"
