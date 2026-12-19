module EntityCaptureTest (tests) where

import Control.Concurrent.Async (Async, AsyncCancelled (..), cancel, race, waitCatch, withAsync)
import Control.Concurrent.STM
import Control.Exception (SomeException, bracket, bracket_, finally, fromException, throwIO, try)
import Control.Monad (forM_)
import Data.ByteString.Char8 qualified as Bytes
import Data.ByteString.Lazy qualified as Lazy
import Data.IORef
import Data.List (sort)
import Data.Text.Encoding qualified as Utf8
import Fixture qualified
import GHC.Conc (threadWaitRead)
import LibTmux.Id qualified as Id
import LibTmux.Internal.Budget qualified as B
import LibTmux.Internal.Capture qualified as C
import LibTmux.Internal.Graph qualified as G
import LibTmux.Internal.Process qualified as P
import LibTmux.Internal.Process.Native qualified as N
import LibTmux.Internal.Runtime qualified as R
import LibTmux.Internal.Scheduler qualified as S
import LibTmux.Internal.SocketPin (pinPath, pinGeneration)
import LibTmux.Internal.TmuxText qualified as Label
import LibTmux.Version qualified as V
import ProcessGate qualified as Gate
import System.Exit (ExitCode (..))
import System.IO.Error (ioeGetErrorString)
import System.OsString.Posix qualified as Os
import System.Posix.Directory.ByteString qualified as Directory
import System.Posix.Files qualified as Files
import System.Posix.IO qualified as Posix
import System.Posix.IO.ByteString qualified as RawIO
import System.Timeout (timeout)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit

tests :: TestTree
tests = testGroup "entity capture"
  [ testCase "hydrates a detached graph while preserving repeated link contexts" $ do
      graph <- withRuntime $ \runtime client fixture -> do
        command fixture ["link-window", "-s", "@0", "-t", "$0:4"]
        command fixture ["new-session", "-d", "-s", "other", "-t", "$0"]
        _ <- rawCommand client fixture ["select-pane", "-t", "%0", "-T", Utf8.encodeUtf8 "editor g λ"]
        (code, title, errors) <- Fixture.command fixture ["-u", "display-message", "-p", "-t", "%0", "#{pane_title}"]
        (code, title, errors) @?= (ExitSuccess, Lazy.fromStrict (Utf8.encodeUtf8 "editor g λ\n"), "")
        (started, ended, graph) <- capture runtime client fixture
        assertBool "reversed capture interval" (started <= ended)
        length (G.graphSessions graph) @?= 2
        length (G.graphWindows graph) @?= 1
        length (G.graphPanes graph) @?= 1
        length (G.graphLinks graph) @?= 4
        length (G.graphOccurrences graph) @?= 4
        map (.name) (G.graphSessions graph) @?= ["fixture", "other"]
        map (.title) (G.graphPanes graph) @?= ["editor g λ"]
        (_, _, serial) <- C.captureGraphWith (pure ()) runtime client (Bytes.pack fixture.executable) 2000000
        serial @?= graph
        command fixture ["rename-session", "-t", "$0", "after-capture"]
        atomically (R.usage runtime) >>= (@?= B.Usage True 1 0 0)
        pure graph
      map (.name) (G.graphSessions graph) @?= ["fixture", "other"]
      length (G.graphOccurrences graph) @?= 4
  , testCase "captures coherent record names before a no-output after hook" $
      withRuntime $ \runtime client fixture -> do
        command fixture ["rename-window", "-t", "@0", "v0"]
        (code, output, errors) <- Fixture.command fixture
          ["new-window", "-d", "-n", "v0", "-P", "-F", "#{window_id} #{pane_pid}", "/bin/cat", "-"]
        (code, errors) @?= (ExitSuccess, "")
        case Bytes.words (Lazy.toStrict output) of
          [window, pid] -> Fixture.withTrackedPane (Lazy.fromStrict (pid <> "\n"))
            (command fixture ["kill-window", "-t", Bytes.unpack window]) $ do
              let rename name = "rename-window -t @0 " <> name
                    <> " ; rename-window -t " <> Bytes.unpack window <> " " <> name
                  hook = "if-shell -F '#{==:#{window_name},v0}' '" <> rename "v1"
                    <> "' '" <> rename "v0" <> "'"
              bracket_ (command fixture ["set-hook", "-g", "after-display-message", hook])
                (command fixture ["set-hook", "-gu", "after-display-message"]) $ do
                  (_, _, graph) <- capture runtime client fixture
                  map (.name) (G.graphWindows graph) @?= ["v0", "v0"]
          other -> assertFailure ("invalid owned-window receipt: " <> show other)
  , testCase "returns a valid empty graph from an existing empty daemon" $
      withRuntime $ \runtime client fixture -> do
        command fixture ["kill-session", "-t", "$0"]
        (_, _, graph) <- capture runtime client fixture
        G.graphSessions graph @?= []
        G.graphPanes graph @?= []
  , testCase "captures metadata and detached attached-client values" $ do
      snapshot <- withRuntime $ \runtime client fixture -> do
        (code, receipt, errors) <- Fixture.command fixture
          ["new-session", "-d", "-s", "other", "-P", "-F", "#{pane_pid}", "/bin/cat", "-"]
        (code, errors) @?= (ExitSuccess, "")
        Fixture.withTrackedPane receipt (command fixture ["kill-session", "-t", "other"]) $
          Fixture.withAttachedClient fixture "$0" $
            Fixture.withAttachedClient fixture "$1" $ do
              (started, ended, snapshot) <- C.captureSnapshot runtime client (Bytes.pack fixture.executable) 2000000
              assertBool "reversed Snapshot interval" (started <= ended)
              let info = G.serverInfo snapshot
              info.generation @?= pinGeneration (R.serverPin client)
              info.socketPath @?= Os.fromBytestring (Bytes.pack fixture.socket)
              reported <- rawCommand client fixture ["display-message", "-p", "-F", "#{pid} #{start_time} #{version}"]
              reported @?= Bytes.pack (show info.pid <> " " <> show info.startedAt <> " ")
                <> Utf8.encodeUtf8 (V.renderVersion info.version) <> "\n"
              length (G.clients snapshot) @?= 2
              mapM_ (\observed -> case observed.attachment of
                Nothing -> assertFailure "attached listing lost attachment"
                Just attached -> do
                  attached.pane.link.session @?= attached.session.ref
                  attached.pane.pane.window @?= attached.window.ref
                  assertBool "inactive client context" (attached.pane.link.active && attached.pane.pane.active))
                (G.clients snapshot)
              pure snapshot
      sort [attached.session.name | observed <- G.clients snapshot, Just attached <- [observed.attachment]]
        @?= ["fixture", "other"]
  , testCase "captures metadata and an explicit empty client section without sessions" $
      withRuntime $ \runtime client fixture -> do
        command fixture ["kill-session", "-t", "$0"]
        (_, _, snapshot) <- C.captureSnapshot runtime client (Bytes.pack fixture.executable) 2000000
        G.clients snapshot @?= []
        G.graphSessions (G.entities snapshot) @?= []
        assertBool "empty server metadata lost" ((G.serverInfo snapshot).pid > 0)
  , testCase "captures lossless window, process and path values" $ do
      (pane, expectedCommand, expectedPath, label) <- withRuntime $ \runtime client fixture -> do
        let raw = rawCommand client fixture
            path = Bytes.pack fixture.directory <> "/\255g\\147"
            readyPath = fixture.directory <> "/ready"
            processName = "cmd\255x"
            rawWindowName = "win\255g\\147x"
        releaseBytes <- raw ["display-message", "-p", "-F", "#{version}"]
        release <- either (fail . show) pure (V.parseVersion (Utf8.decodeUtf8 releaseBytes))
        cleanedNames <- either (fail . show) pure (V.parseVersion "3.7")
        Files.createNamedPipe readyPath 0o600
        bracket_ (Directory.createDirectory path 0o700) (Directory.removeDirectory path) $
          bracket (Posix.openFd readyPath Posix.ReadWrite Posix.defaultFileFlags) Posix.closeFd $ \ready -> do
            receipt <- raw ["new-window", "-d", "-n", "byte-fields", "-P", "-F",
              "#{window_id} #{pane_id} #{pane_pid}", "-c", path, "/bin/bash", "-c",
              "exec -a \"$0\" /bin/sh -c 'printf R > \"$1\"; read -r value' \"$0\" \"$1\"",
              processName, Bytes.pack readyPath]
            case Bytes.words receipt of
              [windowId, paneId, pid] -> Fixture.withTrackedPane (Lazy.fromStrict (pid <> "\n"))
                (raw ["kill-window", "-t", windowId] >> pure ()) $ do
                  observed <- timeout 1000000 (threadWaitRead ready >> RawIO.fdRead ready 1)
                  observed @?= Just "R"
                  (_, _, graph) <- capture runtime client fixture
                  length (G.graphPanes graph) @?= 2
                  ident <- either (fail . show) pure (Id.parsePaneId (Utf8.decodeUtf8 paneId))
                  pane <- either (fail . show) pure (G.lookupPane graph (G.PaneRef (pinGeneration (R.serverPin client)) ident))
                  label <- if release >= cleanedNames then pure Nothing else do
                    named <- raw ["new-window", "-d", "-n", rawWindowName, "-P", "-F",
                      "#{window_id} #{pane_pid}", "/bin/cat", "-"]
                    case Bytes.words named of
                      [namedWindow, namedPid] -> Fixture.withTrackedPane (Lazy.fromStrict (namedPid <> "\n"))
                        (raw ["kill-window", "-t", namedWindow] >> pure ()) $ do
                          (_, _, namedGraph) <- capture runtime client fixture
                          windowIdent <- either (fail . show) pure (Id.parseWindowId (Utf8.decodeUtf8 namedWindow))
                          window <- either (fail . show) pure (G.lookupWindow namedGraph
                            (G.WindowRef (pinGeneration (R.serverPin client)) windowIdent))
                          pure (Just window.name)
                      other -> assertFailure ("invalid named-window receipt: " <> show other) >> pure Nothing
                  pure (pane, if release < cleanedNames then processName else "", path, label)
              other -> assertFailure ("invalid creation receipt: " <> show other)
                >> fail "owned pane receipt required"
      pane.currentCommand @?= Os.fromBytestring expectedCommand
      pane.currentPath @?= Os.fromBytestring expectedPath
      case label of
        Nothing -> pure ()
        Just name -> do
          Label.toBytes name @?= "win\255g\\147x"
          case Label.decodeUtf8 name of
            Left _ -> pure ()
            Right _ -> assertFailure "non-text window name became valid UTF-8"
  , testCase "retries one changed topology and rejects a second inconsistent attempt" $
      withRuntime $ \runtime client fixture -> do
        calls <- newIORef (0 :: Int)
        let changeOnce = do
              n <- atomicModifyIORef' calls (\n -> (n + 1, n))
              if n == 0 then command fixture ["move-window", "-s", "$0:0", "-t", "$0:4"] else pure ()
        (_, _, graph) <- C.captureGraphWith changeOnce runtime client
          (Bytes.pack fixture.executable) 2000000
        readIORef calls >>= (@?= 2)
        length (G.graphLinks graph) @?= 1
        let changeAlways = do
              n <- atomicModifyIORef' calls (\n -> (n + 1, n))
              let (from, to) = if even n then ("4", "5") else ("5", "4")
              command fixture ["move-window", "-s", "$0:" <> from, "-t", "$0:" <> to]
        try @C.CaptureError (C.captureGraphWith changeAlways runtime client
          (Bytes.pack fixture.executable) 2000000) >>= \case
            Left C.CaptureChanged -> pure ()
            other -> assertFailure ("unstable capture escaped: " <> show other)
        readIORef calls >>= (@?= 4)
        atomically (R.usage runtime) >>= (@?= B.Usage True 1 0 0)
  , testCase "cancellation releases the capture lease while Runtime keeps its owners" $
      withRuntime $ \runtime client fixture -> do
        reached <- newEmptyTMVarIO
        let checkpoint = atomically (putTMVar reached ()) >> atomically retry
        withAsync (C.captureGraphWith checkpoint runtime client
          (Bytes.pack fixture.executable) 2000000) $ \worker -> do
            atomically (takeTMVar reached)
            atomically (R.usage runtime) >>= (@?= B.Usage True 1 0 R.captureReserveBytes)
            cancel worker
            atomically (R.usage runtime) >>= (@?= B.Usage True 1 0 0)
  , testCase "three concurrent snapshot captures fit while a fourth is rejected at admission" $
      withRuntime $ \runtime client fixture -> do
        let ordinaryLimit = 128 * 1024 * 1024 - P.inspectionBytes
            parentReserve = R.captureReserveBytes + P.retainedBytes
        assertBool "three full captures must fit ordinary limit"
          (3 * (parentReserve + P.childBytes) <= ordinaryLimit)
        assertBool "four parent reservations must exceed ordinary limit"
          (4 * parentReserve > ordinaryLimit)
        let exe = Bytes.pack fixture.executable
        started <- newTVarIO (0 :: Int)
        release <- newEmptyTMVarIO
        let hooks = P.defaultHooks
              { P.afterStart = atomically (modifyTVar' started (+ 1)) >> atomically (readTMVar release) }
        c2 <- R.adopt runtime (Bytes.pack fixture.socket) (Bytes.pack fixture.directory)
        c3 <- R.adopt runtime (Bytes.pack fixture.socket) (Bytes.pack fixture.directory)
        c4 <- R.adopt runtime (Bytes.pack fixture.socket) (Bytes.pack fixture.directory)
        r1 <- R.readSnapshotWith hooks 2000000 runtime client exe
        r2 <- R.readSnapshotWith hooks 2000000 runtime c2 exe
        r3 <- R.readSnapshotWith hooks 2000000 runtime c3 exe
        let cleanup = atomically (tryPutTMVar release ()) >> mapM_ (try @SomeException . R.awaitRead) [r1, r2, r3]
        (`finally` cleanup) $ do
          atomically (readTVar started >>= \n -> check (n == 3))
          fourth <- try @B.LimitError (R.readSnapshotWith P.defaultHooks 2000000 runtime c4 exe)
          case fourth of
            Left (B.Exhausted B.OrdinaryPendingBytes _ _ _) -> pure ()
            Left other -> assertFailure ("expected synchronous OrdinaryPendingBytes rejection, got " <> show other)
            Right unexpected -> do
              atomically (tryPutTMVar release ()) >> pure ()
              _ <- try @SomeException (R.awaitRead unexpected)
              assertFailure "expected synchronous OrdinaryPendingBytes rejection, got admitted request"
          atomically (putTMVar release ())
          forM_ [r1, r2, r3] R.awaitRead
  , testCase "capture receipts recover repeated malformed responses in the same Runtime" $
      withRuntime $ \runtime client fixture -> do
        bracket_ (command fixture ["set-hook", "-g", "after-display-message", "display-message -p extra"])
          (command fixture ["set-hook", "-gu", "after-display-message"]) $
          forM_ [1 .. 4 :: Int] $ \_ -> do
            failed <- try @SomeException (C.captureSnapshot runtime client (Bytes.pack fixture.executable) 2000000)
            case failed of
              Left problem -> do
                case fromException problem of
                  Just (R.InvalidRecordFrame _) -> pure ()
                  _ -> assertFailure (show problem)
                recovery <- oneRecovery problem
                observed <- atomically (C.inspectRecovery recovery)
                observed.logical.outcome @?= Just S.OutcomeUnknown
                observed.logical.retained @?= True
                observed.nativeOwned @?= False
                observed.workerOwned @?= False
                R.receiptGeneration (C.recoveryReceipt recovery) @?= pinGeneration (R.serverPin client)
                atomically (C.detachRecovery recovery) >>= (@?= True)
              Right _ -> assertFailure "malformed complete capture succeeded"
        (_, _, snapshot) <- C.captureSnapshot runtime client (Bytes.pack fixture.executable) 2000000
        length (G.graphPanes (G.entities snapshot)) @?= 1
  , testCase "capture receipts survive refusal before the request handle is returned" $ do
      counter <- newIORef (0 :: Int)
      let fork :: P.Fork
          fork action = do
            number <- atomicModifyIORef' counter (\n -> (n + 1, n + 1))
            if number == 1 then throwIO (userError "capture worker allocation refused")
              else P.normalFork action
      withRuntimeUsing fork $ \runtime client fixture -> do
        failed <- try @SomeException (C.captureSnapshot runtime client (Bytes.pack fixture.executable) 2000000)
        case failed of
          Left problem -> do
            case fromException problem of
              Just io -> ioeGetErrorString io @?= "capture worker allocation refused"
              Nothing -> assertFailure "capture replaced the allocation exception"
            recovery <- oneRecovery problem
            observed <- atomically (C.inspectRecovery recovery)
            observed.logical @?= S.Status S.Queued (Just S.NotDispatched) False
            observed.workerOwned @?= False
            observed.nativeOwned @?= False
            atomically (C.detachRecovery recovery) >>= (@?= False)
          Right _ -> assertFailure "capture allocation was not refused"
        (_, _, snapshot) <- C.captureSnapshot runtime client (Bytes.pack fixture.executable) 2000000
        length (G.graphPanes (G.entities snapshot)) @?= 1
  , acceptedCapture "cancellation" 1000000 True
  , acceptedCapture "deadline conversion" 50000 False
  , testCase "converts the scheduler deadline and preserves its receipt" $ do
      counter <- newIORef (0 :: Int)
      let fork :: P.Fork
          fork action = do
            number <- atomicModifyIORef' counter (\n -> (n + 1, n + 1))
            if number == 1 then throwIO R.ReadExpired else P.normalFork action
      withRuntimeUsing fork $ \runtime client fixture -> do
        failed <- try @SomeException (C.captureSnapshot runtime client (Bytes.pack fixture.executable) 2000000)
        case failed of
          Left problem -> do
            fromException problem @?= Just C.CaptureDeadline
            recovery <- oneRecovery problem
            observed <- atomically (C.inspectRecovery recovery)
            observed.logical @?= S.Status S.Queued (Just S.NotDispatched) False
            observed.nativeOwned @?= False
            observed.workerOwned @?= False
          Right _ -> assertFailure "capture returned after its scheduler refused with a deadline"
  , testCase "capture deadlines retain receipts before request publication" $ do
      entered <- newEmptyTMVarIO
      counter <- newIORef (0 :: Int)
      let fork :: P.Fork
          fork action = do
            number <- atomicModifyIORef' counter (\n -> (n + 1, n + 1))
            if number == 1 then atomically (putTMVar entered ()) >> atomically retry
              else P.normalFork action
      withRuntimeUsing fork $ \runtime client fixture -> do
        recovery <- withAsync (C.captureSnapshot runtime client (Bytes.pack fixture.executable) 50000) $ \worker -> do
          awaitCaptureReady (atomically (takeTMVar entered)) worker
          waitCatch worker >>= \case
            Left problem -> do
              case fromException problem of
                Just C.CaptureDeadline -> pure ()
                _ -> assertFailure (show problem)
              oneRecovery problem
            Right _ -> assertFailure "registered capture escaped a held fork" >> fail "deadline required"
        observed <- atomically (C.inspectRecovery recovery)
        observed.logical @?= S.Status S.Queued (Just S.NotDispatched) False
        observed.workerOwned @?= False
        observed.nativeOwned @?= False
        (_, _, snapshot) <- C.captureSnapshot runtime client (Bytes.pack fixture.executable) 2000000
        length (G.graphPanes (G.entities snapshot)) @?= 1
  ]

-- The gate holds a real native launch after child creation, before its return
-- to Haskell. A deadline is only the failure under test, never a readiness wait.
acceptedCapture :: String -> Int -> Bool -> TestTree
acceptedCapture label duration cancelled = testCase ("accepted capture " <> label <> " retains correlated recovery") $
  withRuntime $ \runtime client fixture -> Gate.withGate $ \gate -> do
    let executable = Bytes.pack fixture.executable
        hooks = P.defaultHooks {P.launchNative = Gate.launch Gate.AfterLaunch gate}
    recovery <- flip finally (Gate.releaseGate gate) $
      withAsync (C.captureSnapshotWith hooks runtime client executable duration) $ \worker -> do
        awaitCaptureReady (Gate.awaitGate gate) worker
        if cancelled then cancel worker else pure ()
        failed <- waitCatch worker
        problem <- case failed of
          Left problem -> pure problem
          Right _ -> assertFailure "capture returned while its native launch was held" >> fail "capture failed"
        if cancelled then case fromException problem of
          Just AsyncCancelled -> pure ()
          _ -> assertFailure "capture replaced asynchronous cancellation"
        else case fromException problem of
          Just C.CaptureDeadline -> pure ()
          _ -> assertFailure ("deadline conversion lost its error: " <> show problem)
        recovery <- oneRecovery problem
        observed <- atomically (C.inspectRecovery recovery)
        observed.logical.outcome @?= Just S.OutcomeUnknown
        observed.logical.retained @?= True
        observed.workerOwned @?= True
        observed.nativeOwned @?= True
        atomically (R.usage runtime) >>= (@?= B.Usage True 1 1
          (R.captureReserveBytes + P.childBytes + P.retainedBytes))
        request <- R.readServerPid runtime client executable R.InspectionRead
        R.awaitRead request >>= \case
          R.ReadValue pid -> assertBool "inspection PID invalid" (pid > 0)
          other -> assertFailure (show other)
        pure recovery
    (recovered, detached) <- atomically $ do
      observed <- C.inspectRecovery recovery
      check (not observed.workerOwned && not observed.nativeOwned)
      detached <- C.detachRecovery recovery
      pure (observed, detached)
    recovered.logical.outcome @?= Just S.OutcomeUnknown
    detached @?= recovered.logical.retained
    if recovered.logical.retained then pure ()
      else recovered.logical.stage @?= S.OperationComplete
    C.resumeRecovery recovery
    (_, _, snapshot) <- C.captureSnapshot runtime client executable 2000000
    length (G.graphPanes (G.entities snapshot)) @?= 1
    atomically (R.usage runtime) >>= (@?= B.Usage True 1 0 0)

oneRecovery :: SomeException -> IO C.CaptureRecovery
oneRecovery problem = case C.captureRecoveries problem of
  [recovery] -> pure recovery
  other -> assertFailure ("expected one correlated capture recovery: " <> show other) >> fail "missing recovery"

awaitCaptureReady :: IO () -> Async value -> IO ()
awaitCaptureReady ready worker = race ready (waitCatch worker) >>= \case
  Left () -> pure ()
  Right (Left problem) -> assertFailure ("capture failed before its checkpoint: " <> show problem)
  Right (Right _) -> assertFailure "capture completed before its checkpoint"

capture :: R.Runtime -> R.ServerHandle -> Fixture.Fixture -> IO C.CapturedGraph
capture runtime client fixture = C.captureGraph runtime client (Bytes.pack fixture.executable) 2000000

withRuntime :: (R.Runtime -> R.ServerHandle -> Fixture.Fixture -> IO a) -> IO a
withRuntime = withRuntimeUsing P.normalFork

withRuntimeUsing :: P.Fork -> (R.Runtime -> R.ServerHandle -> Fixture.Fixture -> IO a) -> IO a
withRuntimeUsing fork action = Fixture.withFixture $ \fixture ->
  bracket (R.newRuntime fork) R.awaitCleanup $ \runtime -> do
    client <- R.adopt runtime (Bytes.pack fixture.socket) (Bytes.pack fixture.directory)
    action runtime client fixture

command :: Fixture.Fixture -> [String] -> IO ()
command fixture args = do
  (code, _, errors) <- Fixture.command fixture args
  assertEqual (show errors) ExitSuccess code

rawCommand :: R.ServerHandle -> Fixture.Fixture -> [Bytes.ByteString] -> IO Bytes.ByteString
rawCommand client fixture args = do
  let executable = Bytes.pack fixture.executable
      spec = N.spec executable ([executable, "-u", "-N", "-S", pinPath (R.serverPin client)] <> args)
  result <- P.submit B.Ordinary P.defaultHooks (R.serverPool client) spec "" >>= P.await
  (result.exit, result.errors) @?= (Just (N.Exited 0), "")
  pure result.output
