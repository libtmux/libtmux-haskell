module PublicSettingsTest (tests) where

import Control.Exception (ExceptionWithContext (..))
import Data.ByteString qualified as Bytes
import Data.ByteString.Char8 qualified as Ascii
import Fixture qualified
import LibTmux qualified as Tmux
import LibTmux.Recovery qualified as Recovery
import LibTmux.Creation qualified as Creation
import System.Exit (ExitCode (..))
import System.OsString.Posix qualified as Os
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit

tests :: TestTree
tests = testGroup "public settings"
  [ testCase "keeps local, inherited, empty and literal values distinct" $
      withSettings $ \fixture server session window pane -> do
        let local = Tmux.SessionOptionsAt session
            candidate = Tmux.StringValue ("value #{pid}\n" <> Bytes.pack [255, 10] <> "end;")
            readLocal target name = Tmux.readOption server target Tmux.LocalOption name
        Tmux.setOption server Tmux.GlobalSessionOptions "status-left" (Tmux.StringValue "shared")
        expect Nothing (readLocal local "status-left")
        expect (Just (Tmux.StringValue "shared"))
          (Tmux.readOption server local Tmux.EffectiveOption "status-left")
        Tmux.setOption server local "status-left" (Tmux.StringValue "")
        expect (Just (Tmux.StringValue "")) (readLocal local "status-left")
        Tmux.unsetOption server local "status-left"
        expect Nothing (readLocal local "status-left")
        Tmux.setOption server local "@literal" candidate
        expect (Just candidate) (readLocal local "@literal")
        Tmux.setOption server Tmux.ServerOptions "buffer-limit" (Tmux.NumberValue 25)
        expect (Just (Tmux.NumberValue 25)) (readLocal Tmux.ServerOptions "buffer-limit")
        Tmux.setOption server (Tmux.WindowOptionsAt window) "remain-on-exit" (Tmux.ChoiceValue "off")
        Tmux.setOption server (Tmux.PaneOptionsAt pane) "remain-on-exit" (Tmux.ChoiceValue "on")
        expect (Just (Tmux.ChoiceValue "off")) (readLocal (Tmux.WindowOptionsAt window) "remain-on-exit")
        expect (Just (Tmux.ChoiceValue "on")) (readLocal (Tmux.PaneOptionsAt pane) "remain-on-exit")
        configured fixture ["set-hook", "-g", "after-show-options", "display-message -p unrelated-output"]
        expect (Just candidate) (readLocal local "@literal")

  , testCase "rejects wrong scope and kind before native option effects" $
      withSettings $ \_ server session window _ -> do
        let local = Tmux.SessionOptionsAt session
            physical = Tmux.WindowOptionsAt window
        Tmux.setOption server local "status-left" (Tmux.StringValue "before")
        Tmux.tryTmux (Tmux.setOption server physical "status-left" (Tmux.StringValue "wrong session"))
          >>= refused (Tmux.WrongSettingScope "status-left" Tmux.WindowScope)
        Tmux.tryTmux (Tmux.readOption server physical Tmux.LocalOption "status-left")
          >>= refused (Tmux.WrongSettingScope "status-left" Tmux.WindowScope)
        Tmux.tryTmux (Tmux.setOption server local "status-left" (Tmux.NumberValue 1))
          >>= refused (Tmux.WrongOptionKind "status-left" Tmux.StringKind)
        Tmux.tryTmux (Tmux.setOption server local "status-position" (Tmux.ChoiceValue "invalid"))
          >>= refused (Tmux.UnknownOptionChoice "status-position")
        Tmux.tryTmux (Tmux.readOption server local Tmux.LocalOption "status-format")
          >>= refused (Tmux.ExpectedScalarOption "status-format")
        expect (Just (Tmux.StringValue "before"))
          (Tmux.readOption server local Tmux.LocalOption "status-left")

  , testCase "reads ordered native hook entries and fires the selected event" $
      withSettings $ \_ server session window _ -> do
        let local = Tmux.SessionOptionsAt session
            event = "after-rename-window"
        Tmux.readHook server local event >>= (@?= Nothing)
        Tmux.setHook server local event 0 "set-option -g @hook-hit first"
        Tmux.setHook server local event 3 "set-option -g @hook-hit last"
        Tmux.readHook server local event >>= (@?= Just
          "after-rename-window[0] set-option -g @hook-hit first\nafter-rename-window[3] set-option -g @hook-hit last\n")
        Tmux.tryTmux (Tmux.setHook server Tmux.ServerOptions event 0 "display-message wrong")
          >>= refused (Tmux.WrongSettingScope event Tmux.ServerScope)
        Tmux.tryTmux (Tmux.readHook server (Tmux.WindowOptionsAt window) event)
          >>= refused (Tmux.WrongSettingScope event Tmux.WindowScope)
        Tmux.renameWindow server window "hook-target"
        expect (Just (Tmux.StringValue "last"))
          (Tmux.readOption server Tmux.GlobalSessionOptions Tmux.LocalOption "@hook-hit")
        Tmux.unsetHook server local event
        Tmux.readHook server local event >>= (@?= Nothing)

  , testCase "typed OptionKey operations round-trip across server, session, window, pane and user stores" $
      withSettings $ \_ server session window pane -> do
        let sessionStore = Tmux.SessionStoreAt session
            windowStore = Tmux.WindowStoreAt window
            paneStore = Tmux.PaneStoreAt pane
        Tmux.setTypedOption server Tmux.ServerStore Tmux.optBufferLimit 30
        Tmux.readTypedOption server Tmux.ServerStore Tmux.LocalOption Tmux.optBufferLimit >>= (@?= Just 30)
        Tmux.setTypedOption server sessionStore Tmux.optMouse True
        Tmux.readTypedOption server sessionStore Tmux.LocalOption Tmux.optMouse >>= (@?= Just True)
        Tmux.setTypedOption server sessionStore Tmux.optStatusLeft "typed #{pid}"
        Tmux.readTypedOption server sessionStore Tmux.LocalOption Tmux.optStatusLeft >>= (@?= Just "typed #{pid}")
        Tmux.unsetTypedOption server sessionStore Tmux.optStatusLeft
        Tmux.readTypedOption server sessionStore Tmux.LocalOption Tmux.optStatusLeft >>= (@?= Nothing)
        Tmux.setTypedOption server windowStore Tmux.optRemainOnExit (Tmux.OptionChoice "off")
        Tmux.setTypedOption server paneStore Tmux.optRemainOnExit (Tmux.OptionChoice "on")
        Tmux.readTypedOption server windowStore Tmux.LocalOption Tmux.optRemainOnExit >>= (@?= Just (Tmux.OptionChoice "off"))
        Tmux.readTypedOption server paneStore Tmux.LocalOption Tmux.optRemainOnExit >>= (@?= Just (Tmux.OptionChoice "on"))
        key <- either (assertFailure . show) pure (Tmux.userOption "@typed-roundtrip")
        Tmux.setTypedOption server paneStore key "bytes"
        Tmux.readTypedOption server paneStore Tmux.LocalOption key >>= (@?= Just "bytes")
        Tmux.unsetTypedOption server paneStore key
        Tmux.readTypedOption server paneStore Tmux.LocalOption key >>= (@?= Nothing)

  , testCase "a missing local scope and a failed after-hook are distinct failures" $
      withSettings $ \fixture server _ _ _ -> do
        created <- Tmux.createSession server (Creation.defaultSessionOptions {Creation.name = Just "short-settings"})
        Tmux.killSession server created.session
        Tmux.tryTmux (Tmux.readOption server (Tmux.SessionOptionsAt created.session) Tmux.LocalOption "status-left")
          >>= \case
            Left (ExceptionWithContext _ (Tmux.SettingReadRejected _)) -> pure ()
            _ -> assertFailure "missing scope appeared to have an absent option"
        Tmux.setOption server Tmux.GlobalSessionOptions "@local" (Tmux.StringValue "value")
        configured fixture ["set-hook", "-g", "after-show-options", "run-shell -C missing-settings-command"]
        Tmux.tryTmux (Tmux.readOption server Tmux.GlobalSessionOptions Tmux.LocalOption "@local")
          >>= \case
            Left (ExceptionWithContext _ (Tmux.SettingReadHookFailed _)) -> pure ()
            _ -> assertFailure "failed after-hook appeared to be a successful read"

  , testCase "reads, sets, appends and unsets built-in array options with quoting and sparse indices" $
      withSettings $ \_ server session _ _ -> do
        let local = Tmux.SessionOptionsAt session
        Tmux.readOptionArray server Tmux.ServerOptions Tmux.LocalOption "user-keys" >>= (@?= Just [])
        Tmux.setOptionArrayIndex server Tmux.ServerOptions "user-keys" 0 "plain"
        Tmux.setOptionArrayIndex server Tmux.ServerOptions "user-keys" 2 "two words"
        Tmux.setOptionArrayIndex server Tmux.ServerOptions "user-keys" 4 "has \"quote\" and \\slash"
        Tmux.appendOptionArray server Tmux.ServerOptions "user-keys" "appended"
        Tmux.readOptionArray server Tmux.ServerOptions Tmux.LocalOption "user-keys"
          >>= (@?= Just
            [ (0, "plain")
            , (1, "appended")
            , (2, "two words")
            , (4, "has \"quote\" and \\slash")
            ])
        Tmux.unsetOptionArrayIndex server Tmux.ServerOptions "user-keys" 2
        Tmux.readOptionArray server Tmux.ServerOptions Tmux.LocalOption "user-keys"
          >>= (@?= Just
            [ (0, "plain")
            , (1, "appended")
            , (4, "has \"quote\" and \\slash")
            ])
        Tmux.readOptionArray server local Tmux.LocalOption "status-format" >>= (@?= Nothing)
        Tmux.setOptionArrayIndex server Tmux.GlobalSessionOptions "status-format" 0 "shared-fmt"
        Tmux.readOptionArray server local Tmux.LocalOption "status-format" >>= (@?= Nothing)
        effective <- Tmux.readOptionArray server local Tmux.EffectiveOption "status-format"
        (effective >>= lookup 0) @?= Just "shared-fmt"
        Tmux.tryTmux (Tmux.readOptionArray server local Tmux.LocalOption "status-left")
          >>= refused (Tmux.ExpectedArrayOption "status-left")
        Tmux.tryTmux (Tmux.setOptionArrayIndex server Tmux.ServerOptions "user-keys" 2147483648 "x")
          >>= refused Tmux.ArrayIndexOutOfRange
  , testCase "closed handle and foreign target fail before setting name validation" $
      Fixture.withFixture $ \fixture -> do
        let cfg = (Tmux.serverConfig (Os.fromBytestring (Ascii.pack fixture.socket)))
              {Tmux.executable = Os.fromBytestring (Ascii.pack fixture.executable)}
        closed <- Tmux.withServer cfg pure
        Tmux.tryTmux (Tmux.readOption closed Tmux.ServerOptions Tmux.LocalOption "no-such-option") >>= \case
          Left (ExceptionWithContext _ Tmux.ServerClosed) -> pure ()
          Left other -> assertFailure ("expected ServerClosed on readOption, got " <> show other)
          Right _ -> assertFailure "expected ServerClosed on readOption, got Right"
        Tmux.tryTmux (Tmux.setOption closed Tmux.ServerOptions "no-such-option" (Tmux.FlagValue True)) >>= \case
          Left (ExceptionWithContext _ Tmux.ServerClosed) -> pure ()
          Left other -> assertFailure ("expected ServerClosed on setOption, got " <> show other)
          Right _ -> assertFailure "expected ServerClosed on setOption, got Right"
        Tmux.tryTmux (Tmux.unsetOption closed Tmux.ServerOptions "no-such-option") >>= \case
          Left (ExceptionWithContext _ Tmux.ServerClosed) -> pure ()
          Left other -> assertFailure ("expected ServerClosed on unsetOption, got " <> show other)
          Right _ -> assertFailure "expected ServerClosed on unsetOption, got Right"
        Tmux.tryTmux (Tmux.readOptionArray closed Tmux.ServerOptions Tmux.LocalOption "no-such-array") >>= \case
          Left (ExceptionWithContext _ Tmux.ServerClosed) -> pure ()
          Left other -> assertFailure ("expected ServerClosed on readOptionArray, got " <> show other)
          Right _ -> assertFailure "expected ServerClosed on readOptionArray, got Right"
        Tmux.tryTmux (Tmux.readHook closed Tmux.GlobalSessionOptions "no-such-hook") >>= \case
          Left (ExceptionWithContext _ Tmux.ServerClosed) -> pure ()
          Left other -> assertFailure ("expected ServerClosed on readHook, got " <> show other)
          Right _ -> assertFailure "expected ServerClosed on readHook, got Right"
        foreignSession <- Tmux.withServer cfg $ \other -> do
          snap <- Tmux.capture other
          case Tmux.sessions snap of
            [session] -> pure session.ref
            _ -> assertFailure "expected one fixture session"
        Tmux.withServer cfg $ \server ->
          Tmux.tryTmux (Tmux.readOption server (Tmux.SessionOptionsAt foreignSession) Tmux.LocalOption "no-such-option") >>= \case
            Left (ExceptionWithContext _ Tmux.InvalidTarget) -> pure ()
            Left other -> assertFailure ("expected InvalidTarget, got " <> show other)
            Right _ -> assertFailure "expected InvalidTarget, got Right"
  ]

withSettings :: (Fixture.Fixture -> Tmux.Server -> Tmux.SessionRef -> Tmux.WindowRef -> Tmux.PaneRef -> Assertion)
  -> Assertion
withSettings action = Fixture.withFixture $ \fixture -> Tmux.withServer (config fixture) $ \server -> do
  snapshot <- Tmux.capture server
  case (Tmux.sessions snapshot, Tmux.windows snapshot, Tmux.panes snapshot) of
    ([session], [window], [pane]) -> action fixture server session.ref window.ref pane.ref
    _ -> assertFailure "expected one fixture session, window and pane"
  where
    config fixture = (Tmux.serverConfig (Os.fromBytestring (Ascii.pack fixture.socket)))
      {Tmux.executable = Os.fromBytestring (Ascii.pack fixture.executable)}

configured :: Fixture.Fixture -> [String] -> Assertion
configured fixture arguments = do
  (code, output, errors) <- Fixture.command fixture arguments
  (code, output, errors) @?= (ExitSuccess, "", "")

expect :: Maybe Tmux.OptionValue -> IO (Maybe Tmux.OptionValue) -> Assertion
expect expected action = action >>= assertBool "unexpected option value" . (== expected)

refused :: Tmux.OptionError -> Either (ExceptionWithContext Tmux.TmuxException) value -> Assertion
refused expected = \case
  Left (ExceptionWithContext context (Tmux.InvalidSetting actual)) -> do
    actual @?= expected
    assertBool "configuration refusal retained a mutation" (null (Recovery.mutationRecoveries context))
    assertBool "configuration refusal retained a read" (null (Recovery.captureRecoveries context))
  _ -> assertFailure "configuration was admitted"
