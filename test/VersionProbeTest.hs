module VersionProbeTest (tests) where

import Control.DeepSeq (force)
import Control.Exception (evaluate)
import Control.Monad (forM_)
import Data.ByteString qualified as Bytes
import Data.Text.Encoding qualified as Utf8
import LibTmux.Internal.Frame qualified as F
import LibTmux.Internal.VersionProbe qualified as P
import LibTmux.Version qualified as V
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit

tests :: TestTree
tests = testGroup "hook-free version probe"
  [ testCase "only a closed nonce-qualified non-command reaches run-shell -C" $ do
      nonce <- require (F.parseNonce token)
      P.versionArguments nonce @?= ["run-shell", "-C", F.scalarFormat nonce "#{version}"]
  , testCase "the daemon's failed parse supplies a bounded version without stdout" $ do
      nonce <- require (F.parseNonce token)
      forM_ ["3.2", "3.3a", "3.8"] $ \release -> do
        expected <- require (V.parseVersion release)
        P.decodeVersionProbe nonce (Just 1) ""
          ("unknown command: " <> F.scalarFormat nonce (encode release) <> "\n") @?= Right expected
  , testCase "every native token spelling survives the decoder's exact round trip" $ do
      nonce <- require (F.parseNonce token)
      forM_ ["3.3a", "3.8", "3.8a", "3.9", "3.10", "next-3.9", "3.8-rc", "3.8-rc1", "3.8-rc2", "3.8-rc3"] $ \release -> do
        expected <- require (V.parseVersion release)
        V.renderVersion expected @?= release
        P.decodeVersionProbe nonce (Just 1) "" (daemonReply nonce release) @?= Right expected
        evaluate (force expected) >>= (@?= expected)
  , testCase "a failed legacy option lookup carries the actual older daemon release" $ do
      nonce <- require (F.parseNonce token)
      expected <- require (V.parseVersion "3.1c")
      P.decodeVersionProbe nonce (Just 1) ""
        ("invalid option: " <> F.scalarFormat nonce "3.1c" <> "\n") @?= Right expected
  , testCase "legacy usage and protocol refusal stay distinct from an observed version" $ do
      nonce <- require (F.parseNonce token)
      P.decodeVersionProbe nonce (Just 1) ""
        "usage: run-shell [-b] [-t target-pane] shell-command\n" @?= Left P.LegacyProbeRequired
      P.decodeVersionProbe nonce (Just 1) ""
        "server version is too old for client\n" @?= Left P.IncompatibleClientProtocol
      P.decodeVersionProbe nonce (Just 0) ""
        "server version is too old for client\n"
        @?= Left (P.UnexpectedProbeReply (Just 0) "server version is too old for client\n")
  , testCase "the decoder neither guesses a release nor accepts a respelled one" $ do
      nonce <- require (F.parseNonce token)
      forM_ ["master", "3.8-dev", "3.8-rc0", "next-3.8a", "openbsd-7.4"] $ \unknown ->
        P.decodeVersionProbe nonce (Just 1) "" (daemonReply nonce unknown)
          @?= Left (P.InvalidProbeVersion (V.MalformedVersion unknown))
      P.decodeVersionProbe nonce (Just 1) "" (daemonReply nonce "tmux 3.8")
        @?= Left (P.UnexpectedProbeReply (Just 1) (daemonReply nonce "tmux 3.8"))
  , testCase "an unexpected reply keeps its exit status and at most 512 diagnostic bytes" $ do
      nonce <- require (F.parseNonce token)
      P.decodeVersionProbe nonce (Just 1) "" "launcher: tmux is not installed\n"
        @?= Left (P.UnexpectedProbeReply (Just 1) "launcher: tmux is not installed\n")
      P.decodeVersionProbe nonce (Just 127) "" (Bytes.replicate 600 120)
        @?= Left (P.UnexpectedProbeReply (Just 127) (Bytes.replicate 512 120))
      P.decodeVersionProbe nonce (Just 0) "" ("invalid option: " <> F.scalarFormat nonce "3.1c" <> "\n")
        @?= Left (P.UnexpectedProbeReply (Just 0) ("invalid option: " <> F.scalarFormat nonce "3.1c" <> "\n"))
  , testCase "unrelated status, stdout and diagnostic data cannot become version evidence" $ do
      nonce <- require (F.parseNonce token)
      let reply = "unknown command: " <> F.scalarFormat nonce "3.8" <> "\n"
          cases = [(Nothing, "", reply), (Just 0, "", reply), (Just 1, "stdout", reply),
                   (Just 1, "", "prefix\n" <> reply), (Just 1, "", reply <> "extra\n"),
                   (Just 1, "", "unknown command: " <> Bytes.replicate 64 98 <> ":3.8:" <> token <> "\n")]
      forM_ cases $ \(status, output, diagnostic) ->
        case P.decodeVersionProbe nonce status output diagnostic of
          Left _ -> pure ()
          Right _ -> assertFailure "invalid probe response became a version"
  ]
  where
    token = Bytes.replicate 64 97
    encode = Utf8.encodeUtf8
    daemonReply nonce release = "unknown command: " <> F.scalarFormat nonce (encode release) <> "\n"

require :: Show problem => Either problem a -> IO a
require = either (fail . show) pure
