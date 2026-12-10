{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The claim of a node of the user's that wallet mode prunes: one node
-- that prunes on request serves one wallet index. The rule, the file of
-- the claim in the node's data folder, the check that the folder is the
-- node's, the claim in a scratch folder, also by two indexes at once,
-- and the lock that a running index holds on it.
module Haskoin.Indexer.Wallet.Node.ClaimSpec (spec) where

import Control.Concurrent.Async (concurrently)
import Control.Monad (forM)
import Data.ByteString qualified as B
import Data.Either (isRight)
import Data.Maybe (fromMaybe)
import Haskoin.Indexer.Managed.IndexId (IndexId, parseIndexId)
import Haskoin.Indexer.Node.Rpc (RpcAddress (..), newRpc)
import Haskoin.Indexer.Programs (freePort)
import Haskoin.Indexer.RegtestData (withFolderOf)
import Haskoin.Indexer.Wallet.Node.Calls (PruneAnswer (..), pruneTo)
import Haskoin.Indexer.Wallet.Node.Claim
import Haskoin.Indexer.Wallet.Node.Kind (NodeKind (..))
import System.Directory (createDirectory, listDirectory, removeFile)
import System.FilePath ((</>))
import System.IO (readFile')
import System.Posix.Files (setFileMode)
import Test.Hspec

spec :: Spec
spec = describe "the claim of a node of the user's" $ do
  ruleSpec
  fileSpec
  refusalSpec
  folderSpec
  claimSpec
  holdSpec
  pruneSpec

-- | The id of this index, and of another.
thisIndex, otherIndex :: IndexId
thisIndex = fromMaybe (error "the id of an index") (parseIndexId "5f0c2b7e9a14d3c68e21f0a4b7d95c3e")
otherIndex = fromMaybe (error "the id of an index") (parseIndexId "0a1b2c3d4e5f60718293a4b5c6d7e8f9")

-- | A node of the user's in a folder, for this index.
placeIn :: FilePath -> ClaimPlace
placeIn folder = ClaimPlace {folder, index = thisIndex}

-- | The sentence that refuses the node in a folder that the other index
-- claimed.
otherIndexSentence :: FilePath -> String
otherIndexSentence folder =
  "The node in " <> folder <> " deletes its blocks on request (prune=1), and serves the wallet index 0a1b2c3d4e5f60718293a4b5c6d7e8f9: its file " <> folder <> "/indexer-wallet says so. Such a node serves one wallet index only: each index deletes the blocks that it has read, which another may not have read yet. Give this index a node that keeps its blocks (no prune setting), which serves any number of indexes, or another node. If the index 0a1b2c3d4e5f60718293a4b5c6d7e8f9 is deleted, or follows another node now, delete " <> folder <> "/indexer-wallet to free this node: the file index-id in the folder of an index holds its id."

-- | The sentence that refuses the node in a folder whose file the indexer
-- may not read.
cannotOpenSentence :: FilePath -> String
cannotOpenSentence folder =
  "The indexer cannot open " <> folder <> "/indexer-wallet (Permission denied), the file that names the wallet index that the node in " <> folder <> " serves. Make it readable to the indexer, or, if no other wallet index follows this node, delete it to free the node."

-- | The sentence that refuses a copy of this index on the node in a
-- folder, while this index runs there.
copySentence :: FilePath -> String
copySentence folder =
  "A copy of this wallet index runs on the node in " <> folder <> ": the copy has the same id, which " <> folder <> "/indexer-wallet names. The node deletes its blocks on request (prune=1), and two copies would each delete the blocks that they have read, which the other may not have read yet. Stop the other copy first, or give this one a node that keeps its blocks (no prune setting)."

-- | The sentence that refuses the node in a folder whose file of the
-- claim is gone, while another process locks the folder: another index
-- or a copy of this one.
goneSentence :: FilePath -> String
goneSentence folder =
  "Another wallet index runs on the node in " <> folder <> ", or a copy of this one. The node deletes its blocks on request (prune=1), and two indexes would each delete the blocks that they have read, which the other may not have read yet. Stop the other first, or give this one a node that keeps its blocks (no prune setting)."

-- | The end of the sentences of a node that cannot be claimed.
unclaimedEnd :: String
unclaimedEnd = "The indexer prunes a node of --node only once it has noted there that the node serves this index, so that no other wallet index prunes it. Give --node the data folder of a node on this machine, in which the indexer can write, or give the index a node that keeps its blocks (no prune setting)."

ruleSpec :: Spec
ruleSpec = describe "the rule" $ do
  it "never prunes a node that keeps its blocks, and claims nothing of it" $
    map (`rightNeeded` KeepsBlocks) [Nothing, Just (placeIn "/data/node")] `shouldBe` [Given NoPrune, Given NoPrune]
  it "prunes the node that the indexer runs with no claim: its node file names its index" $
    rightNeeded Nothing PrunesByHand `shouldBe` Given IndexersNode
  it "claims a node of the user's that prunes on request before it prunes it" $
    rightNeeded (Just (placeIn "/data/node")) PrunesByHand `shouldBe` ToClaim ClaimPlace {folder = "/data/node", index = thisIndex}

fileSpec :: Spec
fileSpec = describe "the file indexer-wallet" $ do
  it "is in the node's data folder" $
    claimPath "/data/node" `shouldBe` "/data/node/indexer-wallet"
  it "names the index on one line, as the node file of a wallet index does" $
    renderClaim thisIndex `shouldBe` "index 5f0c2b7e9a14d3c68e21f0a4b7d95c3e\n"
  it "leaves the node free when it is not there" $
    claimState thisIndex Nothing `shouldBe` Free
  it "gives the node to this index when it names it" $
    claimState thisIndex (Just "index 5f0c2b7e9a14d3c68e21f0a4b7d95c3e\n") `shouldBe` Ours
  it "gives the node to another index when it names another" $
    claimState thisIndex (Just "index 0a1b2c3d4e5f60718293a4b5c6d7e8f9\n") `shouldBe` Others otherIndex
  it "names no index when it is empty, holds another line, an id that is not one, or two lines" $
    map (claimState thisIndex . Just) ["", "pid 12\n", "index zz\n", "index 5f0c2b7e9a14d3c68e21f0a4b7d95c3e\nindex 0a1b2c3d4e5f60718293a4b5c6d7e8f9\n"]
      `shouldBe` [NamesNone, NamesNone, NamesNone, NamesNone]
  it "names this index when its line ends with CR LF, has spaces and a tab around its words, or an empty line after it" $
    map (claimState thisIndex . Just) ["index 5f0c2b7e9a14d3c68e21f0a4b7d95c3e\r\n", "  index \t5f0c2b7e9a14d3c68e21f0a4b7d95c3e  \n", "index 5f0c2b7e9a14d3c68e21f0a4b7d95c3e\n\n"]
      `shouldBe` [Ours, Ours, Ours]

refusalSpec :: Spec
refusalSpec = describe "the refusal of a node" $ do
  it "refuses no node that is free or this index's" $
    map (claimRefusal "/data/node") [Free, Ours] `shouldBe` [Nothing, Nothing]
  it "names the folder, the other index, and how to free the node, when another index claimed it" $
    claimRefusal "/data/node" (Others otherIndex) `shouldBe` Just (otherIndexSentence "/data/node")
  it "says how to free the node when its file names no index" $
    claimRefusal "/data/node" NamesNone
      `shouldBe` Just "The node in /data/node deletes its blocks on request (prune=1), and its file /data/node/indexer-wallet, which names the wallet index that the node serves, names none. Such a node serves one wallet index only: each index deletes the blocks that it has read, which another may not have read yet. Give this index a node that keeps its blocks (no prune setting), which serves any number of indexes, or another node. If no other wallet index follows this node, delete /data/node/indexer-wallet to free it."
  it "names the file and the reason when its file cannot be opened, and says what to do about the file" $
    claimRefusal "/data/node" (CannotOpen "Permission denied")
      `shouldBe` Just (cannotOpenSentence "/data/node")

folderSpec :: Spec
folderSpec = describe "the folder of a node" $ do
  it "is the node's when its RPC is on the loopback and it writes its log in the folder of its network" $
    map (\host -> folderRefusal host "/data/node" "/data/node/regtest" "/data/node/regtest/debug.log") ["127.0.0.1", "localhost", "::1"]
      `shouldBe` [Nothing, Nothing, Nothing]
  it "cannot be known as the node's when its RPC is on another address" $
    folderRefusal "192.0.2.7" "/data/node" "/data/node/regtest" "/data/node/regtest/debug.log"
      `shouldBe` Just ("The node's RPC is at 192.0.2.7, which is not an address of the loopback (localhost, 127.0.0.1 or ::1): the indexer cannot know that the node runs on this machine, and note in its data folder that the node serves this index. " <> unclaimedEnd)
  it "is not the node's when the node writes its log in another folder" $
    folderRefusal "127.0.0.1" "/data/node" "/data/node/regtest" "/data/other/regtest/debug.log"
      `shouldBe` Just ("The node that answers writes its log in /data/other/regtest, not in /data/node/regtest: /data/node is not its data folder, and the indexer cannot note there that the node serves this index. " <> unclaimedEnd)

claimSpec :: Spec
claimSpec = describe "a claim" $ do
  it "writes the file in a free node's folder, and no other file" $
    withFolderOf [] $ \folder -> do
      claimed <- claimNode (placeIn folder)
      (,,) (isRight claimed) <$> readFile' (folder </> "indexer-wallet") <*> listDirectory folder
        `shouldReturn` (True, "index 5f0c2b7e9a14d3c68e21f0a4b7d95c3e\n", ["indexer-wallet"])
  it "holds again on a node that it claimed, and leaves the file as it is" $
    withFolderOf [] $ \folder -> do
      _ <- claimNode (placeIn folder)
      again <- claimNode (placeIn folder)
      (,) (isRight again) <$> readFile' (folder </> "indexer-wallet")
        `shouldReturn` (True, "index 5f0c2b7e9a14d3c68e21f0a4b7d95c3e\n")
  it "refuses a node that another index claimed, and leaves its file as it is" $
    withFolderOf [] $ \folder -> do
      writeFile (folder </> "indexer-wallet") "index 0a1b2c3d4e5f60718293a4b5c6d7e8f9\n"
      refused <- claimNode (placeIn folder)
      (,) (either Just (const Nothing) refused) <$> readFile' (folder </> "indexer-wallet")
        `shouldReturn` (Just (otherIndexSentence folder), "index 0a1b2c3d4e5f60718293a4b5c6d7e8f9\n")
  it "says how to free the node when its file holds bytes that are no text" $
    withFolderOf [] $ \folder -> do
      -- A zero byte, the byte 255 and a line end: no text in UTF-8
      B.writeFile (folder </> "indexer-wallet") (B.pack [0, 255, 10])
      refused <- claimNode (placeIn folder)
      either Just (const Nothing) refused
        `shouldBe` Just ("The node in " <> folder <> " deletes its blocks on request (prune=1), and its file " <> folder <> "/indexer-wallet, which names the wallet index that the node serves, names none. Such a node serves one wallet index only: each index deletes the blocks that it has read, which another may not have read yet. Give this index a node that keeps its blocks (no prune setting), which serves any number of indexes, or another node. If no other wallet index follows this node, delete " <> folder <> "/indexer-wallet to free it.")
  it "refuses a node whose file it may not read, and leaves the file as it is" $
    withFolderOf [] $ \folder -> do
      let file = folder </> "indexer-wallet"
      writeFile file "index 0a1b2c3d4e5f60718293a4b5c6d7e8f9\n"
      setFileMode file 0
      refused <- claimNode (placeIn folder)
      setFileMode file 0o600
      (,) (either Just (const Nothing) refused) <$> readFile' file
        `shouldReturn` (Just (cannotOpenSentence folder), "index 0a1b2c3d4e5f60718293a4b5c6d7e8f9\n")
  it "gives the node to one index only when two claim it at the same moment, 50 times out of 50" $ do
    rounds <- forM [1 :: Int .. 50] $ \_ -> withFolderOf [] $ \folder -> do
      (one, other) <- concurrently (claimNode (placeIn folder)) (claimNode ClaimPlace {folder, index = otherIndex})
      written <- readFile' (folder </> "indexer-wallet")
      -- The winner is the index that the file names
      let winner = if written == "index 5f0c2b7e9a14d3c68e21f0a4b7d95c3e\n" then [isRight one, isRight other] else [isRight other, isRight one]
      pure (winner, written `elem` ["index 5f0c2b7e9a14d3c68e21f0a4b7d95c3e\n", "index 0a1b2c3d4e5f60718293a4b5c6d7e8f9\n"])
    rounds `shouldBe` replicate 50 ([True, False], True)
  it "refuses a folder in which it cannot write, and writes nothing there" $
    withFolderOf [] $ \scratch -> do
      let folder = scratch </> "node"
      createDirectory folder
      -- Read and search, no write
      setFileMode folder 0o555
      refused <- claimNode (placeIn folder)
      setFileMode folder 0o755
      let sentence = either id (const "") refused
          start = "The indexer cannot write " <> folder <> "/indexer-wallet ("
          end = "), where it notes which wallet index the node in " <> folder <> " serves. " <> unclaimedEnd
      (,,) (take (length start) sentence) (drop (length sentence - length end) sentence) <$> listDirectory folder
        `shouldReturn` (start, end, [])
  it "is refused by the check before the question in a folder in which it cannot write" $
    withFolderOf [] $ \scratch -> do
      let folder = scratch </> "node"
      createDirectory folder
      setFileMode folder 0o555
      refused <- peekClaim (placeIn folder)
      setFileMode folder 0o755
      refused `shouldBe` Just ("The indexer cannot write in " <> folder <> ", where it notes which wallet index the node serves. " <> unclaimedEnd)
  it "is refused by the check before the question when its file may not be read" $
    withFolderOf [] $ \folder -> do
      let file = folder </> "indexer-wallet"
      writeFile file "index 5f0c2b7e9a14d3c68e21f0a4b7d95c3e\n"
      setFileMode file 0
      refused <- peekClaim (placeIn folder)
      setFileMode file 0o600
      refused `shouldBe` Just (cannotOpenSentence folder)
  it "is not made by the check before the question, which refuses a node that another index claimed" $
    withFolderOf [] $ \folder -> do
      free <- peekClaim (placeIn folder)
      untouched <- listDirectory folder
      writeFile (folder </> "indexer-wallet") "index 0a1b2c3d4e5f60718293a4b5c6d7e8f9\n"
      taken <- peekClaim (placeIn folder)
      (free, untouched, taken) `shouldBe` (Nothing, [], Just (otherIndexSentence folder))

holdSpec :: Spec
holdSpec = describe "the lock of a running index on its claim" $ do
  -- Two homes: the lock of the node's folder refuses, as for two users
  it "refuses a copy of the index, which has the same id, while the index holds its claim" $
    withNode $ \folder running copy -> do
      first <- claimedPlace <<$>> claimHeld noLog running (placeIn folder)
      second <- claimedPlace <<$>> claimHeld noLog copy (placeIn folder)
      (first, second) `shouldBe` (Right (placeIn folder), Left (copySentence folder))
  it "takes its own claim again after a restart of the node, with no refusal" $
    withNode $ \folder running _ -> do
      first <- claimedPlace <<$>> claimHeld noLog running (placeIn folder)
      again <- claimedPlace <<$>> claimHeld noLog running (placeIn folder)
      (first, again) `shouldBe` (Right (placeIn folder), Right (placeIn folder))
  it "leaves the file of the claim as it was" $
    withNode $ \folder running _ -> do
      Right _ <- claimNode (placeIn folder)
      _ <- holdClaim noLog running (placeIn folder)
      readFile' (folder </> "indexer-wallet") `shouldReturn` "index 5f0c2b7e9a14d3c68e21f0a4b7d95c3e\n"
  it "refuses a copy of the index while the index runs, after the user deleted the file of the claim" $
    withNode $ \folder running copy -> do
      Right _ <- claimHeld noLog running (placeIn folder)
      removeFile (folder </> "indexer-wallet")
      claimedPlace <<$>> claimHeld noLog copy (placeIn folder) `shouldReturn` Left (goneSentence folder)
  it "refuses a copy of the index while the index runs, after the user deleted the file of the claim and the index wrote it again" $
    withNode $ \folder running copy -> do
      Right _ <- claimHeld noLog running (placeIn folder)
      removeFile (folder </> "indexer-wallet")
      -- The next prune of the running index writes the file again
      Right _ <- claimNode (placeIn folder)
      claimedPlace <<$>> claimHeld noLog copy (placeIn folder) `shouldReturn` Left (copySentence folder)
  it "writes no file of another index while the index runs, after the user deleted the file of the claim" $
    withNode $ \folder running other -> do
      Right _ <- claimHeld noLog running (placeIn folder)
      removeFile (folder </> "indexer-wallet")
      _ <- claimHeld noLog other ClaimPlace {folder, index = otherIndex}
      listDirectory folder `shouldReturn` []
  it "refuses another index that runs on the node with the sentence of its file" $
    withNode $ \folder running other -> do
      Right _ <- claimHeld noLog other ClaimPlace {folder, index = otherIndex}
      claimedPlace <<$>> claimHeld noLog running (placeIn folder) `shouldReturn` Left (otherIndexSentence folder)
  it "lets one copy of two run when both start at the same moment, 50 times out of 50" $ do
    rounds <- forM [1 :: Int .. 50] $ \_ -> withNode $ \folder running copy -> do
      (one, other) <- concurrently (claimHeld noLog running (placeIn folder)) (claimHeld noLog copy (placeIn folder))
      pure (length (filter isRight [one, other]))
    rounds `shouldBe` replicate 50 1
  where
    noLog _ = pure ()
    (<<$>>) = fmap . fmap
    -- A node's folder, and the holds of two indexes with two homes
    withNode run = withFolderOf [] $ \scratch -> do
      let folder = scratch </> "node"
      createDirectory folder
      running <- newClaimHold (scratch </> "home" </> "locks")
      copy <- newClaimHold (scratch </> "home-of-the-copy" </> "locks")
      run folder running copy

pruneSpec :: Spec
pruneSpec = describe "a prune" $ do
  -- The node's RPC is a port where nothing answers: a call would fail
  it "does not ask a node of the user's that another index claimed since this one did: it refuses with the sentence of the claim" $
    withFolderOf [] $ \folder -> do
      Right claim <- claimNode (placeIn folder)
      writeFile (folder </> "indexer-wallet") "index 0a1b2c3d4e5f60718293a4b5c6d7e8f9\n"
      rpc <- nowhere folder
      pruneTo (UsersNode claim) rpc 10 `shouldReturn` NotClaimed (otherIndexSentence folder)
  it "claims again a node of the user's whose file was deleted, then asks the node" $
    withFolderOf [] $ \folder -> do
      Right claim <- claimNode (placeIn folder)
      removeFile (folder </> "indexer-wallet")
      rpc <- nowhere folder
      answer <- pruneTo (UsersNode claim) rpc 10
      -- The call fails: nothing answers on the port
      let asked = case answer of
            CallFailed _ -> True
            _ -> False
      (,) asked <$> readFile' (folder </> "indexer-wallet") `shouldReturn` (True, "index 5f0c2b7e9a14d3c68e21f0a4b7d95c3e\n")
  it "does not ask a node that keeps its blocks" $
    withFolderOf [] $ \folder -> do
      rpc <- nowhere folder
      pruneTo NoPrune rpc 10 `shouldReturn` NotClaimed "The node keeps its blocks: the indexer does not prune it."
  where
    nowhere folder = do
      port <- freePort
      newRpc RpcAddress {host = "127.0.0.1", port, user = Just ("user", "password")} (folder </> ".cookie")
