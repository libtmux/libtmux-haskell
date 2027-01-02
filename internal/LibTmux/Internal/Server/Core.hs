-- | Core server handle lifecycle, observation, control, program, and raw
-- command execution shared by the public "LibTmux.Server" facade.
module LibTmux.Internal.Server.Core
  ( Server (..), Runtime (..)
  , ServerConfig (..), serverConfig, serverConfigFromText, serverConfigFromEnv, withServer
  , OwnedServerConfig (..), defaultOwnedServerConfig, withOwnedServer
  , withRuntime, withServerIn
  , killServer, checkServerOpen, capture, captureFor, captureServerInfo, captureSessions
  , serverGeneration, serverCapabilities
  , withControl, withControlFor, withProgram, runProgram
  , MutationOptions (..), defaultMutationOptions
  , RawCommandOptions (..), defaultRawCommandOptions, runCommand, runCommandWith
  , create, mutate, mutateTargets, checkTarget
  , mutationDuration, limitedDuration, limitedDurationUpTo, tryTmux, resolveExecutable, posixBytes
  ) where

import Control.Concurrent.STM (atomically, readTVar)
import Control.DeepSeq (force)
import Control.Exception
  ( ExceptionWithContext (..), SomeAsyncException
  , catchNoPropagate, evaluate, fromException, mask, onException, rethrowIO, throwIO, toException, tryWithContext
  )
import Control.Exception.Context qualified as Context
import Control.Monad (forM_, unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as Bytes
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List.NonEmpty (NonEmpty)
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Time.Clock (NominalDiffTime)
import Data.Type.Coercion (coerceWith, sym)
import LibTmux.Capabilities qualified as Capabilities
import LibTmux.Creation qualified as Creation
import LibTmux.Environment qualified as Env
import LibTmux.Internal.Budget qualified as B
import LibTmux.Internal.Capture qualified as C
import LibTmux.Internal.Command (ArgumentError (..))
import LibTmux.Internal.Command qualified as Command
import LibTmux.Internal.Control (Control, ControlOptions (..))
import LibTmux.Internal.Control qualified as Control
import LibTmux.Internal.Creation qualified as Create
import LibTmux.Internal.Graph qualified as G
import LibTmux.Internal.Mutation qualified as M
import LibTmux.Internal.OwnedServer qualified as Owned
import LibTmux.Internal.Process qualified as P
import LibTmux.Internal.Process.Native qualified as N
import LibTmux.Internal.Program qualified as Program
import LibTmux.Internal.Runtime qualified as R
import LibTmux.Internal.Scope
  ( ConfigurationProblem (..), ObservationProblem (..), TimeoutKind (..), TmuxException (..), operational )
import LibTmux.Internal.Scope qualified as Scope
import LibTmux.Internal.SocketPin qualified as Pin
import LibTmux.Internal.VersionProbe qualified as VersionProbe
import LibTmux.Id qualified as Id
import LibTmux.Program (Program, ProgramOptions, ProgramResult)
import LibTmux.Snapshot (Generation, SessionRef, Snapshot)
import LibTmux.Version qualified as Version
import Data.Text.Encoding qualified as Utf8
import System.Directory.OsPath qualified as Directory
import System.OsPath.Posix (PosixPath)
import System.OsPath.Posix qualified as Path
import System.OsString qualified as Platform
import System.OsString.Posix qualified as Os

-- | One pinned endpoint and connection generation.
-- Retaining this value after 'withServer' or 'withServerIn' keeps no admission open.
data Server = Server !R.Runtime !R.ServerHandle !ByteString !Int !Capabilities.Capabilities !(IO ())

-- | Shared resource limits and cleanup ownership for Server handles. Create
-- one with 'withRuntime', then adopt endpoints through 'withServerIn'.
-- Detached t'LibTmux.Snapshot.Snapshot' values retain no Runtime.
newtype Runtime = Runtime R.Runtime

-- | Own a Runtime for the callback and perform bounded cleanup afterward.
-- Closing it retires every adopted handle; application-owned threads remain
-- the application's responsibility. Late adoption fails with 'RuntimeClosed'.
-- The daemon remains running.
--
-- Callback failures and cancellation keep their original exception class.
-- Use 'tryTmux' to keep the exception context and "LibTmux.Recovery" to
-- inspect its cleanup owners.
withRuntime :: (Runtime -> IO a) -> IO a
withRuntime action = do
  runtime <- R.newRuntime P.normalFork
  Scope.runScope runtime (action (Runtime runtime))

-- | Adopt one endpoint within an existing Runtime and close only that handle
-- after the callback. Other handles remain admitted under the shared limits;
-- each adoption has its own 'serverGeneration'. Use 'withServer' for one handle.
-- Before the callback, opening refuses a daemon release older than 3.3a or an
-- unrecognized version reply.
--
-- Failed adoption can retain a cleanup owner before a t'Server' exists.
-- Inspection, retry and waiting through that owner stay scoped to the failed
-- adoption. Cleanup preserves application exceptions, incoming masking state
-- and cancellation; known acquisition failures use t'TmuxException'.
withServerIn :: Runtime -> ServerConfig -> (Server -> IO a) -> IO a
withServerIn (Runtime runtime) config action = mask $ \restore -> do
  current <- atomically (R.usage runtime)
  when (not current.accepting) (throwIO RuntimeClosed)
  (executable, duration) <- restore (checkedConfiguration config)
  owner <- operational $
    catchNoPropagate (R.newServerOwner runtime) $
      \original@(ExceptionWithContext context (problem :: B.LimitError)) -> case problem of
        B.AdmissionClosed -> rethrowIO (ExceptionWithContext context RuntimeClosed)
        _ -> rethrowIO original
  Scope.runServerScope runtime owner $ restore $ do
    handle <- operational (R.adoptServerOwnerWith (\_ _ -> pure ()) runtime owner
      (posixBytes config.socketPath) (posixBytes config.pinDirectory))
    version <- operational (qualifyVersion runtime handle executable duration)
    withAdoptedRetirement runtime handle executable duration $ \retire ->
      action (Server runtime handle executable duration (Capabilities.capabilitiesFor version) retire)

-- | Pure configuration, checked when 'withServer' or 'withServerIn' opens the handle.
-- Paths retain POSIX bytes; no text decoding or shell interpretation occurs.
-- Opening the handle runs 'executable' from @\/@ with only @LANG@ set. Select the
-- tmux binary itself: a version-manager shim that needs @HOME@ or @PATH@ fails
-- the version check.
data ServerConfig = ServerConfig
  { socketPath :: !PosixPath -- ^ Existing tmux socket, with an absolute trusted path.
  , executable :: !PosixPath -- ^ Executable path or a program resolved once through PATH.
  , pinDirectory :: !PosixPath -- ^ Writable trusted directory on the socket's filesystem.
  , captureTimeout :: !NominalDiffTime -- ^ Capture and initial version-check deadline in seconds, positive and at most ten. On tmux 3.5 to 3.7c, stopping a client while a user hook's @run-shell@ prints or exits non-zero ends the server; this applies to any timed-out, cancelled or killed client, not only one hook.
  }
  deriving stock (Eq, Show)

-- | Configure an existing socket, resolving @tmux@ through PATH when opened.
-- The private pin uses the socket's parent directory. The capture timeout is
-- two seconds; callers can change it before opening a Server scope.
serverConfig :: PosixPath -> ServerConfig
serverConfig socket = ServerConfig socket (Os.fromBytestring "tmux") (Path.takeDirectory socket) 2

-- | Build a 'ServerConfig' from a UTF-8 socket path.
serverConfigFromText :: Text -> ServerConfig
serverConfigFromText = serverConfig . Creation.posixPathFromText

-- | Build a 'ServerConfig' from a raw @TMUX@ environment variable value.
serverConfigFromEnv :: ByteString -> Either Env.TmuxEnvError ServerConfig
serverConfigFromEnv raw = serverConfig . (.tmuxSocketPath) <$> Env.parseTmuxEnv raw

-- | Pin the endpoint, check the daemon release against the 3.3a admission
-- minimum, run the callback, then perform bounded owned cleanup. Version
-- observation runs no command hook. A release older than 3.3a or an
-- unrecognized reply fails before entering the callback.
-- 'IncompatibleTmuxClientProtocol' means the client could not query this
-- daemon's release; no version is inferred from that protocol refusal.
-- Cleanup never replaces a callback exception. Incomplete cleanup raises
-- 'CleanupFailed' after success, or annotates the original callback failure
-- with a reachable cleanup owner. The daemon stays running.
withServer :: ServerConfig -> (Server -> IO a) -> IO a
withServer config action = do
  (executable, duration) <- checkedConfiguration config
  runtime <- R.newRuntime P.normalFork
  Scope.runScope runtime $ do
    handle <- operational (R.adopt runtime (posixBytes config.socketPath) (posixBytes config.pinDirectory))
    version <- operational (qualifyVersion runtime handle executable duration)
    withAdoptedRetirement runtime handle executable duration $ \retire ->
      action (Server runtime handle executable duration (Capabilities.capabilitiesFor version) retire)

-- | Start an empty daemon in a fresh private directory. The executable is
-- resolved once; the scope chooses and owns its endpoint.
-- It runs from @\/@ with only @LANG@ set, so select the tmux binary itself
-- rather than a version-manager shim.
data OwnedServerConfig = OwnedServerConfig
  { tmuxExecutable :: !PosixPath -- ^ Absolute executable or program to resolve on PATH.
  , operationTimeout :: !NominalDiffTime -- ^ Default operation deadline in seconds, positive and at most ten.
  } deriving stock (Eq, Show)

-- | Resolve @tmux@ on @PATH@ and use a two-second default operation deadline.
defaultOwnedServerConfig :: OwnedServerConfig
defaultOwnedServerConfig = OwnedServerConfig (Os.fromBytestring "tmux") 2

-- | Run with a private foreground daemon. The daemon begins with no sessions.
-- The host must support peer pidfds and expose process data through @/proc@.
-- Cleanup includes every descendant of its native clients and terminal
-- applications. Helper loss or replaced endpoint names retain a cleanup owner
-- through "LibTmux.Recovery".
withOwnedServer :: OwnedServerConfig -> (Server -> IO a) -> IO a
withOwnedServer config action = do
  duration <- limitedDuration OwnedOperationTimeout config.operationTimeout
  executable <- operational (resolveExecutable config.tmuxExecutable)
  lifecycle $ \tracked ->
    Owned.withOwnedServerWith Owned.defaultProbe {Owned.versionMicros=duration} executable $ \owned ->
      tracked (action (Server owned.runtime owned.handle executable duration
        (Capabilities.capabilitiesFor owned.version) (do
          _ <- Owned.killOwnerIf (Owned.admissionOpen owned.handle) owned.owner
          Owned.settle owned.owner)))

data Callback = NotEntered | Returned | Raised

lifecycle :: ((IO a -> IO a) -> IO a) -> IO a
lifecycle scope = do
  state <- newIORef NotEntered
  let tracked body = (body >>= \value -> value <$ writeIORef state Returned)
        `onException` writeIORef state Raised
  catchNoPropagate (scope tracked) $ \original -> do
    retained@(ExceptionWithContext context cause) <- Owned.promoteRecoveries original
    readIORef state >>= \case
      Raised -> rethrowIO retained
      Returned
        | isJust (fromException @SomeAsyncException cause) -> rethrowIO retained
        | recovery : _ <- Context.getExceptionAnnotations context ->
            rethrowIO (ExceptionWithContext context (toException
              (CleanupFailed (Scope.cleanupObservation recovery) (Just cause))))
      _ -> operational (rethrowIO retained)

qualifyVersion :: R.Runtime -> R.ServerHandle -> ByteString -> Int -> IO Version.TmuxVersion
qualifyVersion runtime handle executable duration = do
  (_, _, version) <- catchNoPropagate
    (C.captureVersionWith P.defaultHooks runtime handle executable duration) $
    \original@(ExceptionWithContext annotations (problem :: R.ReadError)) ->
      if problem == R.InvalidVersionProbe VersionProbe.IncompatibleClientProtocol
        then rethrowIO (ExceptionWithContext annotations IncompatibleTmuxClientProtocol)
        else rethrowIO original
  either (throwIO . UnsupportedTmuxVersion) pure (Version.requireSupported version)

checkedConfiguration :: ServerConfig -> IO (ByteString, Int)
checkedConfiguration config = do
  duration <- limitedDuration CaptureTimeout config.captureTimeout
  executable <- operational (resolveExecutable config.executable)
  pure (executable, duration)

withAdoptedRetirement :: R.Runtime -> R.ServerHandle -> ByteString -> Int -> (IO () -> IO a) -> IO a
withAdoptedRetirement runtime handle executable duration action =
  lifecycle $ \tracked ->
    Owned.withKillCapability Owned.defaultProbe {Owned.versionMicros=duration} executable runtime handle $ \admitted ->
      tracked (action (either throwIO retire admitted))
  where
    retire capability = do
      _ <- Owned.killAdoptedIf (Owned.admissionOpen handle) capability
      report <- R.shutdownServerHandle runtime handle
      unless (null report.pending && null report.readWorkers && null report.closeFailures)
        (throwIO (Owned.CleanupPending (show report)))
      remaining <- atomically $ do
        forM_ report.unresolved (R.detachOperation runtime . fst)
        (.unresolved) <$> R.inspectServerHandle runtime handle
      unless (null remaining) (throwIO (Owned.OperationsUnresolved (length remaining)))

-- | Await the exit of this admitted daemon generation. A borrowed scope
-- must have bound a pidfd to the listener during adoption. A stale listener
-- is refused before signalling. The private scope also retires its descendants
-- and endpoint directory. Later operations through this handle fail with
-- 'ServerClosed'. Incomplete cleanup retains an owner in the exception context.
killServer :: Server -> IO ()
killServer (Server _ handle _ _ _ retire) = operational $ do
  closed <- atomically (readTVar (R.serverPool handle).closing)
  when closed (throwIO ServerClosed)
  catchNoPropagate retire (\problem -> Owned.promoteRecoveries problem >>= rethrowIO)

-- | Reject operations on a closed handle without contacting tmux.
checkServerOpen :: Server -> IO ()
checkServerOpen (Server _ handle _ _ _ _) = operational $ do
  closed <- atomically (readTVar (R.serverPool handle).closing)
  when closed (throwIO ServerClosed)

-- | Acquire only daemon metadata without iterating entities or clients.
captureServerInfo :: Server -> IO G.ServerInfo
captureServerInfo (Server runtime handle executable duration _ _) = operational $ do
  closed <- atomically (readTVar (R.serverPool handle).closing)
  when closed (throwIO ServerClosed)
  (_, _, info) <- C.captureServerInfoWith P.defaultHooks runtime handle executable duration
  evaluate (force info)

-- | Acquire daemon metadata and sessions without iterating windows, links,
-- panes, or attached clients.
captureSessions :: Server -> IO (G.ServerInfo, [G.Session])
captureSessions (Server runtime handle executable duration _ _) = operational $ do
  closed <- atomically (readTVar (R.serverPool handle).closing)
  when closed (throwIO ServerClosed)
  (_, _, pair) <- C.captureSessionsWith P.defaultHooks runtime handle executable duration
  evaluate (force pair)

-- | Acquire the complete baseline graph, metadata and attached clients.
-- Returned values own their data and remain usable after 'withServer' exits.
-- Capacity and acquisition failure are errors; they never become empty lists.
capture :: Server -> IO Snapshot
capture server@(Server _ _ _ duration _ _) = operational (captureFor server duration)

captureFor :: Server -> Int -> IO Snapshot
captureFor (Server runtime handle executable _ _ _) duration = do
  closed <- atomically (readTVar (R.serverPool handle).closing)
  when closed (throwIO ServerClosed)
  (started, finished, decoded) <- C.captureSnapshot runtime handle executable duration
  stamped <- either (throwIO . InvalidObservation . InvalidSnapshot) pure
    (G.stampSnapshot started finished decoded)
  evaluate (force stamped)

-- | The handle's opaque generation, available without contacting tmux.
serverGeneration :: Server -> Generation
serverGeneration (Server _ handle _ _ _ _) = Pin.pinGeneration (R.serverPin handle)

-- | Capabilities evaluated against the daemon release observed during endpoint
-- adoption. This pure lookup performs no operation and never substitutes
-- the client executable's release. A dead pinned endpoint cannot enable a
-- replacement daemon; subsequent operations fail through that same pin.
serverCapabilities :: Server -> Capabilities.Capabilities
serverCapabilities (Server _ _ _ _ available _) = available

-- | Observe a session from this Server through an attached control client.
-- Start the callback after tmux acknowledges the selected session. Read
-- bounded notifications through "LibTmux.Control" and make changes through
-- the Server operations. Closing the callback retires its own client.
withControl :: Server -> SessionRef -> ControlOptions -> (Control -> IO a) -> IO a
withControl server@(Server _ _ _ duration _ _) = withControlFor server duration

withControlFor :: Server -> Int -> SessionRef -> ControlOptions -> (Control -> IO a) -> IO a
withControlFor server@(Server _ handle executable _ available _) duration (G.SessionRef generation ident) options action = do
  checkTarget server generation
  either throwIO pure (Capabilities.requireCapability available Capabilities.ControlNotifications)
  let session = Utf8.encodeUtf8 (Id.renderSessionId ident)
      flags = if options.includePaneOutput then "ignore-size" else "ignore-size,no-output"
      args = [executable, "-u", "-N", "-S", Pin.pinPath (R.serverPin handle),
        "-C", "attach-session", "-E", "-f", flags, "-t", session]
      spec = N.spec executable args
  Control.withControlClient (R.serverPool handle) spec duration session options action

-- | Run a literal executable/argv application in a new owned session on this
-- daemon, then terminate its group and remove its resources. The callback may
-- send input and observe bounded rendered output. Cancellation of this owning
-- scope initiates bounded cleanup; cancellation of 'LibTmux.Program.waitProgram'
-- alone does not. Async exceptions retain their original class. One that arrives
-- during cleanup is raised after it.
--
-- tmux 3.8 and Linux 6.9 pidfd process-group signaling are required and checked
-- before application effects. A separately owned pin and bounded native Runtime
-- keep t'LibTmux.Program.ProgramRecovery' usable after this Server closes. The
-- borrowed daemon and its other sessions remain running. See "LibTmux.Program"
-- for the initial contract and explicit limits.
withProgram :: Server -> ProgramOptions -> (Program -> IO a) -> IO a
withProgram (Server _ handle executable _ available _) =
  Program.withOwnedProgram handle executable available

-- | Wait for a terminal application, capture its bounded final rendered output,
-- and clean up before returning a detached result. Cancellation initiates bounded
-- cleanup. Set 'LibTmux.Program.executionTimeout' for an owning setup/observation
-- deadline; cleanup has a separate budget. Without it there is no total limit.
runProgram :: Server -> ProgramOptions -> IO ProgramResult
runProgram (Server _ handle executable _ available _) =
  Program.runOwnedProgram handle executable available

-- | Per-command deadline, checked before admission. Start from
-- 'defaultMutationOptions' and update 'timeout' in seconds.
data MutationOptions = MutationOptions
  { timeout :: !NominalDiffTime -- ^ Positive seconds, at most ten; the default is one.
  }
  deriving stock (Eq, Show)

-- | One second for command submission and its complete response.
defaultMutationOptions :: MutationOptions
defaultMutationOptions = MutationOptions 1

-- | Deadline and reply byte limit for 'runCommandWith'. The transport also
-- bounds the complete framed response (including guards and hook output) to
-- 1 MiB.
data RawCommandOptions = RawCommandOptions
  { rawTimeout :: !NominalDiffTime -- ^ Positive seconds, at most ten; the default is one.
  , rawByteLimit :: !Int -- ^ Positive byte limit, at most 1 MiB; the default is 64 KiB.
  }
  deriving stock (Eq, Show)

-- | One second deadline and 64 KiB reply limit.
defaultRawCommandOptions :: RawCommandOptions
defaultRawCommandOptions = RawCommandOptions 1 65536

-- | Execute one raw tmux command argv vector through this handle using
-- 'defaultRawCommandOptions'. Checks handle liveness and bounds the reply;
-- entity IDs embedded inside raw operands are not generation-checked.
runCommand :: Server -> NonEmpty ByteString -> IO ByteString
runCommand = runCommandWith defaultRawCommandOptions

-- | 'runCommand' with explicit deadline and reply byte limit.
-- Oversized replies raise 'RawCommandTooLarge', rejections raise
-- 'MutationRejected', and failed after-hooks raise 'MutationAppliedWithErrors'.
runCommandWith :: RawCommandOptions -> Server -> NonEmpty ByteString -> IO ByteString
runCommandWith options server@(Server runtime handle executable _ _ _) argv = operational $ do
  checkTarget server (serverGeneration server)
  duration <- limitedDuration RawCommandTimeout options.rawTimeout
  when (options.rawByteLimit < 1 || options.rawByteLimit > 1048576)
    (throwIO (InvalidMutationArgument (InvalidOperand "command.byteLimit" "expected 1 through 1048576 bytes")))
  reply <- catchNoPropagate
    (C.captureRawCommandWith runtime handle executable duration argv options.rawByteLimit) $
      \original@(ExceptionWithContext context problem) -> case problem of
        R.InvalidCommandOperands invalid ->
          rethrowIO (ExceptionWithContext context (InvalidMutationArgument invalid))
        R.InvalidCommandReply Command.ReplyTooLarge ->
          rethrowIO (ExceptionWithContext context (RawCommandTooLarge options.rawByteLimit))
        _ -> rethrowIO original
  case reply of
    Command.ControlData bytes -> pure bytes
    Command.ControlDataExceedsLimit -> throwIO (RawCommandTooLarge options.rawByteLimit)
    Command.ControlDataRejected diagnostic -> throwIO (MutationRejected diagnostic)
    Command.ControlDataHookFailed diagnostic -> throwIO (MutationAppliedWithErrors diagnostic)

create :: MutationOptions -> Server -> [Generation] -> Command.CreationCommand -> IO Creation.CreatedEntities
create options server@(Server runtime handle executable _ _ _) generations command = operational $ do
  duration <- mutationDuration options
  closed <- atomically (readTVar (R.serverPool handle).closing)
  when closed (throwIO ServerClosed)
  unless (all (== serverGeneration server) generations)
    (throwIO InvalidTarget)
  Create.performCommandCreation P.defaultHooks duration runtime handle executable command

mutate :: MutationOptions -> Server -> Generation -> Command.Mutation -> IO ()
mutate options server generation = mutateTargets options server [generation]

mutateTargets :: MutationOptions -> Server -> [Generation] -> Command.Mutation -> IO ()
mutateTargets options server@(Server runtime handle executable _ _ _) generations command = operational $ do
  duration <- mutationDuration options
  mapM_ (checkTarget server) generations
  M.performMutation P.defaultHooks duration runtime handle executable command

checkTarget :: Server -> Generation -> IO ()
checkTarget server@(Server _ handle _ _ _ _) generation = do
  closed <- atomically (readTVar (R.serverPool handle).closing)
  when closed (throwIO ServerClosed)
  unless (generation == serverGeneration server)
    (throwIO InvalidTarget)

mutationDuration :: MutationOptions -> IO Int
mutationDuration options = limitedDuration MutationTimeout options.timeout

limitedDuration :: TimeoutKind -> NominalDiffTime -> IO Int
limitedDuration operation = limitedDurationUpTo operation 10

limitedDurationUpTo :: TimeoutKind -> Rational -> NominalDiffTime -> IO Int
limitedDurationUpTo operation maxSeconds duration = do
  let seconds = toRational duration
  when (seconds <= 0 || seconds > maxSeconds)
    (throwIO (InvalidConfiguration (TimeoutOutOfRange operation)))
  pure (fromInteger (ceiling (seconds * 1000000)))

-- | Catch library operational failures — including t'LibTmux.Control.ControlError',
-- t'LibTmux.Program.ProgramError' and t'LibTmux.Capabilities.CapabilityError' —
-- with their exception context.
-- Retain this value when handling an error so cleanup and operation owners
-- stay reachable. Application exceptions and asynchronous cancellation
-- propagate untouched.
tryTmux :: IO a -> IO (Either (ExceptionWithContext TmuxException) a)
tryTmux = tryWithContext

resolveExecutable :: PosixPath -> IO ByteString
resolveExecutable executable = case Platform.coercionToPlatformTypes of
  Left _ -> throwIO (InvalidConfiguration PosixPathsRequired)
  Right (_, proof) -> do
    selected <- Directory.findExecutable (coerceWith (sym proof) executable)
    path <- maybe (throwIO (InvalidConfiguration ExecutableNotFound)) Directory.makeAbsolute selected
    pure (posixBytes (coerceWith proof path))

posixBytes :: PosixPath -> ByteString
posixBytes = Bytes.pack . map (fromIntegral . fromEnum . Os.toChar) . Os.unpack
