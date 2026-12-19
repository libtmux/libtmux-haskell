module ControlEventTest (tests) where

import Control.Monad (forM_)
import Data.ByteString qualified as Bytes
import LibTmux.Id (parsePaneId, parseSessionId, parseWindowId)
import LibTmux.Internal.ControlEvent
  ( ControlEvent (..), parseControlNotification, unescapeControlOutput )
import LibTmux.Value (mkWindowIndex)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit

tests :: TestTree
tests = testGroup "control notification decoding"
  [ testCase "unescapes valid octal sequences and rejects malformed ones" $ do
      unescapeControlOutput "plain text" @?= Just "plain text"
      unescapeControlOutput "" @?= Just ""
      unescapeControlOutput "\\000\\012\\015\\033\\134\\377"
        @?= Just (Bytes.pack [0, 10, 13, 27, 92, 255])
      unescapeControlOutput "a\\012b\\134c" @?= Just "a\nb\\c"
      forM_ ["\\", "\\0", "\\01", "\\888", "\\400", "ok\\99x"] $ \bad ->
        unescapeControlOutput bad @?= Nothing

  , testCase "parses all tmux 3.3a-3.8 notification forms" $ do
      s0 <- either (fail . show) pure (parseSessionId "$0")
      w1 <- either (fail . show) pure (parseWindowId "@1")
      p2 <- either (fail . show) pure (parsePaneId "%2")
      assertEvent "%output %2 hi\\015\\012" (PaneOutput p2 "hi\r\n")
      assertEvent "%extended-output %2 42 : ok\\134!" (ExtendedPaneOutput p2 42 "ok\\!")
      assertEvent "%extended-output %2 42 : " (ExtendedPaneOutput p2 42 "")
      assertEvent "%extended-output %2 42 : a: b" (ExtendedPaneOutput p2 42 "a: b")
      assertEvent "%extended-output %2 42 reserved1 reserved2 : hi" (ExtendedPaneOutput p2 42 "hi")
      idx3 <- either (fail . show) pure (mkWindowIndex 3)
      assertEvent "%subscription-changed ap $0 @1 3 %2 : val"
        (SubscriptionChanged "ap" s0 (Just w1) (Just idx3) (Just p2) "val")
      assertEvent "%subscription-changed ap $0 @1 3 %2 : "
        (SubscriptionChanged "ap" s0 (Just w1) (Just idx3) (Just p2) "")
      assertEvent "%subscription-changed ap $0 @1 3 %2 : x: y"
        (SubscriptionChanged "ap" s0 (Just w1) (Just idx3) (Just p2) "x: y")
      assertEvent "%subscription-changed aw $0 @1 3 - : @1"
        (SubscriptionChanged "aw" s0 (Just w1) (Just idx3) Nothing "@1")
      assertEvent "%subscription-changed sw $0 - - - : 1"
        (SubscriptionChanged "sw" s0 Nothing Nothing Nothing "1")
      assertEvent "%message hello world" (ServerMessage "hello world")
      assertEvent "%message " (ServerMessage "")
      assertEvent "%config-error /tmp/tmux.conf:1: bad cmd"
        (ConfigError "/tmp/tmux.conf:1: bad cmd")
      assertEvent "%config-error " (ConfigError "")
      assertEvent "%window-add @1" (WindowAdd w1)
      assertEvent "%unlinked-window-add @1" (UnlinkedWindowAdd w1)
      assertEvent "%window-close @1" (WindowClose w1)
      assertEvent "%unlinked-window-close @1" (UnlinkedWindowClose w1)
      assertEvent "%window-renamed @1 edit me" (WindowRenamed w1 "edit me")
      assertEvent "%unlinked-window-renamed @1 hidden" (UnlinkedWindowRenamed w1 "hidden")
      assertEvent "%window-pane-changed @1 %2" (WindowPaneChanged w1 p2)
      assertEvent "%layout-change @1 abc def *Z" (LayoutChange w1 "abc" "def" "*Z")
      assertEvent "%session-changed $0 work" (SessionChanged s0 "work")
      assertEvent "%session-renamed $0 dev" (SessionRenamed s0 "dev")
      assertEvent "%session-window-changed $0 @1" (SessionWindowChanged s0 w1)
      assertEvent "%sessions-changed" SessionsChanged
      assertEvent "%client-session-changed /dev/pts/1 $0 dev"
        (ClientSessionChanged "/dev/pts/1" s0 "dev")
      assertEvent "%client-detached /dev/pts/1" (ClientDetached "/dev/pts/1")
      assertEvent "%pane-mode-changed %2" (PaneModeChanged p2)
      assertEvent "%paste-buffer-changed buffer0" (PasteBufferChanged "buffer0")
      assertEvent "%paste-buffer-deleted buffer0" (PasteBufferDeleted "buffer0")
      assertEvent "%pause %2" (PanePaused p2)
      assertEvent "%continue %2" (PaneContinued p2)

  , testCase "falls back losslessly to UnknownNotification on unknown or malformed input" $ do
      let cases =
            [ "%future-event 1 2 3"
            , "%window-add bad"
            , "%window-add @1 extra"
            , "%output %bad hi"
            , "%output %2 \\400"
            , "%extended-output %2 -1 : hi"
            , "%extended-output %2 10 missing-colon"
            , "%extended-output %2 42  : hi"
            , "%extended-output %2 10 : \\400"
            , "%subscription-changed ap $bad - - - : 1"
            , "%subscription-changed ap $0 @1 3 %2 missing-colon"
            , "%subscription-changed  $0 - - - : 1"
            , "%sessions-changed extra"
            , "%client-detached two words"
            , "%layout-change @1 only-one"
            , "%layout-change @1 a b c extra"
            , "%pause not-a-pane"
            , "%continue @1"
            ]
      forM_ cases $ \raw ->
        assertEvent raw (UnknownNotification raw)
  ]
  where
    assertEvent raw expected =
      assertBool ("unexpected control event for " <> show raw)
        (parseControlNotification raw == expected)
