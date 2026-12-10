-- | The question before the first sync of wallet mode, for each kind of
-- node, the question of a node folder that holds the blocks of another,
-- and whether the indexer asks them.
module Haskoin.Indexer.Wallet.Mode.QuestionSpec (spec) where

import Data.List (isInfixOf)
import Data.Word (Word64)
import Haskoin.Indexer.Wallet.Mode.Question
import Test.Hspec

spec :: Spec
spec = do
  questionSpec
  newSyncSpec
  addSpec
  othersSpec
  askingSpec
  sizesSpec
  minutesSpec

-- | Two accounts of one wallet.
twoAccounts :: [String]
twoAccounts = ["wpkh 0d434833/84'/0'/0'", "tr 0d434833/86'/0'/0'"]

-- | The bytes of the whole chain: about 812 GB.
chainBytes :: Word64
chainBytes = 812345678901

questionSpec :: Spec
questionSpec = describe "the question before the first sync" $ do
  it "lists the accounts, says that the node of the indexer deletes each block once read, and what an account added later costs" $
    firstSyncQuestion QuestionFacts {accounts = twoAccounts, node = IndexersNode, chain = chainBytes}
      `shouldBe` "Wallet mode follows only these 2 accounts, and keeps the whole history of each:\n\
                 \  wpkh 0d434833/84'/0'/0'\n\
                 \  tr 0d434833/86'/0'/0'\n\
                 \The node deletes each block once the indexer has read it.\n\
                 \An account with transactions that you add after this first sync needs the whole chain downloaded again: about 812 GB, and as long as this first sync. An account never used can be added at any time.\n\
                 \Start the first sync with these 2 accounts? [y/N] "
  it "warns, on a node of the user's with prune=1, that the indexer deletes the blocks that the node keeps, for every program" $
    -- 9,876,543,210 bytes: about 10 GB
    firstSyncQuestion QuestionFacts {accounts = take 1 twoAccounts, node = PrunedNode "/data/bitcoin" 9876543210, chain = chainBytes}
      `shouldBe` "Wallet mode follows only this account, and keeps the whole history of it:\n\
                 \  wpkh 0d434833/84'/0'/0'\n\
                 \The node in /data/bitcoin keeps about 10 GB of blocks. Wallet mode deletes each block once it has read it; only a new download of the whole chain brings them back, and any other program that reads old blocks of this node stops working.\n\
                 \An account with transactions that you add after this first sync needs the whole chain downloaded again: about 812 GB, and as long as this first sync. An account never used can be added at any time.\n\
                 \Start the first sync with this account? [y/N] "
  it "says, on a node of the user's that keeps its blocks, that an account added later costs a read of the chain from it" $
    firstSyncText QuestionFacts {accounts = twoAccounts, node = KeptNode 50 80, chain = chainBytes}
      `shouldBe` "Wallet mode follows only these 2 accounts, and keeps the whole history of each:\n\
                 \  wpkh 0d434833/84'/0'/0'\n\
                 \  tr 0d434833/86'/0'/0'\n\
                 \An account with transactions that you add after this first sync needs the whole chain read again from your node: about 812 GB, about 50 to 80 minutes, during which hw cannot sync this wallet. An account never used can be added at any time.\n"
  it "says nothing of deleted blocks on a node of the user's that keeps its blocks" $
    ("delete" `isInfixOf` firstSyncQuestion QuestionFacts {accounts = twoAccounts, node = KeptNode 50 80, chain = chainBytes}) `shouldBe` False
  it "gives a read of 2 hours or more in hours, rounded out" $
    -- 150 minutes from 2 hours, 250 minutes to 5 hours
    firstSyncText QuestionFacts {accounts = take 1 twoAccounts, node = KeptNode 150 250, chain = chainBytes}
      `shouldBe` "Wallet mode follows only this account, and keeps the whole history of it:\n\
                 \  wpkh 0d434833/84'/0'/0'\n\
                 \An account with transactions that you add after this first sync needs the whole chain read again from your node: about 812 GB, about 2 to 5 hours, during which hw cannot sync this wallet. An account never used can be added at any time.\n"

newSyncSpec :: Spec
newSyncSpec = describe "the question before a new first sync" $ do
  it "lists the accounts, says that the node of the indexer downloads the chain again, and that hw cannot sync meanwhile" $
    newSyncQuestion QuestionFacts {accounts = twoAccounts, node = IndexersNode, chain = chainBytes}
      `shouldBe` "A new first sync reads the whole chain again, from its first block, for these 2 accounts:\n\
                 \  wpkh 0d434833/84'/0'/0'\n\
                 \  tr 0d434833/86'/0'/0'\n\
                 \The node of the indexer deletes its blocks, and needs the whole chain downloaded again: about 812 GB, and as long as the first sync.\n\
                 \Until it ends, hw cannot sync this wallet: the indexer answers as during its first sync.\n\
                 \Start a new first sync of these 2 accounts? [y/N] "
  it "tells the user, on a node of the user's with prune=1, to start the node again with -reindex" $
    newSyncText QuestionFacts {accounts = take 1 twoAccounts, node = PrunedNode "/data/bitcoin" 9876543210, chain = chainBytes}
      `shouldBe` "A new first sync reads the whole chain again, from its first block, for this account:\n\
                 \  wpkh 0d434833/84'/0'/0'\n\
                 \The node in /data/bitcoin has deleted old blocks: start it again with -reindex once the indexer runs. It needs the whole chain downloaded again: about 812 GB, and as long as the first sync.\n\
                 \Until it ends, hw cannot sync this wallet: the indexer answers as during its first sync.\n"
  it "says, on a node of the user's that keeps its blocks, that the sync is a read of the chain from it" $
    newSyncText QuestionFacts {accounts = take 1 twoAccounts, node = KeptNode 50 80, chain = chainBytes}
      `shouldBe` "A new first sync reads the whole chain again, from its first block, for this account:\n\
                 \  wpkh 0d434833/84'/0'/0'\n\
                 \The indexer reads the whole chain again from your node: about 812 GB, about 50 to 80 minutes.\n\
                 \Until it ends, hw cannot sync this wallet: the indexer answers as during its first sync.\n"
  it "names the option of the sync when it cannot ask" $
    cannotAskNewSync
      `shouldBe` "The indexer cannot ask whether to start a new first sync: its standard input is not a terminal. Start it once in a terminal to answer, or give --yes with --new-sync to say yes in advance."

addSpec :: Spec
addSpec = describe "the question of accounts that a later start adds" $ do
  it "lists the accounts followed and those added, says of each added one whether the index read blocks that paid it, that hw cannot sync a portfolio that holds a refused one, and the way out with its cost on the node of the indexer" $
    addQuestion AddFacts {followed = take 1 twoAccounts, added = [("tr 0d434833/86'/0'/0'", False), ("pkh 0d434833/44'/0'/0'", True)], sync = Just QuestionFacts {accounts = twoAccounts, node = IndexersNode, chain = chainBytes}, running = False}
      `shouldBe` "The index follows this account:\n\
                 \  wpkh 0d434833/84'/0'/0'\n\
                 \--descriptors adds these 2 accounts:\n\
                 \  tr 0d434833/86'/0'/0': the index lacks none of its history, and answers it whole at once.\n\
                 \  pkh 0d434833/44'/0'/0': the index read blocks that paid this account before it followed it, and refuses the addresses that they paid until a new first sync.\n\
                 \Until a new first sync, hw cannot sync a portfolio that holds an account whose addresses are refused: it says that its network is not synced. The accounts that the index follows already are answered as before.\n\
                 \A new first sync makes them exact: start the indexer again with --new-sync. The node of the indexer deletes its blocks, and needs the whole chain downloaded again: about 812 GB, and as long as the first sync.\n\
                 \Add these 2 accounts? [y/N] "
  it "says the cost of the way out on a node of the user's that keeps its blocks: a read of the chain from it" $
    addText AddFacts {followed = take 1 twoAccounts, added = [("pkh 0d434833/44'/0'/0'", True)], sync = Just QuestionFacts {accounts = twoAccounts, node = KeptNode 50 80, chain = chainBytes}, running = False}
      `shouldBe` "The index follows this account:\n\
                 \  wpkh 0d434833/84'/0'/0'\n\
                 \--descriptors adds this account:\n\
                 \  pkh 0d434833/44'/0'/0': the index read blocks that paid this account before it followed it, and refuses the addresses that they paid until a new first sync.\n\
                 \Until a new first sync, hw cannot sync a portfolio that holds an account whose addresses are refused: it says that its network is not synced. The accounts that the index follows already are answered as before.\n\
                 \A new first sync makes them exact: start the indexer again with --new-sync. The indexer reads the whole chain again from your node: about 812 GB, about 50 to 80 minutes.\n"
  it "tells, on a node of the user's with prune=1, to start the node again with -reindex for the way out" $
    addText AddFacts {followed = take 1 twoAccounts, added = [("pkh 0d434833/44'/0'/0'", True)], sync = Just QuestionFacts {accounts = twoAccounts, node = PrunedNode "/data/bitcoin" 9876543210, chain = chainBytes}, running = False}
      `shouldBe` "The index follows this account:\n\
                 \  wpkh 0d434833/84'/0'/0'\n\
                 \--descriptors adds this account:\n\
                 \  pkh 0d434833/44'/0'/0': the index read blocks that paid this account before it followed it, and refuses the addresses that they paid until a new first sync.\n\
                 \Until a new first sync, hw cannot sync a portfolio that holds an account whose addresses are refused: it says that its network is not synced. The accounts that the index follows already are answered as before.\n\
                 \A new first sync makes them exact: start the indexer again with --new-sync. The node in /data/bitcoin has deleted old blocks: start it again with -reindex once the indexer runs. It needs the whole chain downloaded again: about 812 GB, and as long as the first sync.\n"
  it "says nothing of refused addresses when the index lacks none of the history of the accounts added" $
    addText AddFacts {followed = twoAccounts, added = [("pkh 0d434833/44'/0'/0'", False)], sync = Nothing, running = False}
      `shouldBe` "The index follows these 2 accounts:\n\
                 \  wpkh 0d434833/84'/0'/0'\n\
                 \  tr 0d434833/86'/0'/0'\n\
                 \--descriptors adds this account:\n\
                 \  pkh 0d434833/44'/0'/0': the index lacks none of its history, and answers it whole at once.\n"
  it "asks, while a new first sync runs, to start it again with every account when an added account has a past, and says what it costs on the node of the indexer" $
    addQuestion AddFacts {followed = take 1 twoAccounts, added = [("pkh 0d434833/44'/0'/0'", True)], sync = Just QuestionFacts {accounts = twoAccounts, node = IndexersNode, chain = chainBytes}, running = True}
      `shouldBe` "The index follows this account:\n\
                 \  wpkh 0d434833/84'/0'/0'\n\
                 \--descriptors adds this account:\n\
                 \  pkh 0d434833/44'/0'/0': blocks that the index read paid this account, and the new first sync that runs cannot tell whether it has read them already.\n\
                 \To read their whole past, the new first sync starts again from its first block, with every account. The node of the indexer deletes its blocks, and needs the whole chain downloaded again: about 812 GB, and as long as the first sync.\n\
                 \Until it ends, hw cannot sync this wallet: the indexer answers as during its first sync.\n\
                 \Add this account, and start the new first sync again? [y/N] "
  it "says, while a new first sync runs, that it reads the whole history of an added account without a past, and does not start it again" $
    addQuestion AddFacts {followed = take 1 twoAccounts, added = [("pkh 0d434833/44'/0'/0'", False)], sync = Nothing, running = True}
      `shouldBe` "The index follows this account:\n\
                 \  wpkh 0d434833/84'/0'/0'\n\
                 \--descriptors adds this account:\n\
                 \  pkh 0d434833/44'/0'/0': the new first sync that runs reads its whole history.\n\
                 \Add this account? [y/N] "
  it "says, without a terminal, that an add that starts the new first sync again needs the terminal or the option of a new first sync" $
    cannotAskAddRunning
      `shouldBe` "The indexer cannot ask whether to add these accounts and start the new first sync again: its standard input is not a terminal. It goes on with the accounts that it follows. Start it once in a terminal to answer, or give --yes with --new-sync to say yes in advance."
  it "says, of accounts that --descriptors leaves out, that the index goes on following them, and how to drop them" $
    leftOutText twoAccounts
      `shouldBe` "--descriptors leaves out these 2 accounts, which the index follows:\n\
                 \  wpkh 0d434833/84'/0'/0'\n\
                 \  tr 0d434833/86'/0'/0'\n\
                 \The index goes on following them: an account cannot be removed from a wallet index. A new index of the other accounts, in another folder, leaves them out, and reads the whole chain.\n"
  it "goes on without the accounts when it cannot ask, and names the option that says yes" $
    cannotAskAdd
      `shouldBe` "The indexer cannot ask whether to add these accounts: its standard input is not a terminal. It goes on with the accounts that it follows. Start it once in a terminal to answer, or give --yes to say yes in advance."

othersSpec :: Spec
othersSpec = describe "a node folder that holds the blocks of another" $ do
  it "is named in the question before the first sync, with what holds it, and the warning that wallet mode deletes its blocks" $
    -- 9,876,543,210 bytes: about 10 GB
    firstSyncText QuestionFacts {accounts = take 1 twoAccounts, node = OthersFolder "/data/node" "the node of a whole index of haskoin-indexer" 9876543210, chain = chainBytes}
      `shouldBe` "Wallet mode follows only this account, and keeps the whole history of it:\n\
                 \  wpkh 0d434833/84'/0'/0'\n\
                 \The folder /data/node holds the node of a whole index of haskoin-indexer.\n\
                 \The node in /data/node keeps about 10 GB of blocks. Wallet mode deletes each block once it has read it; only a new download of the whole chain brings them back, and any other program that reads old blocks of this node stops working.\n\
                 \An account with transactions that you add after this first sync needs the whole chain downloaded again: about 812 GB, and as long as this first sync. An account never used can be added at any time.\n"
  it "has a question of its own at a later start, which names it and what holds it" $
    nodeFolderQuestion "/data/node" "the blocks of a node that haskoin-indexer did not start" 9876543210
      `shouldBe` "The folder /data/node holds the blocks of a node that haskoin-indexer did not start.\n\
                 \The node in /data/node keeps about 10 GB of blocks. Wallet mode deletes each block once it has read it; only a new download of the whole chain brings them back, and any other program that reads old blocks of this node stops working.\n\
                 \Run the node of wallet mode in this folder? [y/N] "
  it "names, when it cannot ask, the folder, what holds it and the bytes of its blocks, says that --yes does not answer, and what to do" $
    -- 9,876,543,210 bytes: about 10 GB
    cannotAskNodeFolder "/data/node" "the node of a whole index of haskoin-indexer" 9876543210
      `shouldBe` "The indexer cannot ask whether to run its node in /data/node, which holds the node of a whole index of haskoin-indexer: its standard input is not a terminal. The node would delete the blocks of that folder (about 10 GB). Only an answer at a terminal says yes to that; --yes does not. Start the indexer once in a terminal to answer, or give another folder for the node with --node-data, or none for the folder of the index."

askingSpec :: Spec
askingSpec = describe "whether the indexer asks a question" $ do
  it "asks on a terminal" $
    asking TerminalOrYes True False `shouldBe` Ask
  it "cannot ask without a terminal" $
    asking TerminalOrYes False False `shouldBe` CannotAsk
  it "does not ask when the option said yes, with or without a terminal" $
    map (\terminal -> asking TerminalOrYes terminal True) [True, False] `shouldBe` [Agreed, Agreed]
  it "asks a question that only the terminal answers on its terminal, also when the option said yes" $
    map (asking TerminalOnly True) [False, True] `shouldBe` [Ask, Ask]
  it "cannot ask a question that only the terminal answers without a terminal, also when the option said yes" $
    map (asking TerminalOnly False) [False, True] `shouldBe` [CannotAsk, CannotAsk]

sizesSpec :: Spec
sizesSpec = describe "a size in the question" $ do
  it "is less than 1 MB below half a megabyte" $
    sizeText 499999 `shouldBe` "less than 1 MB"
  it "is in megabytes, rounded to the nearest, below 1,000 of them" $
    -- 1,499,999 bytes to 1 MB, 1,500,000 to 2 MB
    map sizeText [1499999, 1500000] `shouldBe` ["about 1 MB", "about 2 MB"]
  it "is 1 GB, and not 1000 MB, when the megabytes round to 1,000" $
    sizeText 999600000 `shouldBe` "about 1 GB"
  it "is in gigabytes, rounded to the nearest, from 1,000 megabytes" $
    -- 812,345,678,901 bytes to 812 GB, 812,500,000,000 to 813 GB
    map sizeText [812345678901, 812500000000] `shouldBe` ["about 812 GB", "about 813 GB"]

minutesSpec :: Spec
minutesSpec = describe "the time of a read of the whole chain from a node that keeps its blocks" $ do
  it "is from the bytes at 490 MB/s to the bytes at 141 MB/s, in whole minutes rounded up" $
    -- 787,000,000,000 / 29,400,000,000 a minute = 26.8, so 27;
    -- / 8,460,000,000 a minute = 93.03, so 94
    keptMinutes 787000000000 `shouldBe` (27, 94)
  it "is none for a chain of no bytes" $
    keptMinutes 0 `shouldBe` (0, 0)
  it "is a minute or less in the question when the read takes a minute at most" $
    firstSyncText QuestionFacts {accounts = take 1 twoAccounts, node = KeptNode 1 1, chain = 5000000}
      `shouldBe` "Wallet mode follows only this account, and keeps the whole history of it:\n\
                 \  wpkh 0d434833/84'/0'/0'\n\
                 \An account with transactions that you add after this first sync needs the whole chain read again from your node: about 5 MB, a minute or less, during which hw cannot sync this wallet. An account never used can be added at any time.\n"
