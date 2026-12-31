module CapabilitiesTest (tests) where

import Control.Monad (forM_)
import Data.Text (Text)
import Data.Text.IO qualified as Text
import LibTmux.Capabilities
import LibTmux.Internal.Capabilities (haskellCapabilityManifest, quote)
import LibTmux.Version
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit

tests :: TestTree
tests = testGroup "daemon capabilities"
  [ testCase "the released event-wait boundary rejects candidates and older patches" $
      forM_ ["3.3a", "3.7", "3.7c", "3.7z", "next-3.8", "3.8-rc", "3.8-rc10"] $ \raw -> do
        version <- release raw
        forM_ [ManagedPrograms, ProgramInput, RenderedScreen, ProgramExitEvents] $ \feature -> do
          supports (capabilitiesFor version) feature @?= False
          requireCapability (capabilitiesFor version) feature @?=
            Left (CapabilityUnavailable feature version)
  , testCase "released, patched and newer daemons admit every registered operation" $
      forM_ ["3.8", "3.8a", "3.8z", "3.9", "3.10", "next-4.0"] $ \raw -> do
        version <- release raw
        forM_ capabilityRegistry $ \info ->
          requireCapability (capabilitiesFor version) info.capability @?= Right ()
  , testCase "raw paste flags exist from tmux 3.7 while older daemons use their native raw path" $ do
      forM_ ["3.3a", "3.6b", "3.7-rc"] $ \raw -> do
        version <- release raw
        supports (capabilitiesFor version) RawBufferPasteFlag @?= False
      forM_ ["3.7", "3.8"] $ \raw -> do
        version <- release raw
        supports (capabilitiesFor version) RawBufferPasteFlag @?= True
      (capabilityInfo RawBufferPasteFlag).handling @?= Fallback
  , testCase "exact buffer deletion requires tmux 3.4" $ do
      forM_ ["3.3a", "3.4-rc"] $ \raw -> do
        version <- release raw
        requireCapability (capabilitiesFor version) ExactBufferDelete @?=
          Left (CapabilityUnavailable ExactBufferDelete version)
      forM_ ["3.4", "3.8"] $ \raw -> do
        version <- release raw
        requireCapability (capabilitiesFor version) ExactBufferDelete @?= Right ()
  , testCase "control attachment flags first exist in tmux 3.2" $ do
      forM_ ["3.1c", "3.2-rc"] $ \raw -> do
        version <- release raw
        requireCapability (capabilitiesFor version) ControlNotifications @?=
          Left (CapabilityUnavailable ControlNotifications version)
      forM_ ["3.2", "3.3a", "3.8"] $ \raw -> do
        version <- release raw
        requireCapability (capabilitiesFor version) ControlNotifications @?= Right ()
  , testCase "breakPaneDefaultNameQuirk applies only to tmux 3.7" $ do
      forM_ ["3.3a", "3.6b", "3.7a", "3.8", "3.9"] $ \raw -> do
        version <- release raw
        breakPaneDefaultNameQuirk (capabilitiesFor version) @?= False
      v37 <- release "3.7"
      breakPaneDefaultNameQuirk (capabilitiesFor v37) @?= True
  , testCase "packaged capability metadata matches the runtime registry" $ do
      Text.readFile "capabilities.json" >>= (@?= capabilityManifest)
      Text.readFile "docs/capabilities-haskell.json" >>= (@?= haskellCapabilityManifest)
  , testCase "a manifest string escapes a quote, a backslash and control characters" $
      quote "say \"hi\" to C:\\tmux\nbell\BEL" @?= "\"say \\\"hi\\\" to C:\\\\tmux\\nbell\\u0007\""
  ]

release :: Text -> IO TmuxVersion
release = either (fail . show) pure . parseVersion
