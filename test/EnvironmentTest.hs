module EnvironmentTest (tests) where

import Data.ByteString qualified as Bytes
import LibTmux.Environment
  ( TmuxEnvError (..), TmuxEnvHint (..), parseTmuxEnv, parseTmuxPaneEnv )
import LibTmux.Id (IdError (..), parsePaneId, parseSessionId)
import System.OsString.Posix qualified as Os
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit

tests :: TestTree
tests = testGroup "TMUX environment parsers"
  [ testCase "parses standard TMUX value and session id" $ do
      s3 <- either (fail . show) pure (parseSessionId "$3")
      parseTmuxEnv "/tmp/tmux-1000/default,12345,3"
        @?= Right (TmuxEnvHint (Os.fromBytestring "/tmp/tmux-1000/default") 12345 (Just s3))

  , testCase "parses socket paths containing commas and session 0" $ do
      s0 <- either (fail . show) pure (parseSessionId "$0")
      parseTmuxEnv "/tmp/a,b,c/sock,42,0"
        @?= Right (TmuxEnvHint (Os.fromBytestring "/tmp/a,b,c/sock") 42 (Just s0))

  , testCase "parses -1 session index as Nothing" $ do
      parseTmuxEnv "/tmp/tmux-1000/default,99,-1"
        @?= Right (TmuxEnvHint (Os.fromBytestring "/tmp/tmux-1000/default") 99 Nothing)

  , testCase "rejects empty, NUL, malformed comma layout, bad pid and bad session" $ do
      parseTmuxEnv "" @?= Left EmptyTmuxEnv
      parseTmuxEnv "/tmp/a\NULb,1,0" @?= Left InvalidTmuxEnv
      parseTmuxEnv "/tmp/sock,1" @?= Left InvalidTmuxEnv
      parseTmuxEnv ",1,0" @?= Left InvalidTmuxEnv
      parseTmuxEnv "/tmp/sock,01,0" @?= Left InvalidTmuxEnvPid
      parseTmuxEnv "/tmp/sock,0,0" @?= Left InvalidTmuxEnvPid
      parseTmuxEnv "/tmp/sock,-5,0" @?= Left InvalidTmuxEnvPid
      parseTmuxEnv "/tmp/sock,abc,0" @?= Left InvalidTmuxEnvPid
      parseTmuxEnv "/tmp/sock,10," @?= Left InvalidTmuxEnvSession
      parseTmuxEnv "/tmp/sock,10,01" @?= Left InvalidTmuxEnvSession
      parseTmuxEnv "/tmp/sock,10,-2" @?= Left InvalidTmuxEnvSession
      parseTmuxEnv "/tmp/sock,10,x" @?= Left InvalidTmuxEnvSession

  , testCase "parses TMUX_PANE and rejects invalid prefix or invalid UTF-8" $ do
      p7 <- either (fail . show) pure (parsePaneId "%7")
      parseTmuxPaneEnv "%7" @?= Right p7
      parseTmuxPaneEnv "@7" @?= Left (InvalidId '%' "@7")
      parseTmuxPaneEnv (Bytes.pack [0xff]) @?= Left (InvalidId '%' "")
  ]
