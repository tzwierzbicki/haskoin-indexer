-- | What the first build reads of the machine: the sizes of the files
-- of @\/proc@, the control group of the process, and the budget of the
-- steps.
module Haskoin.Indexer.Build.MachineSpec (spec) where

import Haskoin.Indexer.Build.Machine
import Test.Hspec

spec :: Spec
spec = do
  describe "budgetOf" $ do
    it "gives half of the memory that the system has available, without a setting" $
      budgetOf Nothing 1000 8000 `shouldBe` 4000
    it "gives the memory of the setting less what the build holds after its map" $
      -- 5,000 − 1,200
      budgetOf (Just 5000) 1200 8000 `shouldBe` 3800
    it "gives the whole setting when the process gave memory back during the map" $
      budgetOf (Just 5000) (-300) 8000 `shouldBe` 5000
    it "gives no memory when the map holds more than the setting" $
      budgetOf (Just 1000) 1200 8000 `shouldBe` 0

  describe "kibField" $ do
    it "gives a size of /proc in bytes: 1,234 kB are 1,263,616 bytes" $
      -- 1,234 × 1,024
      kibField "VmRSS" "Name:\tx\nVmRSS:\t    1234 kB\nVmHWM:\t 99 kB\n" `shouldBe` Just 1263616
    it "gives nothing for a field that the file does not have" $
      kibField "MemAvailable" "MemTotal: 10 kB\nMemFree: 5 kB\n" `shouldBe` Nothing
    it "does not take a field whose name starts with the name" $
      kibField "Mem" "MemTotal: 10 kB\n" `shouldBe` Nothing

  describe "controlGroup" $ do
    it "gives the path of the line of version 2" $
      controlGroup "0::/user.slice/user-1000.slice/run-1.scope\n" `shouldBe` Just "/user.slice/user-1000.slice/run-1.scope"
    it "gives nothing for the lines of version 1 alone" $
      controlGroup "12:memory:/user.slice\n11:cpu:/user.slice\n" `shouldBe` Nothing

  describe "groupsAbove" $ do
    it "gives a group and each group above it, without the root" $
      groupsAbove "/user.slice/user-1000.slice/run-1.scope" `shouldBe` ["/user.slice/user-1000.slice/run-1.scope", "/user.slice/user-1000.slice", "/user.slice"]
    it "gives no group for the root" $
      groupsAbove "/" `shouldBe` []
