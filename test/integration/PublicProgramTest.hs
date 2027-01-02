module PublicProgramTest (tests) where

import Control.Concurrent (forkIO, getNumCapabilities, setNumCapabilities, threadDelay, yield)
import Control.Concurrent.Async (asyncThreadId, forConcurrently, race_, wait, withAsync, withAsyncOn)
import Control.Concurrent.STM
import Control.Exception
import Control.Monad (filterM, forM, forM_, forever, when)
import Data.ByteString.Char8 qualified as Bytes
import Data.ByteString.Lazy qualified as Lazy
import Data.List (group, nub)
import Data.Maybe (isJust)
import Data.Text qualified as Text
import Fixture qualified
import GHC.Conc (ThreadStatus (..), listThreads, threadStatus, threadWaitRead)
import GHC.Conc.Sync (threadLabel)
import LibTmux qualified as Tmux
import LibTmux.Capabilities qualified as Cap
import LibTmux.Id qualified as Id
import LibTmux.Internal.Command qualified as Command
import LibTmux.Internal.Frame qualified as Frame
import LibTmux.Internal.Process.Native qualified as Native
import LibTmux.Program qualified as Program
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..))
import System.Directory qualified as Directory
import System.FilePath ((</>), takeDirectory)
import System.Posix.Files qualified as File
import System.Posix.IO qualified as Posix
import System.Posix.Types (Fd (..))
import System.OsString.Posix qualified as Os
import System.Timeout (timeout)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit

-- The floor daemon executes refusal. Enabled workloads are assembled from an
-- actual daemon probe; they are absent, rather than passing empty, below 3.8,
-- where the refusal case takes their place.
tests :: IO TestTree
tests = do
  enabled <- withServer $ \_ server ->
    pure (Cap.supports (Tmux.serverCapabilities server) Cap.ManagedPrograms)
  pure (testGroup "public Program API" [discovery, if enabled then applications else belowRelease])

belowRelease :: TestTree
belowRelease = testCase "a daemon below the Program release refuses every start before a pane exists" $
  withServer $ \_ server -> do
    before <- Tmux.capture server
    let unavailable = Cap.CapabilityUnavailable Cap.ManagedPrograms (Tmux.serverInfo before).version
    try @Cap.CapabilityError (Tmux.runProgram server (options "/bin/true" [])) >>= \case
      Left problem -> problem @?= unavailable
      Right _ -> assertFailure "an unsupported daemon ran a Program"
    try @Cap.CapabilityError (Tmux.withProgram server (options "/bin/cat" ["-"]) (const (pure ()))) >>= \case
      Left problem -> problem @?= unavailable
      Right () -> assertFailure "an unsupported daemon started a Program"
    after <- Tmux.capture server
    map (.ref) (Tmux.sessions after) @?= map (.ref) (Tmux.sessions before)
    map (.ref) (Tmux.panes after) @?= map (.ref) (Tmux.panes before)

discovery :: TestTree
discovery = testCase "daemon discovery and refusal precede application effects" $
  Fixture.withFixture $ \fixture -> do
    alternate <- lookupEnv "LIBTMUX_TEST_CLIENT_TMUX"
    forM_ (fixture.executable : maybe [] pure alternate) $ \client ->
      Tmux.withServer ((config fixture) {Tmux.executable = Os.fromBytestring (Bytes.pack client)}) $ \server -> do
        before <- Tmux.capture server
        Cap.daemonVersion (Tmux.serverCapabilities server) @?= (Tmux.serverInfo before).version
        if Cap.supports (Tmux.serverCapabilities server) Cap.ManagedPrograms
          then Tmux.runProgram server (options "/bin/true" []) >>= \result ->
            result.programExit @?= Program.ProgramExited 0
          else do
            try @Cap.CapabilityError (Tmux.runProgram server (options "/bin/true" [])) >>= \case
              Left (Cap.CapabilityUnavailable Cap.ManagedPrograms version) ->
                version @?= (Tmux.serverInfo before).version
              _ -> assertFailure "unsupported daemon admitted an application"
            Tmux.tryTmux (Tmux.runProgram server (options "/bin/true" [])) >>= \case
              Left (ExceptionWithContext _ (Tmux.CapabilityFailed (Cap.CapabilityUnavailable Cap.ManagedPrograms version))) ->
                version @?= (Tmux.serverInfo before).version
              other -> assertFailure ("tryTmux missed CapabilityError: " <> show other)
        Tmux.tryTmux (Tmux.runProgram server (options "" [])) >>= \case
          Left (ExceptionWithContext _ (Tmux.ProgramFailed (Program.InvalidProgramOptions _))) -> pure ()
          other -> assertFailure ("tryTmux missed InvalidProgramOptions: " <> show other)
        borrowedOnly server

applications :: TestTree
applications = testGroup "enabled application operations"
  [ testCase "native CString paths terminate before bytes outside a slice" $
      withServer $ \fixture server -> do
        snapshot <- Tmux.capture server
        let sliced value = let bytes = Bytes.pack value in
              Bytes.take (Bytes.length bytes) (bytes <> "/unowned-suffix")
        bracket (Native.daemonWatch (sliced fixture.socket) (Tmux.serverInfo snapshot).pid)
          Native.close (const (pure ()))
        bracket (Native.watchDirectory (sliced fixture.directory)) Native.close (const (pure ()))
  , testCase "literal argv, native bytes, cwd, environment and terminal geometry" $
      withServer $ \fixture server -> do
        -- Each output case here ends in a read, and `kept` holds the program
        -- until the screen shows its text.
        let script = "[ -t 0 ] && [ -t 1 ] && [ -t 2 ] || exit 98; printf 'cwd=%s env=%s arg=%s\\n' \"$PWD\" \"$VALUE\" \"$1\"; stty size; IFS= read -r line"
        result <- kept server (options "/bin/sh" ["-c", script, "literal", "#{pid};"])
          { Program.workingDirectory = Just (Os.fromBytestring (Bytes.pack fixture.directory))
          , Program.environment = [(Os.fromBytestring "VALUE", Os.fromBytestring "#{pid};")]
          , Program.columns = 91, Program.rows = 31 } "31 91"
        result.programExit @?= Program.ProgramExited 0
        assertBool "cwd/env/argv changed" (Bytes.pack ("cwd=" <> fixture.directory <> " env=#{pid}; arg=#{pid};") `Bytes.isPrefixOf` result.programOutput.screenBytes)
        assertBool "terminal geometry changed" ("31 91" `Bytes.isInfixOf` result.programOutput.screenBytes)
        bytes <- kept server (Program.programOptions (Os.fromBytestring "/bin/sh")
          [Os.fromBytestring "-c", Os.fromBytestring "printf '%s' \"$1\" | od -An -tx1; IFS= read -r line", Os.fromBytestring "bytes", Os.fromBytestring "\255;#{pid}"])
          "ff 3b 23 7b 70 69 64 7d"
        bytes.programExit @?= Program.ProgramExited 0
        descriptors <- Tmux.runProgram server (options "/bin/sh"
          ["-c", "for fd in /proc/$$/fd/*; do [ -p \"$fd\" ] && exit 93; done; exit 0"])
        descriptors.programExit @?= Program.ProgramExited 0
        File.createSymbolicLink "/bin/true" (fixture.directory </> "-literal")
        leading <- Tmux.runProgram server (options "-literal" [])
          {Program.environment = [(Os.fromBytestring "PATH", Os.fromBytestring (Bytes.pack fixture.directory))]}
        leading.programExit @?= Program.ProgramExited 0
        -- Bash runs the bootstrap and gives both names a meaning of its own.
        -- Read them from the running application, with no shell or screen between.
        Tmux.withProgram server (options "/bin/cat" ["-"])
          {Program.environment = [(Os.fromBytestring "error", Os.fromBytestring "literal error"),
            (Os.fromBytestring "RANDOM", Os.fromBytestring "literal random")]} $ \_ -> do
          (code, rows, errors) <- Fixture.command fixture ["list-panes", "-a", "-F", "#{session_name}:#{pane_pid}"]
          (code, errors) @?= (ExitSuccess, "")
          pid <- case [Bytes.drop 1 rest | row <- Bytes.lines (Lazy.toStrict rows),
              "libtmux-haskell-program-" `Bytes.isPrefixOf` row, let rest = Bytes.dropWhile (/= ':') row] of
            [value] -> pure (Bytes.unpack value)
            _ -> fail "application process was not unique"
          -- The bootstrap takes the overrides as arguments, so they reach this
          -- file only once the application has been executed.
          let exported = Bytes.split '\0' <$> Bytes.readFile ("/proc/" <> pid <> "/environ") >>= \entries ->
                if "error=literal error" `elem` entries then pure entries else threadDelay 10000 >> exported
          entries <- bounded exported
          assertBool "bootstrap altered an application environment value" ("RANDOM=literal random" `elem` entries)
        borrowedOnly server
  , testCase "capture strips ANSI escapes, joins wrapped lines, preserves wide and combining UTF-8 and clips bytes" $
      withServer $ \_ server -> do
        let wide = "\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e"
            combining = "e\xcc\x81"
            longLine = "0123456789abcdefghij0123456789"
            script = "printf '\\033[31mred\\033[0m\\n%s %s\\n%s\\nbad:\\377end\\nfoo\\rbar\\n\\033]0;hidden-osc\\007osc\\n\\033Phidden-dcs\\033\\\\dcs\\ndone\\n' \"$1\" \"$2\" \"$3\"; IFS= read -r line"
        result <- kept server
          (Program.programOptions (Os.fromBytestring "/bin/sh")
            [Os.fromBytestring "-c", Os.fromBytestring script, Os.fromBytestring "vt",
             Os.fromBytestring wide, Os.fromBytestring combining, Os.fromBytestring longLine])
          {Program.columns = 20, Program.rows = 12, Program.historyLines = 0}
          "done"
        let screen = result.programOutput.screenBytes
        assertBool "ANSI escape leaked into capture-pane -J output" (not ("\x1b[" `Bytes.isInfixOf` screen))
        assertBool "stripped text missing" ("red" `Bytes.isInfixOf` screen)
        assertBool "wide CJK text missing" (wide `Bytes.isInfixOf` screen)
        assertBool "combining mark missing" (combining `Bytes.isInfixOf` screen)
        assertBool "wrapped line was not joined by -J" (longLine `Bytes.isInfixOf` screen)
        assertBool "non-UTF-8 byte was not replaced with U+FFFD" ("bad:\xef\xbf\xbd\&end" `Bytes.isInfixOf` screen)
        assertBool "bare CR did not overwrite foo with bar" ("bar" `Bytes.isInfixOf` screen && not ("foo" `Bytes.isInfixOf` screen))
        assertBool "OSC/DCS payload leaked into capture-pane -J output" (not ("hidden-osc" `Bytes.isInfixOf` screen) && not ("hidden-dcs" `Bytes.isInfixOf` screen))
        assertBool "text after OSC/DCS missing" ("osc" `Bytes.isInfixOf` screen && "dcs" `Bytes.isInfixOf` screen)
        -- Two wrapped rows join into one line, so 12 screen rows yield 11 lines.
        length (Bytes.lines screen) @?= 11
        clipped <- kept server
          (Program.programOptions (Os.fromBytestring "/bin/sh")
            [Os.fromBytestring "-c", Os.fromBytestring "printf '%s%s' \"$1\" \"$1\"; IFS= read -r line",
             Os.fromBytestring "clip", Os.fromBytestring wide])
          {Program.outputLimit = 4}
          "\xe6\x97\xa5\xe6"
        Bytes.length clipped.programOutput.screenBytes @?= 4
        assertBool "clipped multi-byte UTF-8 omittedBytes was zero" (clipped.programOutput.omittedBytes > 0)
        borrowedOnly server
  , testCase "scanEnviron finds entries past and across the 64 KiB chunk boundary" $
      Fixture.withFixture $ \fixture -> do
        let path = fixture.directory </> "fake-environ"
            past = Bytes.intercalate "\0" ["PAD=" <> Bytes.replicate 70000 'x', "LIBTMUX_TEST_TOKEN=found", ""]
            straddle = Bytes.intercalate "\0" ["PAD=" <> Bytes.replicate 65528 'x', "LIBTMUX_SPLIT=ok", ""]
            cap = 1048576
            token = "LIBTMUX_AT_LIMIT=1"
            atLimitNoNul = "PAD=" <> Bytes.replicate (cap - 4 - Bytes.length token - 1) 'x' <> "\0" <> token <> "EXTRA"
            pastLimit = Bytes.intercalate "\0" ["PAD=" <> Bytes.replicate cap 'x', token, ""]
        Bytes.writeFile path past
        Native.scanEnviron path "LIBTMUX_TEST_TOKEN=found" >>= (@?= True)
        Native.scanEnviron path "LIBTMUX_TEST_TOKEN=missing" >>= (@?= False)
        Bytes.writeFile path straddle
        Native.scanEnviron path "LIBTMUX_SPLIT=ok" >>= (@?= True)
        Bytes.writeFile path atLimitNoNul
        Native.scanEnviron path token >>= (@?= False)
        Bytes.writeFile path pastLimit
        Native.scanEnviron path token >>= (@?= False)
  , testCase "fast exit, zero arguments, normal 137 and a real signal remain distinct" $
      withServer $ \_ server -> do
        forM_ [1 :: Int .. 3] $ \_ -> do
          result <- Tmux.runProgram server (options "/usr/bin/printf" ["%s", "final-output"])
          result.programExit @?= Program.ProgramExited 0
        -- The output case keeps its program until the screen shows the text:
        -- a retained pane can miss what a program writes right before it exits.
        final <- Tmux.withProgram server (options "/bin/sh" ["-c", "printf '%s' shown-output; IFS= read -r line"]) $ \program -> do
          _ <- shown program "shown-output"
          Program.sendProgramInput program "\n"
          Program.waitProgram program >>= (@?= Program.ProgramExited 0)
          Program.readProgramScreen program
        assertBool "output shown before the exit left the screen" ("shown-output" `Bytes.isPrefixOf` final.screenBytes)
        forM_ [(options "/bin/true" [], Program.ProgramExited 0),
               (options "/bin/sh" ["-c", "exit 137"], Program.ProgramExited 137),
               (options "/bin/sh" ["-c", "kill -KILL $$"], Program.ProgramSignalled "9")] $ \(settings, expected) ->
          Tmux.runProgram server settings >>= \result -> case (result.programExit, expected) of
            (Program.ProgramSignalled actual, Program.ProgramSignalled _) ->
              assertBool "KILL status lost its native signal spelling" (actual `elem` ["9", "KILL"])
            _ -> result.programExit @?= expected
        borrowedOnly server
  , testCase "exit 7, a signal and an immediate exit are reported, and cleanup removes only the owned pane" $
      withServer $ \_ server -> do
        before <- Tmux.capture server
        seven <- Tmux.runProgram server (options "/bin/sh" ["-c", "exit 7"])
        seven.programExit @?= Program.ProgramExited 7
        signalled <- Tmux.runProgram server (options "/bin/sh" ["-c", "kill -TERM $$"])
        case signalled.programExit of
          Program.ProgramSignalled spelling ->
            assertBool "TERM lost its native signal spelling" (spelling `elem` ["15", "TERM"])
          other -> assertFailure ("a signalled program became " <> show other)
        immediate <- Tmux.runProgram server (options "/bin/false" [])
        immediate.programExit @?= Program.ProgramExited 1
        owned <- Tmux.withProgram server (options "/bin/cat" ["-"]) $ \_ -> do
          during <- Tmux.capture server
          pure [pane.ref | pane <- Tmux.panes during, pane.ref `notElem` map (.ref) (Tmux.panes before)]
        length owned @?= 1
        after <- Tmux.capture server
        map (.ref) (Tmux.sessions after) @?= map (.ref) (Tmux.sessions before)
        map (.ref) (Tmux.panes after) @?= map (.ref) (Tmux.panes before)
  , testCase "a space, a dollar, an empty argument, a trailing semicolon and a lone executable stay literal" $
      withServer $ \fixture server -> do
        -- Each probe records its own argv in a file: a retained pane can miss
        -- the end of what a program writes just before it exits.
        let probe = fixture.directory </> "argv-probe"
            alone = fixture.directory </> "one $HOME word;"
            record path line = do
              Bytes.writeFile path ("#!/bin/sh\n" <> line <> " > \"$0.argv\"\n")
              File.setFileMode path 0o700
        record probe "printf '[%s]\\n' \"$@\""
        record alone "printf '%s:%s\\n' \"$#\" \"$0\""
        several <- Tmux.runProgram server (options probe ["two words", "$HOME", "", "tail;"])
        several.programExit @?= Program.ProgramExited 0
        Bytes.readFile (probe <> ".argv") >>= (@?= "[two words]\n[$HOME]\n[]\n[tail;]\n")
        single <- Tmux.runProgram server (options alone [])
        single.programExit @?= Program.ProgramExited 0
        Bytes.readFile (alone <> ".argv") >>= (@?= Bytes.pack ("0:" <> alone <> "\n"))
        borrowedOnly server
  , testCase "an exit wait runs no tmux command until its pane dies, and an immediate exit is observed" $
      Fixture.withFixture $ \fixture -> do
        let wrapper = fixture.directory </> "logging-client"
            calls = fixture.directory </> "client-calls"
        Bytes.writeFile calls ""
        Bytes.writeFile wrapper (Bytes.pack ("#!/bin/sh\nprintf '%s\\n' \"$*\" >> " <> shellWord calls
          <> "\nexec " <> shellWord fixture.executable <> " \"$@\"\n"))
        File.setFileMode wrapper 0o700
        Tmux.withServer ((config fixture) {Tmux.executable = Os.fromBytestring (Bytes.pack wrapper)}) $ \server -> do
          Tmux.withProgram server (options "/bin/sh" ["-c", "IFS= read -r line; exit 7"]) $ \program -> do
            armed <- Bytes.readFile calls
            assertBool ("no pane-died waiter was armed: " <> show armed)
              (any (\call -> "wait-for -E -F" `Bytes.isInfixOf` call && "pane-died" `Bytes.isSuffixOf` call) (Bytes.lines armed))
            Program.waitProgramFor 0.25 program >>= (@?= Nothing)
            waited <- Bytes.readFile calls
            assertBool ("the wait ran tmux: " <> show (Bytes.drop (Bytes.length armed) waited)) (waited == armed)
            withAsync (Program.waitProgram program) $ \observer -> do
              Program.sendProgramInput program "exit\n"
              bounded (wait observer) >>= (@?= Program.ProgramExited 7)
          Tmux.withProgram server (options "/bin/false" []) $ \program ->
            bounded (Program.waitProgram program) >>= (@?= Program.ProgramExited 1)
          borrowedOnly server
  , testCase "an exit is returned while a process that the program left behind still writes" $
      withServer $ \fixture server -> do
        -- tmux shows the status at once. While the terminal has unread bytes it
        -- neither marks the pane dead nor reports the exit.
        let leaving :: String -> String -> Program.ProgramOptions
            leaving child end = options "/bin/sh" ["-c", "timeout -s KILL 8 " <> child <> " & sleep 0.3; " <> end]
            soon name action = timeout 4000000 action >>= maybe (assertFailure (name <> " waited for the other process") >> fail "unreachable") pure
            short program = Program.waitProgramFor 0.2 program >>= maybe (short program) pure
        forM_ [("exit 7", Program.ProgramExited 7), ("kill -TERM $$", Program.ProgramSignalled "15")] $ \(end, expected) ->
          forM_ [("waitProgram", Program.waitProgram), ("waitProgramFor", short),
                 ("terminateProgram", \program -> threadDelay 600000 >> Program.terminateProgram program)] $ \(name, call) ->
            Tmux.withProgram server (leaving "yes background" end) $ \program -> do
              first <- soon name (call program)
              screen <- Program.readProgramScreen program
              later <- mapM (\again -> soon name (again program)) [Program.terminateProgram, Program.waitProgram]
              (name :: String, first, later, screen.historyTruncated) @?= (name, expected, [expected, expected], True)
        -- A wait with less time than the output gets returns the exit as well,
        -- while tmux still holds its report back.
        let held = (== "0") <$> printed fixture
              ["list-panes", "-a", "-f", "#{m:libtmux-haskell-program-*,#{session_name}}", "-F", "#{pane_dead}"]
            brief attempts = do
              answer <- Tmux.withProgram server (leaving "yes background" "exit 7") $ \program -> do
                threadDelay 800000
                first <- Program.waitProgramFor 0.2 program
                (first,) <$> held
              if answer == (Just (Program.ProgramExited 7), True) then pure () else
                if attempts > (1 :: Int) then brief (attempts - 1) else assertFailure ("a short wait gave " <> show answer)
        brief 10
        ran <- soon "runProgram" (Tmux.runProgram server (leaving "yes background" "exit 7"))
        ran.programExit @?= Program.ProgramExited 7
        -- Nothing scrolls here: only the open terminal leaves the screen incomplete.
        -- The rest of the output gets a quarter of a second.
        let exited = fixture.directory </> "exited"
            returned = fixture.directory </> "returned"
            written file = File.modificationTimeHiRes <$> File.getFileStatus file
            marked attempts = do
              (open, truncated) <- Tmux.withProgram server (leaving "tr '\\0' '\\r' < /dev/zero" (": > " <> exited <> "; exit 7")) $ \program -> do
                soon "waitProgram" (Program.waitProgram program) >>= (@?= Program.ProgramExited 7)
                writeFile returned ""
                screen <- Program.readProgramScreen program
                (, screen.historyTruncated) <$> held
              pause <- (-) <$> written returned <*> written exited
              if open then (truncated, pause >= 0.24) @?= (True, True) else
                if attempts > (1 :: Int) then marked (attempts - 1) else assertFailure "tmux reported every exit at once"
        marked 10
        borrowedOnly server
  , testCase "a known exit waits for a user's pipe that is behind" $
      withServer $ \fixture server -> do
        -- More than the pipe itself holds, so that tmux still has the rest.
        let rows = 60000 :: Int
            file = fixture.directory </> "piped"
            piped reader = bracket_ (configured fixture ["set-hook", "-g", "after-new-session", "pipe-pane '" <> reader <> "'"])
              (configured fixture ["set-hook", "-gu", "after-new-session"])
            idle = piped "exec sleep 10"
            printing = options "/bin/sh" ["-c", "seq 1 " <> show rows <> "; exit 7"]
            ended = Program.ProgramExited 7
            within name seconds action = timeout (seconds * 1000000) action >>= maybe (fail (name <> " took too long")) pure
            -- The wait has read the exit and now waits for the pipe.
            heldBack = do
              session <- ownSession server
              let value = printed fixture ["display-message", "-p", "-t", session <> ":", "#{pane_dead} #{pane_dead_status}"]
                  status = value >>= \found -> if found == "0 7" then pure session else threadDelay 20000 >> status
              within "the exit" 5 status <* threadDelay 1000000
        piped ("sleep 4; cat > " <> file <> "; touch " <> file <> "-done") $
          Tmux.withProgram server printing $ \program ->
            withAsync (Program.waitProgram program) $ \observer -> do
              _ <- heldBack
              -- The handle stays free for other calls.
              _ <- within "a read beside the wait" 1 (Program.readProgramScreen program)
              within "the wait" 10 (wait observer) >>= (@?= ended)
        let complete = Directory.doesFileExist (file <> "-done") >>= \done -> if done then pure () else threadDelay 10000 >> complete
        within "the pipe's command" 5 complete
        written <- Bytes.readFile file
        length (Bytes.lines written) @?= rows
        -- Near a caller's deadline the exit is the answer, and it stays.
        idle $ Tmux.withProgram server printing $ \program -> do
          first <- Program.waitProgramFor 3 program
          later <- within "a later call" 1 (mapM ($ program) [Program.waitProgram, Program.terminateProgram])
          (first, later) @?= (Just ended, [ended, ended])
        idle $ Tmux.withProgram server printing $ \program ->
          heldBack >> within "termination" 4 (Program.terminateProgram program) >>= (@?= ended)
        idle $ do
          ran <- Tmux.runProgram server printing {Program.executionTimeout = Just 4}
          ran.programExit @?= ended
        -- A read that fails does not take the exit back.
        idle $ Tmux.withProgram server printing $ \program ->
          withAsync (Program.waitProgram program) $ \observer -> do
            _ <- heldBack
            bracket_ (configured fixture ["set-hook", "-g", "after-display-message", "select-window -t missing"])
              (configured fixture ["set-hook", "-gu", "after-display-message"]) $
              within "the wait" 2 (wait observer) >>= (@?= ended)
        -- Another client takes the pane once the exit is known.
        forM_ [["kill-pane"], ["respawn-pane", "-k"]] $ \change -> idle $ do
          closed <- tryWithContext @SomeException $ Tmux.withProgram server printing $ \program ->
            withAsync (Program.waitProgram program) $ \observer -> do
              session <- heldBack
              configured fixture (change <> ["-t", session <> ":"] <> ["exec sleep 10" | length change > 1])
              first <- within "the wait" 2 (wait observer)
              later <- mapM ($ program) [Program.waitProgram, Program.terminateProgram]
              (change, first : later) @?= (change, [ended, ended, ended])
          case closed of
            Right () -> when (length change > 1) $
              ownSession server >>= \session -> configured fixture ["kill-session", "-t", session]
            Left failure -> rethrowIO failure
        borrowedOnly server
  , testCase "strict cwd and failed exec differ from application exit 127" $
      withServer $ \_ server -> do
        missingCwd <- Tmux.runProgram server (options "/bin/true" [])
          {Program.workingDirectory = Just (Os.fromBytestring "/libtmux-haskell-missing-cwd")}
        case missingCwd.programExit of
          Program.ProgramStartFailed (Program.StartFailure Program.WorkingDirectory _) -> pure ()
          other -> assertFailure ("cwd failure became " <> show other)
        missing <- Tmux.runProgram server (options "/libtmux-haskell-missing-executable" [])
        missing.programExit @?= Program.ProgramStartFailed (Program.StartFailure Program.Executable 127)
        normal <- Tmux.runProgram server (options "/bin/sh" ["-c", "exit 127"])
        normal.programExit @?= Program.ProgramExited 127
        borrowedOnly server
  , testCase "removing, moving or emptying the pane wakes an observation while the borrowed daemon stays alive" $
      withServer $ \fixture server -> forM_ [(False, ["kill-pane", "-t"]), (True, ["kill-pane", "-t"]), (True, ["break-pane", "-d", "-s"]),
          (False, ["join-pane", "-d", "-t", "fixture:", "-s"]), (False, ["respawn-pane", "-k", "-E", "-t"])] $ \(hasForeign, change) -> do
        observed <- newEmptyTMVarIO
        selected <- newEmptyTMVarIO
        outcome <- tryWithContext @SomeException $ Tmux.withProgram server (options "/bin/cat" ["-"]) $ \program -> do
          snapshot <- Tmux.capture server
          session <- case [value | value <- Tmux.sessions snapshot, value.name /= "fixture"] of
            [value] -> pure (Text.unpack (Tmux.renderSessionId (Tmux.sessionId value.ref)))
            _ -> fail "owned application session was not unique"
          atomically (putTMVar selected session)
          if not hasForeign then do
            configured fixture ["resize-window", "-t", session <> ":", "-x", "81", "-y", "25"]
            configured fixture ["resize-window", "-t", session <> ":", "-x", "80", "-y", "24"]
            Program.waitProgramFor 0.001 program >>= (@?= Nothing)
          else pure ()
          (code, pane, errors) <- Fixture.command fixture ["display-message", "-p", "-t", session <> ":", "#{pane_id}"]
          (code, errors) @?= (ExitSuccess, "")
          if hasForeign then configured fixture ["split-window", "-t", session <> ":", "/bin/cat", "-"] else pure ()
          -- Another pane comes and goes without ending the observation.
          if hasForeign then Program.waitProgramFor 0.05 program >>= (@?= Nothing) else pure ()
          configured fixture (change <> [Bytes.unpack (Bytes.takeWhile (/= '\n') (Lazy.toStrict pane))])
          result <- try @Program.ProgramError (Program.waitProgramFor 0.1 program)
          atomically (putTMVar observed result)
        session <- atomically (tryReadTMVar selected) >>= maybe (assertFailure ("the program did not start: " <> show (() <$ outcome))) pure
        (present, _, _) <- Fixture.command fixture ["has-session", "-t", session]
        if present == ExitSuccess then configured fixture ["kill-session", "-t", session] else pure ()
        either (\(ExceptionWithContext context _) -> mapM_ Program.resumeProgramCleanup (Program.programRecoveries context)) pure outcome
        atomically (tryReadTMVar observed) >>= \case
          Just (Left (Program.ProgramObservationLost _)) -> pure ()
          other -> assertFailure ("the observation after " <> unwords change <> " became " <> show other)
        borrowedOnly server
  , testCase "terminateProgram reports the signal that ended a running program" $
      withServer $ \_ server -> do
        forM_ [("", ["15", "TERM"]), ("trap '' HUP TERM; ", ["9", "KILL"])] $ \(resist, spellings) -> do
          ended <- Tmux.withProgram server (options "/bin/sh" ["-c", resist <> "printf started; exec /bin/cat -"]) $ \program ->
            shown program "started" >> Program.terminateProgram program
          case ended of
            Program.ProgramSignalled spelling ->
              assertBool ("a terminated program reported signal " <> show spelling) (spelling `elem` spellings)
            other -> assertFailure ("a terminated program became " <> show other)
        borrowedOnly server
  , testCase "a pane removed or respawned before or during terminateProgram is a prompt, lasting loss" $
      withServer $ \fixture server -> do
        let running = options "/bin/cat" ["-"]
            exiting = options "/bin/sh" ["-c", "exit 5"]
            now = configured fixture
            -- The daemon makes the change as it records the exit, before the
            -- call can read it.
            recorded command = configured fixture ["set-hook", "-g", "pane-died", unwords (map shellWord command)]
            cases = [(verb <> " " <> order, settings, \target -> change target [verb, "-t", target])
              | verb <- ["kill-pane", "kill-window", "kill-session"]
              , (order, settings, change) <-
                  [ ("before the call, program running", running, const now)
                  , ("before the call, program exited", exiting, \target command -> paneDied fixture target >> now command)
                  , ("during the call", running, const recorded)
                  ]]
              <> [("respawn-pane before the call", running, \target -> now ["respawn-pane", "-k", "-t", target, "/bin/cat", "-"])
                 , ("emptied before the call, program running", running, \target -> now ["respawn-pane", "-k", "-E", "-t", target])
                 , ("emptied before the call, program exited", exiting, \target -> paneDied fixture target >> now ["respawn-pane", "-k", "-E", "-t", target])]
            wrong = \case
              answers@(Just (Left (Tmux.ProgramFailed (Program.ProgramObservationLost _))) : _) -> not (same answers)
              _ -> True
        answered <- forM cases $ \(order, settings, before) ->
          (order,) <$> terminating fixture server settings before (const (pure ()))
            `finally` configured fixture ["set-hook", "-gu", "pane-died"]
        allRight [entry | entry@(_, answers) <- answered, wrong answers]
  , testCase "a respawn whose replacement has already ended is a loss, also beside a slow hook" $
      withServer $ \fixture server -> do
        let replaced :: String -> Program.ProgramOptions -> (String -> IO ()) -> IO (Bool, Bool, [Bool], [Bytes.ByteString])
            replaced event settings before = do
              answers <- newEmptyTMVarIO
              selected <- newEmptyTMVarIO
              outcome <- bracket_ (configured fixture ["set-hook", "-g", event, "run-shell 'sleep 1'"]) (configured fixture ["set-hook", "-gu", event]) $
                tryWithContext @SomeException $ Tmux.withProgram server settings {Program.commandTimeout = 10} $ \program -> do
                  target <- (<> ":") <$> ownSession server
                  atomically (putTMVar selected target)
                  before target
                  -- The renamed window starts the slow hook before the respawn.
                  configured fixture ["rename-window", "-t", target, "busy"]
                  configured fixture ["respawn-pane", "-k", "-t", target, "echo theirs; exit 42"]
                  paneDied fixture target
                  waited <- try @Program.ProgramError (Program.waitProgram program)
                  screen <- try @Tmux.TmuxException (Program.readProgramScreen program)
                  atomically (putTMVar answers (case waited of Left (Program.ProgramObservationLost _) -> True; _ -> False, either (const True) (const False) screen))
              (lostExit, lostScreen) <- atomically (tryReadTMVar answers) >>= maybe (either rethrowIO (const (fail "no answer")) outcome) pure
              target <- atomically (readTMVar selected)
              left <- printed fixture ["display-message", "-p", "-t", target, "#{pane_dead} #{pane_dead_status}"]
              configured fixture ["kill-session", "-t", target]
              let recoveries = either (\(ExceptionWithContext context _) -> Program.programRecoveries context) (const []) outcome
              mapM_ Program.resumeProgramCleanup recoveries
              borrowedOnly server
              pure (lostExit, lostScreen, map (isJust . Program.programCleanupFailure) recoveries, [Bytes.pack left])
        forM_ ["window-renamed", "pane-died", "window-layout-changed", "pane-created"] $ \event ->
          forM_ [("running", options "/bin/cat" ["-"], const (pure ())), ("ended", options "/bin/sh" ["-c", "exit 5"], paneDied fixture)] $ \(state, settings, before) -> do
            answer <- replaced event settings before
            (event, state :: String, answer) @?= (event, state, (True, True, [], ["1 42"]))
  , testCase "a pane removed after terminateProgram leaves its outcome in place" $
      withServer $ \fixture server -> do
        let wrong = \case answers@(Just (Right (Program.ProgramSignalled _)) : _) -> not (same answers); _ -> True
        answered <- forM ["kill-pane", "kill-window", "kill-session"] $ \removal ->
          (removal,) <$> terminating fixture server (options "/bin/cat" ["-"]) (const (pure ()))
            (\target -> configured fixture [removal, "-t", target])
        allRight [entry | entry@(_, answers) <- answered, wrong answers]
  , testCase "a program stopped before it runs ends by that signal" $
      withServer $ \fixture server -> do
        -- This shell pauses between the claim of the bootstrap and its exec.
        let pausing = fixture.directory </> "pausing-shell"
        writeFile pausing (unlines ["#!/bin/bash",
          "set -- \"${@:1:4}\" \"${5/__libtmux_phase=cwd;/__libtmux_phase=cwd; sleep 5;}\" \"${@:6}\"", "exec /bin/bash \"$@\""])
        File.setFileMode pausing 0o700
        Tmux.withProgram server (options "/bin/cat" ["-"]) {Program.bootstrapShell = Os.fromBytestring (Bytes.pack pausing)} $ \program -> do
          Program.terminateProgram program >>= (@?= Program.ProgramSignalled "15")
          Program.waitProgram program >>= (@?= Program.ProgramSignalled "15")
        borrowedOnly server
  , testCase "cancelled reads of an exit leave it readable" $
      withServer $ \fixture server -> do
        Tmux.withProgram server (options "/bin/sh" ["-c", "exit 5"]) $ \program -> do
          bracket_
            (configured fixture ["set-hook", "-g", "after-display-message", "wait-for -S program-state-read ; wait-for program-state-held"])
            (configured fixture ["set-hook", "-gu", "after-display-message"]) $
            forM_ [1 .. 3 :: Int] $ \_ ->
              withAsync (try @AsyncException (Program.waitProgram program)) $ \observer -> do
                bounded (configured fixture ["wait-for", "program-state-read"])
                throwTo (asyncThreadId observer) ThreadKilled
                bounded (wait observer) >>= (@?= Left ThreadKilled)
          tryWithContext @SomeException (Program.waitProgram program) >>= \case
            Right status -> status @?= Program.ProgramExited 5
            Left (ExceptionWithContext _ problem) -> assertFailure ("an exit after cancelled reads became " <> show problem)
        borrowedOnly server
  , testCase "a cancelled start, read or input gives its request up" $
      withServer $ \fixture server -> do
        let held :: String -> IO a -> IO a
            held event = bracket_ (configured fixture ["set-hook", "-g", event, "wait-for -S program-request-held ; wait-for program-request-never"])
              (configured fixture ["set-hook", "-gu", event])
            cancelled :: IO a -> IO (Either (ExceptionWithContext SomeException) a)
            cancelled action = withAsync (tryWithContext action) $ \owner -> do
              bounded (configured fixture ["wait-for", "program-request-held"])
              throwTo (asyncThreadId owner) ThreadKilled
              timeout 5000000 (wait owner) >>= maybe (assertFailure "a cancelled request did not return") pure
            patient = (options "/bin/cat" ["-"]) {Program.commandTimeout = 2}
        -- With this option a pane that is left does not end with its bootstrap.
        bracket_ (configured fixture ["set-option", "-wg", "remain-on-exit", "on"]) (configured fixture ["set-option", "-wgu", "remain-on-exit"]) $ do
          forM_ ["after-new-session", "after-set-option", "after-resize-window"] $ \event -> do
            outcome <- held event (cancelled (Tmux.withProgram server patient (const (pure ()))))
            (event, raised outcome) @?= (event, (Just ThreadKilled, 0))
            borrowedOnly server
          -- This client creates the session and keeps the reply back.
          let silent = fixture.directory </> "silent-client"
              short = fixture.directory </> "slow"
              forged = "#{s/0(.[0-9a-f]+)$/1\\1/:#{E:hook_flag_F}}"
              unreported = Tmux.withServer ((config fixture) {Tmux.executable = Os.fromBytestring (Bytes.pack silent)}) $ \cut ->
                cancelled (Tmux.withProgram cut patient (const (pure ())))
          writeFile silent (unlines ["#!/bin/sh", "for word; do", "case $word in", "new-session)",
            fixture.executable <> " \"$@\" > /dev/null 2>&1",
            fixture.executable <> " -N -S " <> fixture.socket <> " wait-for -S program-request-held", "exec sleep 30;;",
            -- It can also end each row of one listing early, or have one removal
            -- refused, as tmux does when it is slow.
            "list-panes)", "rm " <> short <> ".list 2> /dev/null && { " <> fixture.executable <> " \"$@\" | sed 's/:[^:]*$//'; exit; };;",
            "*kill-pane*)", "rm " <> short <> ".kill 2> /dev/null && exec " <> fixture.executable <> " -N -S " <> fixture.socket <> " has-session -t =libtmux-refused;;",
            "esac", "done", "exec " <> fixture.executable <> " \"$@\""])
          File.setFileMode silent 0o700
          forM_ [[], [".list"], [".kill"], [".list", ".kill"]] $ \slow -> do
            forM_ slow $ \step -> writeFile (short <> step) ""
            outcome <- unreported
            unused <- filterM (Directory.doesFileExist . (short <>)) slow
            (slow, raised outcome, unused) @?= (slow, (Just ThreadKilled, 0), [])
            borrowedOnly server
          -- A hook that prints another pane does not make it the program's, also
          -- when it copies the library's line or turns that line's answer around.
          configured fixture ["new-window", "-d", "-t", "fixture:", "exec /bin/sleep 60"]
          others <- map fst <$> paneRows fixture
          -- Without the option the program's pane is gone before the listing.
          forM_ [(remain, line) | remain <- ["off", "on"], line <- ["#{pane_id}", "#{E:hook_flag_F}", "#{hook_flag_F}", "", forged]] $ \(remain, line) -> do
            configured fixture ["set-option", "-wg", "remain-on-exit", remain]
            outcome <- bracket_ (configured fixture ["set-hook", "-g", "after-list-panes", "display-message -p -t " <> last others <> " '" <> line <> "'"])
              (configured fixture ["set-hook", "-gu", "after-list-panes"]) unreported
            left <- map fst <$> paneRows fixture
            (remain, line, raised outcome, left) @?= (remain, line, (Just ThreadKilled, 0), others)
            either (\(ExceptionWithContext context _) -> mapM_ Program.resumeProgramCleanup (Program.programRecoveries context)) pure outcome
          configured fixture ["kill-pane", "-t", last others]
          -- A hook's pane that quotes the program's command is not the program's.
          let quoting = "run-shell \"" <> fixture.executable <> " -N -S " <> fixture.socket
                <> " split-window -d -t fixture: /bin/sh -c 'exec /bin/sleep 30' #{q:pane_start_command}\""
          beside <- bracket_ (configured fixture ["set-hook", "-g", "after-new-session", quoting]) (configured fixture ["set-hook", "-gu", "after-new-session"]) $
            unreported
          remaining <- paneRows fixture
          (raised beside, length remaining, length [row | (_, row) <- remaining, "libtmux-program" `Bytes.isInfixOf` row, " 0 /bin/sh" `Bytes.isInfixOf` row])
            @?= ((Just ThreadKilled, 0), 2, 1)
          withoutOthers fixture server
        Tmux.withProgram server patient $ \program -> do
          forM_ [("after-capture-pane", () <$ Program.readProgramScreen program),
                 ("after-send-keys", Program.sendProgramInput program "cancelled\n")] $ \(event, request) ->
            held event $ forM_ [1 .. 3 :: Int] $ \_ -> do
              outcome <- cancelled request
              (event, raised outcome) @?= (event, (Just ThreadKilled, 0))
          Program.sendProgramInput program "after cancellations\n"
          () <$ shown program "after cancellations"
        borrowedOnly server
  , testCase "a format that tmux stopped reading allows nothing" $
      withServer $ \fixture _ -> do
        configured fixture ["new-window", "-d", "-t", "fixture:", "exec /bin/sleep 60"]
        others <- map fst <$> paneRows fixture
        -- Each option doubles the work, so the 100 ms of tmux end in the last one.
        configured fixture ["set-option", "-g", "@slow0", "x"]
        forM_ [1 .. 24 :: Int] $ \level -> do
          let half = "#{?#{E:@slow" <> show (level - 1) <> "},,}"
          configured fixture ["set-option", "-g", "@slow" <> show level, half <> half]
        pane <- either (assertFailure . show) pure (Id.parsePaneId (Text.pack (last others)))
        nonce <- either (assertFailure . show) pure (Frame.parseNonce (Bytes.replicate 64 'a'))
        let registered = printed fixture ["wait-for", "-E", "-l", "pane-created"] >>= \names ->
              if null names then threadDelay 10000 >> registered else pure (Bytes.pack (takeWhile (/= '\n') names))
            witnessed action = withAsync (Fixture.command fixture ["wait-for", "-E", "pane-created"]) $ \witness ->
              bounded registered >>= action >> () <$ bounded (wait witness)
            perform change guarded = do
              arguments <- either (assertFailure . show) pure (Command.compileProgramMutation nonce guarded)
              (_, output, _) <- Fixture.command fixture (map (change . Bytes.unpack) arguments)
              pure (Lazy.toStrict output)
        -- A capture counts as whole only on a full answer about its rows.
        fields <- words <$> printed fixture ["display-message", "-p", "-t", last others, "#{pane_pid} #{pane_width} #{pane_height}"]
        (pid, columns, rows) <- case fields of
          [pid, columns, rows] -> pure (read pid, read columns, read rows)
          _ -> assertFailure (show fields)
        forM_ [("#{alternate_on}", False), ("#{E:@slow24}", True)] $ \(question, partial) -> witnessed $ \client -> do
          output <- perform (Text.unpack . Text.replace "#{alternate_on}" question . Text.pack)
            (Command.ProgramGuarded (Command.ProgramIdentity pane pid) client False (Command.ProgramCapture pane "captured" 10 columns rows))
          (question, [stage | stage <- ["partial", "applied"], Frame.scalarFormat nonce stage `elem` Bytes.lines output])
            @?= (question, ["partial" | partial] <> ["applied"])
        -- A comparison that tmux stopped has two empty texts, which are equal.
        -- The refused removal leaves the witness to the next one.
        witnessed $ \client ->
          forM_ [("#{==:#{E:@slow24}#{pane_id},%999999}", others), ("#{==:#{pane_id}," <> Bytes.pack (last others) <> "}", init others)] $ \(own, expected) -> do
            _ <- perform id (Command.ProgramGuarded (Command.ProgramIdentity pane 0) client False (Command.ProgramKillPane pane own))
            left <- map fst <$> paneRows fixture
            (own, left) @?= (own, expected)
  , testCase "an exception while a scope closes waits until nothing is left" $
      withServer $ \fixture server -> do
        -- The program makes the close take its 100 ms for TERM.
        let own = fixture.directory </> "stubborn-pid"
            stubborn = options "/bin/sh" ["-c", "trap '' HUP TERM; printf %s \"$$\" > \"$1\"; exec /bin/sleep 30", "app", own]
        forM_ [(cut, delay) | cut <- [False, True], delay <- [0, 20000, 60000, 110000, 160000]] $ \(cut, delay) -> do
          entered <- newEmptyTMVarIO
          release <- newEmptyTMVarIO
          answer <- newEmptyTMVarIO
          Bytes.writeFile own ""
          let body _ = do
                pid <- bounded written
                atomically (putTMVar entered pid)
                atomically (readTMVar release)
              written = Bytes.readFile own >>= \pid -> if Bytes.null pid then threadDelay 1000 >> written else pure pid
          withAsync (mask $ \restore -> tryWithContext @SomeException (restore (Tmux.withProgram server stubborn body))
              >>= atomically . putTMVar answer) $ \owner -> do
            pid <- timeout 5000000 (atomically (readTMVar entered)) >>= maybe (fail "the program never started") pure
            if cut then throwTo (asyncThreadId owner) ThreadKilled else atomically (putTMVar release ())
            threadDelay delay
            throwTo (asyncThreadId owner) UserInterrupt
            outcome <- timeout 5000000 (atomically (readTMVar answer)) >>= maybe (fail "the scope never closed") pure
            running <- Directory.doesPathExist ("/proc/" <> Bytes.unpack pid)
            let (problem, recoveries) = raised outcome
            (cut, delay, running, recoveries) @?= (cut, delay, False, 0)
            -- After a callback that returned, the exception can also arrive behind the scope.
            assertBool ("the scope raised " <> show problem)
              (if cut then problem == Just ThreadKilled else problem `elem` [Just UserInterrupt, Nothing])
            borrowedOnly server
  , testCase "a read, an input or a start that several exceptions stop leaves the handle usable" $
      withServer $ \fixture server -> do
        let patient = (options "/bin/cat" ["-"]) {Program.commandTimeout = 2}
        forM_ ["after-new-session", "after-set-option", "after-resize-window"] $ \event -> do
          stopped fixture event 0 (Tmux.withProgram server patient (const (pure ())))
          borrowedOnly server
        Tmux.withProgram server patient $ \program -> do
          forM_ [("after-capture-pane", () <$ Program.readProgramScreen program),
                 ("after-send-keys", Program.sendProgramInput program "cancelled\n")] $ \(event, request) ->
            forM_ [1 .. 6 :: Int] (const (stopped fixture event 0 request))
          Program.sendProgramInput program "after cancellations\n"
          () <$ shown program "after cancellations"
        borrowedOnly server
  , testCase "a start that several exceptions stop does not keep its lease thread" $
      withServer $ \fixture server -> do
        let leases = listThreads >>= filterM (fmap (`notElem` [ThreadFinished, ThreadDied]) . threadStatus)
              >>= mapM threadLabel >>= pure . length . filter (== Just "libtmux program lease")
            none = leases >>= \count -> if count == 0 then pure () else threadDelay 50000 >> none
        -- The start runs on a busy capability, so the lease thread moves to
        -- another one. Only there can an exception interrupt its cancellation.
        bracket (getNumCapabilities <* setNumCapabilities 4) setNumCapabilities $ \_ ->
          withAsyncOn 0 (forever yield) $ \_ -> withAsyncOn 0 (forever yield) $ \_ ->
            forM_ [1 .. 4 :: Int] $ \_ -> stopped fixture "after-new-session" 600000
              (Tmux.withProgram server (options "/bin/cat" ["-"]) {Program.commandTimeout = 5} (const (pure ())))
        timeout 5000000 none >>= maybe (assertFailure "a cancelled start left its lease thread") pure
        borrowedOnly server
  , testCase "input and cancelled or expired observations leave the owner running" $
      withServer $ \_ server -> do
        Tmux.withProgram server (options "/bin/sh" ["-c", "IFS= read -r line; printf 'ack=%s\\n' \"$line\"; IFS= read -r end"]) $ \program -> do
          Program.waitProgramFor 0.001 program >>= (@?= Nothing)
          observing <- newEmptyTMVarIO
          withAsync (try @AsyncException (atomically (putTMVar observing ()) >> Program.waitProgram program)) $ \observer -> do
            atomically (readTMVar observing)
            throwTo (asyncThreadId observer) ThreadKilled
            bounded (wait observer) >>= (@?= Left ThreadKilled)
          Program.sendProgramInput program "#{pid}; literal\n"
          _ <- shown program "ack=#{pid}; literal"
          Program.sendProgramInput program "\n"
          Program.waitProgram program >>= (@?= Program.ProgramExited 0)
        borrowedOnly server
  , testCase "stale input and cleanup preserve a replacement at dispatch" $
      Fixture.withFixture $ \fixture -> do
        let wrapper = fixture.directory </> "client-wrapper"
            targetFile = fixture.directory </> "replacement-target"
            armFile = fixture.directory </> "replace-before-input"
            reportFile = fixture.directory </> "replacement-input"
            native = shellWord fixture.executable <> " -N -S " <> shellWord fixture.socket
            replacement = "stty -echo -icanon min 1 time 0; " <> native <> " wait-for -S program-replacement-ready; "
              <> native <> " wait-for program-replacement-release; IFS= read -r -t 0.1 -N 1 received; printf '%s' \"$received\" > "
              <> shellWord reportFile <> "; " <> native <> " wait-for -S program-replacement-done"
            shim = "#!/bin/sh\nif [ -f " <> shellWord armFile <> " ]; then\n  for argument in \"$@\"; do\n    case \"$argument\" in *send-keys*)\n"
              <> "      /bin/rm -- " <> shellWord armFile <> "\n      " <> native <> " respawn-pane -k -t \"$(/bin/cat " <> shellWord targetFile <> ")\" /bin/bash -c " <> shellWord replacement <> " || exit $?\n"
              <> "      " <> native <> " wait-for program-replacement-ready || exit $?\n      break;;\n    esac\n  done\nfi\nexec " <> shellWord fixture.executable <> " \"$@\"\n"
        Bytes.writeFile wrapper (Bytes.pack shim)
        File.setFileMode wrapper 0o700
        Tmux.withServer ((config fixture) {Tmux.executable = Os.fromBytestring (Bytes.pack wrapper)}) $ \server -> do
          selected <- newEmptyTMVarIO
          observed <- newEmptyTMVarIO
          outcome <- tryWithContext @SomeException $ Tmux.withProgram server (options "/bin/cat" ["-"]) $ \program -> do
            snapshot <- Tmux.capture server
            session <- case [value | value <- Tmux.sessions snapshot, value.name /= "fixture"] of
              [value] -> pure (Text.unpack (Tmux.renderSessionId (Tmux.sessionId value.ref)))
              _ -> fail "owned application session was not unique"
            (code, pane, errors) <- Fixture.command fixture ["display-message", "-p", "-t", session <> ":", "#{pane_id}"]
            (code, errors) @?= (ExitSuccess, "")
            Bytes.writeFile targetFile (Lazy.toStrict pane)
            Bytes.writeFile armFile "armed"
            atomically (putTMVar selected session)
            refusal <- try @SomeException (Program.sendProgramInput program "must not reach replacement\n")
            configured fixture ["wait-for", "-S", "program-replacement-release"]
            bounded (configured fixture ["wait-for", "program-replacement-done"])
            received <- Bytes.readFile reportFile
            let refused = case refusal of Left _ -> True; Right () -> False
            atomically (putTMVar observed (refused, received))
          case outcome of
            Right () -> do
              session <- bounded (atomically (readTMVar selected))
              configured fixture ["has-session", "-t", session]
              (code, dead, errors) <- Fixture.command fixture ["display-message", "-p", "-t", session <> ":", "#{pane_dead}"]
              (code, dead, errors) @?= (ExitSuccess, "1\n", "")
              configured fixture ["kill-session", "-t", session]
            Left failure -> rethrowIO failure
          (refused, received) <- bounded (atomically (readTMVar observed))
          assertBool "stale input was accepted" refused
          received @?= ""
          borrowedOnly server
  , testCase "capture hooks cannot add output and byte bounds report omission" $ do
      retained <- withServer $ \fixture server -> do
        configured fixture ["set-buffer", "-b", "borrowed", "borrowed bytes"]
        configured fixture ["set-hook", "-g", "after-capture-pane", "display-message -p injected-after-capture"]
        flip finally (configured fixture ["set-hook", "-gu", "after-capture-pane"]) $ do
          result <- kept server (options "/bin/sh" ["-c", "printf %s 0123456789abcdef; IFS= read -r line"])
            {Program.outputLimit = 8} "01234567"
          result.programOutput.screenBytes @?= "01234567"
          assertBool "omitted bytes were hidden" (result.programOutput.omittedBytes > 0)
        (code, buffers, errors) <- Fixture.command fixture ["list-buffers", "-F", "#{buffer_name}"]
        (code, buffers, errors) @?= (ExitSuccess, "borrowed\n", "")
        failure <- tryWithContext @SomeException $
          Tmux.withProgram server (options "/bin/cat" ["-"]) $ \program -> do
            snapshot <- Tmux.capture server
            session <- case [value | value <- Tmux.sessions snapshot, value.name /= "fixture"] of
              [value] -> pure (Text.unpack (Tmux.renderSessionId (Tmux.sessionId value.ref)))
              _ -> fail "owned application session was not unique"
            (splitCode, createdPane, splitErrors) <- Fixture.command fixture
              ["split-window", "-P", "-F", "#{pane_id}", "-t", session <> ":", "/bin/cat", "-"]
            (splitCode, splitErrors) @?= (ExitSuccess, "")
            foreignPane <- case Bytes.lines (Lazy.toStrict createdPane) of
              [value] -> pure (Bytes.unpack value)
              _ -> fail "foreign pane identity was not unique"
            flip finally (configured fixture ["kill-pane", "-t", foreignPane]) $
              Program.readProgramScreen program >> pure ()
        borrowedOnly server
        (bufferCode, contents, bufferErrors) <- Fixture.command fixture ["show-buffer", "-b", "borrowed"]
        (bufferCode, contents, bufferErrors) @?= (ExitSuccess, "borrowed bytes", "")
        pure failure
      case retained of
        Left (ExceptionWithContext context problem) -> do
          let recoveries = Program.programRecoveries context
          -- The daemon has exited, so a failing regression can retire its
          -- retained owner without sending another remote mutation.
          mapM_ Program.resumeProgramCleanup recoveries
          case fromException problem of
            Just (Tmux.MutationAppliedWithErrors _) -> pure ()
            _ -> assertFailure ("capture refusal lost its original failure: " <> displayException problem)
          assertBool ("an absent owned buffer retained cleanup: " <>
            show (map (fmap displayException . Program.programCleanupFailure) recoveries)) (null recoveries)
        Right () -> assertFailure "capture accepted the externally split pane"
  , testCase "a screen that can lack earlier rows says so" $
      withServer $ \fixture server -> do
        let rows = "stty -echo; while IFS= read -r n; do case $n in alternate) printf '\\033[?1049h';; main) printf '\\033[?1049l';; *) "
              <> "i=0; while [ $i -lt $n ]; do i=$((i+1)); echo row $i; done;; esac; echo \"end $n\"; done"
            sized session width = configured fixture ["resize-window", "-t", session <> ":", "-x", width, "-y", "24"]
            seen program step = do
              Program.sendProgramInput program (step <> "\n")
              screen <- shown program ("end " <> step)
              pure (step, all (`elem` Bytes.lines screen.screenBytes) firstRows, screen.historyTruncated)
            firstRows = ["row " <> Bytes.pack (show row) | row <- [1 .. 30 :: Int]]
            started :: (Program.Program -> IO a) -> IO a
            started = Tmux.withProgram server (options "/bin/bash" ["-c", rows]) {Program.historyLines = 100}
        -- tmux drops a tenth of a full history at once, so its size is below
        -- the limit again while the first rows are gone.
        started (\program -> mapM (seen program) ["90", "200"]) >>= (@?= [("90", True, False), ("200", False, True)])
        -- A pane made under a history-limit of 0 keeps no history at any later limit.
        -- Below a border the library reads the pane again once it has set the limit.
        bracket_ (configured fixture ["set-option", "-g", "history-limit", "0"]) (configured fixture ["set-option", "-gu", "history-limit"]) $
          forM_ ["off", "top"] $ \border ->
            bracket_ (configured fixture ["set-option", "-wg", "pane-border-status", border]) (configured fixture ["set-option", "-wgu", "pane-border-status"]) $
              started (\program -> mapM (seen program) ["30"]) >>= (@?= (border :: String, [("30", False, True)])) . (border,)
        -- One row has left the screen, and tmux has not dropped any from the history.
        forM_ [("23", False), ("24", True)] $ \(count, truncated) -> do
          ended <- kept server (options "/bin/sh" ["-c", "seq " <> count <> "; printf 'the end'; IFS= read -r line"])
            {Program.historyLines = 0} "the end"
          (count, ended.programOutput.historyTruncated) @?= (count, truncated)
        started (\program -> mapM (seen program) ["30", "alternate", "main"])
          >>= (@?= [("30", True, False), ("alternate", False, True), ("main", True, False)])
        forM_ [("a narrower window", \session -> sized session "40" >> sized session "80"),
               ("a cleared history", \session -> configured fixture ["clear-history", "-t", session <> ":"])] $ \(name, change) ->
          started (\program -> do
            before <- seen program "30"
            ownSession server >>= change
            screen <- Program.readProgramScreen program
            pure (name, before, screen.historyTruncated)) >>= (@?= (name :: String, ("30", True, False), True))
        borrowedOnly server
  , testCase "capture refuses changed geometry before allocating output" $
      withServer $ \fixture server -> do
        Tmux.withProgram server (options "/bin/cat" ["-"]) $ \program -> do
          snapshot <- Tmux.capture server
          session <- case [value | value <- Tmux.sessions snapshot, value.name /= "fixture"] of
            [value] -> pure (Text.unpack (Tmux.renderSessionId (Tmux.sessionId value.ref)))
            _ -> fail "owned application session was not unique"
          configured fixture ["resize-window", "-t", session <> ":", "-x", "501", "-y", "201"]
          refusedOnly "a capture of changed terminal bounds" (Program.readProgramScreen program)
          configured fixture ["resize-window", "-t", session <> ":", "-x", "80", "-y", "24"]
          Program.sendProgramInput program "after refusals\n"
          () <$ shown program "after refusals"
        (code, buffers, errors) <- Fixture.command fixture ["list-buffers", "-F", "#{buffer_name}"]
        (code, buffers, errors) @?= (ExitSuccess, "", "")
        borrowedOnly server
  , testCase "a program beside pane borders or a scrollbar is read at the size that tmux gives its pane" $
      withServer $ \fixture server -> forM_ [("pane-border-status", "top", "23 80", True), ("pane-border-status", "bottom", "23 80", False),
          ("pane-scrollbars", "on", "24 79", False)] $ \(name, value, size, split) ->
        bracket_ (configured fixture ["set-option", "-wg", name, value]) (configured fixture ["set-option", "-wgu", name]) $
          bracket_ (if split then configured fixture ["set-hook", "-g", "after-new-session", "split-window -h /bin/cat -"] else pure ())
            (configured fixture ["set-hook", "-gu", "after-new-session"]) $ do
              Tmux.withProgram server (options "/bin/sh" ["-c", "stty size; IFS= read -r line; exit 7"]) $ \program -> do
                screen <- shown program size
                length (Bytes.lines screen.screenBytes) @?= read (takeWhile (/= ' ') (Bytes.unpack size))
                Program.sendProgramInput program "\n"
                Program.waitProgram program >>= (@?= Program.ProgramExited 7)
                () <$ shown program size
              withoutOthers fixture server
  , testCase "a hook that holds the last removal command back does not keep the pane" $
      withServer $ \fixture server -> do
        -- The hook runs after the first display-message of the command.
        flip finally (configured fixture ["set-hook", "-gu", "after-display-message"]) $
          Tmux.withProgram server (options "/bin/cat" ["-"]) {Program.commandTimeout = 0.5} $ \_ ->
            configured fixture ["set-hook", "-g", "after-display-message", "run-shell 'sleep 1'"]
        borrowedOnly server
  , testCase "a program that ignores SIGHUP and closed its terminal is read, then ended by terminateProgram or its scope" $
      withServer $ \fixture server -> forM_ [True, False] $ \explicit -> do
        let own = fixture.directory </> "closed-terminal-pid"
            closing = options "/bin/sh" ["-c", "printf %s \"$$\" > \"$1\"; printf started; IFS= read -r line; "
              <> "trap '' HUP; exec 0<&- 1>&- 2>&-; exec /bin/sleep 30", "app", own]
            -- tmux 3.8 prints no process ID for a live program without a terminal.
            detached = Fixture.command fixture ["list-panes", "-a", "-F", "#{session_name}:#{pane_dead}:#{pane_pid}"] >>= \(_, rows, _) ->
              if any (\row -> "libtmux-haskell-program-" `Bytes.isPrefixOf` row && ":0:" `Bytes.isSuffixOf` row) (Bytes.lines (Lazy.toStrict rows))
                then pure () else threadDelay 10000 >> detached
        pid <- Tmux.withProgram server closing $ \program -> do
          _ <- shown program "started"
          Program.sendProgramInput program "\n"
          bounded detached
          pid <- Bytes.unpack <$> Bytes.readFile own
          Directory.doesPathExist ("/proc/" <> pid) >>= (@?= True)
          refusedOnly "input without a terminal" (Program.sendProgramInput program "late\n")
          _ <- shown program "started"
          if not explicit then pure () else do
            Program.terminateProgram program >>= \case
              Program.ProgramSignalled spelling -> assertBool ("reported signal " <> show spelling) (spelling `elem` ["15", "TERM"])
              other -> assertFailure ("a terminated program became " <> show other)
            Directory.doesPathExist ("/proc/" <> pid) >>= (@?= False)
          pure pid
        Directory.doesPathExist ("/proc/" <> pid) >>= (@?= False)
        borrowedOnly server
  , testCase "invalid settings refuse before new sessions" $
      withServer $ \_ server ->
        forM_ [(options "/bin/true" []) {Program.arguments = [Os.fromBytestring "bad\NULarg"]},
               (options "/bin/true" []) {Program.outputLimit = 0},
               (options "/bin/true" []) {Program.columns = 501},
               (options "/bin/true" []) {Program.environment = [(Os.fromBytestring "bad-name", Os.fromBytestring "x")]},
               (options "/bin/true" []) {Program.environment = [(Os.fromBytestring "PPID", Os.fromBytestring "x")]},
               (options "/bin/true" []) {Program.environment = [(Os.fromBytestring "A=B", Os.fromBytestring "x")]}] $ \settings -> do
          try @Program.ProgramError (Tmux.runProgram server settings) >>= \case
            Left (Program.InvalidProgramOptions _) -> pure ()
            _ -> assertFailure "invalid settings reached application execution"
          borrowedOnly server
  , testCase "owning execution deadline cleans up before returning" $
      withServer $ \_ server -> do
        entered <- newEmptyTMVarIO
        try @Program.ProgramError (Tmux.withProgram server
          (options "/bin/sh" ["-c", "trap '' HUP TERM; exec /bin/cat -"])
            {Program.executionTimeout = Just 2} $ \program ->
              atomically (putTMVar entered ()) >> Program.waitProgram program) >>= \case
          Left Program.ProgramTimedOut -> pure ()
          other -> assertFailure ("owning timeout became " <> show other)
        atomically (tryReadTMVar entered) >>= (@?= Just ())
        borrowedOnly server
  , testCase "unavailable or incompatible Bash refuses before application creation" $
      withServer $ \_ server -> forM_ ["/libtmux-haskell-missing-bash", "/bin/sh"] $ \shell -> do
        try @Program.ProgramError (Tmux.runProgram server
          (options "/bin/true" []) {Program.bootstrapShell = Os.fromBytestring shell}) >>= \case
          Left Program.ProgramBootstrapUnavailable -> pure ()
          _ -> assertFailure "unqualified bootstrap shell admitted an application"
        borrowedOnly server
  , testCase "rename before acquisition preserves identity and respawn refuses execution" $
      Fixture.withFixture $ \fixture -> forM_ [False, True] $ \replace -> do
        let marker = fixture.directory </> "application-effect"
            hook = "wait-for -S program-created-entered ; wait-for program-created-release"
        bracket_ (configured fixture ["set-hook", "-g", "after-new-session", hook])
          (configured fixture ["set-hook", "-gu", "after-new-session"]) $
          Tmux.withServer (config fixture) $ \server -> do
            withAsync (tryWithContext @SomeException (Tmux.runProgram server
              (options "/bin/sh" ["-c", "printf launched > \"$1\"", "app", marker])
                {Program.commandTimeout = 0.25})) $ \owner -> do
              configured fixture ["wait-for", "program-created-entered"]
              (code, targets, errors) <- Fixture.command fixture ["list-sessions", "-F", "#{session_id}:#{session_name}"]
              (code, errors) @?= (ExitSuccess, "")
              session <- case [Bytes.takeWhile (/= ':') row | row <- Bytes.lines (Lazy.toStrict targets),
                  ":libtmux-haskell-program-" `Bytes.isInfixOf` row] of
                [value] -> pure (Bytes.unpack value)
                _ -> fail "created application session was not unique"
              configured fixture ["rename-session", "-t", session, "renamed-program"]
              if replace then do
                configured fixture ["respawn-pane", "-k", "-t", session <> ":", "/bin/cat", "-"]
                configured fixture ["set-option", "-p", "-t", session <> ":", "remain-on-exit", "off"]
                configured fixture ["set-option", "-p", "-t", session <> ":", "remain-on-exit-format", "replacement-format"]
                configured fixture ["set-option", "-t", session, "history-limit", "17"]
                configured fixture ["resize-window", "-t", session <> ":", "-x", "47", "-y", "13"]
              else pure ()
              configured fixture ["wait-for", "-S", "program-created-release"]
              result <- bounded (wait owner)
              if replace then case result of
                Left (ExceptionWithContext context _) -> do
                  Directory.doesFileExist marker >>= (@?= False)
                  length (Program.programRecoveries context) @?= 0
                  flip finally (configured fixture ["kill-session", "-t", session]) $ do
                      forM_ [("remain-on-exit", "off\n"), ("remain-on-exit-format", "replacement-format\n")] $ \(key, expected) -> do
                        (optionCode, value, optionErrors) <- Fixture.command fixture ["show-options", "-p", "-v", "-t", session <> ":", key]
                        (optionCode, value, optionErrors) @?= (ExitSuccess, expected, "")
                      (historyCode, history, historyErrors) <- Fixture.command fixture ["show-options", "-v", "-t", session, "history-limit"]
                      (historyCode, history, historyErrors) @?= (ExitSuccess, "17\n", "")
                      (geometryCode, geometry, geometryErrors) <- Fixture.command fixture ["display-message", "-p", "-t", session <> ":", "#{pane_width}|#{pane_height}"]
                      (geometryCode, geometry, geometryErrors) @?= (ExitSuccess, "47|13\n", "")
                Right _ -> assertFailure "factory executed through external respawn"
              else case result of
                Right output -> do
                  output.programExit @?= Program.ProgramExited 0
                  Bytes.readFile marker >>= (@?= "launched")
                  Directory.removeFile marker
                Left problem -> rethrowIO problem
            borrowedOnly server
  , testCase "startup cancellation releases a blocked bootstrap without executing the application" $
      Fixture.withFixture $ \fixture -> do
        let marker = fixture.directory </> "cancelled-startup-effect"
            hook = "wait-for -S program-cancel-created ; wait-for program-cancel-release"
        bracket_ (configured fixture ["set-hook", "-g", "after-new-session", hook])
          (configured fixture ["set-hook", "-gu", "after-new-session"]) $
          Tmux.withServer (config fixture) $ \server -> do
            withAsync (tryWithContext @SomeException (Tmux.runProgram server
              (options "/bin/sh" ["-c", "printf forbidden > \"$1\"", "app", marker]))) $ \owner -> do
              configured fixture ["wait-for", "program-cancel-created"]
              (code, pid, errors) <- Fixture.command fixture ["list-panes", "-a", "-F", "#{session_name}:#{pane_pid}"]
              (code, errors) @?= (ExitSuccess, "")
              selected <- case [Bytes.drop 1 rest | row <- Bytes.lines (Lazy.toStrict pid),
                  "libtmux-haskell-program-" `Bytes.isPrefixOf` row, let rest = Bytes.dropWhile (/= ':') row] of
                [value] -> pure value
                _ -> fail "blocked bootstrap process was not unique"
              Fixture.withTrackedPane (Lazy.fromStrict (selected <> "\n"))
                (configured fixture ["wait-for", "-S", "program-cancel-release"]) $
                bracket (Native.openPid (read (Bytes.unpack selected))) Native.close $ \application -> do
                  throwTo (asyncThreadId owner) ThreadKilled
                  configured fixture ["wait-for", "-S", "program-cancel-release"]
                  outcome <- wait owner
                  case outcome of
                    Left (ExceptionWithContext context problem)
                      | Just ThreadKilled <- fromException problem -> do
                          bounded (threadWaitRead (Fd application))
                          mapM_ Program.resumeProgramCleanup (Program.programRecoveries context)
                    other -> assertFailure ("startup cancellation became " <> show other)
              Directory.doesFileExist marker >>= (@?= False)
            borrowedOnly server
  , testCase "a bootstrap that opens its gate after cleanup leaves no private directory" $
      Fixture.withFixture $ \fixture -> do
        let shell = fixture.directory </> "late-bootstrap"
            opened = fixture.directory </> "gate-path"
        -- The preflight runs Bash at once. The bootstrap records its gate and
        -- starts Bash once cleanup has removed the pipe.
        Bytes.writeFile shell $ Bytes.pack $ "#!/bin/sh\nif [ \"$6\" = libtmux-program ]; then\n  printf %s \"$9\" > "
          <> shellWord opened <> "\n  while [ -e \"$9\" ]; do /bin/sleep 0.01; done\nfi\nexec /bin/bash \"$@\"\n"
        File.setFileMode shell 0o700
        Tmux.withServer (config fixture) $ \server -> do
          tryWithContext @SomeException (Tmux.runProgram server
            (options "/bin/true" []) {Program.bootstrapShell = Os.fromBytestring (Bytes.pack shell)}) >>= \case
            Left (ExceptionWithContext context _) ->
              map (fmap displayException . Program.programCleanupFailure) (Program.programRecoveries context) @?= []
            Right _ -> assertFailure "an application ran without its bootstrap claim"
          gate <- Bytes.unpack <$> Bytes.readFile opened
          Directory.doesDirectoryExist (takeDirectory gate) >>= (@?= False)
          borrowedOnly server
  , testCase "closing or a cancelled start removes the program's pane, wherever it is, and nothing else" $
      withServer $ \fixture server -> do
        let opened session = printed fixture ["new-window", "-d", "-P", "-F", "#{pane_id}", "-t", session <> ":", "/bin/cat", "-"]
            joined _ pane = do
              other <- printed fixture ["split-window", "-d", "-P", "-F", "#{pane_id}", "-t", "fixture:", "/bin/cat", "-"]
              other <$ configured fixture ["join-pane", "-d", "-s", pane, "-t", other]
            swapped _ pane = do
              other <- printed fixture ["split-window", "-d", "-P", "-F", "#{pane_id}", "-t", "fixture:", "/bin/cat", "-"]
              other <$ configured fixture ["swap-pane", "-d", "-s", other, "-t", pane]
            -- The other client's pane is what it was, the program's is gone.
            settled name closed pane pid other before = do
              after <- paneRows fixture
              running <- Directory.doesPathExist ("/proc/" <> pid)
              let recoveries = either (\(ExceptionWithContext context _) -> Program.programRecoveries context) (const []) closed
              (name :: String, lookup other after, lookup pane after, running, length recoveries) @?= (name, before, Nothing, False, 0)
              withoutOthers fixture server
        forM_ [("another window", \session _ -> opened session), ("a pane moved to another session", joined), ("a swapped pane", swapped)] $
          \(name, share) -> do
          shared <- newEmptyTMVarIO
          closed <- tryWithContext @SomeException $ Tmux.withProgram server (options "/bin/cat" ["-"]) $ \_ -> do
            session <- ownSession server
            [pane, pid] <- words <$> printed fixture ["display-message", "-p", "-t", session <> ":", "#{pane_id} #{pane_pid}"]
            other <- share session pane
            before <- lookup other <$> paneRows fixture
            atomically (putTMVar shared (pane, pid, other, before))
          atomically (tryReadTMVar shared) >>= \case
            Just (pane, pid, other, before) -> settled name closed pane pid other before
            Nothing -> either rethrowIO pure closed
        -- Another client opens a window while a start waits for its bootstrap,
        -- which starts Bash once the test or the removal of its gate says so.
        let shell = fixture.directory </> "held-bootstrap"
            opening = fixture.directory </> "open-bootstrap"
            ran = fixture.directory </> "started-application"
            waiting = Fixture.command fixture ["wait-for", "-E", "-l", "window-layout-changed"] >>= \(_, waiters, _) ->
              if Lazy.null waiters then threadDelay 10000 >> waiting else pure ()
        Bytes.writeFile shell $ Bytes.pack $ "#!/bin/sh\nif [ \"$6\" = libtmux-program ]; then\n  while [ -e \"$9\" ] && [ ! -e "
          <> shellWord opening <> " ]; do /bin/sleep 0.01; done\nfi\nexec /bin/bash \"$@\"\n"
        File.setFileMode shell 0o700
        forM_ [("a cancelled start", False, \owner -> throwTo (asyncThreadId owner) ThreadKilled),
               ("a completed start", True, \_ -> Bytes.writeFile opening "")] $ \(name, runs, finish) ->
          withAsync (tryWithContext @SomeException (Tmux.runProgram server (options "/bin/sh" ["-c", "printf ran > \"$1\"", "app", ran])
            {Program.bootstrapShell = Os.fromBytestring (Bytes.pack shell), Program.commandTimeout = 10})) $ \owner -> do
              timeout 5000000 waiting >>= maybe (assertFailure "the start never waited for its bootstrap") pure
              session <- ownSession server
              [pane, pid] <- words <$> printed fixture ["display-message", "-p", "-t", session <> ":", "#{pane_id} #{pane_pid}"]
              other <- opened session
              before <- lookup other <$> paneRows fixture
              finish owner
              outcome <- (() <$) <$> wait owner
              settled name outcome pane pid other before
              Directory.doesFileExist ran >>= (@?= (name, runs)) . (name,)
  , testCase "a program runs beside the panes that hooks and other clients bring into its session" $
      withServer $ \fixture server -> do
        let brought :: String -> String -> IO () -> IO ()
            brought event hook meanwhile = do
              configured fixture ["new-window", "-d", "-t", "fixture:9", "/bin/cat -"]
              configured fixture ["split-window", "-d", "-t", "fixture:9", "/bin/cat -"]
              before <- paneRows fixture
              answer <- bracket_ (configured fixture ["set-hook", "-g", event, hook]) (configured fixture ["set-hook", "-gu", event]) $
                withAsync meanwhile $ \other -> Tmux.withProgram server
                  (options "/bin/sh" ["-c", "stty size; IFS= read -r line; exit 7"]) {Program.commandTimeout = 10} $ \program -> do
                    _ <- shown program "24 80"
                    bounded (wait other)
                    during <- paneRows fixture
                    Program.sendProgramInput program "\n"
                    status <- Program.waitProgram program
                    pure (status, during)
              after <- paneRows fixture
              let own = [pane | (pane, row) <- snd answer, "libtmux-program" `Bytes.isInfixOf` row]
              (hook, fst answer, [row | row <- before, row `notElem` after]) @?= (hook, Program.ProgramExited 7, [])
              (hook, length own, after) @?= (hook, 1, [row | row@(pane, _) <- snd answer, pane `notElem` own])
              withoutOthers fixture server
            -- Act in the program's session while its hook holds the creation.
            client :: [String] -> IO ()
            client arguments = do
              bounded (configured fixture ["wait-for", "program-hook-waits"])
              session <- ownSession server
              configured fixture (map (\argument -> if argument == "SESSION" then session <> ":" else argument) arguments)
              configured fixture ["wait-for", "-S", "program-hook-continues"]
            held = "wait-for -S program-hook-waits ; wait-for program-hook-continues"
        forM_ ["split-window -h /bin/cat -", "split-window -d -b /bin/cat -", "new-window /bin/cat -",
               "split-window /bin/cat - ; new-window -d /bin/cat -", "link-window -d -s fixture:9 -t :7",
               "join-pane -d -s fixture:9.1", "set-hook -g after-set-option 'set-hook -gu after-set-option ; new-window -d /bin/cat -'"] $ \hook ->
          brought "after-new-session" hook (pure ())
        brought "session-created" "split-window -h /bin/cat -" (pure ())
        forM_ [["split-window", "-d", "-t", "SESSION", "/bin/cat -"], ["link-window", "-d", "-s", "fixture:9", "-t", "SESSION"],
               ["join-pane", "-d", "-s", "fixture:9.1", "-t", "SESSION"]] $ brought "after-new-session" held . client
  , testCase "a locale that is not installed neither refuses a start nor prints on its screen" $
      withServer $ \_ server -> forM_ [("LC_ALL", "zz_ZZ.UTF-8"), ("LC_CTYPE", "UTF-8")] $ \(name, value) -> do
        ended <- kept server (options "/bin/sh" ["-c", "printf '%s' \"only $" <> name <> "\"; IFS= read -r line"])
          {Program.environment = [(Os.fromBytestring (Bytes.pack name), Os.fromBytestring (Bytes.pack value))]} (Bytes.pack value)
        Bytes.takeWhile (/= '\n') ended.programOutput.screenBytes @?= Bytes.pack ("only " <> value)
        borrowedOnly server
  , testCase "a slow hook or a busy host does not refuse a start" $
      withServer $ \fixture server -> do
        -- The hook outlasts the bootstrap's one-second lease.
        bracket_ (configured fixture ["set-hook", "-g", "after-new-session", "run-shell 'sleep 1.5'"])
          (configured fixture ["set-hook", "-gu", "after-new-session"]) $ do
            slow <- Tmux.runProgram server (options "/bin/sh" ["-c", "exit 7"]) {Program.commandTimeout = 10}
            slow.programExit @?= Program.ProgramExited 7
        -- Each creation makes tmux notify the other control clients.
        overlapping <- forConcurrently [1 .. 24 :: Int] $ \_ -> (fmap (.programExit)) <$> try @SomeException
          (Tmux.runProgram server (options "/bin/sh" ["-c", "exit 7"]) {Program.commandTimeout = 10})
        map (either displayException show) overlapping @?= replicate 24 (show (Program.ProgramExited 7))
        borrowedOnly server
  , testCase "a start that a hook fails leaves only the hook's own pane" $
      Fixture.withFixture $ \fixture -> do
        -- The bootstrap ends its pane by itself before the delayed removal.
        let wrapper = fixture.directory </> "delayed-removal"
        Bytes.writeFile wrapper $ Bytes.pack $ "#!/bin/sh\nfor argument in \"$@\"; do case \"$argument\" in *kill-*) /bin/sleep 0.3;; esac; done\nexec "
          <> shellWord fixture.executable <> " \"$@\"\n"
        File.setFileMode wrapper 0o700
        Tmux.withServer ((config fixture) {Tmux.executable = Os.fromBytestring (Bytes.pack wrapper)}) $ \server ->
          forM_ [("run-shell 'exit 1'", 0), ("split-window -d /bin/cat - ; run-shell 'exit 1'", 1)] $ \(hook, kept') -> do
            before <- paneRows fixture
            refused <- bracket_ (configured fixture ["set-hook", "-g", "after-new-session", hook])
              (configured fixture ["set-hook", "-gu", "after-new-session"]) $
              tryWithContext @SomeException (Tmux.runProgram server (options "/bin/true" []))
            after <- paneRows fixture
            case refused of
              Left (ExceptionWithContext context _) -> do
                map (fmap displayException . Program.programCleanupFailure) (Program.programRecoveries context) @?= []
                (hook, length after - length before) @?= (hook, kept')
              Right _ -> assertFailure "a failing hook was hidden"
            withoutOthers fixture server
        -- The second hook works, and tmux's client then exits with 0.
        Tmux.withServer (config fixture) $ \server ->
          forM_ ["after-set-option", "after-capture-pane"] $ \event -> do
            failed <- bracket_ (configured fixture ["set-hook", "-g", event <> "[0]", "select-window -t missing"] >> configured fixture ["set-hook", "-g", event <> "[1]", "run-shell true"])
              (configured fixture ["set-hook", "-gu", event]) $
              try (Tmux.runProgram server (options "/bin/true" []))
            case failed of
              Left (Tmux.MutationAppliedWithErrors message) -> (event, Bytes.takeWhile (/= '\n') message) @?= (event, "can't find window: missing")
              outcome -> assertFailure (event <> " became " <> show outcome)
            borrowedOnly server
  , testCase "daemon replacement preserves the new daemon and settles the original group" $
      Fixture.withFixture $ \fixture -> Fixture.withFixture $ \replacement -> do
        let inputFile = fixture.directory </> "daemon-loss-input"
            rebound = replacement {Fixture.socket = fixture.socket}
        File.createNamedPipe inputFile 0o600
        (beforeCode, beforePid, beforeErrors) <- Fixture.command replacement ["display-message", "-p", "#{pane_pid}"]
        (beforeCode, beforeErrors) @?= (ExitSuccess, "")
        bracket (Posix.openFd inputFile Posix.ReadWrite
          Posix.defaultFileFlags {Posix.nonBlock = True, Posix.cloexec = True}) Posix.closeFd $ \_ ->
          Tmux.withServer (config fixture) $ \server -> do
            snapshot <- Tmux.capture server
            bracket (Native.daemonWatch (Bytes.pack fixture.socket) (Tmux.serverInfo snapshot).pid) Native.close $ \daemon -> do
              entered <- newEmptyTMVarIO
              release <- newEmptyTMVarIO
              withAsync (tryWithContext @SomeException $ Tmux.withProgram server
                (options "/bin/sh" ["-c", "trap '' HUP TERM; exec /bin/cat \"$1\"", "application", inputFile]) $ \program -> do
                  current <- Tmux.capture server
                  session <- case [value | value <- Tmux.sessions current, value.name /= "fixture"] of
                    [value] -> pure (Text.unpack (Tmux.renderSessionId (Tmux.sessionId value.ref)))
                    _ -> fail "owned application session was not unique"
                  (code, pid, errors) <- Fixture.command fixture ["display-message", "-p", "-t", session <> ":", "#{pane_pid}"]
                  (code, errors) @?= (ExitSuccess, "")
                  atomically (putTMVar entered pid)
                  atomically (readTMVar release)
                  Program.waitProgram program) $ \owner -> do
                    pid <- bounded (atomically (readTMVar entered))
                    Fixture.withTrackedPane pid (atomically (putTMVar release ())) $
                      bracket (Native.openPid (read (Bytes.unpack (Lazy.toStrict pid)))) Native.close $ \application -> do
                        configured fixture ["kill-server"]
                        bounded (threadWaitRead (Fd daemon))
                        Directory.renameFile replacement.socket fixture.socket
                        Native.pidReady application >>= (@?= False)
                    bounded (wait owner) >>= \case
                      Left (ExceptionWithContext context problem)
                        | Just (Program.ProgramObservationLost _) <- fromException problem ->
                            assertBool "daemon loss retained unnecessary cleanup" (null (Program.programRecoveries context))
                      other -> assertFailure ("daemon loss became " <> show other)
        (afterCode, afterPid, afterErrors) <- Fixture.command rebound ["display-message", "-p", "#{pane_pid}"]
        (afterCode, afterPid, afterErrors) @?= (ExitSuccess, beforePid, "")
  , testCase "closing and slow-hook reads after respawn finish cleanly with sticky loss" $
      withServer $ \fixture server -> do
        -- Finding 1: external respawn/empty closes with 0 recoveries and leaves the replacement.
        forM_
          [ ("dead", ["exec /bin/sh -c 'echo theirs; exit 42'"])
          , ("live", ["/bin/sleep", "30"])
          , ("empty", ["-E"])
          ] $ \(label, extra) -> do
            selected <- newEmptyTMVarIO
            closed <- tryWithContext @SomeException $
              Tmux.withProgram server (options "/bin/cat" ["-"]) {Program.commandTimeout = 5} $ \_ -> do
                session <- ownSession server
                atomically (putTMVar selected session)
                configured fixture (["respawn-pane", "-k", "-t", session <> ":"] <> extra)
                threadDelay 100000
            case closed of
              Right () -> pure ()
              Left (ExceptionWithContext context problem) ->
                assertFailure (label <> " close failed (recoveries=" <> show (length (Program.programRecoveries context)) <> "): " <> displayException problem)
            session <- atomically (readTMVar selected)
            (present, _, _) <- Fixture.command fixture ["has-session", "-t", session]
            (label :: String, present) @?= (label, ExitSuccess)
            configured fixture ["kill-session", "-t", session]
            borrowedOnly server
        -- Finding 1 (same command): closing after same-command respawn leaves replacement untouched.
        do
          selected <- newEmptyTMVarIO
          closed <- tryWithContext @SomeException $
            Tmux.withProgram server (options "/bin/cat" ["-"]) {Program.commandTimeout = 5} $ \_ -> do
              session <- ownSession server
              atomically (putTMVar selected session)
              configured fixture ["respawn-pane", "-k", "-t", session <> ":"]
              threadDelay 100000
          case closed of
            Right () -> pure ()
            Left (ExceptionWithContext context problem) ->
              assertFailure ("same-command close failed (recoveries=" <> show (length (Program.programRecoveries context)) <> "): " <> displayException problem)
          session <- atomically (readTMVar selected)
          (present, _, _) <- Fixture.command fixture ["has-session", "-t", session]
          present @?= ExitSuccess
          configured fixture ["kill-session", "-t", session]
          borrowedOnly server
        -- Finding 2a: live or same-command respawn during slow after-display-message raises sticky ProgramObservationLost.
        forM_ [("live", ["/bin/sleep", "30"]), ("same", [])] $ \(label, extra) -> do
          selected <- newEmptyTMVarIO
          closed <- tryWithContext @SomeException $
            Tmux.withProgram server (options "/bin/cat" ["-"]) {Program.commandTimeout = 5} $ \program -> do
              session <- ownSession server
              atomically (putTMVar selected session)
              bracket_
                (configured fixture ["set-hook", "-g", "after-display-message", "run-shell 'sleep 0.6'"])
                (configured fixture ["set-hook", "-gu", "after-display-message"]) $
                withAsync (threadDelay 150000 >> configured fixture (["respawn-pane", "-k", "-t", session <> ":"] <> extra)) $ \respawner -> do
                  r1 <- try @Program.ProgramError (Program.readProgramScreen program)
                  wait respawner
                  r2 <- try @Program.ProgramError (Program.readProgramScreen program)
                  w <- try @Program.ProgramError (Program.waitProgram program)
                  t <- try @Program.ProgramError (Program.terminateProgram program)
                  let isLost = \case Left (Program.ProgramObservationLost _) -> True; _ -> False
                  (label :: String, isLost r1, isLost r2, isLost w, isLost t) @?= (label, True, True, True, True)
          case closed of
            Right () -> pure ()
            Left (ExceptionWithContext context problem) ->
              assertFailure (label <> " post-display close failed (recoveries=" <> show (length (Program.programRecoveries context)) <> "): " <> displayException problem)
          session <- atomically (readTMVar selected)
          (present, _, _) <- Fixture.command fixture ["has-session", "-t", session]
          (label, present) @?= (label, ExitSuccess)
          configured fixture ["kill-session", "-t", session]
          borrowedOnly server
        -- Finding 2b: respawn during startup beside slow after-display-message raises ProgramObservationLost with 0 recoveries.
        do
          outcome <- bracket_
            (configured fixture ["set-hook", "-g", "after-display-message", "run-shell 'sleep 0.6'"])
            (configured fixture ["set-hook", "-gu", "after-display-message"]) $
            withAsync (do
              let findOwn = do
                    (code, output, _) <- Fixture.command fixture ["list-panes", "-a", "-F", "#{session_name} #{pane_id}"]
                    case [words (Bytes.unpack row) | code == ExitSuccess, row <- Bytes.lines (Lazy.toStrict output), "libtmux-haskell-program-" `Bytes.isPrefixOf` row] of
                      [[_, pane]] -> pure pane
                      _ -> threadDelay 20000 >> findOwn
              pane <- timeout 5000000 findOwn >>= maybe (assertFailure "startup pane did not appear" >> fail "unreachable") pure
              threadDelay 100000
              configured fixture ["respawn-pane", "-k", "-t", pane, "/bin/sleep", "30"]
              pure pane) $ \respawner -> do
                res <- tryWithContext @SomeException $
                  Tmux.withProgram server (options "/bin/cat" ["-"]) {Program.commandTimeout = 5} (const (pure ()))
                pane <- wait respawner
                pure (res, pane)
          case outcome of
            (Left (ExceptionWithContext context problem), pane) -> do
              case fromException problem of
                Just (Program.ProgramObservationLost _) -> pure ()
                _ -> assertFailure ("startup respawn raised wrong exception: " <> displayException problem)
              length (Program.programRecoveries context) @?= 0
              (present, _, _) <- Fixture.command fixture ["has-session", "-t", pane]
              present @?= ExitSuccess
              configured fixture ["kill-pane", "-t", pane]
            (Right (), _) -> assertFailure "startup respawn succeeded"
          borrowedOnly server
  , testCase "cleanup retains its cause and survives the borrowing Server scope" $
      Fixture.withFixture $ \fixture -> do
        let wrapper = fixture.directory </> "fail-kill-wrapper"
            armFile = fixture.directory </> "block-kill"
            shim = "#!/bin/sh\nif [ -f " <> shellWord armFile <> " ]; then\n  for argument in \"$@\"; do\n    case \"$argument\" in *kill-pane*)\n"
              <> "      printf 'injected kill failure\\n' >&2; exit 1;;\n    esac\n  done\nfi\nexec " <> shellWord fixture.executable <> " \"$@\"\n"
        Bytes.writeFile wrapper (Bytes.pack shim)
        File.setFileMode wrapper 0o700
        selected <- newEmptyTMVarIO
        outcome <- Tmux.withServer ((config fixture) {Tmux.executable = Os.fromBytestring (Bytes.pack wrapper)}) $ \server ->
          tryWithContext @SomeException $ Tmux.withProgram server (options "/bin/cat" ["-"]) $ \_ -> do
            snapshot <- Tmux.capture server
            session <- case [value | value <- Tmux.sessions snapshot, value.name /= "fixture"] of
              [value] -> pure (Text.unpack (Tmux.renderSessionId (Tmux.sessionId value.ref)))
              _ -> fail "owned application session was not unique"
            atomically (putTMVar selected session)
            Bytes.writeFile armFile "armed"
            throwIO (userError "original program callback")
        case outcome of
          Left (ExceptionWithContext context problem) -> do
            assertBool "primary callback failure was replaced" ("original program callback" `Text.isInfixOf` Text.pack (displayException problem))
            recovery <- case Program.programRecoveries context of
              [value] -> pure value
              _ -> fail "expected one Program recovery"
            assertBool "cleanup failure cause was discarded" (isJust (Program.programCleanupFailure recovery))
            before <- Program.inspectProgramCleanup recovery
            before.resourcesRetired @?= False
            Directory.removeFile armFile
            Program.resumeProgramCleanup recovery
            after <- Program.inspectProgramCleanup recovery
            after @?= Program.ProgramCleanupStatus True True False
          Right () -> assertFailure "callback failure did not propagate"
  , testCase "owning cleanup settles a TERM-resistant same-group descendant" $
      withServer $ \fixture server -> do
        entered <- newEmptyTMVarIO
        release <- newEmptyTMVarIO
        let pidFile = fixture.directory </> "descendant-pid"
            inputFile = fixture.directory </> "descendant-input"
            child = "trap '' HUP TERM; printf '%s\\n' \"$$\" > \"$1\"; \"$2\" -N -S \"$3\" wait-for -S program-child-ready; exec /bin/cat \"$4\""
            parent = "trap '' HUP TERM; /bin/sh -c \"$1\" child \"$2\" \"$3\" \"$4\" \"$5\" & wait"
        File.createNamedPipe inputFile 0o600
        -- A background shell otherwise redirects cat's stdin to /dev/null.
        bracket (Posix.openFd inputFile Posix.ReadWrite
          Posix.defaultFileFlags {Posix.nonBlock = True, Posix.cloexec = True}) Posix.closeFd $ \_ ->
          withAsync (Tmux.withProgram server (options "/bin/sh" ["-c", parent, "parent", child,
              pidFile, fixture.executable, fixture.socket, inputFile]) $ \_ -> do
            configured fixture ["wait-for", "program-child-ready"]
            childPid <- Bytes.readFile pidFile
            atomically (putTMVar entered childPid)
            atomically (readTMVar release)) $ \owner -> do
              childPid <- bounded (atomically (readTMVar entered))
              Fixture.withTrackedPane (Lazy.fromStrict childPid) (atomically (putTMVar release ())) (pure ())
              bounded (wait owner)
        borrowedOnly server
  , testCase "callback failure and owning cancellation preserve exception classes" $
      withServer $ \fixture server -> forM_ [False, True] $ \cancelled -> do
        entered <- newEmptyTMVarIO
        release <- newEmptyTMVarIO
        withAsync (tryWithContext @SomeException (Tmux.withProgram server
          (options "/bin/sh" ["-c", "trap '' HUP TERM; exec /bin/cat -"]) $ \_ -> do
            snapshot <- Tmux.capture server
            let owned = [session | session <- Tmux.sessions snapshot, session.name /= "fixture"]
            session <- case owned of [one] -> pure one; _ -> fail "application session identity missing"
            let target = Text.unpack (Tmux.renderSessionId (Tmux.sessionId session.ref)) <> ":"
            (code, pid, errors) <- Fixture.command fixture ["display-message", "-p", "-t", target, "#{pane_pid}"]
            (code, errors) @?= (ExitSuccess, "")
            atomically (putTMVar entered pid)
            atomically (readTMVar release)
            throwIO (userError "program callback failure"))) $ \owner -> do
              pid <- bounded (atomically (readTMVar entered))
              Fixture.withTrackedPane pid
                (if cancelled then throwTo (asyncThreadId owner) ThreadKilled else atomically (putTMVar release ())) (pure ())
              bounded (wait owner) >>= \case
                Left (ExceptionWithContext _ problem)
                  | cancelled -> fromException @AsyncException problem @?= Just ThreadKilled
                  | otherwise -> assertBool "callback failure was replaced" ("program callback failure" `Text.isInfixOf` Text.pack (displayException problem))
                _ -> assertFailure "owning failure did not propagate"
        borrowedOnly server
  ]

withServer :: (Fixture.Fixture -> Tmux.Server -> IO a) -> IO a
withServer action = Fixture.withFixture $ \fixture -> Tmux.withServer (config fixture) (action fixture)

config :: Fixture.Fixture -> Tmux.ServerConfig
config fixture = (Tmux.serverConfig (Os.fromBytestring (Bytes.pack fixture.socket)))
  {Tmux.executable = Os.fromBytestring (Bytes.pack fixture.executable)}

options :: String -> [String] -> Program.ProgramOptions
options file args = Program.programOptions (Os.fromBytestring (Bytes.pack file))
  (map (Os.fromBytestring . Bytes.pack) args)

borrowedOnly :: Tmux.Server -> IO ()
borrowedOnly server = do
  snapshot <- Tmux.capture server
  map (.name) (Tmux.sessions snapshot) @?= ["fixture"]

-- The one session that is not the fixture's.
ownSession :: Tmux.Server -> IO String
ownSession server = Tmux.capture server >>= \snapshot -> case [value | value <- Tmux.sessions snapshot, value.name /= "fixture"] of
  [value] -> pure (Text.unpack (Tmux.renderSessionId (Tmux.sessionId value.ref)))
  found -> fail ("owned application session was not unique: " <> show (length found))

-- Every pane once, with its process, state and command.
paneRows :: Fixture.Fixture -> IO [(String, Bytes.ByteString)]
paneRows fixture = do
  (code, output, errors) <- Fixture.command fixture ["list-panes", "-a", "-F", "#{pane_id} #{pane_pid} #{pane_dead} #{pane_start_command}"]
  (code, errors) @?= (ExitSuccess, "")
  pure (nub [(Bytes.unpack pane, rest) | row <- Bytes.lines (Lazy.toStrict output), let (pane, rest) = Bytes.break (== ' ') row])

printed :: Fixture.Fixture -> [String] -> IO String
printed fixture arguments = do
  (code, output, errors) <- Fixture.command fixture arguments
  (code, errors) @?= (ExitSuccess, "")
  pure (Bytes.unpack (Bytes.takeWhile (/= '\n') (Lazy.toStrict output)))

-- End the other clients' panes that a case opened.
withoutOthers :: Fixture.Fixture -> Tmux.Server -> IO ()
withoutOthers fixture server = do
  configured fixture ["kill-session", "-a", "-t", "fixture"]
  configured fixture ["kill-window", "-a", "-t", "fixture:0"]
  configured fixture ["kill-pane", "-a", "-t", "fixture:0.0"]
  borrowedOnly server

configured :: Fixture.Fixture -> [String] -> IO ()
configured fixture args = do
  (code, _, errors) <- Fixture.command fixture args
  (code, errors) @?= (ExitSuccess, "")

shellWord :: String -> String
shellWord value = "'" <> concatMap (\character -> if character == '\'' then "'\\''" else [character]) value <> "'"

-- The exception that ended a call, and how many recoveries it carries.
raised :: Either (ExceptionWithContext SomeException) a -> (Maybe AsyncException, Int)
raised = \case
  Left (ExceptionWithContext context problem) -> (fromException problem, length (Program.programRecoveries context))
  Right _ -> (Nothing, 0)

-- Hold a request in tmux by a hook, then stop it with many exceptions: all but
-- the first arrive while that one is handled.
stopped :: Fixture.Fixture -> String -> Int -> IO () -> IO ()
stopped fixture event pause action = do
  answer <- newEmptyTMVarIO
  bracket_ (configured fixture ["set-hook", "-g", event, "wait-for -S program-request-held ; wait-for program-request-never"])
    (configured fixture ["set-hook", "-gu", event]) $
    withAsyncOn 0 (mask $ \restore -> tryWithContext (restore action) >>= atomically . putTMVar answer) $ \owner -> do
      let early = atomically (readTMVar answer) >>= either rethrowIO (const (fail "the request ended before its hook ran"))
      timeout 5000000 (race_ early (configured fixture ["wait-for", "program-request-held"])) >>= maybe (fail "the request was never held") pure
      threadDelay pause
      forM_ [1 .. 16 :: Int] (const (forkIO (throwTo (asyncThreadId owner) ThreadKilled)))
      outcome <- timeout 10000000 (atomically (readTMVar answer)) >>= maybe (fail "a cancelled request did not return") pure
      (event, raised outcome) @?= (event, (Just ThreadKilled, 0))

-- Nothing is an answer that took more than half of commandTimeout.
type Answer = Maybe (Either Tmux.TmuxException Program.ProgramExit)

same :: [Answer] -> Bool
same answers = length (group (map show answers)) == 1

allRight :: [(String, [Answer])] -> IO ()
allRight wrong = if null wrong then pure () else
  assertFailure (unlines [order <> " became " <> show answers | (order, answers) <- wrong])

-- Change the owned session around a terminateProgram call. Return the call's
-- answer, then those of four more calls and a wait. A replacement is removed
-- here before cleanup resumes.
terminating
  :: Fixture.Fixture -> Tmux.Server -> Program.ProgramOptions -> (String -> IO ()) -> (String -> IO ())
  -> IO [Answer]
terminating fixture server settings before after = do
  answers <- newEmptyTMVarIO
  selected <- newEmptyTMVarIO
  outcome <- tryWithContext @SomeException $ Tmux.withProgram server settings {Program.commandTimeout = 10} $ \program -> do
    snapshot <- Tmux.capture server
    session <- case [value | value <- Tmux.sessions snapshot, value.name /= "fixture"] of
      [value] -> pure (Text.unpack (Tmux.renderSessionId (Tmux.sessionId value.ref)))
      _ -> fail "owned application session was not unique"
    atomically (putTMVar selected session)
    let prompt = timeout 5000000 . try
    before (session <> ":")
    first <- prompt (Program.terminateProgram program)
    after (session <> ":")
    later <- mapM prompt (replicate 4 (Program.terminateProgram program) <> [Program.waitProgram program])
    atomically (putTMVar answers (first : later))
  case outcome of
    Left failure@(ExceptionWithContext context _) -> do
      atomically (tryReadTMVar selected) >>= mapM_ (\session -> do
        (present, _, _) <- Fixture.command fixture ["has-session", "-t", session]
        if present == ExitSuccess then configured fixture ["kill-session", "-t", session] else pure ())
      mapM_ Program.resumeProgramCleanup (Program.programRecoveries context)
      answered <- atomically (tryReadTMVar answers)
      if isJust answered then pure () else rethrowIO failure
    Right () ->
      atomically (tryReadTMVar selected) >>= mapM_ (\session -> do
        (present, _, _) <- Fixture.command fixture ["has-session", "-t", session]
        if present == ExitSuccess then configured fixture ["kill-session", "-t", session] else pure ())
  borrowedOnly server
  atomically (readTMVar answers)

paneDied :: Fixture.Fixture -> String -> IO ()
paneDied fixture target = bounded poll
  where
    poll = Fixture.command fixture ["display-message", "-p", "-t", target, "#{pane_dead}"] >>= \(_, dead, _) ->
      if dead == "1\n" then pure () else threadDelay 10000 >> poll

-- More refusals than a Program has event observers. Each keeps its own error.
refusedOnly :: String -> IO a -> IO ()
refusedOnly name action = do
  answers <- forM [1 .. 8 :: Int] (const (try @Tmux.TmuxException action))
  forM_ answers $ \case
    Left (Tmux.MutationAppliedWithErrors _) -> pure ()
    Left problem -> assertFailure (name <> " raised " <> show problem)
    Right _ -> assertFailure (name <> " was accepted")

-- Read the screen of a running program until it shows the text.
shown :: Program.Program -> Bytes.ByteString -> IO Program.ProgramScreen
shown program expected = timeout 5000000 poll >>= maybe (assertFailure ("the screen never showed " <> show expected)) pure
  where
    poll = Program.readProgramScreen program >>= \screen ->
      if expected `Bytes.isInfixOf` screen.screenBytes then pure screen else threadDelay 10000 >> poll

-- Run a program whose last step reads a line. Return the screen that showed
-- the text while the program ran, and its exit once a line released it: a
-- retained pane can miss what a program writes right before it exits.
kept :: Tmux.Server -> Program.ProgramOptions -> Bytes.ByteString -> IO Program.ProgramResult
kept server settings expected = Tmux.withProgram server settings $ \program -> do
  screen <- shown program expected
  Program.sendProgramInput program "\n"
  status <- Program.waitProgram program
  pure (Program.ProgramResult status screen)

bounded :: IO a -> IO a
bounded action = timeout 1000000 action >>= maybe (assertFailure "event watchdog elapsed" >> fail "unreachable") pure
