{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module      : Haskoin.Indexer.Managed.Confine
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Stability   : experimental
-- Portability : Linux
--
-- The confinement of the node that the indexer runs: the paths that it
-- may reach, and what happens on a system that cannot confine it.
--
-- == The problem
--
-- The node talks to strangers on the network all day. A flaw of the node
-- that a peer finds would give the peer a program that runs as the user,
-- with every file of the user: the keys of a wallet, the files of
-- @~\/.ssh@, the user's own programs to change. The indexer starts that
-- node, so it can start it with less.
--
-- == The design
--
-- The node starts confined ("Haskoin.Indexer.Managed.Spawn"), by two
-- means of Linux that need no privilege:
--
-- * __Landlock__ lets it reach only the paths of a rule ('nodeRule'):
--   write in its own folder, where its blocks are too; read and run the
--   folders of the system ('systemFolders'); read @\/etc@, and the file
--   that @\/etc\/resolv.conf@ leads to, for the names of its peers; read
--   and run the program and its loader, and read its libraries, wherever
--   they are. The node of either mode has one folder: the indexer gives
--   it as @-datadir@ and @-blocksdir@. Landlock also keeps the node from
--   sending a signal to a process outside its confinement, and from
--   connecting to an abstract Unix socket outside it (ABI 6 and later).
-- * __A filter of system calls__ refuses it Unix sockets. Up to Landlock
--   ABI 8, Landlock does not restrict a connection to a Unix socket that
--   has a path. Through the bus of the user's session, which is one, the
--   user's service manager starts any command, outside the confinement.
--   The filter closes that door on every kernel; on ABI 9 and later,
--   Landlock closes it too. The nodes make such a socket for one thing
--   only: the cache of names of the C library, which answers the same
--   without it.
--
-- What is not confined: the network, which a node needs, to any port;
-- the memory and the processors; @\/proc@, which the node does not get
-- (its refused reads are extra seeds of its random numbers, and the
-- count of the processors, which the C library then takes from the
-- process's own set).
--
-- The paths of the rule come from the running machine, not from a layout
-- written here: the folder of the node, the program as the system finds
-- it, its loader as its ELF header names it ('elfInterpreter'), its
-- libraries as that loader lists them ('listedLibraries'), and the file
-- that @\/etc\/resolv.conf@ leads to. Only the names of the folders of the
-- system are fixed: those of the Filesystem Hierarchy Standard, which is
-- the layout of the common distributions, and the stores of Nix and Guix
-- ('systemFolders'); a folder that a system does not have is left out. A library outside them, as in a folder of a build of
-- the user's, gets a rule of its own, on the file alone.
--
-- == A system that cannot confine
--
-- Before each start, a probe asks the system ('probeHere'), in a child,
-- and 'systemOf' decides:
--
-- * The kernel gives no Landlock ('NoLandlock'): a kernel before Linux
--   5.13 or built without it (@ENOSYS@), Landlock not turned on at boot
--   (@EOPNOTSUPP@), or a filter of system calls around the indexer, as in
--   a container or a service, that refuses the question (@EPERM@,
--   @ENOSYS@) or ends the process that asks it (@SIGSYS@). The node starts
--   as before the confinement, and a line says so. The probe asks in a
--   child so that such a filter ends the child, not the indexer.
-- * The kernel gives Landlock, and a later call fails ('CannotConfine'),
--   in the probe or in the start: the node does not start, and the line
--   says why and names @--node@. A confinement that falls away on an
--   error would be none, and such an error is a defect of the rule on an
--   unusual system, which a user should see and report.
-- * The build has no filter for the processor ('Confines' with 'False'):
--   x86-64, AArch64 and 64-bit RISC-V have one. On another, the node is
--   confined by Landlock alone, and the line says that Unix sockets stay
--   open.
--
-- Rejected: a container for the node, which needs a runtime that the
-- indexer cannot assume; a wrapper program that confines and then runs
-- the node, whose death signal would follow the wrapper; and an option to
-- turn the confinement off, since a system that cannot confine is seen
-- and the node then starts as before.
--
-- A node of the user's, given with @--node@, is not the indexer's to
-- start, and is not confined by it.
module Haskoin.Indexer.Managed.Confine
  ( -- * What the system gives
    System (..),
    systemOf,
    probeSystem,
    describeSystem,

    -- * The rule of a node
    NodePaths (..),
    nodeRule,
    systemFolders,
    nodePaths,
    confinementFor,

    -- * The program and its libraries
    elfInterpreter,
    listedLibraries,
  )
where

import Control.Exception (Exception (..), IOException, throwIO, try)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Char8 qualified as C
import Data.List (find, isPrefixOf, nub)
import Data.Maybe (mapMaybe)
import Data.Text qualified as T
import Haskoin.Indexer.Managed.Spawn (Call (..), ConfineFailure (..), Confinement (..), Grant (..), How (..), Probe (..), Reach (..), probeHere)
import System.Directory (canonicalizePath)
import System.Exit (ExitCode (..))
import System.FilePath (splitDirectories)
import System.IO (IOMode (..), withBinaryFile)
import System.Posix.Signals (sigSYS)
import System.Process (CreateProcess (..), proc, readCreateProcessWithExitCode)

-- | What the system gives to confine a node: see the head of the module.
data System
  = -- | Landlock of this ABI, and whether the filter of Unix sockets
    -- comes with it: this build has one for some processors only
    Confines !Int !Bool
  | -- | no Landlock: the question of its ABI failed so; the node starts
    -- unconfined
    NoLandlock !How
  | -- | Landlock, but a later call failed so: the node does not start
    CannotConfine !Call !How
  deriving (Eq, Show)

-- | What the system gives, from what the probe found.
systemOf :: Probe -> System
systemOf probe = case probe.stopped of
  Just (Query, how) -> NoLandlock how
  Just (call, how) -> CannotConfine call how
  Nothing -> Confines probe.abi probe.filterBuilt

-- | Asks the system: 'probeHere', then 'systemOf'. Throws an 'IOError'
-- when it cannot make the child that it asks.
probeSystem :: IO System
probeSystem = systemOf <$> probeHere

-- | The line of the start of a node: how it is confined, or why it is
-- not. A line, not a warning, when it is confined; the program warns when
-- it is not.
describeSystem :: System -> String
describeSystem = \case
  Confines abi True -> "The node is confined: it may write only in its folder, read only there and in the folders of the system, and open no Unix socket (Landlock ABI " <> show abi <> ")."
  Confines abi False ->
    "The node is confined: it may write only in its folder, and read only there and in the folders of the system (Landlock ABI "
      <> show abi
      <> "). On this processor, the indexer has no filter of Unix sockets: through them, the node can still reach the services of this user's session."
  NoLandlock how -> "The node is not confined: this system does not give Landlock (" <> describeRefusal how <> "), and the node may read and write every file of this user."
  -- Not said: the start fails with this sentence
  CannotConfine call how -> "The node " <> drop (length ("it " :: String)) (displayException (ConfineFailure call how)) <> "."
  where
    describeRefusal = \case
      Refused why -> why
      Ended signal
        | signal == sigSYS -> "a filter of system calls ends a process that asks for it"
        | otherwise -> "the signal " <> show signal <> " ends a process that asks for it"

-- | The paths of the running machine that the rule of a node names, each
-- canonical: see 'nodePaths'.
data NodePaths = NodePaths
  { -- | the data folder of the node, which holds its blocks too
    folder :: !FilePath,
    -- | the program of the node
    program :: !FilePath,
    -- | the loader that the program names, if any
    loader :: !(Maybe FilePath),
    -- | the libraries that the loader finds for the program
    libraries :: ![FilePath],
    -- | the file that @\/etc\/resolv.conf@ leads to
    resolver :: !(Maybe FilePath)
  }
  deriving (Eq, Show)

-- | The folders of the system that a node reads and runs: its loader and
-- libraries, the C library's modules of names and locales, the zones of
-- time, and a shell for a @-blocknotify@ of the user's. Those of the
-- Filesystem Hierarchy Standard, and the stores of Nix and Guix, which
-- hold every program of NixOS and Guix System, with @\/bin\/sh@, and
-- whose files any user may read: they hold no secret by design. Not
-- @\/opt@ nor @\/usr\/local@ apart: @\/usr@ holds the second, and a
-- program in the first gets the rules of its own paths.
systemFolders :: [FilePath]
systemFolders = ["/usr", "/lib", "/lib32", "/lib64", "/libx32", "/bin", "/sbin", "/nix/store", "/gnu/store"]

-- | The rule of a node: see the head of the module. A loader or a library
-- in a folder of the system or in @\/etc@ needs no rule of its own.
nodeRule :: NodePaths -> [Grant]
nodeRule paths =
  [Grant paths.folder ReadWrite, Grant paths.program ReadRun]
    <> map (`Grant` ReadRun) systemFolders
    <> [Grant "/etc" ReadOnly]
    <> [Grant file ReadOnly | Just file <- [paths.resolver], elsewhere file]
    <> [Grant "/dev/null" ReadWrite, Grant "/dev/urandom" ReadOnly, Grant "/dev/random" ReadOnly]
    <> [Grant file ReadRun | Just file <- [paths.loader], elsewhere file]
    <> [Grant file ReadOnly | file <- nub paths.libraries, elsewhere file, Just file /= paths.loader]
  where
    elsewhere file = not (any (`holds` file) ("/etc" : systemFolders))
    holds folder file = splitDirectories folder `isPrefixOf` splitDirectories file

-- | The paths of the rule of a node, given its data folder and its
-- program, as this machine has them: see t'NodePaths'. The loader lists
-- the libraries with @--list@, as @ldd@ asks it, which runs no code of
-- the program; a loader that cannot list them gives none.
nodePaths :: FilePath -> FilePath -> IO NodePaths
nodePaths folder program = do
  folder' <- canonicalizePath folder
  program' <- canonicalizePath program
  -- The program headers of an ELF file come first; 64 KiB hold them
  start <- either (\(_ :: IOException) -> B.empty) id <$> try (withBinaryFile program' ReadMode (`B.hGet` 65536))
  loader <- traverse canonical (elfInterpreter start)
  libraries <- maybe (pure []) (`listedBy` program') loader
  resolver <- either (\(_ :: IOException) -> Nothing) Just <$> try (canonicalizePath "/etc/resolv.conf")
  pure NodePaths {folder = folder', program = program', loader, libraries, resolver}
  where
    canonical path = either (\(_ :: IOException) -> path) id <$> try (canonicalizePath path)
    listedBy loader program' = do
      answer <- try (readCreateProcessWithExitCode (proc loader ["--list", program']) {close_fds = True} "")
      case answer of
        Right (ExitSuccess, out, _) -> mapM canonical (listedLibraries out)
        Right _ -> pure []
        Left (_ :: IOException) -> pure []

-- | The confinement of a node on a system, given its data folder and its
-- program: 'Nothing' without Landlock. Throws a t'ConfineFailure' when
-- the system cannot confine it.
confinementFor :: System -> FilePath -> FilePath -> IO (Maybe Confinement)
confinementFor system folder program = case system of
  Confines abi filtered -> Just . Confinement abi filtered . nodeRule <$> nodePaths folder program
  NoLandlock _ -> pure Nothing
  CannotConfine call how -> throwIO (ConfineFailure call how)

-- | The loader that a program names in the head of its ELF file (the
-- segment @PT_INTERP@): 'Nothing' for a file that is not ELF, such as a
-- script, for a program linked statically, or for a loader past the
-- bytes given. ELF of 32 or 64 bits, in either order of bytes.
elfInterpreter :: ByteString -> Maybe FilePath
elfInterpreter bytes = do
  wide <- case (B.take 4 bytes, B.indexMaybe bytes 4) of
    ("\DELELF", Just 1) -> Just False
    ("\DELELF", Just 2) -> Just True
    _ -> Nothing
  little <- case B.indexMaybe bytes 5 of
    Just 1 -> Just True
    Just 2 -> Just False
    _ -> Nothing
  let field at size =
        let piece = B.take size (B.drop at bytes)
            ordered = if little then B.reverse piece else piece
         in if at >= 0 && B.length piece == size then Just (B.foldl' (\n byte -> n * 256 + fromIntegral byte) 0 ordered) else Nothing
      word = if wide then 8 else 4
  table <- field (if wide then 0x20 else 0x1C) word
  size <- field (if wide then 0x36 else 0x2A) 2
  count <- field (if wide then 0x38 else 0x2C) 2
  -- PT_INTERP is the type 3
  header <- find (\at -> field at 4 == Just 3) [table + i * size | i <- [0 .. count - 1]]
  offset <- field (header + if wide then 8 else 4) word
  length' <- field (header + if wide then 32 else 16) word
  let name = B.takeWhile (/= 0) (B.take length' (B.drop offset bytes))
  if offset >= 0 && not (B.null name) then Just (C.unpack name) else Nothing

-- | The files that a loader lists with @--list@: a line @NAME => PATH
-- (ADDRESS)@ for a library that it found, @PATH (ADDRESS)@ for itself,
-- and no path for the code of the kernel or for a library not found.
listedLibraries :: String -> [FilePath]
listedLibraries = mapMaybe (pathOf . T.strip . afterArrow) . T.lines . T.pack
  where
    afterArrow line = case T.breakOn " => " line of
      (whole, "") -> whole
      (_, arrowAndRest) -> T.drop (T.length " => ") arrowAndRest
    -- The address is the last part in brackets; a path may hold spaces
    pathOf text =
      let path = case T.breakOnEnd " (" text of
            ("", _) -> text
            (before, _) -> T.dropEnd (T.length " (") before
       in if "/" `T.isPrefixOf` path then Just (T.unpack path) else Nothing
