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
-- that outlive a process: the generation of the index that answers, the
-- one that a new first sync builds beside it, the node that the new one
-- reads, and the flags that the indexer set on its nodes. A start reads
-- them all in one place, before it starts a node.
--
-- == The format
--
-- Text in ASCII, as the manifest of the whole index
-- ("Haskoin.Indexer.Files.Manifest"): a first line with the name of the
-- format and its version, one field on each line, a name and a value
-- with one space between them, and a last line @end@. During a new first
-- sync, for example:
--
-- > haskoin-indexer-wallet 1
-- > network btc
-- > width 64
-- > live wallet-7
-- > new wallet-8
-- > reads second
-- > hold on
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
-- * @new@: the folder of the generation that a new first sync builds
--   beside the live one. Absent: no such sync.
-- * @reads@: the node that the new generation reads, @second@ or
--   @first@. Absent: @second@. Only with @new@.
-- * @hold@: @on@ while the live index prunes the first node no lower than
--   the new generation has read. Absent: no hold. Only with @new@.
-- * @waits@: @word@ while no new first sync may start before the user
--   says so. Absent: one may start by itself, when the user allowed it.
-- * @offline@: the nodes whose network the indexer turned off, to turn
--   on again at the next start: @first@, @second@, or both as
--   @first second@. Absent: none. @second@ only with @new@: the second
--   node runs for the time of a new first sync.
-- * @reindex@: during a new first sync in place on the node that the
--   indexer runs, which deletes its blocks, whether that node still needs
--   @-reindex@ to download the chain again: @wanted@ from the change that
--   makes the new generation live, @started@ once the node answers after
--   a start with the option. Absent: no such sync, or it has ended. Not
--   with @new@. A start gives the option only while the field is
--   @wanted@: a second @-reindex@ would download the chain again from its
--   first block (Bitcoin Core and Bitcoin Cash Node both start over),
--   where a start without it goes on from where the node stopped.
--
-- A start acts only on the fields of 'actedOn'. A file that holds
-- another field, which a later version of the indexer writes, is
-- refused as made by a newer version: a program that read @hold@ and did
-- not act on it would prune the node behind a sync.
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
-- line would read as one with fewer fields, which may drop a sync that
-- runs or a network that the indexer turned off. A version that adds a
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
    Background (..),
    Reads (..),
    Offline (..),
    Reindex (..),
    reindexArguments,
    newModeFile,
    modeFilePath,
    actedOn,
    notActedOn,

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
    -- | the new first sync that runs beside the live generation, if any
    background :: !(Maybe Background),
    -- | whether a new first sync waits for the user's word
    waits :: !Bool,
    offline :: !Offline,
    -- | whether the node that the indexer runs needs @-reindex@, during a
    -- new first sync in place
    reindex :: !(Maybe Reindex)
  }
  deriving (Eq, Show)

-- | Where the node that the indexer runs stands with @-reindex@, during a
-- new first sync in place.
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

-- | A new first sync that builds a new generation beside the live one.
data Background = Background
  { -- | the generation that it builds
    new :: !Generation,
    -- | the node that it reads
    reads :: !Reads,
    -- | whether the live index prunes the first node no lower than the
    -- new generation has read
    hold :: !Bool
  }
  deriving (Eq, Show)

-- | The node that a new generation reads.
data Reads
  = -- | a second node, which runs for the time of the sync
    SecondNode
  | -- | the first node, the one of the live generation
    FirstNode
  deriving (Eq, Show)

-- | The nodes whose network the indexer turned off.
data Offline = Offline
  { first :: !Bool,
    second :: !Bool
  }
  deriving (Eq, Show)

-- | The mode file of the first start of wallet mode: the first
-- generation, and nothing else.
newModeFile :: Network -> Width -> ModeFile
newModeFile network width =
  ModeFile {network, width, live = firstGeneration, background = Nothing, waits = False, offline = Offline False False, reindex = Nothing}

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
knownFields = ["network", "width", "live", "reindex", "new", "reads", "hold", "waits", "offline"]

-- | The fields that a start of this version acts on. A later step adds
-- the field that it acts on, in the change that acts on it.
actedOn :: [String]
actedOn = ["network", "width", "live", "reindex", "offline"]

-- | The fields of a mode file that a start of this version does not act
-- on: see the head of the module.
notActedOn :: ModeFile -> [String]
notActedOn mode = [name | (name, _) <- fieldLines mode, name `notElem` actedOn]

-- | The text of a mode file: its first line, its fields, then its last
-- line.
renderModeFile :: ModeFile -> String
renderModeFile mode = unlines ([firstLine] <> map (\(name, value) -> name <> " " <> value) (fieldLines mode) <> [lastLine])

-- | The fields of a mode file, each a name and a value, in the order of
-- 'knownFields': an optional field only when it differs from its
-- absence, but @reads@, which is written with @new@ always.
fieldLines :: ModeFile -> [(String, String)]
fieldLines mode =
  [("network", mode.network.name), ("width", show (widthBits mode.width)), ("live", generationFolder mode.live)]
    <> maybe [] (\state -> [("reindex", reindexValue state)]) mode.reindex
    <> maybe [] backgroundLines mode.background
    <> [("waits", "word") | mode.waits]
    <> maybe [] (\value -> [("offline", value)]) (offlineValue mode.offline)
  where
    backgroundLines sync = [("new", generationFolder sync.new), ("reads", readsValue sync.reads)] <> [("hold", "on") | sync.hold]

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
  | -- | @reads@, @hold@ or @offline second@ without @new@
    NeedsNew !String
  | -- | @live@ and @new@ name one generation
    NewIsLive
  | -- | @reindex@ with @new@: a sync in place with one beside the index
    ReindexWithNew
  | -- | the file is there and cannot be read, with the reason of the
    -- system
    Unreadable !String
  | -- | A field that the parser reads and a start of this version does not
    -- act on ('notActedOn'): the start refuses it, not the parser.
    NotActedOn !String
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
  NeedsNew name -> "it has the field " <> name <> " without the field new"
  NewIsLive -> "its fields live and new name the same folder"
  ReindexWithNew -> "it has both the field reindex, of a new first sync in place, and the field new, of one beside the index"
  Unreadable why -> "it cannot be read: " <> why
  NotActedOn name -> "it has the field " <> name <> ", which a newer version of the indexer writes, and this version does not act on"
  where
    valuesOf = \case
      "network" -> "the name of a network, " <> oneOf (map (.name) knownNetworks)
      "width" -> oneOf ["48", "56", "64", "72", "80", "88", "96"]
      "reads" -> oneOf ["second", "first"]
      "hold" -> "on"
      "waits" -> "word"
      "reindex" -> oneOf ["wanted", "started"]
      "offline" -> oneOf ["first", "second", "first second"]
      -- live and new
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
  new <- optional "new" generationNamed
  reading <- optional "reads" (`lookup` [("second", SecondNode), ("first", FirstNode)])
  hold <- optional "hold" (exactly "on")
  waits <- optional "waits" (exactly "word")
  offline <- optional "offline" (`lookup` [("first", Offline True False), ("second", Offline False True), ("first second", Offline True True)])
  reindex <- optional "reindex" (`lookup` [(reindexValue state, state) | state <- [ReindexWanted, ReindexStarted]])
  when (isJust reindex && isJust new) (Left ReindexWithNew)
  background <- case new of
    Nothing -> Nothing <$ mapM_ (Left . NeedsNew) (["reads" | isJust reading] <> ["hold" | isJust hold] <> ["offline second" | maybe False (\nodes -> nodes.second) offline])
    Just generation
      | generation == live -> Left NewIsLive
      | otherwise -> Right (Just Background {new = generation, reads = fromMaybe SecondNode reading, hold = isJust hold})
  pure ModeFile {network, width, live, background, waits = isJust waits, offline = fromMaybe (Offline False False) offline, reindex}
  where
    addField seen line = case break (== ' ') line of
      (name, ' ' : value)
        | null name -> Left (BadLine line)
        | name `notElem` knownFields -> Left (UnknownField name)
        | Map.member name seen -> Left (FieldTwice name)
        | otherwise -> Right (Map.insert name value seen)
      _ -> Left (BadLine line)
    exactly word value = if value == word then Just () else Nothing

-- | A number written as 'show' writes it: no sign, no zero in front, no
-- space, so that each value has one text.
decimal :: String -> Maybe Int
decimal text = readMaybe text >>= \n -> if show n == text then Just n else Nothing

-- | The value of the field @reads@.
readsValue :: Reads -> String
readsValue = \case
  SecondNode -> "second"
  FirstNode -> "first"

-- | The value of the field @reindex@.
reindexValue :: Reindex -> String
reindexValue = \case
  ReindexWanted -> "wanted"
  ReindexStarted -> "started"

-- | The value of the field @offline@, when one node is off at least.
offlineValue :: Offline -> Maybe String
offlineValue = \case
  Offline True True -> Just "first second"
  Offline True False -> Just "first"
  Offline False True -> Just "second"
  Offline False False -> Nothing
