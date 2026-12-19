module ControlEventTest (tests) where

import Control.Monad (forM_)
import Data.ByteString qualified as Bytes
import LibTmux.Id (parsePaneId, parseSessionId, parseWindowId)
import LibTmux.Internal.ControlEvent
  ( ControlEvent (..), parseControlNotification, unescapeControlOutput )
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
      parseControlNotification "%output %2 hi\\015\\012"
        @?= PaneOutput p2 "hi\r\n"
      parseControlNotification "%extended-output %2 42 : ok\\134!"
        @?= ExtendedPaneOutput p2 42 "ok\\!"
      parseControlNotification "%window-add @1" @?= WindowAdd w1
      parseControlNotification "%unlinked-window-add @1" @?= UnlinkedWindowAdd w1
      parseControlNotification "%window-close @1" @?= WindowClose w1
      parseControlNotification "%unlinked-window-close @1" @?= UnlinkedWindowClose w1
      parseControlNotification "%window-renamed @1 edit me" @?= WindowRenamed w1 "edit me"
      parseControlNotification "%unlinked-window-renamed @1 hidden" @?= UnlinkedWindowRenamed w1 "hidden"
      parseControlNotification "%window-pane-changed @1 %2" @?= WindowPaneChanged w1 p2
      parseControlNotification "%layout-change @1 abc def *Z"
        @?= LayoutChange w1 "abc" "def" "*Z"
      parseControlNotification "%session-changed $0 work" @?= SessionChanged s0 "work"
      parseControlNotification "%session-renamed $0 dev" @?= SessionRenamed s0 "dev"
      parseControlNotification "%session-window-changed $0 @1" @?= SessionWindowChanged s0 w1
      parseControlNotification "%sessions-changed" @?= SessionsChanged
      parseControlNotification "%client-session-changed /dev/pts/1 $0 dev"
        @?= ClientSessionChanged "/dev/pts/1" s0 "dev"
      parseControlNotification "%client-detached /dev/pts/1" @?= ClientDetached "/dev/pts/1"
      parseControlNotification "%pane-mode-changed %2" @?= PaneModeChanged p2
      parseControlNotification "%paste-buffer-changed buffer0" @?= PasteBufferChanged "buffer0"
      parseControlNotification "%paste-buffer-deleted buffer0" @?= PasteBufferDeleted "buffer0"
      parseControlNotification "%pause %2" @?= PanePaused p2
      parseControlNotification "%continue %2" @?= PaneContinued p2

  , testCase "falls back losslessly to UnknownNotification on unknown or malformed input" $ do
      let cases =
            [ "%future-event 1 2 3"
            , "%window-add bad"
            , "%window-add @1 extra"
            , "%output %bad hi"
            , "%output %2 \\400"
            , "%extended-output %2 -1 : hi"
            , "%extended-output %2 10 missing-colon"
            , "%sessions-changed extra"
            , "%client-detached two words"
            , "%layout-change @1 only-one"
            , "%layout-change @1 a b c extra"
            , "%pause not-a-pane"
            , "%continue @1"
            ]
      forM_ cases $ \raw ->
        parseControlNotification raw @?= UnknownNotification raw
  ]
