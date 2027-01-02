module CreationTest (tests) where

import Data.List.NonEmpty (NonEmpty (..))
import Control.Monad (forM_)
import Data.ByteString (ByteString)
import Data.ByteString qualified as Bytes
import Data.Text qualified as Text
import LibTmux.Id qualified as Id
import LibTmux.Creation qualified as Creation
import LibTmux.Internal.Command qualified as C
import LibTmux.Internal.Frame qualified as F
import LibTmux.Snapshot qualified as Snapshot
import LibTmux.Value qualified as Value
import System.OsString.Posix qualified as Os
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase, (@?=))

tests :: TestTree
tests = testGroup "creation receipts"
  [ testCase "window placement keeps exact session and index context" $ do
      nonce <- require (F.parseNonce token)
      session <- require (Id.parseSessionId "$1")
      index <- require (Value.mkWindowIndex 4)
      let prefix = ["new-window", "-d", "-P", "-F", C.sessionCreationFormat nonce, "-t"]
      forM_ [(C.NextFree session, ["$1:"]),
             (C.At session index, ["$1:4"]),
             (C.Before session index, ["$1:4", "-b"]),
             (C.After session index, ["$1:4", "-a"])] $ \(placement, target) ->
        C.compileCreation nonce (C.NewWindow placement Creation.defaultWindowOptions) @?=
          Right (prefix <> target <> ["--"])
  , testCase "window names and cwd expand literally while command and environment retain bytes" $ do
      nonce <- require (F.parseNonce token)
      session <- require (Id.parseSessionId "$1")
      let settings = Creation.defaultWindowOptions
            { Creation.windowLabel = Just "#{pid};"
            , Creation.windowDirectory = Just (Os.fromBytestring "/tmp/#{pid};")
            , Creation.windowEnvironment = [(Os.fromBytestring "KEY", Os.fromBytestring "#{pid};")]
            , Creation.selectWindow = True
            , Creation.collision = Creation.ReplaceOccupied
            , Creation.windowProcess = Creation.DirectCommand (Os.fromBytestring "/bin/printf")
                (Os.fromBytestring "%s" :| [Os.fromBytestring "#{pid};"])
            }
      C.compileCreation nonce (C.NewWindow (C.NextFree session) settings) @?= Right
        ["new-window", "-P", "-F", C.sessionCreationFormat nonce, "-t", "$1:", "-k"
        , "-n", "#{a:35}{pid}\\;", "-c", "/tmp/#{a:35}{pid}\\;"
        , "-e", "KEY=#{pid}\\;", "--", "/bin/printf", "%s", "#{pid}\\;"]
  , testCase "split lowering targets one pane in one exact link" $ do
      nonce <- require (F.parseNonce token)
      session <- require (Id.parseSessionId "$1")
      pane <- require (Id.parsePaneId "%3")
      index <- require (Value.mkWindowIndex 4)
      cells <- require (Value.mkDimension 20)
      let split size = C.SplitPane session index pane
            Creation.defaultSplitOptions {Creation.direction = Creation.LeftRight,
              Creation.size = size, Creation.before = True, Creation.fullWindow = True,
              Creation.zoom = True}
          prefix = ["split-window", "-d", "-P", "-F", C.sessionCreationFormat nonce,
            "-t", "$1:4.%3", "-h", "-b", "-f", "-Z", "-l"]
      C.compileCreation nonce (split (Creation.SplitCells cells)) @?= Right (prefix <> ["20", "--"])
      C.compileCreation nonce (split (Creation.SplitPercent 25)) @?= Right (prefix <> ["25%", "--"])
      forM_ [0, 101] $ \percentage ->
        C.compileCreation nonce (split (Creation.SplitPercent percentage)) @?=
          Left (C.InvalidOperand "split.size" "percentage must be between 1 and 100")
  , testCase "window and split operands share pre-admission bounds" $ do
      nonce <- require (F.parseNonce token)
      session <- require (Id.parseSessionId "$1")
      pane <- require (Id.parsePaneId "%3")
      index <- require (Value.mkWindowIndex 2147483648)
      maximumIndex <- require (Value.mkWindowIndex 2147483647)
      small <- require (Value.mkWindowIndex 0)
      huge <- require (Value.mkDimension 2147483648)
      C.compileCreation nonce (C.NewWindow (C.At session index)
        Creation.defaultWindowOptions) @?= Left (C.InvalidOperand "window.index" "index exceeds 2147483647")
      C.compileCreation nonce (C.NewWindow (C.After session maximumIndex)
        Creation.defaultWindowOptions) @?=
          Left (C.InvalidOperand "window.index" "cannot insert after 2147483647")
      C.compileCreation nonce (C.NewWindow (C.NextFree session)
        Creation.defaultWindowOptions {Creation.windowLabel = Just (Snapshot.labelFromBytes (Bytes.replicate 10000 35))}) @?=
          Left (C.EncodedCommandTooLarge "window.creation")
      C.compileCreation nonce (C.SplitPane session small pane
        Creation.defaultSplitOptions {Creation.size = Creation.SplitCells huge}) @?=
          Left (C.InvalidOperand "split.size" "size exceeds 2147483647 cells")
      C.compileCreation nonce (C.SplitPane session small pane
        Creation.defaultSplitOptions {Creation.splitProcess = Creation.ShellCommand "bad\NULcommand"}) @?=
          Left (C.NulOperand "initialProcess")
  , testCase "default creation keeps tmux process defaults and requests detached receipts" $ do
      nonce <- require (F.parseNonce token)
      C.compileSessionCreation nonce C.defaultSessionOptions @?=
        Right ["new-session", "-d", "-P", "-F", C.sessionCreationFormat nonce, "--"]
  , testCase "creation distinguishes format operands from literal process and environment bytes" $ do
      nonce <- require (F.parseNonce token)
      width <- require (Value.mkDimension 120)
      let options = C.defaultSessionOptions
            { C.name = Just "#{pid};"
            , C.windowName = Just (Snapshot.labelFromBytes "#[red]")
            , C.workingDirectory = Just (Os.fromBytestring "/tmp/#{pid};")
            , C.environment = [(Os.fromBytestring "KEY", Os.fromBytestring "#{pid};")]
            , C.width = Just width
            , C.updateEnvironment = False
            , C.process = C.ShellCommand "printf '%s' '#{pid}';"
            }
      C.compileSessionCreation nonce options @?= Right
        ["new-session", "-d", "-P", "-F", C.sessionCreationFormat nonce
        , "-s", "#{a:35}{pid}\\;", "-n", "#{a:35}[red]"
        , "-c", "/tmp/#{a:35}{pid}\\;", "-x", "120", "-E"
        , "-e", "KEY=#{pid}\\;", "--", "printf '%s' '#{pid}'\\;"]
  , testCase "native argv and empty shell input retain their distinct command forms" $ do
      nonce <- require (F.parseNonce token)
      let compile process = C.compileSessionCreation nonce
            C.defaultSessionOptions {C.process = process}
          base = ["new-session", "-d", "-P", "-F", C.sessionCreationFormat nonce, "--"]
      compile (C.DirectCommand (Os.fromBytestring "/bin/printf")
        (Os.fromBytestring "%s" :| [Os.fromBytestring "#{pid};"])) @?=
        Right (base <> ["/bin/printf", "%s", "#{pid}\\;"])
      compile (C.ShellCommand "") @?= Right (base <> [""])
  , testCase "creation rejects invalid domains and bounded vectors before expansion" $ do
      nonce <- require (F.parseNonce token)
      large <- require (Value.mkDimension 65536)
      let compile = C.compileSessionCreation nonce
      compile C.defaultSessionOptions {C.name = Just "bad\NULname"} @?=
        Left (C.NulOperand "session.name")
      compile C.defaultSessionOptions {C.environment = [(Os.fromBytestring "A=B", Os.fromBytestring "x")]} @?=
        Left (C.InvalidOperand "environment" "invalid variable name")
      compile C.defaultSessionOptions {C.environment = [(Os.fromBytestring "", Os.fromBytestring "x")]} @?=
        Left (C.InvalidOperand "environment" "invalid variable name")
      compile C.defaultSessionOptions {C.width = Just large} @?=
        Left (C.InvalidOperand "width" "dimension exceeds 65535 cells")
      compile C.defaultSessionOptions {C.process = C.DirectCommand (Os.fromBytestring "/bin/echo")
        (Os.fromBytestring "x" :| repeat (Os.fromBytestring "x"))} @?=
        Left (C.InvalidOperand "initialProcess" "argument count exceeds 4096")
      compile C.defaultSessionOptions {C.environment = repeat (Os.fromBytestring "A", Os.fromBytestring "x")} @?=
        Left (C.InvalidOperand "environment" "variable count exceeds 4096")
      compile C.defaultSessionOptions {C.windowName = Just (Snapshot.labelFromBytes (Bytes.replicate 10000 35))} @?=
        Left (C.EncodedCommandTooLarge "session.creation")
  , testCase "creation fits the native command message including argv terminators" $ do
      nonce <- require (F.parseNonce token)
      base <- require (C.compileSessionCreation nonce C.defaultSessionOptions)
      let cost = sum . map ((+ 1) . Bytes.length)
          available = 16364 - cost base - 4
          compile count = cost <$> C.compileSessionCreation nonce
            C.defaultSessionOptions {C.name = Just (Text.replicate count "x")}
      compile available @?= Right 16364
      compile (available + 1) @?= Left (C.EncodedCommandTooLarge "session.creation")
  , testCase "creation bounds expanded argv with room for client arguments" $ do
      nonce <- require (F.parseNonce token)
      let compile options = length <$> C.compileSessionCreation nonce options
          direct count = C.defaultSessionOptions {C.process = C.DirectCommand
            (Os.fromBytestring "/bin/echo") (Os.fromBytestring "x" :| replicate (count - 1) (Os.fromBytestring "x"))}
      compile (direct 4083) @?= Right 4090
      compile (direct 4084) @?= Left (C.EncodedCommandTooLarge "session.creation")
      compile C.defaultSessionOptions {C.environment = replicate 2043
        (Os.fromBytestring "A", Os.fromBytestring "x")} @?=
        Left (C.EncodedCommandTooLarge "session.creation")
  , testCase "creation prints only nonce-qualified native identities" $ do
      nonce <- require (F.parseNonce token)
      C.sessionCreationFormat nonce @?= F.scalarFormat nonce
        "#{pid} #{session_id} #{window_id} #{pane_id} #{window_index}"
  , testCase "native completion retains every created identity" $ do
      nonce <- require (F.parseNonce token)
      expected <- receipt
      C.decodeSessionCreation nonce (Just 0) (packet line "") "" @?= C.SessionCreated expected
      -- Another client's new session can put a notification before the reply.
      C.decodeSessionCreation nonce (Just 0) ("%sessions-changed\n" <> packet line "%sessions-changed\n") "" @?= C.SessionCreated expected
  , testCase "a rejected command cannot acquire receipts from its diagnostic" $ do
      nonce <- require (F.parseNonce token)
      forM_ [line, line <> "following diagnostic\n", "duplicate session: bad\n" <> line] $ \diagnostic ->
        C.decodeSessionCreation nonce (Just 1) (begin <> diagnostic <> failed <> footer) "" @?=
          C.SessionCreationRejected diagnostic
  , testCase "following hooks cannot replace the primary receipt" $ do
      nonce <- require (F.parseNonce token)
      expected <- receipt
      let guardedHook = "%begin 1794000000 28 0\n" <> framed "200 $9 @8 %7 6" <>
            "%error 1794000000 28 0\n"
      forM_ [guardedHook, "plain hook output\n"] $ \hook -> do
        C.decodeSessionCreation nonce (Just 0) (packet line hook) "" @?= C.SessionCreated expected
        C.decodeSessionCreation nonce (Just 1) (packet line hook) "" @?=
          C.SessionCreatedWithErrors expected hook
  , testCase "incomplete native completion preserves a proved historical receipt" $ do
      nonce <- require (F.parseNonce token)
      expected <- receipt
      let unknown = C.SessionCreationUnknown (Just expected) C.UnexpectedReply
      forM_ [begin <> line, begin <> line <> ended,
             begin <> line <> "%end 1794000000 28 0\n" <> footer,
             begin <> line <> ended <> "%exit terminated\n"] $ \output ->
        C.decodeSessionCreation nonce (Just 0) output "" @?= unknown
      forM_ [Nothing, Just 1, Just 2] $ \status ->
        C.decodeSessionCreation nonce status (packet line "") "" @?= unknown
      C.decodeSessionCreation nonce (Just 0) (packet line "") "unexpected stderr" @?= unknown
      forM_ [begin <> Bytes.init line, begin <> Bytes.take 100 line] $ \output ->
        C.decodeSessionCreation nonce Nothing output "" @?=
          C.SessionCreationUnknown Nothing C.UnexpectedReply
  , testCase "native fields require canonical bounded domains and the matching nonce" $ do
      nonce <- require (F.parseNonce token)
      let unknown = C.SessionCreationUnknown Nothing C.UnexpectedReply
      forM_ ["0 $1 @2 %3 4", "01 $1 @2 %3 4", "2147483648 $1 @2 %3 4",
             "100 $01 @2 %3 4", "100 $4294967296 @2 %3 4", "100 @1 @2 %3 4",
             "100 $1 @2 %3 -1", "100 $1 @2 %3 04", "100 $1 @2 %3 2147483648",
             "100  $1 @2 %3 4", "100\t$1 @2 %3 4", "100 $1 @2 %3 4 extra",
             "100 $1 @2 %3 4\NUL"] $ \payload ->
        C.decodeSessionCreation nonce (Just 0) (packet (framed payload) "") "" @?= unknown
      let wrong = Bytes.replicate 64 98 <> ":100 $1 @2 %3 4:" <> Bytes.replicate 64 98 <> "\n"
      C.decodeSessionCreation nonce (Just 0) (packet wrong "") "" @?= unknown
      C.decodeSessionCreation nonce (Just 0) ("%begin 1794000000 27 1\n" <> line <> ended <> footer) "" @?= unknown
  , testCase "oversized tails cannot erase a bounded receipt or become success" $ do
      nonce <- require (F.parseNonce token)
      expected <- receipt
      let large = Bytes.replicate 1048577 120
          unknown = C.SessionCreationUnknown (Just expected) C.ReplyTooLarge
      C.decodeSessionCreation nonce (Just 0) (packet line large) "" @?= unknown
      C.decodeSessionCreation nonce (Just 0) (packet line "") large @?= unknown
      C.decodeSessionCreation nonce (Just 0) large "" @?=
        C.SessionCreationUnknown Nothing C.ReplyTooLarge
  , testCase "creation success requires a standalone exit footer" $ do
      nonce <- require (F.parseNonce token)
      expected <- receipt
      C.decodeSessionCreation nonce (Just 0) (packet line "junk") "" @?=
        C.SessionCreationUnknown (Just expected) C.UnexpectedReply
  , testCase "creation hook errors require a standalone exit footer" $ do
      nonce <- require (F.parseNonce token)
      expected <- receipt
      C.decodeSessionCreation nonce (Just 1) (packet line "junk") "" @?=
        C.SessionCreationUnknown (Just expected) C.UnexpectedReply
  , testCase "creation rejection requires a standalone exit footer" $ do
      nonce <- require (F.parseNonce token)
      C.decodeSessionCreation nonce (Just 1) (begin <> "rejected\n" <> failed <> "junk" <> footer) "" @?=
        C.SessionCreationUnknown Nothing C.UnexpectedReply
  ]

token, begin, ended, failed, footer, line :: ByteString
token = Bytes.replicate 64 97
begin = "%begin 1794000000 27 0\n"
ended = "%end 1794000000 27 0\n"
failed = "%error 1794000000 27 0\n"
footer = "%exit\n"
line = framed "100 $1 @2 %3 4"

framed :: ByteString -> ByteString
framed value = token <> ":" <> value <> ":" <> token <> "\n"

packet :: ByteString -> ByteString -> ByteString
packet value following = begin <> value <> ended <> following <> footer

receipt :: IO C.SessionReceipt
receipt = C.SessionReceipt 100
  <$> require (Id.parseSessionId "$1")
  <*> require (Id.parseWindowId "@2")
  <*> require (Id.parsePaneId "%3")
  <*> require (Value.mkWindowIndex 4)

require :: Show problem => Either problem value -> IO value
require = either (fail . show) pure
