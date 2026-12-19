module ErgonomicsTest (tests) where

import Data.List.NonEmpty (NonEmpty (..))
import LibTmux.Creation
  ( InitialProcess (..), directCommand, posixFromText, posixPathFromText, shellCommand )
import LibTmux.Environment (TmuxEnvError (..))
import LibTmux.Id (parsePaneId, parseSessionId, parseWindowId)
import LibTmux.Server (ServerConfig (..), serverConfigFromEnv, serverConfigFromText)
import LibTmux.Snapshot
  ( LookupError (..), Pane (..), PaneOccurrence (..), Session (..), Window (..), WindowLink (..)
  , activePane, activePaneInSession, activeWindowLink, labelFromBytes
  , linkSlot, lookupWindowLink, occurrenceSlot
  )
import LibTmux.Snapshot.Fixture
  ( Fixture (..), emptyFixture, fixtureOrigin, paneRef, sessionRef, validateFixture, windowRef )
import LibTmux.Creation (WindowSlot (..))
import LibTmux.Value (mkDimensionInt, mkPaneIndexInt, mkWindowIndexInt)
import LibTmux.Version (parseVersion)
import System.OsString.Posix qualified as Os
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit

tests :: TestTree
tests = testGroup "ergonomics helpers"
  [ testCase "slot and active-entity helpers resolve observed context" $ do
      ver <- either (fail . show) pure (parseVersion "3.8")
      let origin = fixtureOrigin "ergonomics"
      sid <- either (fail . show) pure (parseSessionId "$0")
      wid <- either (fail . show) pure (parseWindowId "@0")
      pid0 <- either (fail . show) pure (parsePaneId "%0")
      pid1 <- either (fail . show) pure (parsePaneId "%1")
      w <- either (fail . show) pure (mkDimensionInt 80)
      h <- either (fail . show) pure (mkDimensionInt 24)
      wi <- either (fail . show) pure (mkWindowIndexInt 0)
      pi0 <- either (fail . show) pure (mkPaneIndexInt 0)
      pi1 <- either (fail . show) pure (mkPaneIndexInt 1)
      let sRef = sessionRef origin sid
          wRef = windowRef origin wid
          p0Ref = paneRef origin pid0
          p1Ref = paneRef origin pid1
          sess = Session sRef "work" 0 Nothing
          win = Window wRef (labelFromBytes "main") w h "even-horizontal" False
          p0 = Pane p0Ref wRef pi0 w h False False "inactive"
            (posixFromText "sh") (posixPathFromText "/tmp") 0 0 0 Nothing
          p1 = Pane p1Ref wRef pi1 w h True False "active"
            (posixFromText "sh") (posixPathFromText "/tmp") 0 0 0 Nothing
          link = WindowLink sRef wi wRef True "*"
          base = emptyFixture origin ver
          fixture = base {sessions = [sess], windows = [win], panes = [p0, p1], windowLinks = [link]}
      snapshot <- either (fail . show) pure (validateFixture origin fixture)
      aLink <- either (fail . show) pure (activeWindowLink snapshot sRef)
      case aLink of
        Nothing -> assertFailure "expected active window link"
        Just observed -> do
          let slot = linkSlot observed
          either (fail . show) pure (lookupWindowLink snapshot slot) >>= (@?= observed)
      aPane <- either (fail . show) pure (activePane snapshot wRef)
      fmap (.ref) aPane @?= Just p1Ref
      aOcc <- either (fail . show) pure (activePaneInSession snapshot sRef)
      case aOcc of
        Nothing -> assertFailure "expected active pane occurrence"
        Just occ -> do
          occ.pane.ref @?= p1Ref
          occurrenceSlot occ @?= linkSlot occ.link
      -- Error paths: foreign generation, missing session, missing window/index.
      let otherOrigin = fixtureOrigin "other"
          foreignSession = sessionRef otherOrigin sid
          foreignWindow = windowRef otherOrigin wid
      sidMissing <- either (fail . show) pure (parseSessionId "$99")
      widMissing <- either (fail . show) pure (parseWindowId "@99")
      wiMissing <- either (fail . show) pure (mkWindowIndexInt 9)
      let missingSession = sessionRef origin sidMissing
          missingWindow = windowRef origin widMissing
      lookupWindowLink snapshot (WindowSlot foreignSession wi) @?= Left ForeignGeneration
      lookupWindowLink snapshot (WindowSlot missingSession wi) @?= Left (MissingSession missingSession)
      lookupWindowLink snapshot (WindowSlot sRef wiMissing) @?= Left (MissingWindowSlot (WindowSlot sRef wiMissing))
      activeWindowLink snapshot foreignSession @?= Left ForeignGeneration
      activeWindowLink snapshot missingSession @?= Left (MissingSession missingSession)
      activePane snapshot foreignWindow @?= Left ForeignGeneration
      activePane snapshot missingWindow @?= Left (MissingWindow missingWindow)
      activePaneInSession snapshot foreignSession @?= Left ForeignGeneration
      activePaneInSession snapshot missingSession @?= Left (MissingSession missingSession)

  , testCase "UTF-8 process, path and ServerConfig constructors preserve bytes" $ do
      posixFromText "λ" @?= Os.fromBytestring "\xce\xbb"
      posixPathFromText "/tmp/tmux.sock" @?= Os.fromBytestring "/tmp/tmux.sock"
      assertBool "shellCommand mismatch" (shellCommand "echo ok" == ShellCommand "echo ok")
      assertBool "directCommand mismatch"
        (directCommand "/bin/cat" ("-" :| [])
          == DirectCommand (Os.fromBytestring "/bin/cat") (Os.fromBytestring "-" :| []))
      (serverConfigFromText "/tmp/a.sock").socketPath @?= Os.fromBytestring "/tmp/a.sock"
      case serverConfigFromEnv "/tmp/a,b/sock,42,0" of
        Right cfg -> cfg.socketPath @?= Os.fromBytestring "/tmp/a,b/sock"
        Left err -> assertFailure ("unexpected error: " <> show err)
      case serverConfigFromEnv "" of
        Left EmptyTmuxEnv -> pure ()
        other -> assertFailure ("expected EmptyTmuxEnv, got " <> show other)
  ]
