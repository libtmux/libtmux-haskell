-- | Application lifetime over the native Runtime. A separate pin and Runtime
-- keep incomplete cleanup usable after the borrowing Server scope has closed.
module LibTmux.Internal.Program
  ( Program, ProgramOptions (..), programOptions
  , ProgramExit (..), StartFailure (..), StartPhase (..)
  , ProgramScreen (..), ProgramResult (..), ProgramError (..)
  , ProgramRecovery, ProgramCleanupStatus (..), programRecoveries, programCleanupFailure
  , inspectProgramCleanup, resumeProgramCleanup
  , withOwnedProgram, runOwnedProgram
  , sendProgramInput, readProgramScreen, waitProgram, waitProgramFor, terminateProgram
  ) where

import Control.Concurrent (forkIOWithUnmask, myThreadId, threadDelay, yield)
import Control.Concurrent.Async (async, race, uninterruptibleCancel)
import Control.Concurrent.MVar
import Control.Concurrent.STM
import Control.Exception hiding (handle)
import Control.Exception.Annotation (ExceptionAnnotation)
import Control.Exception.Context (ExceptionContext)
import Control.Exception.Context qualified as Context
import Control.Monad (forM, forM_, forever, unless, void, when)
import Data.Bits ((.&.), shiftR)
import Data.ByteString (ByteString)
import Data.ByteString qualified as Bytes
import Data.ByteString.Char8 qualified as Ascii
import Data.IORef
import Data.List.NonEmpty (NonEmpty (..))
import Data.Text (Text)
import Data.Text.Encoding qualified as Utf8
import Data.Time.Clock (NominalDiffTime)
import Data.Word (Word64)
import Foreign.C.Error (eSRCH)
import Foreign.C.Types (CInt)
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Conc (labelThread, threadWaitRead, threadWaitReadSTM)
import LibTmux.Capabilities qualified as Cap
import LibTmux.Creation qualified as Creation
import LibTmux.Id qualified as Id
import LibTmux.Internal.Budget qualified as B
import LibTmux.Internal.Command qualified as C
import LibTmux.Internal.Creation qualified as Create
import LibTmux.Internal.Entropy qualified as Entropy
import LibTmux.Internal.Graph qualified as G
import LibTmux.Internal.Mutation qualified as M
import LibTmux.Internal.Process qualified as P
import LibTmux.Internal.Process.Native qualified as N
import LibTmux.Internal.Runtime qualified as R
import LibTmux.Internal.Scope (ProgramError (..), TmuxException (..), operational)
import LibTmux.Internal.SocketPin qualified as Pin
import LibTmux.Value qualified as Value
import System.Directory qualified as Directory
import System.FilePath ((</>), takeDirectory)
import System.IO (IOMode (ReadMode), hClose, hFileSize, openBinaryTempFile, withBinaryFile)
import System.IO.Error (isDoesNotExistError)
import System.OsPath.Posix (PosixPath)
import System.OsString.Posix (PosixString)
import System.OsString.Posix qualified as Os
import System.Posix.Directory.ByteString qualified as PosixDirectory
import System.Posix.Files.ByteString qualified as File
import System.Posix.IO.ByteString qualified as Posix
import System.Posix.Temp (mkdtemp)
import System.Posix.Types (Fd (..))
import System.Timeout (timeout)

-- | A literal executable and its arguments. The record has no Show instance:
-- command and environment values may contain credentials. The working
-- directory defaults to the caller's directory; environment values override
-- the daemon's inherited application environment. Start from 'programOptions'.
data ProgramOptions = ProgramOptions
  { executable :: !PosixString -- ^ Nonempty executable, resolved on the application's PATH when relative.
  , arguments :: ![PosixString] -- ^ Literal non-NUL bytes; an empty list is valid.
  , bootstrapShell :: !PosixPath -- ^ Bash with dynamic descriptors and timed reads; default @\/bin\/bash@. Checked before application creation.
  , workingDirectory :: !(Maybe PosixPath) -- ^ Strict cwd; Nothing selects the caller's current directory.
  , environment :: ![(PosixString, PosixString)] -- ^ Application overrides. Shell identifiers and reserved names are validated before launch.
  , columns :: !Int -- ^ Width of the window, 1 to 500 cells; default 80. A pane scrollbar takes its cells from it.
  , rows :: !Int -- ^ Height of the window, 1 to 200 cells; default 24. A pane border status takes its row from it.
  , historyLines :: !Int -- ^ 0 to 10000 lines, with at most one million cells; default 1000. No effect when the server's global history-limit is 0.
  , outputLimit :: !Int -- ^ Returned rendered bytes, 1 to 1 MiB; default 65536.
  , commandTimeout :: !NominalDiffTime -- ^ Each native command, positive and at most ten seconds; default one. The separate one-second bootstrap lease does not bound whole startup.
  , executionTimeout :: !(Maybe NominalDiffTime) -- ^ Whole owning setup/callback deadline, with a separate cleanup budget. Nothing imposes no overall deadline.
  }

-- | Default terminal, bounded history and output, with a literal argv tail.
-- An empty tail executes a zero-argument application without tmux shell mode.
programOptions :: PosixString -> [PosixString] -> ProgramOptions
programOptions file args = ProgramOptions file args (Os.fromBytestring "/bin/bash") Nothing [] 80 24 1000 65536 1 Nothing

-- | The pane's actual process outcome. A signal is never encoded as 128+signal.
-- Successful creation and bootstrap release do not establish successful exec.
data ProgramExit
  = ProgramExited !Int -- ^ The real leader exit code, from 0 through 255.
  | ProgramSignalled !Text -- ^ Native tmux signal name or decimal spelling.
  | ProgramStartFailed !StartFailure -- ^ Bootstrap or strict application setup failed before exec.
  deriving stock (Eq, Show)

-- | Setup failed before replacing the bootstrap with the requested executable.
data StartFailure = StartFailure !StartPhase !Int
  deriving stock (Eq, Show)

-- | Strict application setup, independent of tmux's cwd fallback.
data StartPhase = Bootstrap | WorkingDirectory | Environment | Executable
  deriving stock (Eq, Show)

-- | A rendered terminal snapshot, including retained history. This is not a
-- byte stream or a separation of stdout and stderr. Newlines and terminal
-- editing follow capture-pane. Byte omission is exact for this snapshot;
-- history omission is reported separately.
data ProgramScreen = ProgramScreen
  { screenBytes :: !ByteString -- ^ At most outputLimit bytes; clipping may split UTF-8.
  , omittedBytes :: !Integer -- ^ Exact bytes clipped from this captured snapshot.
  , historyTruncated :: !Bool -- ^ Earlier output may have exceeded retained history, or output may still be on its way after the exit.
  }
  deriving stock (Eq, Show)

-- | Detached final output and process status, usable after all scopes close.
data ProgramResult = ProgramResult
  { programExit :: !ProgramExit
  , programOutput :: !ProgramScreen
  }
  deriving stock (Eq, Show)

data Observer = Observer
  { ticket :: !P.Ticket, clientName :: !ByteString, lease :: !B.ByteLease, beside :: ![ByteString] }

data PendingObserver = PendingObserver !P.Ticket !B.ByteLease

-- | An interactive owner, valid only inside its withProgram callback. The
-- borrowed Server may close independently; incomplete cleanup retains its own
-- pin and Runtime through t'ProgramRecovery'.
data Program = Program
  { runtime :: !R.Runtime
  , backend :: !(IORef (Maybe R.ServerHandle))
  , clientExecutable :: !ByteString
  , available :: !Cap.Capabilities
  , settings :: !ProgramOptions
  , duration :: !Int
  , deadline :: !(Maybe Integer)
  , token :: !ByteString
  , directory :: !(IORef (Maybe FilePath))
  , errorFile :: !(IORef (Maybe FilePath))
  , acceptedFile :: !(IORef (Maybe FilePath))
  , fifo :: !(IORef (Maybe FilePath))
  , writer :: !(IORef (Maybe Fd))
  , watch :: !(IORef (Maybe CInt))
  , daemon :: !(IORef (Maybe CInt))
  , candidate :: !(IORef (Maybe (CInt, Integer)))
  , successor :: !(IORef (Maybe Observer))
  , generation :: !(TVar (Maybe Observer))
  , began :: !(IORef (Maybe PaneState))
  , observers :: !(TVar [PendingObserver])
  , released :: !(IORef Bool)
  , files :: !(IORef [(FilePath, Integer, Integer)])
  , created :: !(IORef (Maybe G.CreatedSession))
  , group :: !(IORef (Maybe CInt))
  , processId :: !(IORef (Maybe Integer))
  , eventWaiter :: !(TVar (Maybe P.Ticket))
  , lossWaiters :: !(TVar [P.Ticket])
  , ended :: !(IORef (Maybe Word64))
  , known :: !(TVar (Maybe ProgramExit))
  , exitResult :: !(TMVar (Either Text ProgramExit))
  , buffers :: !(IORef [ByteString])
  , creations :: !(IORef [Create.CreationRecovery])
  , mutations :: !(IORef [M.MutationRecovery])
  , gate :: !(MVar ())
  , closed :: !(TVar Bool)
  , retired :: !(IORef Bool)
  }

-- | Reachable cleanup ownership, including a live pin, native Runtime and
-- identity-bound application group. Resume does not run the application again.
data ProgramRecovery = ProgramRecovery !Program !(Maybe SomeException)
instance Show ProgramRecovery where show _ = "ProgramRecovery"
instance ExceptionAnnotation ProgramRecovery

-- | Nonblocking cleanup metadata, without application arguments or output.
data ProgramCleanupStatus = ProgramCleanupStatus
  { resourcesRetired :: !Bool -- ^ Application group, remote resources and private files have retired.
  , nativeRetired :: !Bool -- ^ No native command, cleanup worker or unresolved operation remains.
  , groupDescriptorOwned :: !Bool -- ^ A retained application-group pidfd still needs retirement.
  }
  deriving stock (Eq, Show)

-- | Retrieve owners from an exception caught with its exception context.
programRecoveries :: ExceptionContext -> [ProgramRecovery]
programRecoveries = Context.getExceptionAnnotations

-- | The failure from the cleanup attempt that attached this owner. The
-- original callback exception remains the thrown exception.
programCleanupFailure :: ProgramRecovery -> Maybe SomeException
programCleanupFailure (ProgramRecovery _ problem) = problem

-- | Inspect local ownership without contacting tmux or waiting.
inspectProgramCleanup :: ProgramRecovery -> IO ProgramCleanupStatus
inspectProgramCleanup (ProgramRecovery program _) = do
  resourcesRetired <- readIORef program.retired
  report <- atomically (R.inspect program.runtime)
  groupDescriptorOwned <- maybe False (const True) <$> readIORef program.group
  pure ProgramCleanupStatus {resourcesRetired, nativeRetired = nativeComplete report, groupDescriptorOwned}

-- | Retry cleanup through its retained pin, including after the borrowing
-- Server scope ends. Application launch and input are never repeated. An
-- exception that arrives meanwhile is raised once cleanup has ended.
resumeProgramCleanup :: ProgramRecovery -> IO ()
resumeProgramCleanup recovery@(ProgramRecovery program _) =
  retaining recovery (operational (cleanup program))

withOwnedProgram
  :: R.ServerHandle -> ByteString -> Cap.Capabilities -> ProgramOptions
  -> (Program -> IO a) -> IO a
withOwnedProgram source executable available options action = mask $ \restore -> do
  (duration, runtime, token) <- operational $ do
    duration <- either (throwIO . InvalidProgramOptions) pure (validateOptions options)
    either throwIO pure (Cap.requireCapability available Cap.ManagedPrograms)
    atomically (readTVar (R.serverPool source).closing) >>= flip when (throwIO ProgramClosed)
    support <- N.groupSignalSupport
    when (support /= 0) (throwIO (ProgramHostUnsupported (fromIntegral support)))
    runtime <- R.newRuntimeFromPool (R.serverPool source)
    token <- hexToken <$> Entropy.freshToken32
    pure (duration, runtime, token)
  deadline <- forM options.executionTimeout $ \seconds ->
    (+ 1000 * toInteger (timerMicros seconds)) . toInteger <$> getMonotonicTimeNSec
  backend <- newIORef Nothing
  directory <- newIORef Nothing
  errorFile <- newIORef Nothing
  acceptedFile <- newIORef Nothing
  fifo <- newIORef Nothing
  writer <- newIORef Nothing
  watch <- newIORef Nothing
  daemon <- newIORef Nothing
  candidate <- newIORef Nothing
  successor <- newIORef Nothing
  generation <- newTVarIO Nothing
  began <- newIORef Nothing
  observers <- newTVarIO []
  released <- newIORef False
  files <- newIORef []
  created <- newIORef Nothing
  group <- newIORef Nothing
  processId <- newIORef Nothing
  eventWaiter <- newTVarIO Nothing
  lossWaiters <- newTVarIO []
  ended <- newIORef Nothing
  known <- newTVarIO Nothing
  exitResult <- newEmptyTMVarIO
  buffers <- newIORef []
  creations <- newIORef []
  mutations <- newIORef []
  gate <- newMVar ()
  closed <- newTVarIO False
  retired <- newIORef False
  let program = Program {runtime, backend, clientExecutable = executable, available,
        settings = options, duration, deadline, token, directory, errorFile, acceptedFile,
        fifo, writer, watch, daemon, candidate, successor, generation, began, observers,
        released, files, created, group, processId, eventWaiter, lossWaiters, ended, known, exitResult, buffers,
        creations, mutations, gate, closed, retired}
      prepare = operational $ do
        let socket = Pin.pinPath (R.serverPin source)
            parent = Ascii.pack (takeDirectory (takeDirectory (Ascii.unpack socket)))
        mask_ $ R.adopt runtime socket parent >>= writeIORef backend . Just
        selected <- requireBackend program
        pid <- tracked program $ M.performRequest duration runtime selected
          (\remaining -> remaining >>= \left -> R.readServerPidWith P.defaultHooks left runtime selected executable R.ScalarRead) pure
        mask_ $ N.daemonWatch (Pin.pinPath (R.serverPin selected)) pid >>= writeIORef daemon . Just
        mask_ $ mkdtemp "/tmp/libtmux-haskell-program-" >>= writeIORef directory . Just
        setup program
      acquire = prepare >> action program
  body <- tryWithContext @SomeException $ restore $ case options.executionTimeout of
    Nothing -> acquire
    Just seconds -> timeout (timerMicros seconds) acquire >>= maybe (throwIO ProgramTimedOut) pure
  release <- tryWithContext @SomeException (operational (cleanup program))
  case release of
    Right () -> either rethrowIO pure body
    Left problem@(ExceptionWithContext _ cause) -> case body of
      Left primary -> rethrowIO (annotate (ProgramRecovery program (Just cause)) primary)
      Right _ -> rethrowIO (annotate (ProgramRecovery program (Just cause)) problem)

runOwnedProgram :: R.ServerHandle -> ByteString -> Cap.Capabilities -> ProgramOptions -> IO ProgramResult
runOwnedProgram source executable available options =
  withOwnedProgram source executable available options $ \program -> do
    programExit <- waitProgram program
    programOutput <- readProgramScreen program
    pure ProgramResult {programExit, programOutput}

validateOptions :: ProgramOptions -> Either Text Int
validateOptions options = do
  let raw = osBytes options.executable : map osBytes (take 4097 options.arguments)
        <> concatMap (\(key, value) -> [osBytes key, osBytes value]) (take 4097 options.environment)
        <> maybe [] (pure . osBytes) options.workingDirectory
  when (Os.null options.executable) (Left "executable is empty")
  let shell = osBytes options.bootstrapShell
  when (not ("/" `Bytes.isPrefixOf` shell) || Bytes.elem 0 shell || Bytes.length shell > 4096)
    (Left "bootstrapShell must be an absolute non-NUL path of at most 4096 bytes")
  when (length (take 4097 options.arguments) > 4096 || length (take 4097 options.environment) > 4096)
    (Left "argv or environment exceeds 4096 entries")
  when (any (Bytes.elem 0) raw) (Left "argv, environment or cwd contains NUL")
  when (sum (map ((+ 1) . toInteger . Bytes.length) raw) > 8192)
    (Left "argv, environment and cwd exceed 8192 bytes")
  forM_ options.environment $ \(key, _) -> when (Os.null key || Bytes.elem 61 (osBytes key))
    (Left "environment variable name is empty or contains equals")
  forM_ options.environment $ \(key, _) -> do
    let name = osBytes key
        letter byte = byte >= 65 && byte <= 90 || byte >= 97 && byte <= 122 || byte == 95
    unless (maybe False (letter . fst) (Bytes.uncons name)
      && Bytes.all (\byte -> letter byte || byte >= 48 && byte <= 57) name)
      (Left "environment names must be ASCII shell identifiers")
    when ("__libtmux_" `Bytes.isPrefixOf` name || name `elem`
      ["LIBTMUX_PROGRAM_TOKEN", "_", "SHLVL", "POSIXLY_CORRECT", "BASH_COMPAT"])
      (Left "environment name is reserved by the bootstrap")
  when (options.columns < 1 || options.columns > 500 || options.rows < 1 || options.rows > 200)
    (Left "terminal geometry exceeds 500 by 200 cells or is empty")
  when (options.historyLines < 0 || options.historyLines > 10000
      || toInteger options.columns * toInteger (options.rows + options.historyLines) > 1000000)
    (Left "terminal history exceeds one million cells or 10000 lines")
  when (options.outputLimit < 1 || options.outputLimit > 1048576)
    (Left "outputLimit must be between one byte and one MiB")
  let seconds = toRational options.commandTimeout
  when (seconds <= 0 || seconds > 10) (Left "commandTimeout must be positive and at most ten seconds")
  forM_ options.executionTimeout $ \value ->
    when (toRational value * 1000000 < 1 || toRational value * 1000000 > fromIntegral (maxBound @Int))
      (Left "executionTimeout is outside the positive timer range")
  pure (fromInteger (ceiling (seconds * 1000000)))

setup :: Program -> IO ()
setup program = do
  handle <- requireBackend program
  root <- requireDirectory program
  startupPath <- newPrivateFile program "start-error"
  acceptedPath <- newPrivateFile program "accepted"
  writeIORef program.errorFile (Just startupPath)
  writeIORef program.acceptedFile (Just acceptedPath)
  let fifo = root </> "gate"
  mask_ $ do
    File.createNamedPipe (Ascii.pack fifo) 0o600
    rememberFile program fifo
    writeIORef program.fifo (Just fifo)
    Posix.openFd (Ascii.pack fifo) Posix.ReadWrite
      Posix.defaultFileFlags {Posix.nonBlock = True, Posix.cloexec = True}
      >>= writeIORef program.writer . Just
    N.watchDirectory (Ascii.pack root) >>= writeIORef program.watch . Just
  checkBootstrap program fifo
  initial <- observe program "pane-created" "#{created_respawn}"
  atomically (writeTVar program.generation (Just initial))
  callerDirectory <- PosixDirectory.getWorkingDirectory
  let requested = maybe callerDirectory osBytes program.settings.workingDirectory
      cwd = if Bytes.isPrefixOf "/" requested then requested else callerDirectory <> "/" <> requested
      socket = Pin.pinPath (R.serverPin handle)
      assignments = map (\(key, value) -> osBytes key <> "=" <> osBytes value) program.settings.environment
      argv = [bootstrap, "libtmux-program", Ascii.pack startupPath, Ascii.pack acceptedPath,
        Ascii.pack fifo, program.clientExecutable, socket, cwd, gateDuration, Ascii.pack (show (length assignments))]
        <> assignments <> [osBytes program.settings.executable] <> map osBytes program.settings.arguments
  width <- either (fail . show) pure (Value.mkDimension (toInteger program.settings.columns))
  height <- either (fail . show) pure (Value.mkDimension (toInteger program.settings.rows))
  let options = Creation.defaultSessionOptions
        { Creation.name = Just (Utf8.decodeUtf8 ("libtmux-haskell-program-" <> Bytes.take 24 program.token))
        , Creation.width = Just width, Creation.height = Just height
        , Creation.workingDirectory = Just (Os.fromBytestring "/")
        , Creation.updateEnvironment = False
        , Creation.environment = [(Os.fromBytestring "LIBTMUX_PROGRAM_TOKEN", Os.fromBytestring program.token)]
        , Creation.process = Creation.DirectCommand program.settings.bootstrapShell
            (Os.fromBytestring "--noprofile" :| map Os.fromBytestring (["--norc", "-p", "-c"] <> argv))
        }
  -- The lease ends the bootstrap soon after its controller is lost. A live
  -- controller renews it, so a slow host does not refuse the start.
  previous <- bracket (async (renewLease program)) uninterruptibleCancel (const (launch program options))
  claimed <- bounded program (acceptCandidate program)
  unless claimed (throwIO (ProgramObservationLost "bootstrap ownership claim was refused"))
  closeObserver program previous
  ensureGeneration program

renewLease :: Program -> IO ()
renewLease program = do
  myThreadId >>= flip labelThread "libtmux program lease"
  forever $ do
    readIORef program.writer >>= mapM_ (\fd -> Posix.fdWrite fd "renew\n")
    threadDelay 250000

-- Create the pane, register its witnesses and grant the bootstrap its claim.
-- The result is the waiter that the claim names.
launch :: Program -> Creation.SessionOptions -> IO Observer
launch program options = do
  handle <- requireBackend program
  let retainCreation failure@(ExceptionWithContext context (_ :: SomeException)) = do
        let recoveries = Context.getExceptionAnnotations @Create.CreationRecovery context
        modifyIORef' program.creations (recoveries <>)
        forM_ recoveries $ \recovery -> atomically (Create.observedReceipt recovery) >>= \case
          Just receipt -> writeIORef program.created (Just receipt)
          Nothing -> pure ()
        rethrowIO failure
  mask $ \restore -> do
    created <- catchNoPropagate
      (restore (Create.performCreation P.defaultHooks program.duration program.runtime handle program.clientExecutable options))
      retainCreation
    writeIORef program.created (Just created)
  (session, pane) <- identities program
  created <- readIORef program.created >>= maybe (throwIO ProgramCleanupIncomplete) pure
  let G.WindowRef _ window = created.window
  ensureGeneration program
  state <- readState program
  pid <- maybe (throwIO (ProgramObservationLost "bootstrap exited before ownership acquisition")) pure state.pid
  writeIORef program.processId (Just pid)
  let openCandidate = N.openGroup (fromInteger pid) `catch` \(problem :: IOException) ->
        if isDoesNotExistError problem
          then lose program "bootstrap exited before ownership acquisition"
          else throwIO problem
  mask $ \restore -> bracketOnError openCandidate N.close $ \fd -> do
    owned <- restore (timeout program.duration (N.environmentShows fd pid ("LIBTMUX_PROGRAM_TOKEN=" <> program.token)))
    unless (owned == Just True)
      (throwIO (ProgramObservationLost "pane process is outside the local owned bootstrap"))
    live <- N.cSignal fd 0
    unless (live == 0) (throwIO (ProgramObservationLost "bootstrap identity expired during acquisition"))
    writeIORef program.candidate (Just (fd, pid))
  forM_ [C.ProgramHistory session program.settings.historyLines,
    C.ProgramRemain pane, C.ProgramRemainFormat pane,
    C.ProgramGeometry window program.settings.columns program.settings.rows] (transfer program True)
  -- A hook of the creation can have split the window. tmux passes a size on to
  -- a terminal at most every 250 ms, so wait until the program's is right.
  -- Borders and scrollbars take their cells from it. A server whose
  -- history-limit was 0 made a pane that keeps none under any later limit.
  let configured = (program.settings.columns, program.settings.rows)
  settled <- if state.size == configured then pure state else readState program
  when (settled.size /= state.size) (threadDelay 250000)
  writeIORef program.began (Just settled {retains = state.retains})
  current <- currentGeneration program
  next <- observe program "pane-created" (panePredicate pane)
  writeIORef program.successor (Just next)
  exited <- observe program "pane-died" (panePredicate pane)
  atomically (writeTVar program.eventWaiter (Just exited.ticket))
  let windowPredicate = "#{==:#{window}," <> Utf8.encodeUtf8 (Id.renderWindowId window) <> "}"
      -- Event filters expose payload IDs without an attached target. Select the
      -- recorded session/window explicitly. A removed pane leaves the layout first.
      layout = "#{S:#{?#{==:#{session_id}," <> Utf8.encodeUtf8 (Id.renderSessionId session)
        <> "},#{W:#{?#{==:#{window_id}," <> Utf8.encodeUtf8 (Id.renderWindowId window)
        <> "},#{window_layout},}},}}"
  unlinked <- observe program "window-unlinked" ("#{&&:" <> windowPredicate <>
    ",#{==:#{session}," <> Utf8.encodeUtf8 (Id.renderSessionId session) <> "}}")
  gone <- observe program "window-layout-changed" ("#{&&:" <> windowPredicate <> ",#{?#{m:*\""
    <> Utf8.encodeUtf8 (Id.renderPaneId pane) <> "\"*," <> layout <> "},0,1}}")
  atomically (writeTVar program.lossWaiters [unlinked.ticket, gone.ticket])
  mask_ $ do
    writer <- readIORef program.writer >>= maybe (throwIO ProgramCleanupIncomplete) pure
    writeIORef program.released True
    let bytes = Bytes.intercalate " " [current.clientName, Utf8.encodeUtf8 (Id.renderPaneId pane), Ascii.pack (show pid)] <> "\n"
    count <- Posix.fdWrite writer bytes
    unless (toInteger count == toInteger (Bytes.length bytes))
      (throwIO (ProgramObservationLost "partial bootstrap claim submission"))
  pure current

-- All caller bytes are positional parameters. Successful exec discards the
-- EXIT trap; a failed exec or cd leaves a separate bounded startup diagnostic.
-- Bash warns about a locale that is not installed; that is not the program's.
bootstrap :: ByteString
bootstrap = "for __libtmux_entry in \"${!__libtmux_@}\"; do unset -v \"$__libtmux_entry\"; done; "
  <> "__libtmux_error=$1; __libtmux_accepted=$2; __libtmux_gate=$3; __libtmux_tmux=$4; __libtmux_socket=$5; __libtmux_cwd=$6; __libtmux_budget=$7; __libtmux_count=$8; "
  <> "__libtmux_environment=(\"${@:9:__libtmux_count}\"); shift \"$((8 + __libtmux_count))\"; shopt -s execfail || exit 125; "
  <> "__libtmux_phase=gate; trap 'status=$?; printf \"%s:%s\\n\" \"$__libtmux_phase\" \"$status\" > \"$__libtmux_error\"' EXIT; "
  <> "exec {__libtmux_gatefd}<> \"$__libtmux_gate\" || exit 125; "
  <> "while IFS=' ' read -r -t \"$__libtmux_budget\" -u \"$__libtmux_gatefd\" __libtmux_claim __libtmux_pane __libtmux_pid; __libtmux_read_status=$?; [ \"$__libtmux_read_status\" -eq 0 ] && [ \"$__libtmux_claim\" = renew ]; do :; done; "
  <> "exec {__libtmux_gatefd}<&- || exit 125; [ \"$__libtmux_read_status\" -eq 0 ] || exit 125; __libtmux_phase=claim; "
  <> "[ \"$TMUX_PANE\" = \"$__libtmux_pane\" ] && [ \"$$\" = \"$__libtmux_pid\" ] || exit 125; "
  <> "__libtmux_condition=\"#{&&:#{==:#{pane_id},$__libtmux_pane},#{==:#{pane_pid},$__libtmux_pid}}\"; "
  <> "__libtmux_receipt=$(\"$__libtmux_tmux\" -N -S \"$__libtmux_socket\" wait-for -E -w \"$__libtmux_claim\" pane-created ';' if-shell -F -t \"$__libtmux_pane\" \"$__libtmux_condition\" \"display-message -p '$LIBTMUX_PROGRAM_TOKEN:$$'\" \"has-session -t =libtmux-refused-$LIBTMUX_PROGRAM_TOKEN\") || exit 125; "
  <> "[ \"$__libtmux_receipt\" = \"$LIBTMUX_PROGRAM_TOKEN:$$\" ] || exit 125; printf '%s:%s\\n' \"$LIBTMUX_PROGRAM_TOKEN\" \"$$\" > \"$__libtmux_accepted\"; "
  <> "__libtmux_phase=cwd; CDPATH= cd -- \"$__libtmux_cwd\" || exit $?; __libtmux_phase=environment; "
  <> "for __libtmux_entry in \"${__libtmux_environment[@]}\"; do __libtmux_name=${__libtmux_entry%%=*}; unset -v \"$__libtmux_name\" && export \"$__libtmux_entry\" || exit 125; done 2> /dev/null; "
  <> "__libtmux_phase=exec; exec -- \"$@\"; exit \"$?\""
-- Probe the exact builtins before any application is created. Opening a FIFO
-- read/write cannot wait for a partner; the timed read also covers a self-held
-- writer when cancellation closes the controller's writer first.
checkBootstrap :: Program -> FilePath -> IO ()
checkBootstrap program path = do
  let script = "shopt -s execfail || exit 96; exec {__libtmux_probe}<> \"$1\" || exit 97; shift; IFS= read -r -t 0.001 -u \"$__libtmux_probe\" __libtmux_value; __libtmux_code=$?; exec {__libtmux_probe}<&- || exit 98; [[ $__libtmux_code -gt 128 && ! -e /proc/$$/fd/$__libtmux_probe ]] || exit 99; for __libtmux_entry in \"$@\"; do __libtmux_name=${__libtmux_entry%%=*}; unset -v \"$__libtmux_name\" && export \"$__libtmux_entry\" || { printf '%s' \"$__libtmux_name\"; exit 95; }; done 2> /dev/null; printf LIBTMUX_BASH_READY"
      shell = osBytes program.settings.bootstrapShell
      assignments = map (\(key, value) -> osBytes key <> "=" <> osBytes value) program.settings.environment
      spec = N.spec shell ([shell, "--noprofile", "--norc", "-p", "-c", script, "probe", Ascii.pack path] <> assignments)
  result <- try @N.Failure (inspectProcess program spec)
  case result of
    Right completed | completed.exit == Just (N.Exited 0)
      && completed.output == "LIBTMUX_BASH_READY" && Bytes.null completed.errors -> pure ()
    Right completed | completed.exit == Just (N.Exited 95) ->
      throwIO (InvalidProgramOptions ("bootstrap cannot preserve environment name: " <> Utf8.decodeUtf8 completed.output))
    _ -> throwIO ProgramBootstrapUnavailable
-- Setup spans several separately bounded native commands. Its startup lease
-- must not reuse the budget of just one command.
gateDuration :: ByteString
gateDuration = "1"

observe :: Program -> ByteString -> ByteString -> IO Observer
observe program event predicate = mask $ \restore -> do
  handle <- requireBackend program
  let args = ["wait-for", "-E", "-F", predicate, event]
      spec = nativeSpec program handle args
  lease <- atomically (B.acquireBytes (R.serverPool handle).budget B.Ordinary P.retainedBytes)
  registered <- newTVarIO False
  let register ticket = do
        current <- readTVar program.observers
        when (length current >= 5) (throwSTM P.ResourceLimit)
        writeTVar program.observers (PendingObserver ticket lease : current)
        writeTVar registered True
      undo = atomically $ readTVar registered >>= \present -> unless present (B.releaseBytes lease)
  ticket <- P.submitRegistered register B.Ordinary P.defaultHooks (R.serverPool handle) spec "" `onException` undo
  flip onException (releaseObserver program (PendingObserver ticket lease)) $ restore $ do
    pid <- bounded program (P.clientProcessId ticket)
    let clientName = "client-" <> Ascii.pack (show pid)
        checkRegistration = do
          atomically (tryReadTMVar ticket.result) >>= \case
            Just _ -> throwIO (ProgramObservationLost "event client exited before registration")
            Nothing -> pure ()
          beside <- Ascii.lines . (.output) <$> inspectNative program ["wait-for", "-E", "-l", event]
          if clientName `elem` beside then pure Observer {ticket, clientName, lease, beside} else checkRegistration
    timeout program.duration checkRegistration
      >>= maybe (throwIO (ProgramObservationLost "event waiter registration timed out")) pure

panePredicate :: Id.PaneId -> ByteString
panePredicate pane = "#{==:#{pane}," <> Utf8.encodeUtf8 (Id.renderPaneId pane) <> "}"

acceptCandidate :: Program -> IO Bool
acceptCandidate program = readIORef program.candidate >>= \case
  Nothing -> maybe False (const True) <$> readIORef program.group
  Just (fd, pid) -> do
    file <- readIORef program.acceptedFile >>= maybe (throwIO ProgramCleanupIncomplete) pure
    let expected = program.token <> ":" <> Ascii.pack (show pid) <> "\n"
        admit = mask_ $ do
          next <- readIORef program.successor >>= maybe (throwIO ProgramCleanupIncomplete) pure
          writeIORef program.group (Just fd)
          writeIORef program.candidate Nothing
          atomically (writeTVar program.generation (Just next))
          pure True
    value <- readBoundedFile file 128
    if value == expected then admit else do
      errorFile <- readIORef program.errorFile >>= maybe (throwIO ProgramCleanupIncomplete) pure
      failure <- readBoundedFile errorFile 64
      exited <- N.pidReady fd
      if not (Bytes.null failure) || exited then do
        -- Exec and its exit can follow the first empty read. The receipt is
        -- written before either terminal observation, so sample it again.
        final <- readBoundedFile file 128
        if final == expected then admit else pure False
      else do
        watch <- readIORef program.watch >>= maybe (throwIO ProgramCleanupIncomplete) pure
        race (threadWaitRead (Fd watch)) (threadWaitRead (Fd fd)) >>= \case
          Left () -> N.watchRead watch >>= \ready -> when (ready < 0) (N.raise (-ready))
          Right () -> pure ()
        acceptCandidate program

currentGeneration :: Program -> IO Observer
currentGeneration program = atomically (readTVar program.generation) >>= maybe
  (throwIO (ProgramObservationLost "application generation is unavailable")) pure

ensureGeneration :: Program -> IO ()
ensureGeneration program = do
  current <- currentGeneration program
  registered <- inspectNative program ["wait-for", "-E", "-l", "pane-created"]
  unless (current.clientName `elem` Ascii.lines registered.output)
    (lose program "pane process generation changed")

guardIdentity :: Program -> IO C.ProgramIdentity
guardIdentity program = do
  (_, pane) <- identities program
  C.ProgramIdentity pane <$> (readIORef program.processId >>= maybe (throwIO ProgramCleanupIncomplete) pure)

-- A new waiter takes over before the action runs. It was registered while the
-- old one still waited, so both witness the same process, and the action's
-- outcome does not matter: the old waiter is released after a refused or
-- cancelled action too.
transfer :: Program -> Bool -> C.ProgramCommand -> IO Bool
transfer program live action = mask $ \restore -> do
  previous <- currentGeneration program
  identity@(C.ProgramIdentity pane _) <- guardIdentity program
  next <- restore (observe program "pane-created" (panePredicate pane))
  let given = PendingObserver previous.ticket previous.lease
  unless (previous.clientName `elem` next.beside) $
    releaseObserver program (PendingObserver next.ticket next.lease) >> lose program "pane process generation changed"
  atomically (writeTVar program.generation (Just next))
  let guardedCall = restore (mutation program (C.ProgramGuarded identity previous.clientName live action) <* closePending program given)
        `onException` releaseObserver program given
  partial <- catchNoPropagate guardedCall $ \failure@(ExceptionWithContext _ (problem :: SomeException)) ->
    case fromException problem of
      Just (MutationAppliedWithErrors _) -> restore (ensureGeneration program) >> rethrowIO failure
      _ -> rethrowIO failure
  partial <$ restore (ensureGeneration program)

closeObserver :: Program -> Observer -> IO ()
closeObserver program observer = closePending program (PendingObserver observer.ticket observer.lease)

-- The failure that ends an observation stays the one the caller sees. Cleanup
-- closes a waiter that did not end in time.
releaseObserver :: Program -> PendingObserver -> IO ()
releaseObserver program = void . try @ProgramError . finishing . closePending program

closePending :: Program -> PendingObserver -> IO ()
closePending program (PendingObserver ticket lease) = mask $ \restore -> do
  handle <- requireBackend program
  let pool = R.serverPool handle
  P.abort ticket
  P.resumeCleanup pool ticket
  restore $ bounded program $ atomically $ do
    void (readTMVar ticket.result)
    P.ticketOwned pool ticket >>= check . not
  atomically $ do
    B.releaseBytes lease
    modifyTVar' program.observers (filter (\(PendingObserver selected _) -> selected.key /= ticket.key))

-- | Send literal bytes to the real application PTY. A call admits at most
-- 1024 bytes, including NUL; terminal line discipline still applies. Sending
-- bytes is not evidence that the application consumed them.
sendProgramInput :: Program -> ByteString -> IO ()
sendProgramInput program bytes = operational $ withMVar program.gate $ \_ -> do
  checkOpen program Cap.ProgramInput
  when (Bytes.length bytes > 1024) (throwIO (InvalidProgramOptions "input exceeds 1024 bytes"))
  unless (Bytes.null bytes) $ do
    (_, pane) <- identities program
    void $ transfer program True (C.ProgramInputBytes pane bytes)

-- | Capture the current rendered terminal. Limits are configured before launch;
-- the result reports clipped bytes and possible history loss explicitly. An
-- external resize refuses capture before allocation; cleanup remains available.
readProgramScreen :: Program -> IO ProgramScreen
readProgramScreen program = operational $ withMVar program.gate $ \_ -> do
  checkOpen program Cap.RenderedScreen
  atomically (tryReadTMVar program.exitResult) >>= \case
    Just (Left reason) -> throwIO (ProgramObservationLost reason)
    _ -> pure ()
  (_, pane) <- identities program
  start <- readIORef program.began >>= maybe (throwIO ProgramCleanupIncomplete) pure
  buffer <- ("libtmux-haskell-" <>) . hexToken <$> Entropy.freshToken32
  bracket (mask_ $ do
    modifyIORef' program.buffers (buffer :)
    newPrivateFile program "screen")
    (removePrivateFile program) $ \path -> do
      partial <- transfer program False (C.ProgramCapture pane buffer program.settings.historyLines
        (min program.settings.columns (fst start.size)) (min program.settings.rows (snd start.size)))
      _ <- mutation program (C.ProgramSave buffer (Ascii.pack path))
      size <- withBinaryFile path ReadMode hFileSize
      screenBytes <- readBoundedFile path program.settings.outputLimit
      state <- readState program
      deleteBuffer program buffer
      ensureGeneration program
      pure ProgramScreen {screenBytes, omittedBytes = max 0 (size - toInteger (Bytes.length screenBytes)),
        historyTruncated = partial || not start.retains || state.collected > 0 || state.rewrites /= start.rewrites}

-- | Observe the real process exit after tmux's last read of the pane's terminal, which can miss the
-- end of the output. A process that the program left behind can keep that terminal busy: the exit is
-- then returned a quarter of a second after it happened, and 'historyTruncated' marks the screen.
-- While a pipe-pane command is behind, the exit is returned once tmux ends the pane, after 30 seconds
-- at most and one 'commandTimeout' before 'executionTimeout'.
-- Cancelling this observation leaves the owning scope and application running.
-- A destroyed pane or lost daemon raises an observation error instead of inventing an exit.
waitProgram :: Program -> IO ProgramExit
waitProgram program = operational $ do
  checkOpen program Cap.ProgramExitEvents
  waitExitReady program
  awaitExit program pipeLimit $ \look -> withMVar program.gate $ \_ -> checkOpen program Cap.ProgramExitEvents >> look

-- | Bound only this observation. Nothing means the deadline elapsed; it does
-- not terminate the application. An exit that is only held back for a
-- pipe-pane command is returned at the deadline. Async cancellation also leaves
-- the application running.
waitProgramFor :: NominalDiffTime -> Program -> IO (Maybe ProgramExit)
waitProgramFor seconds program = operational $ do
  let micros = ceiling (toRational seconds * 1000000)
  when (micros < 1 || micros > toInteger (maxBound @Int))
    (throwIO (InvalidProgramOptions "wait duration is outside the positive timer range"))
  timeout (fromInteger micros) (waitProgram program) >>= maybe (atomically (knownExit program)) (pure . Just)

-- | Request TERM, wait up to 100ms for leader exit, then send KILL to the retained
-- process-group identity. Descendants that move to another group/session are
-- outside this ownership contract. The returned outcome belongs to the leader.
-- A pipe-pane command that is behind gets one 'commandTimeout' to catch up.
terminateProgram :: Program -> IO ProgramExit
terminateProgram program = operational $ withMVar program.gate $ \_ -> do
  checkOpen program Cap.ManagedPrograms
  stopGroup program
  awaitExit program program.duration id

-- The leader has ended, or tmux has reported its exit. Look until the exit can
-- be returned. The first answer is that of every later call.
awaitExit :: Program -> Int -> (IO (Either Int ProgramExit) -> IO (Either Int ProgramExit)) -> IO ProgramExit
awaitExit program patience locked = locked (catchNoPropagate (lookForExit program patience) kept) >>= \case
  Right result -> pure result
  Left pause -> timeout pause (atomically (exitReport program)) >> awaitExit program patience locked
  where
    -- A failed look does not take back an exit that an earlier one read.
    kept failure@(ExceptionWithContext _ problem) = case fromException problem of
      Just (SomeAsyncException _) -> rethrowIO failure
      Nothing -> atomically (knownExit program) >>= maybe (rethrowIO failure) (pure . Right)

-- tmux reports an exit once it has read the rest of the output. On tmux 3.8 a
-- process that the program left behind, and that writes without a pause, holds
-- the report back for as long as it writes. So take the status that the pane
-- already shows, but give the output 250 ms after the leader's end.
--
-- A user's pipe-pane that is behind holds the report back too, and loses the
-- rest when the pane goes. tmux does not say which of the two it is, so look
-- on while the pane has a pipe, for PATIENCE after the leader's end at most.
-- Do neither in the last command of the owner's time. Left is the time to the
-- next look.
lookForExit :: Program -> Int -> IO (Either Int ProgramExit)
lookForExit program patience = do
  atomically ((Just <$> exitReport program) `orElse` pure Nothing) >>= \case
    Just Nothing -> settled
    Just (Just ticket) -> do
      completed <- P.await ticket
      unless (completed.exit == Just (N.Exited 0) && Bytes.null completed.errors)
        (lose program "exit observation failed")
      ensureGeneration program
      state <- readState program
      unless state.dead
        (lose program "retained pane no longer identifies the application")
      paneExit program state >>= answer
    Nothing -> do
      early <- sinceEnd
      if early < 50000 then pure (Left (50000 - early)) else do
        state <- readState program
        since <- sinceEnd
        now <- getMonotonicTimeNSec
        if state.status == Nothing && Bytes.null state.signal then do
          when (since > 250000 + program.duration)
            (throwIO (ProgramObservationLost "tmux shows no status for the ended application"))
          pure (Left 10000)
          else do
            result <- paneExit program state
            let roomy = all ((toInteger now + toInteger program.duration * 1000) <) program.deadline
                held = since < 250000 || state.piped && since < patience
            if state.dead || not (held && roomy) then answer result
              else Left (if since < 250000 then 250000 - since else 100000) <$ atomically (writeTVar program.known (Just result))
  where
    answer result = atomically (void (tryPutTMVar program.exitResult (Right result))) >> settled
    settled = atomically (readTMVar program.exitResult) >>= either (throwIO . ProgramObservationLost) (pure . Right)
    -- In microseconds, from the first look that found the leader ended.
    sinceEnd = do
      now <- getMonotonicTimeNSec
      first <- maybe now id <$> readIORef program.ended
      writeIORef program.ended (Just first)
      pure (fromIntegral ((now - first) `div` 1000))

-- How long a wait looks on for a user's pipe, in microseconds.
pipeLimit :: Int
pipeLimit = 30000000

-- The outcome that the pane's state and the startup evidence give.
paneExit :: Program -> PaneState -> IO ProgramExit
paneExit program state = do
  ensureGeneration program
  startup <- readIORef program.errorFile >>= maybe (pure "") (flip readBoundedFile 64)
  -- A signal that ends the bootstrap also makes it write its phase.
  if Bytes.null startup || not (Bytes.null state.signal) then case (state.status, state.signal) of
    (Just code, "") -> pure (ProgramExited code)
    (Nothing, signal) | not (Bytes.null signal) -> pure (ProgramSignalled (Utf8.decodeUtf8 signal))
    _ -> throwIO (ProgramObservationLost "exit has neither exact status nor signal")
    else case Ascii.split ':' (stripLF startup) of
      [phase, code] | Just value <- number code, value <= 255 -> case phase of
        "cwd" -> pure (ProgramStartFailed (StartFailure WorkingDirectory (fromInteger value)))
        "exec" -> pure (ProgramStartFailed (StartFailure Executable (fromInteger value)))
        "environment" -> pure (ProgramStartFailed (StartFailure Environment (fromInteger value)))
        "gate" -> pure (ProgramStartFailed (StartFailure Bootstrap (fromInteger value)))
        "claim" -> pure (ProgramStartFailed (StartFailure Bootstrap (fromInteger value)))
        _ -> throwIO (ProgramObservationLost "unrecognized startup phase")
      _ -> throwIO (ProgramObservationLost "invalid startup evidence")

-- Without tmux, wait until an exit can be read.
waitExitReady :: Program -> IO ()
waitExitReady program = bracket watched snd $ \(ended, _) ->
  atomically (void (exitReport program) `orElse` ended)
  where
    -- Cleanup closes the descriptor, so it must not run during this step.
    watched = withMVar program.gate $ \_ -> do
      checkOpen program Cap.ProgramExitEvents
      readIORef program.group >>= maybe (throwIO ProgramCleanupIncomplete) (threadWaitReadSTM . Fd)

-- The waiter that saw the exit. Nothing once the answer is settled, as it is by
-- a loss.
exitReport :: Program -> STM (Maybe P.Ticket)
exitReport program = (Nothing <$ readTMVar program.exitResult) `orElse` do
  selected <- readTVar program.eventWaiter >>= maybe (throwSTM (ProgramObservationLost "exit observer unavailable")) pure
  let exited = Just selected <$ readTMVar selected.result
      replaced = do
        current <- readTVar program.generation >>= maybe (throwSTM ProgramClosed) pure
        void (readTMVar current.ticket.result)
        loss "pane process generation changed"
      lost = do
        readTVar program.lossWaiters >>= foldr (\ticket -> orElse (void (readTMVar ticket.result))) retry
        loss "owned pane layout or window lifetime changed"
      loss reason = Nothing <$ settleLoss program reason
  exited `orElse` replaced `orElse` lost

-- An exit that was read, also while a pipe still held its report back. It
-- becomes the answer.
knownExit :: Program -> STM (Maybe ProgramExit)
knownExit program = do
  readTVar program.known >>= mapM_ (tryPutTMVar program.exitResult . Right)
  (>>= either (const Nothing) Just) <$> tryReadTMVar program.exitResult

-- An exit that was read before the loss stays the answer.
settleLoss :: Program -> Text -> STM ()
settleLoss program reason = readTVar program.known >>= void . tryPutTMVar program.exitResult . maybe (Left reason) Right

data PaneState = PaneState {pid :: !(Maybe Integer), dead :: !Bool, status :: !(Maybe Int), signal :: !ByteString, collected, rewrites :: !Integer, retains, piped :: !Bool, size :: !(Int, Int)}

-- Defense-in-depth backstop behind the @wait-for -E pane-created@ witness:
-- tmux 3.8a+ clears @pane_tty@ (printed as @"0"@) on @respawn-pane -k -E@.
readState :: Program -> IO PaneState
readState program = do
  handle <- requireBackend program
  (_, pane) <- identities program
  bytes <- tracked program $ paneRead program $ M.performRequest program.duration program.runtime handle
    (\remaining -> remaining >>= \left -> R.readEntityFieldWith (R.ProgramState pane) P.defaultHooks left program.runtime handle
      program.clientExecutable R.ScalarRead) pure
  case Ascii.split ':' bytes of
    [pid, dead, status, signal, collections, generations, limit, pipe, tty, size] | tty == "0" -> lose program "pane process generation changed"
      -- tmux 3.8 prints no pid for an exited pane or a program without a terminal. An emptied pane has no tty from 3.8a.
      | Bytes.null pid || maybe False (\value -> value > 0 && value <= toInteger (maxBound @CInt)) (number pid)
      , Just collected <- number collections, Just rewrites <- number generations, Just retained <- number limit
      , Just [width, height] <- mapM number (Ascii.split 'x' size), dead == "0" || dead == "1", pipe == "0" || pipe == "1"
      , Bytes.null status || maybe False (<= 255) (number status)
      , Bytes.all (\byte -> byte >= 65 && byte <= 90 || byte >= 48 && byte <= 57) signal ->
          pure (PaneState (number pid) (dead == "1") (fromInteger <$> number status) signal collected rewrites (retained > 0) (pipe == "1") (fromInteger width, fromInteger height))
    _ -> throwIO (ProgramObservationLost "invalid pane state")

stopGroup :: Program -> IO ()
stopGroup program = readIORef program.group >>= \case
  Nothing -> pure ()
  Just fd -> do
    signal fd 15
    graceful <- timeout 100000 (threadWaitRead (Fd fd))
    when (graceful == Nothing) (signal fd 9)
    -- A leader may exit before another group member; always settle the group.
    signal fd 9
    bounded program (threadWaitRead (Fd fd))
    bounded program (groupEmpty fd)
  where
    signal fd value = N.signalGroup fd value >>= \result ->
      unless (result == 0 || result == N.errno eSRCH) (N.raise result)
    -- Linux exposes no group-empty readiness descriptor. ESRCH through this
    -- retained pidfd is conclusive; a zombie or uninterruptible member keeps
    -- cleanup incomplete. Yield between bounded signal-zero observations.
    groupEmpty fd = N.signalGroup fd 0 >>= \result ->
      if result == N.errno eSRCH then pure () else
        if result == 0 then yield >> groupEmpty fd else N.raise result

-- Each step has its own limit, so a caller that waits for the end does not
-- wait without one.
cleanup :: Program -> IO ()
cleanup program = finishing $ withMVar program.gate $ \_ -> mask $ \restore -> do
  atomically (writeTVar program.closed True)
  retired <- readIORef program.retired
  unless retired $ restore $ do
    closeGate program
    readIORef program.candidate >>= mapM_ (\(fd, _) -> do
      released <- readIORef program.released
      accepted <- if released then bounded program (acceptCandidate program) else pure False
      unless accepted $ do
        bounded program (threadWaitRead (Fd fd))
        mask_ $ N.close fd >> writeIORef program.candidate Nothing)
    stopGroup program
    -- The removal needs the permit that a cancelled request still holds.
    settleRequests program
    let remoteCleanup = do
          panes <- readIORef program.created >>= maybe (unreportedPanes program) (const (pure . snd <$> identities program))
          own <- if null panes then pure "" else ownPane program
          mapM_ (removePane program own 3) panes
          readIORef program.buffers >>= mapM_ (deleteBuffer program)
    gone <- daemonExited program
    unless gone $ catchNoPropagate remoteCleanup $ \failure -> do
      ended <- daemonExited program
      unless ended (rethrowIO (failure :: ExceptionWithContext SomeException))
    atomically (readTVar program.observers) >>= mapM_ (closePending program)
    report <- atomically (R.inspect program.runtime)
    atomically $ forM_ report.unresolved $ \(operation, _) -> void (R.detachOperation program.runtime operation)
    mask_ $ do
      readIORef program.watch >>= mapM_ N.close
      writeIORef program.watch Nothing
    readIORef program.files >>= mapM_ (\(path, _, _) -> removePrivateFile program path)
    readIORef program.directory >>= mapM_ (removePrivateDirectory program)
    writeIORef program.retired True
  report <- restore (R.shutdown program.runtime)
  unless (nativeComplete report) (throwIO ProgramCleanupIncomplete)
  readIORef program.group >>= mapM_ N.close
  writeIORef program.group Nothing
  readIORef program.daemon >>= mapM_ N.close
  writeIORef program.daemon Nothing

nativeComplete :: R.Report -> Bool
nativeComplete report = null report.pending && null report.closeFailures
  && null report.unresolved && null report.readWorkers

-- The answer says whether a capture can lack rows.
mutation :: Program -> C.ProgramCommand -> IO Bool
mutation program command = do
  handle <- requireBackend program
  tracked program $ M.performRequest program.duration program.runtime handle
    (\remaining -> remaining >>= \left -> R.programMutationWith P.defaultHooks left program.runtime handle program.clientExecutable command) $ \case
      C.Applied -> pure False
      C.AppliedPartly -> pure True
      C.Rejected diagnostic -> throwIO (MutationRejected diagnostic)
      C.AppliedWithErrors diagnostic -> throwIO (MutationAppliedWithErrors diagnostic)

-- A failed or cancelled request gives up its scheduler permit once its tmux
-- client has ended. Cleanup waits for a client that did not end in time.
tracked :: Program -> IO a -> IO a
tracked program action = catchNoPropagate action $ \failure@(ExceptionWithContext context (_ :: SomeException)) -> do
  modifyIORef' program.mutations (Context.getExceptionAnnotations @M.MutationRecovery context <>)
  void (try @ProgramError (finishing (settleRequests program)))
  rethrowIO failure

settleRequests :: Program -> IO ()
settleRequests program = do
  readIORef program.mutations >>= mapM_ (\recovery -> do
    void (bounded program (M.awaitRecovery recovery))
    void (atomically (M.detachRecovery recovery)))
  writeIORef program.mutations []
  readIORef program.creations >>= mapM_ (\recovery -> do
    void (bounded program (Create.awaitRecovery recovery))
    void (atomically (Create.detachRecovery recovery))
    atomically (Create.observedReceipt recovery) >>= mapM_ (writeIORef program.created . Just))

daemonExited :: Program -> IO Bool
daemonExited program = readIORef program.daemon >>= maybe (pure False) N.pidReady

-- tmux refuses a removal whose guard it stopped reading, so a refused one is
-- tried again. A pane verified externally replaced or emptied is left alone
-- so cleanup finishes without retaining an unretriable recovery.
removePane :: Program -> ByteString -> Int -> Id.PaneId -> IO ()
removePane program own attempts pane = do
  previous <- currentGeneration program
  catchNoPropagate
    (void (mutation program (C.ProgramGuarded (C.ProgramIdentity pane 0) previous.clientName False (C.ProgramKillPane pane own))))
    (\failure@(ExceptionWithContext _ (problem :: SomeException)) -> do
      remaining <- panePresent program pane
      when remaining $ do
        replaced <- case (fromException @TmuxException problem, fromException @R.ReadError problem) of
          (Just (MutationAppliedWithErrors diagnostic), _) -> paneReplaced program pane own previous.clientName diagnostic
          (_, Just (R.InvalidCommandReply C.UnexpectedReply)) -> paneReplaced program pane own previous.clientName ""
          (Just (OperationFailed inner), _) | Just (R.InvalidCommandReply C.UnexpectedReply) <- fromException inner ->
            paneReplaced program pane own previous.clientName ""
          _ -> pure False
        unless replaced $
          if attempts > 1 then threadDelay 20000 >> removePane program own (attempts - 1) pane
            else rethrowIO failure)

-- True only when this pane is verified externally replaced or emptied: either
-- our armed pane-created waiter fired (same-command or -k -E respawn), or an
-- intact list-panes row confirms pane_start_command no longer matches own.
paneReplaced :: Program -> Id.PaneId -> ByteString -> ByteString -> ByteString -> IO Bool
paneReplaced program pane own client diagnostic
  | ("waiter " <> client <> " not found") `Bytes.isInfixOf` diagnostic || Bytes.null diagnostic = do
      registered <- inspectNative program ["wait-for", "-E", "-l", "pane-created"]
      if client `notElem` Ascii.lines registered.output then pure True else ownMismatch
  | otherwise = ownMismatch
  where
    ownMismatch = do
      mark <- hexToken <$> Entropy.freshToken32
      let start = mark <> ":"
          target = Utf8.encodeUtf8 (Id.renderPaneId pane)
          rowAnswer line = case Ascii.split ':' <$> (Bytes.stripPrefix start line >>= Bytes.stripSuffix (":" <> mark)) of
            Just [found, answer] | found == target && answer `elem` ["0", "1"] -> Just (answer == "1")
            _ -> Nothing
      listed <- inspectNativeAny program ["list-panes", "-a", "-F", start <> "#{pane_id}:" <> own <> ":#{l:" <> mark <> "}"]
      pure (listed.exit == Just (N.Exited 0) && any (== Just False) (map rowAnswer (Ascii.lines listed.output)))

panePresent :: Program -> Id.PaneId -> IO Bool
panePresent program pane = do
  completed <- inspectNativeAny program ["has-session", "-t", Utf8.encodeUtf8 (Id.renderPaneId pane)]
  case completed.exit of
    Just (N.Exited 0) | Bytes.null completed.errors -> pure True
    Just (N.Exited 1) | Bytes.null completed.output
      && completed.errors == "can't find pane: " <> Utf8.encodeUtf8 (Id.renderPaneId pane) <> "\n" -> pure False
    _ -> throwIO (ProgramObservationLost "owned pane presence is uncertain")

-- True in tmux for this program's pane only: its bootstrap was started with the
-- path of the private gate. Any other pane that names it, such as a hook's,
-- quotes the command: tmux then shows a backslash before the script's own quotes.
ownPane :: Program -> IO ByteString
ownPane program = do
  root <- requireDirectory program
  pure ("#{m:* --noprofile --norc -p -c \"" <> Bytes.takeWhile (/= 34) bootstrap <> "*"
    <> Ascii.pack (root </> "gate") <> "*,#{pane_start_command}}")

-- A creation that was cut off can have made a pane without reporting it. A
-- user's hook can add lines to the listing, so only a row between two fresh
-- marks counts. tmux prints the last mark only if the row had enough time.
unreportedPanes :: Program -> IO [Id.PaneId]
unreportedPanes program = readIORef program.creations >>= \case
  [] -> pure []
  _ -> do
    own <- ownPane program
    mark <- hexToken <$> Entropy.freshToken32
    let start = mark <> ":"
        paneRow line = case Ascii.split ':' <$> (Bytes.stripPrefix start line >>= Bytes.stripSuffix (":" <> mark)) of
          Just [pane, answer] | answer `elem` ["0", "1"] ->
            either (const Nothing) (\found -> Just (found, answer == "1")) (Id.parsePaneId (Utf8.decodeUtf8Lenient pane))
          _ -> Nothing
        -- A row that tmux stopped early. A number sign is a hook's copy of the format.
        cut line = Bytes.take (Bytes.length start) line `Bytes.isPrefixOf` start
          && Bytes.notElem 35 line && paneRow line == Nothing
        look attempts = do
          listed <- inspectNativeAny program ["list-panes", "-a", "-F", start <> "#{pane_id}:" <> own <> ":#{l:" <> mark <> "}"]
          let found = Ascii.lines listed.output
              rows = [row | Just row <- map paneRow found]
              stopped = filter cut found
          if not (null stopped) && attempts > (1 :: Int) then threadDelay 20000 >> look (attempts - 1)
            -- An empty line that stays is a hook's.
            else if any (not . Bytes.null) stopped || null rows && listed.exit /= Just (N.Exited 0)
              then throwIO (ProgramObservationLost "invalid pane listing")
              else pure [pane | (pane, True) <- rows]
    look 5

allowMissing :: ByteString -> IO () -> IO ()
allowMissing expected action = catchNoPropagate action $ \failure@(ExceptionWithContext _ (problem :: SomeException)) ->
  case fromException problem of
    Just (MutationRejected diagnostic) | diagnostic == expected -> pure ()
    _ -> rethrowIO failure

deleteBuffer :: Program -> ByteString -> IO ()
deleteBuffer program name = do
  allowMissing ("unknown buffer: " <> name <> "\n") (void (mutation program (C.ProgramDeleteBuffer name)))
  modifyIORef' program.buffers (filter (/= name))

inspectNative :: Program -> [ByteString] -> IO P.Completion
inspectNative program args = do
  completed <- inspectNativeAny program args
  unless (completed.exit == Just (N.Exited 0) && Bytes.null completed.errors)
    (throwIO (ProgramObservationLost "event registration inspection failed"))
  pure completed

inspectNativeAny :: Program -> [ByteString] -> IO P.Completion
inspectNativeAny program args = do
  handle <- requireBackend program
  inspectProcess program (nativeSpec program handle args)

inspectProcess :: Program -> N.Spec -> IO P.Completion
inspectProcess program spec = do
  handle <- requireBackend program
  let pool = R.serverPool handle
  bracket (atomically (B.acquireBytes pool.budget B.Inspection P.retainedBytes))
    (atomically . B.releaseBytes) $ \_ -> mask $ \restore -> do
      ticket <- P.submit B.Inspection P.defaultHooks pool spec ""
      completed <- restore (bounded program (P.await ticket)) `onException` P.abort ticket
      pure completed

nativeSpec :: Program -> R.ServerHandle -> [ByteString] -> N.Spec
nativeSpec program handle args = N.spec program.clientExecutable
  ([program.clientExecutable, "-u", "-N", "-S", Pin.pinPath (R.serverPin handle)] <> args)

-- The first settled answer stays, so every later wait or termination repeats
-- this loss without asking tmux again.
lose :: Program -> Text -> IO a
lose program reason = do
  atomically (settleLoss program reason)
  throwIO (ProgramObservationLost reason)

paneRead :: Program -> IO a -> IO a
paneRead program action = catchNoPropagate action $ \failure@(ExceptionWithContext _ (problem :: SomeException)) ->
  case fromException problem of
    Just R.InvalidEntityReceipt -> lose program "owned pane was removed"
    Just (R.ReadExit _) -> throwIO (ProgramObservationLost "pane state read failed")
    _ -> rethrowIO failure

-- A bootstrap that opens its gate after the pipe is gone creates a regular
-- file there, then writes its status. It does each once, so this ends.
removePrivateDirectory :: Program -> FilePath -> IO ()
removePrivateDirectory program root = do
  late <- ((root </> "gate") :) . maybe [] pure <$> readIORef program.errorFile
  forM_ late $ \path -> Directory.removeFile path `catch` \problem ->
    unless (isDoesNotExistError problem) (throwIO problem)
  Directory.removeDirectory root `catch` \problem -> do
    written <- or <$> mapM Directory.doesPathExist late
    if written then removePrivateDirectory program root else throwIO (problem :: IOException)

checkOpen :: Program -> Cap.Capability -> IO ()
checkOpen program capability = do
  either throwIO pure (Cap.requireCapability program.available capability)
  atomically (readTVar program.closed) >>= flip when (throwIO ProgramClosed)

identities :: Program -> IO (Id.SessionId, Id.PaneId)
identities program = readIORef program.created >>= \case
  Just created -> let G.SessionRef _ session = created.session; G.PaneRef _ pane = created.pane in pure (session, pane)
  Nothing -> throwIO (ProgramObservationLost "creation has no owned identities")

requireBackend :: Program -> IO R.ServerHandle
requireBackend program = readIORef program.backend >>= maybe (throwIO ProgramCleanupIncomplete) pure

requireDirectory :: Program -> IO FilePath
requireDirectory program = readIORef program.directory >>= maybe (throwIO ProgramCleanupIncomplete) pure

-- Run an action to its end in a thread that no caller can reach. A mask alone
-- does not keep a second exception out of a step that waits. An exception for
-- the caller arrives after the action.
finishing :: IO a -> IO a
finishing action = mask_ $ do
  done <- newEmptyMVar
  void (forkIOWithUnmask (\unmask -> tryWithContext @SomeException (unmask action) >>= putMVar done))
  uninterruptibleMask_ (takeMVar done) >>= either rethrowIO pure

bounded :: Program -> IO a -> IO a
bounded program action = timeout program.duration action >>= maybe (throwIO ProgramCleanupIncomplete) pure

readBoundedFile :: FilePath -> Int -> IO ByteString
readBoundedFile file limit = withBinaryFile file ReadMode (\handle -> Bytes.hGet handle limit)

newPrivateFile :: Program -> String -> IO FilePath
newPrivateFile program prefix = mask_ $ do
  root <- requireDirectory program
  (path, file) <- openBinaryTempFile root prefix
  rememberFile program path `finally` hClose file
  pure path

rememberFile :: Program -> FilePath -> IO ()
rememberFile program path = do
  status <- File.getSymbolicLinkStatus (Ascii.pack path)
  modifyIORef' program.files ((path, toInteger (File.deviceID status), toInteger (File.fileID status)) :)

removePrivateFile :: Program -> FilePath -> IO ()
removePrivateFile program path = do
  owned <- readIORef program.files
  case [(device, inode) | (name, device, inode) <- owned, name == path] of
    [(device, inode)] -> do
      result <- try @IOException (File.getSymbolicLinkStatus (Ascii.pack path))
      case result of
        Left problem | isDoesNotExistError problem -> pure ()
        Left problem -> throwIO problem
        Right status -> do
          unless (toInteger (File.deviceID status) == device && toInteger (File.fileID status) == inode)
            (throwIO (ProgramObservationLost "owned file identity changed"))
          Directory.removeFile path
      modifyIORef' program.files (filter (\(name, _, _) -> name /= path))
    [] -> pure ()
    _ -> throwIO ProgramCleanupIncomplete

closeGate :: Program -> IO ()
closeGate program = mask_ $ do
  -- A blank claim wakes a blocked bootstrap without granting execution. Its
  -- private descriptor is separate from the application's terminal input.
  readIORef program.writer >>= mapM_ (\fd -> void (Posix.fdWrite fd "\n"))
  readIORef program.fifo >>= mapM_ (removePrivateFile program)
  readIORef program.writer >>= mapM_ Posix.closeFd
  writeIORef program.writer Nothing
  writeIORef program.fifo Nothing

timerMicros :: NominalDiffTime -> Int
timerMicros = fromInteger . ceiling . (* 1000000) . toRational

osBytes :: PosixString -> ByteString
osBytes = Bytes.pack . map (fromIntegral . fromEnum . Os.toChar) . Os.unpack

hexToken :: ByteString -> ByteString
hexToken = Bytes.concatMap $ \byte -> let alphabet = "0123456789abcdef" in
  Bytes.pack [Bytes.index alphabet (fromIntegral (shiftR byte 4)), Bytes.index alphabet (fromIntegral (byte .&. 15))]

number :: ByteString -> Maybe Integer
number bytes
  | Bytes.null bytes || not (Bytes.all (\byte -> byte >= 48 && byte <= 57) bytes) = Nothing
  | otherwise = case Ascii.readInteger bytes of Just (value, "") -> Just value; _ -> Nothing

stripLF :: ByteString -> ByteString
stripLF bytes = maybe bytes id (Bytes.stripSuffix "\n" bytes)

annotate :: ProgramRecovery -> ExceptionWithContext SomeException -> ExceptionWithContext SomeException
annotate recovery (ExceptionWithContext context problem) =
  ExceptionWithContext (Context.addExceptionAnnotation recovery context) problem

retaining :: ProgramRecovery -> IO a -> IO a
retaining (ProgramRecovery program _) action = catchNoPropagate action $ \failure@(ExceptionWithContext _ cause) ->
  rethrowIO (annotate (ProgramRecovery program (Just cause)) failure)
