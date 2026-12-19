module OptionCatalogueTest (tests) where

import Control.Monad (forM_)
import Data.Text (Text)
import LibTmux.Capabilities (Capabilities, capabilitiesFor)
import LibTmux.Internal.OptionTable (definitions)
import LibTmux.Options
import LibTmux.Version (parseVersion, renderVersion)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit

tests :: TestTree
tests = testGroup "tmux option and hook catalogue"
  [ testCase "retain types for the actual release and keep first availability" $ do
      old <- capabilities "3.3a"
      intermediate <- capabilities "3.4"
      checkKind (lookupOption old "allow-passthrough") FlagKind
      checkKind (lookupOption intermediate "allow-passthrough") ChoiceKind
      latest <- capabilities "3.8"
      entry <- require (lookupOption latest "remain-on-exit")
      entry.optionScopes @?= [WindowScope, PaneScope]
      entry.optionChoices @?= ["off", "on", "failed", "key", "failed-key"]
      renderVersion entry.optionSince @?= "3.3a"
      array <- require (lookupOption old "status-format")
      array.optionShape @?= Array
      array.optionKind @?= StringKind
  , testCase "read hook scopes and account for additions and removal" $ do
      old <- capabilities "3.3a"
      latest <- capabilities "3.8"
      lookupHook old "pane-created" @?= Nothing
      hook <- require (lookupHook latest "pane-created")
      hook.hookScopes @?= [WindowScope, PaneScope]
      renderVersion hook.hookSince @?= "3.8"
      _ <- require (lookupHook old "after-queue")
      lookupHook latest "after-queue" @?= Nothing
      lookupOption latest "after-new-session" @?= Nothing
      length (knownOptions old) @?= 116
      length (knownHooks old) @?= 65
      length (knownOptions latest) @?= 183
      length (knownHooks latest) @?= 89
  , testCase "releases newer than 3.8 reuse the latest catalogued table" $ do
      latest <- capabilities "3.8"
      forM_ ["3.9", "next-3.9", "4.0"] $ \raw -> do
        newer <- capabilities raw
        length (knownOptions newer) @?= length (knownOptions latest)
        length (knownHooks newer) @?= length (knownHooks latest)
        lookupOption newer "remain-on-exit" @?= lookupOption latest "remain-on-exit"
        lookupHook newer "pane-created" @?= lookupHook latest "pane-created"
  , testCase "typed built-in OptionKey tokens match OptionTable across 3.3a and 3.8" $ do
      old <- capabilities "3.3a"
      latest <- capabilities "3.8"
      let checks =
            [ (optionKeyName optBufferLimit, NumberKind, [ServerScope])
            , (optionKeyName optDefaultTerminal, StringKind, [ServerScope])
            , (optionKeyName optEscapeTime, NumberKind, [ServerScope])
            , (optionKeyName optFocusEvents, FlagKind, [ServerScope])
            , (optionKeyName optBaseIndex, NumberKind, [SessionScope])
            , (optionKeyName optHistoryLimit, NumberKind, [SessionScope])
            , (optionKeyName optMouse, FlagKind, [SessionScope])
            , (optionKeyName optRenumberWindows, FlagKind, [SessionScope])
            , (optionKeyName optStatusLeft, StringKind, [SessionScope])
            , (optionKeyName optStatusRight, StringKind, [SessionScope])
            , (optionKeyName optStatusPosition, ChoiceKind, [SessionScope])
            , (optionKeyName optStatus, ChoiceKind, [SessionScope])
            , (optionKeyName optDetachOnDestroy, ChoiceKind, [SessionScope])
            , (optionKeyName optAggressiveResize, FlagKind, [WindowScope])
            , (optionKeyName optAutomaticRename, FlagKind, [WindowScope])
            , (optionKeyName optModeKeys, ChoiceKind, [WindowScope])
            , (optionKeyName optPaneBaseIndex, NumberKind, [WindowScope])
            , (optionKeyName optAllowRename, FlagKind, [WindowScope, PaneScope])
            , (optionKeyName optRemainOnExit, ChoiceKind, [WindowScope, PaneScope])
            , (optionKeyName optSynchronizePanes, FlagKind, [WindowScope, PaneScope])
            ]
      forM_ [old, latest] $ \caps ->
        forM_ checks $ \(name, kind, scopes) -> do
          info <- require (lookupOption caps name)
          info.optionShape @?= Scalar
          info.optionKind @?= kind
          info.optionScopes @?= scopes
      optionKeyName <$> userOption "@typed_key-1.a" @?= Right "@typed_key-1.a"
      optionKeyName <$> userOption "plain" @?= Left (InvalidUserOptionName "plain")
      optionKeyName <$> userOption "@" @?= Left (InvalidUserOptionName "@")
      optionKeyName <$> userOption "@bad name" @?= Left (InvalidUserOptionName "@bad name")
  , testCase "every raw version string in OptionTable parses cleanly" $
      forM_ definitions $ \(name, history) ->
        forM_ history $ \(release, entry) -> do
          case parseVersion release of
            Right _ -> pure ()
            Left err -> assertFailure (show name <> " release " <> show release <> ": " <> show err)
          case entry of
            Nothing -> pure ()
            Just (since, _) -> case parseVersion since of
              Right _ -> pure ()
              Left err -> assertFailure (show name <> " since " <> show since <> ": " <> show err)
  ]

checkKind :: Maybe OptionInfo -> OptionKind -> Assertion
checkKind option kind = require option >>= (@?= kind) . (.optionKind)

capabilities :: Text -> IO Capabilities
capabilities = either (fail . show) (pure . capabilitiesFor) . parseVersion

require :: Maybe a -> IO a
require = maybe (fail "missing catalogue entry") pure
