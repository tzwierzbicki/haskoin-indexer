{-# LANGUAGE OverloadedStrings #-}

-- | The addresses of the chains of an account, against the nodes.
--
-- The addresses of Bitcoin are those that @deriveaddresses@ of Bitcoin
-- Core 32.1 gives each descriptor on a scratch node of its network, and
-- each script the one that @validateaddress@ gives its address. Bitcoin
-- Cash Node 29.2.0 has no @deriveaddresses@: its addresses are those that
-- its @validateaddress@ gives for the legacy addresses that Bitcoin Core
-- derives from the same key, with their scripts; the first one of
-- regtest is also the one that @hw@ gives its account. The addresses of
-- BIP 49, BIP 84 and SLIP-132 are those of their documents. Each address
-- key is the first 12 bytes of the SHA-256 of its script, by Python's
-- hashlib.
module Haskoin.Indexer.Wallet.DeriveSpec (spec) where

import Haskoin.Address (addrToText, scriptToAddressBS)
import Haskoin.Indexer.Hex (hex)
import Haskoin.Indexer.Wallet.Derive
import Haskoin.Indexer.Wallet.Descriptor (Branch (..), Descriptor)
import Haskoin.Indexer.Wallet.TestKeys
import Haskoin.Network.Constants (bch, bchRegTest, btc, btcRegTest)
import Haskoin.Util (eitherToMaybe)
import Test.Hspec

spec :: Spec
spec = do
  describe "chainScript" $ do
    bitcoinCore
    documents
    bitcoinCashNode
    it "gives no script at an index with the hard bit, past the last of a chain" $
      chainScript (chainOf Receiving testWpkh) 0x80000000 `shouldBe` Nothing
  describe "chainAddressKey" $ do
    it "gives the address key of a wpkh address" $
      -- SHA-256 of 0014f083e85b0af2c8474fc8d3b42d2ff01a358bdb04
      chainAddressKey btcRegTest (chainOf Receiving testWpkh) 0 `shouldBe` Just "808973ea89640479adc237e9"
    it "gives the address key of a pkh address" $
      -- SHA-256 of 76a914e4a8e4161606ee0ad6ac5cf3a7490d4bc4e733ba88ac
      chainAddressKey btcRegTest (chainOf Receiving testPkh) 0 `shouldBe` Just "0d42127812623bb8df15c723"
    it "gives the address key of a sh(wpkh) address" $
      -- SHA-256 of a914336caa13e08b96080a32b5d818d59b4ab3b3674287
      chainAddressKey btcRegTest (chainOf Receiving bip49) 0 `shouldBe` Just "7f6dfeef8751e5aec43c801c"
    it "gives the address key of a pkh address on Bitcoin Cash" $
      -- SHA-256 of 76a9149fbff69e7f32cd79b225bedfa8be1db11816ffbf88ac
      chainAddressKey bch (chainOf Receiving cashPkh) 0 `shouldBe` Just "6e3a16ec107516029371158e"
  describe "addressKeys" $ do
    it "gives the keys of a range, each with its index, in the order of the indexes" $
      addressKeys btcRegTest (chainOf Receiving testWpkh) 0 2
        `shouldBe` [(0, "808973ea89640479adc237e9"), (1, "47fb1eb222594753ecc36d96"), (2, "7b84e0f901c9186fd0327d72")]
    it "stops a range at the last index of a chain, 2147483647" $
      map fst (addressKeys btcRegTest (chainOf Receiving testWpkh) 2147483646 4294967295) `shouldBe` [2147483646, 2147483647]
    it "gives nothing for a range whose first index is past its last" $
      addressKeys btcRegTest (chainOf Receiving testWpkh) 5 4 `shouldBe` []

-- | The accounts of the wallet of hw and of the BIPs, as descriptors.
testPkh, testWpkh, bip49, mainPkh, mainWpkh, mainShWpkh, bip84, cashPkh, cashRegtestPkh :: Descriptor
testPkh = parsed btcRegTest ("pkh([0d434833/44h/1h/0h]" <> testPkhKey <> "/<0;1>/*)")
testWpkh = parsed btcRegTest ("wpkh([0d434833/84h/1h/0h]" <> testWpkhKey <> "/<0;1>/*)")
bip49 = parsed btcRegTest bip49Upub
mainPkh = parsed btc ("pkh([0d434833/44h/0h/0h]" <> mainPkhKey <> "/<0;1>/*)")
mainWpkh = parsed btc ("wpkh([0d434833/84h/0h/0h]" <> mainWpkhKey <> "/<0;1>/*)")
mainShWpkh = parsed btc ("sh(wpkh([0d434833/84h/0h/0h]" <> mainWpkhKey <> "/<0;1>/*))")
bip84 = parsed btc bip84Zpub
cashPkh = parsed bch ("pkh([0d434833/44h/145h/0h]" <> cashPkhKey <> "/<0;1>/*)")
cashRegtestPkh = parsed bchRegTest ("pkh([0d434833/44h/1h/0h]" <> testPkhKey <> "/<0;1>/*)")

bitcoinCore :: Spec
bitcoinCore = do
  it "derives the receiving addresses of Bitcoin Core for pkh on the test networks" $
    map (chainScript (chainOf Receiving testPkh)) [0, 1, 2]
      `shouldBe` map
        (Just . hex)
        [ "76a914e4a8e4161606ee0ad6ac5cf3a7490d4bc4e733ba88ac", -- n2MzgYLaqbLDxZQsJpJHBJsn4mchseuwCa
          "76a9145c08c471919eb8264068ba53f96f6031948a396288ac", -- mouaxsMzsP1VjWDTX5G5LmHeGvg4Su1z4D
          "76a91444220ed08c9e02c2ffcb7ce3e06c4774b5e6764388ac" -- mmjD3UqYBe8GC2riDhKKprhctke3hv5ReX
        ]
  it "derives the change addresses of Bitcoin Core for pkh on the test networks" $
    map (chainScript (chainOf Change testPkh)) [0, 1, 2]
      `shouldBe` map
        (Just . hex)
        [ "76a914ba745f2294c98b2def9741443b7ecad9155856dd88ac", -- mxWqPNnkbKpKMxFnD21EM4nUiCKBhxjDNh
          "76a9149d140e717448f069b51c83a1b9c0917fc3e37ff488ac", -- muqWQiUCDkETVxQfMqStLy43CnTBPcdtiz
          "76a914711d2a64da8964d5857f8db310ca55c087b4e04888ac" -- mqq3bC7PR3EpD6u9MreLZ3PN1utb9BoKuP
        ]
  it "derives the receiving addresses of Bitcoin Core for wpkh on regtest" $
    map (chainScript (chainOf Receiving testWpkh)) [0, 1, 2]
      `shouldBe` map
        (Just . hex)
        [ "0014f083e85b0af2c8474fc8d3b42d2ff01a358bdb04", -- bcrt1q7zp7skc27tyywn7g6w6z6tlsrg6chkcyt8s073
          "001469c1498f33bfad30562fa3340f909bd2ac33eaa9", -- bcrt1qd8q5nrenh7knq4305v6qlyym62kr864fgetl2k
          "00146da166411e5fc3dc6d8a24a2290beabdff1d1c18" -- bcrt1qdkskvsg7tlpacmv2yj3zjzl2hhl368qcvkd3py
        ]
  it "derives the change addresses of Bitcoin Core for wpkh on regtest" $
    map (chainScript (chainOf Change testWpkh)) [0, 1, 2]
      `shouldBe` map
        (Just . hex)
        [ "0014ccc608ba6f70809af54f9f0b4236984a907ff94a", -- bcrt1qenrq3wn0wzqf4a20nu95yd5cf2g8l722s9a8fw
          "001455ebc4eeebec1ba4419a909ee37db04ac5c38298", -- bcrt1q2h4ufmhtasd6gsv6jz0wxldsftzu8q5clpjuf3
          "00143364d05e757fde4e9327bd8cf623c30e9f9dde20" -- bcrt1qxdjdqhn40l0yaye8hkx0vg7rp60emh3qyj6lsy
        ]
  it "derives the addresses of Bitcoin Core at index 100000, the end of the first window, of both chains" $
    (chainScript (chainOf Receiving testWpkh) 100000, chainScript (chainOf Change testWpkh) 100000)
      `shouldBe` ( Just (hex "001436b1b1f380410f955abb260313b48f97a7323b1b"), -- bcrt1qx6cmruuqgy8e2k4mycp38dy0j7nnywcmcgltcy
                   Just (hex "00142223fe863af2a8821f16be9625acb06fd2475cf3") -- bcrt1qyg3lap36725gy8ckh6tztt9sdlfywh8np249dc
                 )
  it "derives the addresses of Bitcoin Core at index 2147483647, the last of a chain, of both chains" $
    (chainScript (chainOf Receiving testWpkh) 2147483647, chainScript (chainOf Change testWpkh) 2147483647)
      `shouldBe` ( Just (hex "00145c4711e5201a7b60410129cce0ebcb7bfbd81051"), -- bcrt1qt3r3refqrfakqsgp98xwp67t00aasyz3wnt6cy
                   Just (hex "0014dcd66ff9f5c3ddfac0e69e800ec450cd11c4206f") -- bcrt1qmntxl704c0wl4s8xn6qqa3zse5guggr0fzxe5t
                 )
  it "derives the receiving addresses of Bitcoin Core for sh(wpkh) on the test networks" $
    map (chainScript (chainOf Receiving bip49)) [0, 1, 2]
      `shouldBe` map
        (Just . hex)
        [ "a914336caa13e08b96080a32b5d818d59b4ab3b3674287", -- 2Mww8dCYPUpKHofjgcXcBCEGmniw9CoaiD2
          "a91481d74bcd380c05f791d1f4c81837565dec9b234a87", -- 2N55m54k8vr95ggehfUcNkdbUuQvaqG2GxK
          "a914b078f67e03a5806b262d153ddaf7ed5cc1f048f787" -- 2N9LKph9TKtv1WLDfaUJp4D8EKwsyASYnGX
        ]
  it "derives the change addresses of Bitcoin Core for sh(wpkh) on the test networks" $
    map (chainScript (chainOf Change bip49)) [0, 1, 2]
      `shouldBe` map
        (Just . hex)
        [ "a914251dd11457a259c3ba47e5cca3717fe4214e029887", -- 2MvdUi5o3f2tnEFh9yGvta6FzptTZtkPJC8
          "a914d76c8752f1c7a26f350ad9f918831f436d978b9e87", -- 2NCtHHE9TjYrYnUWfZv79w9ktk1f2uPUzqu
          "a914b6eeefb4b8afa898286f9ebe3e9d70b6a9c0023d87" -- 2N9vVCnXmavTBmxRjoPjoHZ9q9ujEKXXGXe
        ]
  it "derives the receiving addresses of Bitcoin Core for pkh on mainnet" $
    map (chainScript (chainOf Receiving mainPkh)) [0, 1, 2]
      `shouldBe` map
        (Just . hex)
        [ "76a914f0f6f0d713d68231dd2536543c682cea2a7bc3a388ac", -- 1Ny6znZpM1MxDws6WVD7AQ4egQdMo7hwZo
          "76a91453fb4374ddebe31462e802781f8bd0b4bc7fedb188ac", -- 18f461wBBvvj6w8ZDgVp2PtekZNrtSsasz
          "76a914a6de8ab7f7730eb73adc4f04dcd8570d904b7b1c88ac" -- 1GDKmKo2G2HwdnCKe62AecDKUwo9jNTWQT
        ]
  it "derives the change addresses of Bitcoin Core for pkh on mainnet" $
    map (chainScript (chainOf Change mainPkh)) [0, 1, 2]
      `shouldBe` map
        (Just . hex)
        [ "76a9146c91cd73afffae4545637f97f56fb16e5a0744fd88ac", -- 1Au4eFruur4WkYZnF8NUhLRG1CB4tFRZiq
          "76a9146fcf280c0f8647663428ef943e7f4125268ba6f388ac", -- 1BCCAmvaZA9kGasFoCB6UHw682fbADkTMb
          "76a914b03fa997c9acbc3029175d438705172a45e2ad4a88ac" -- 1H4vC7HFYVMWrqhWur62ci4eUnT7jkYvTt
        ]
  it "derives the receiving addresses of Bitcoin Core for wpkh on mainnet" $
    map (chainScript (chainOf Receiving mainWpkh)) [0, 1, 2]
      `shouldBe` map
        (Just . hex)
        [ "0014c1f1a559bc0ecdb02aa9f24eb45876c357fed16d", -- bc1qc8c62kdupmxmq24f7f8tgkrkcdtla5tdsf0ah9
          "0014d440b51a7482971c6ea970f369a4a216f8505ec2", -- bc1q63qt2xn5s2t3cm4fwreknf9zzmu9qhkz8uudnv
          "0014ce48eacd484206fb3793d652e11e2edc8f0efd19" -- bc1qeeyw4n2gggr0kdun6efwz83wmj8salgedlm2ag
        ]
  it "derives the change addresses of Bitcoin Core for wpkh on mainnet" $
    map (chainScript (chainOf Change mainWpkh)) [0, 1, 2]
      `shouldBe` map
        (Just . hex)
        [ "0014258ed400d1207bf6f96432f32a3276089c899cdb", -- bc1qyk8dgqx3ypald7tyxtej5vnkpzwgn8xm6yeq5l
          "00147fe842f1fd6bca69b7a66a8e95573bc57dc39984", -- bc1q0l5y9u0ad09xndaxd28f24emc47u8xvyykl42j
          "0014e6e05e85038873e4f113a5d64d5d39437624da2e" -- bc1qums9apgr3pe7fugn5hty6hfegdmzfk3ww940n6
        ]
  it "derives the receiving addresses of Bitcoin Core for sh(wpkh) on mainnet" $
    map (chainScript (chainOf Receiving mainShWpkh)) [0, 1, 2]
      `shouldBe` map
        (Just . hex)
        [ "a914f1c6b480c0c89b1c9899cb27ebbcd93d2f25fe1f87", -- 3PjQp3erSdtVptm5pSxQXiPkLbdE7ZBdWC
          "a9141eb878c7f877bc05cd39eb364aae846a8c1f478487", -- 34VTBd9omWMokaPpfii4WzddpDYJE4vk86
          "a914c89e2170a670ab55fd3f3b8786ff065d059f433b87" -- 3KynW21nLwybwim25CoYMMxqzDtnygJQWJ
        ]
  it "derives the change addresses of Bitcoin Core for sh(wpkh) on mainnet" $
    map (chainScript (chainOf Change mainShWpkh)) [0, 1, 2]
      `shouldBe` map
        (Just . hex)
        [ "a9149adcabfeb08d0b28195de94bf6d3e744d72451b787", -- 3ForLdn8Xvrx4Sdc6p3PJjF1CW5PH6PEty
          "a9147d1c39af683d45a76a30c78935639d2562d9fca187", -- 3D6YCeq8sA5BVAkHVisNwy5A4kocgRouef
          "a9142c46725151472bb5a22d0485cca62406b6c3baaa87" -- 35j83hMhmKFKJAeDDZsFp5wszprNtkN5AL
        ]

documents :: Spec
documents = do
  it "derives the addresses of BIP 84 from its zpub" $
    (chainScript (chainOf Receiving bip84) 0, chainScript (chainOf Receiving bip84) 1, chainScript (chainOf Change bip84) 0)
      `shouldBe` ( Just (hex "0014c0cebcd6c3d3ca8c75dc5ec62ebe55330ef910e2"), -- bc1qcr8te4kr609gcawutmrza0j4xv80jy8z306fyu
                   Just (hex "00149c90f934ea51fa0f6504177043e0908da6929983"), -- bc1qnjg0jd8228aq7egyzacy8cys3knf9xvrerkf9g
                   Just (hex "00143e34985dca6fddc9fb369940e4c7d8e2873f529c") -- bc1q8c6fshw2dlwun7ekn9qwf37cu2rn755upcp6el
                 )
  it "derives the first address of the xpub of SLIP-132 as pkh" $
    -- 1LqBGSKuX5yYUonjxT5qGfpUsXKYYWeabA
    chainScript (chainOf Receiving (parsed btc ("pkh(" <> slip132Xpub <> "/<0;1>/*)"))) 0
      `shouldBe` Just (hex "76a914d986ed01b7a22225a70edbf2ba7cfb63a15cb3aa88ac")
  it "derives the first address of the ypub of SLIP-132" $
    -- 37VucYSaXLCAsxYyAPfbSi9eh4iEcbShgf
    chainScript (chainOf Receiving (parsed btc slip132Ypub)) 0
      `shouldBe` Just (hex "a9143fb6e95812e57bb4691f9a4a628862a61a4f769b87")

bitcoinCashNode :: Spec
bitcoinCashNode = do
  it "derives the receiving addresses of Bitcoin Cash Node on Bitcoin Cash" $
    map (chainScript (chainOf Receiving cashPkh)) [0, 1, 2]
      `shouldBe` map
        (Just . hex)
        [ "76a9149fbff69e7f32cd79b225bedfa8be1db11816ffbf88ac", -- bitcoincash:qz0mla570uev67djykldl297rkc3s9hlhum3qzr48z
          "76a9144508f70c1a22479456eb8d4126503cd55c95404988ac", -- bitcoincash:qpzs3acvrg3y09zkawx5zfjs8n24e92qfyv6lj037g
          "76a914e896eb6aab31e24a5617d71908052577742ea90e88ac" -- bitcoincash:qr5fd6m24vc7yjjkzlt3jzq9y4mhgt4fpcchsjrhy3
        ]
  it "derives the change addresses of Bitcoin Cash Node on Bitcoin Cash" $
    map (chainScript (chainOf Change cashPkh)) [0, 1, 2]
      `shouldBe` map
        (Just . hex)
        [ "76a914250d12aa1703c95a192426ac8c24781d302d91cf88ac", -- bitcoincash:qqjs6y42zupujkseysn2erpy0qwnqtv3eunmmdmtvw
          "76a914cf5bf49e18099a84f8487fda935e63832ffb8ece88ac", -- bitcoincash:qr84hay7rqye4p8cfpla4y67vwpjl7uwec9cgywdnx
          "76a914c614f958a6269a5b00410978a8f8c4800fafda3b88ac" -- bitcoincash:qrrpf72c5cnf5kcqgyyh328ccjqqlt768vtm5vu4r8
        ]
  it "derives the first receiving address that Bitcoin Cash Node writes on Bitcoin Cash" $
    (chainScript (chainOf Receiving cashPkh) 0 >>= eitherToMaybe . scriptToAddressBS bch >>= addrToText bch)
      `shouldBe` Just "bitcoincash:qz0mla570uev67djykldl297rkc3s9hlhum3qzr48z"
  it "derives the first receiving address that hw and Bitcoin Cash Node write on Bitcoin Cash regtest" $
    (chainScript (chainOf Receiving cashRegtestPkh) 0 >>= eitherToMaybe . scriptToAddressBS bchRegTest >>= addrToText bchRegTest)
      `shouldBe` Just "bchreg:qrj23eqkzcrwuzkk43w08f6fp49ufeenhgaup82e3k"
