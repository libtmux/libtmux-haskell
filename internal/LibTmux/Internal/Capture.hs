-- | Acquisition of detached physical graphs and the finite Snapshot profile.
--
-- 'captureSnapshot' includes daemon metadata and attached clients; 'captureGraph'
-- acquires only physical entities and links. Read failures and cancellation
-- can leave logical uncertainty. t'CaptureRecovery' in the exception context
-- retains the exact read and its recovery owner, without retaining its result.
-- "LibTmux.Server" owns the public scope and cleanup policy.
module LibTmux.Internal.Capture
  ( CapturedGraph, CapturedSnapshot, CaptureError (..), captureGraph, captureGraphWith, captureSnapshot, captureSnapshotWith
  , captureServerInfoWith, captureSessionsWith
  , capturePidWith, captureVersionWith, capturePaneWith, waitForPaneText, TextObservation (..)
  , captureEnvironmentWith, captureSettingWith
  , captureListBuffersWith, captureRawCommandWith
  , CaptureRecovery, captureRecoveries, recoveryReceipt, inspectRecovery, resumeRecovery, detachRecovery
  ) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.STM (STM)
import Control.DeepSeq (NFData, force)
import Control.Exception (Exception, ExceptionWithContext (..), Handler (..), SomeException,
  catchNoPropagate, catches, evaluate, fromException, mask, onException, rethrowIO, someExceptionContext, throwIO, toException)
import Control.Exception.Annotation (ExceptionAnnotation)
import Control.Exception.Context qualified as Context
import Control.Monad (forM, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as Bytes
import Data.IORef
import Data.List.NonEmpty (NonEmpty)
import Data.Maybe (listToMaybe)
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Word (Word64)
import GHC.Clock (getMonotonicTimeNSec)
import LibTmux.Environment (EnvironmentVisibility (..))
import LibTmux.Id (PaneId, SessionId)
import LibTmux.Internal.Command (ControlDataReply (ControlData, ControlDataRejected))
import LibTmux.Internal.Command qualified as Command
import LibTmux.Internal.Graph qualified as G
import LibTmux.Internal.Graph qualified as Session (Session (..))
import LibTmux.Internal.Graph qualified as Window (Window (..))
import LibTmux.Internal.Field qualified as Field
import LibTmux.Internal.Process qualified as P
import LibTmux.Internal.Runtime qualified as R
import LibTmux.Internal.Scheduler qualified as S
import LibTmux.Internal.SocketPin (pinGeneration)
import LibTmux.Pane (PaneCaptureOptions)
import LibTmux.Version qualified as Version
import LibTmux.Internal.VersionProbe qualified as VersionProbe
import LibTmux.Internal.Topology qualified as T
import System.Timeout (timeout)

type CapturedGraph = (Word64, Word64, G.EntityGraph)
type CapturedSnapshot = (Word64, Word64, G.Snapshot)

data CaptureError
  = CaptureChanged | CaptureDeadline | InvalidCaptureDeadline !Int
  | CaptureByteLimit !Integer | InvalidCapturedField !Field.FieldError
  | CaptureReadUnavailable !S.Outcome
  deriving stock (Eq, Show)
instance Exception CaptureError

-- | A reachable owner for one failed or cancelled capture. The receipt holds
-- metadata only; the Runtime retains any remaining native and logical owners.
data CaptureRecovery = CaptureRecovery !R.Runtime !R.ServerHandle !R.ReadReceipt
instance Show CaptureRecovery where
  showsPrec precedence (CaptureRecovery _ _ receipt) =
    showParen (precedence > 10) (showString "CaptureRecovery " . shows receipt)
instance ExceptionAnnotation CaptureRecovery

captureRecoveries :: SomeException -> [CaptureRecovery]
captureRecoveries = Context.getExceptionAnnotations . someExceptionContext

recoveryReceipt :: CaptureRecovery -> R.ReadReceipt
recoveryReceipt (CaptureRecovery _ _ receipt) = receipt

inspectRecovery :: CaptureRecovery -> STM R.ReadRecovery
inspectRecovery (CaptureRecovery runtime client receipt) = R.inspectReceipt runtime client receipt

-- | Resume only existing cleanup, leaving Runtime admission open. Never retry
-- the tmux read; a new capture is a separately requested observation.
resumeRecovery :: CaptureRecovery -> IO ()
resumeRecovery (CaptureRecovery runtime client receipt) = R.resumeReceipt runtime client receipt

-- | Explicitly release logical uncertainty without releasing native owners.
detachRecovery :: CaptureRecovery -> STM Bool
detachRecovery (CaptureRecovery runtime client receipt) = R.detachReceipt runtime client receipt

-- | Read the daemon PID through the same hook-free, recovery-tracked ownership
-- path as 'captureVersionWith'.
capturePidWith :: P.Hooks -> R.Runtime -> R.ServerHandle -> ByteString -> Int -> IO (Word64, Word64, Integer)
capturePidWith hooks runtime client executable duration = withinDeadline runtime client duration $ \receipt deadline -> do
  left <- remaining deadline
  owned runtime receipt (R.readServerPidWith hooks left runtime client executable R.ScalarRead)

-- | Qualify adoption through the same bounded read/recovery ownership as a
-- capture. The version probe runs no tmux after-hook and acquires no graph.
captureVersionWith :: P.Hooks -> R.Runtime -> R.ServerHandle -> ByteString -> Int -> IO (Word64, Word64, Version.TmuxVersion)
captureVersionWith hooks runtime client executable duration = withinDeadline runtime client duration $ \receipt deadline -> do
  left <- remaining deadline
  catchNoPropagate (owned runtime receipt (R.readServerVersionWith hooks left runtime client executable R.ScalarRead)) $
    \original@(ExceptionWithContext _ (problem :: R.ReadError)) ->
      if problem == R.InvalidVersionProbe VersionProbe.LegacyProbeRequired then do
        legacyBudget <- remaining deadline
        owned runtime receipt (R.readLegacyServerVersionWith hooks legacyBudget runtime client executable R.ScalarRead)
      else rethrowIO original

capturePaneWith :: R.Runtime -> R.ServerHandle -> ByteString -> Int -> PaneId
  -> PaneCaptureOptions -> IO (Word64, Word64, ControlDataReply)
capturePaneWith runtime client executable duration pane options =
  withinDeadline runtime client duration $ \receipt deadline -> do
    left <- remaining deadline
    owned runtime receipt (R.readPaneCaptureWith P.defaultHooks left runtime client executable pane options)

data TextObservation
  = TextMatched !Text
  | TextPaneEnded !(Maybe Text)
  | TextWaitExpired !(Maybe Text) !(Maybe CaptureRecovery)

-- | Acquire the visible evidence and liveness through the pinned daemon.
-- The complete wait shares one monotonic deadline and one active read owner,
-- with each individual read capped at @rpcDuration@ microseconds.
waitForPaneText :: R.Runtime -> R.ServerHandle -> ByteString -> Int -> Int -> PaneId
  -> PaneCaptureOptions -> (ControlDataReply -> IO Text) -> Text -> Int -> IO TextObservation
waitForPaneText runtime client executable duration rpcDuration pane options decode needle initialCount = do
  when (rpcDuration < 1 || rpcDuration > 10000000) (throwIO (InvalidCaptureDeadline rpcDuration))
  latest <- newIORef Nothing
  let observe = do
        (_, _, result) <- withinDeadlineUpTo 300000000 runtime client duration
          (\receipt deadline -> loop latest receipt deadline initialCount)
        maybe (TextPaneEnded <$> readIORef latest) (pure . TextMatched) result
  catchNoPropagate observe $ \original@(ExceptionWithContext context (problem :: SomeException)) ->
    if fromException problem == Just CaptureDeadline
      then TextWaitExpired <$> readIORef latest <*> pure (listToMaybe (Context.getExceptionAnnotations context))
      else rethrowIO original
  where
    loop latest receipt deadline required = do
      reply <- nextWaitRead runtime receipt deadline $ \left ->
        R.readPaneCaptureWith P.defaultHooks (min left rpcDuration) runtime client executable pane options
      case reply of
        ControlDataRejected _ -> do
          alive <- paneAlive receipt deadline
          if alive then Just <$> decode reply else pure Nothing
        _ -> do
          text <- decode reply
          writeIORef latest (Just text)
          let count = Text.count needle text
          if count > required then pure (Just text) else do
            alive <- paneAlive receipt deadline
            if not alive then pure Nothing else do
              left <- remaining deadline
              threadDelay (min 100000 left)
              loop latest receipt deadline (if count == 0 then 0 else required)

    paneAlive receipt deadline = nextWaitRead runtime receipt deadline $ \left ->
      R.readPaneAliveWith P.defaultHooks (min left rpcDuration) runtime client executable pane

nextWaitRead :: R.Runtime -> IORef (Maybe R.ReadReceipt) -> Word64 -> (Int -> IO (R.Request value)) -> IO value
nextWaitRead runtime receipt deadline start = do
  left <- remaining deadline
  value <- owned runtime receipt (start left)
  writeIORef receipt Nothing
  pure value

-- | Read an ordinary entry, or a hidden entry when tmux acknowledges the
-- name but emits no ordinary value. Both reads share the same deadline.
captureEnvironmentWith :: R.Runtime -> R.ServerHandle -> ByteString -> Int
  -> Maybe SessionId -> ByteString -> IO (Word64, Word64, (EnvironmentVisibility, ControlDataReply))
captureEnvironmentWith runtime client executable duration scope name =
  withinDeadline runtime client duration $ \receipt deadline -> do
    let readEntry visibility = do
          left <- remaining deadline
          owned runtime receipt (R.readEnvironmentWith P.defaultHooks left runtime client executable scope visibility name)
        observe retries = do
          visible <- readEntry Visible
          case visible of
            ControlData bytes | Bytes.null bytes -> do
              hidden <- readEntry Hidden
              case hidden of
                ControlData payload | Bytes.null payload && retries > 0 -> observe (retries - 1)
                ControlData payload | Bytes.null payload -> throwIO CaptureChanged
                _ -> pure (Hidden, hidden)
            _ -> pure (Visible, visible)
    observe (1 :: Int)

captureSettingWith :: R.Runtime -> R.ServerHandle -> ByteString -> Int
  -> Command.OptionDestination -> ByteString -> Command.SettingRead -> IO ControlDataReply
captureSettingWith runtime client executable duration destination name request = do
  (_, _, value) <- withinDeadline runtime client duration $ \receipt deadline ->
    nextWaitRead runtime receipt deadline $ \left ->
      R.readSettingWith P.defaultHooks left runtime client executable destination name request
  pure value

captureListBuffersWith :: R.Runtime -> R.ServerHandle -> ByteString -> Int -> IO ControlDataReply
captureListBuffersWith runtime client executable duration = do
  (_, _, value) <- withinDeadline runtime client duration $ \receipt deadline ->
    nextWaitRead runtime receipt deadline $ \left ->
      R.readListBuffersWith P.defaultHooks left runtime client executable
  pure value

captureRawCommandWith :: R.Runtime -> R.ServerHandle -> ByteString -> Int
  -> NonEmpty ByteString -> Int -> IO ControlDataReply
captureRawCommandWith runtime client executable duration argv limit = do
  (_, _, value) <- withinDeadline runtime client duration $ \receipt deadline ->
    nextWaitRead runtime receipt deadline $ \left ->
      R.readRawCommandWith P.defaultHooks left runtime client executable argv limit
  pure value

captureGraph :: R.Runtime -> R.ServerHandle -> ByteString -> Int -> IO CapturedGraph
captureGraph runtime client executable duration = withinDeadline runtime client duration $ \receipt deadline -> do
  left <- remaining deadline
  owned runtime receipt (R.readGraphWith P.defaultHooks left runtime client executable)

captureSnapshot :: R.Runtime -> R.ServerHandle -> ByteString -> Int -> IO CapturedSnapshot
captureSnapshot = captureSnapshotWith P.defaultHooks

-- | Use the native process checkpoints while retaining capture correlation
-- across worker handoff, cancellation and conversion of a deadline failure.
captureSnapshotWith :: P.Hooks -> R.Runtime -> R.ServerHandle -> ByteString -> Int -> IO CapturedSnapshot
captureSnapshotWith hooks runtime client executable duration = withinDeadline runtime client duration $ \receipt deadline -> do
  left <- remaining deadline
  owned runtime receipt (R.readSnapshotWith hooks left runtime client executable)

captureServerInfoWith :: P.Hooks -> R.Runtime -> R.ServerHandle -> ByteString -> Int -> IO (Word64, Word64, G.ServerInfo)
captureServerInfoWith hooks runtime client executable duration = withinDeadline runtime client duration $ \receipt deadline -> do
  left <- remaining deadline
  owned runtime receipt (R.readServerInfoWith hooks left runtime client executable)

captureSessionsWith :: P.Hooks -> R.Runtime -> R.ServerHandle -> ByteString -> Int -> IO (Word64, Word64, (G.ServerInfo, [G.Session]))
captureSessionsWith hooks runtime client executable duration = withinDeadline runtime client duration $ \receipt deadline -> do
  left <- remaining deadline
  owned runtime receipt (R.readSessionsWith hooks left runtime client executable)

-- | Serial comparison path with a checkpoint before its final topology read.
-- The production capture path uses one tagged envelope instead.
captureGraphWith :: IO () -> R.Runtime -> R.ServerHandle -> ByteString -> Int -> IO CapturedGraph
captureGraphWith checkpoint runtime client executable duration =
  withinDeadline runtime client duration (\receipt deadline -> R.withCaptureBudget runtime (attempt receipt deadline 2))
  where
    generation = pinGeneration (R.serverPin client)
    attempt :: IORef (Maybe R.ReadReceipt) -> Word64 -> Int -> IO G.EntityGraph
    attempt receipt deadline tries = oneAttempt receipt deadline `catches`
      [ Handler $ \problem -> case problem of
          CaptureChanged -> retry receipt deadline tries
          _ -> throwIO problem
      , Handler $ \problem -> case problem of
          T.TopologyGraphError _ -> retry receipt deadline tries
          _ -> throwIO problem
      , Handler $ \problem -> case problem of
          R.InvalidEntityReceipt -> retry receipt deadline tries
          _ -> throwIO problem
      ]
    retry receipt deadline tries
      | tries > 1 = attempt receipt deadline (tries - 1)
      | otherwise = throwIO CaptureChanged
    oneAttempt receipt deadline = do
      retained <- newIORef 0
      let charge amount = do
            old <- readIORef retained
            let total = old + amount
            when (total > toInteger R.captureReserveBytes) (throwIO (CaptureByteLimit total))
            writeIORef retained total
          topology = do
            left <- remaining deadline
            bytes <- owned runtime receipt (R.readTopologyWith P.defaultHooks left runtime client executable R.ScalarRead)
            charge (4 * toInteger (Bytes.length bytes))
            graph <- either throwIO pure (T.decodeTopology generation bytes)
            -- Both topology graphs coexist; reserve their metadata and payloads.
            charge (1024 * toInteger (length (G.graphSessions graph) + length (G.graphWindows graph)
              + length (G.graphPanes graph) + length (G.graphLinks graph)))
            pure graph
          scalar field = do
            left <- remaining deadline
            bytes <- owned runtime receipt (R.readEntityFieldWith field P.defaultHooks left runtime client executable R.ScalarRead)
            charge (4 * toInteger (Bytes.length bytes))
            pure bytes
          decoded :: Field.Field row value -> R.EntityField -> IO value
          decoded field target = do
            bytes <- scalar target
            either (throwIO . InvalidCapturedField) pure (Field.decodeField field bytes)
      before <- topology
      sessions <- forM (G.graphSessions before) $ \row -> do
        name <- decoded Field.SessionName (R.SessionName (Field.project Field.SessionId row))
        group <- decoded Field.SessionGroup (R.SessionGroup (Field.project Field.SessionId row))
        pure row {Session.name = name, Session.group = group}
      windows <- forM (G.graphWindows before) $ \row -> do
        name <- decoded Field.WindowName (R.WindowName (Field.project Field.WindowId row))
        let ident = Field.project Field.WindowId row
        layout <- decoded Field.WindowLayout (R.WindowLayout ident)
        zoomed <- decoded Field.WindowZoomed (R.WindowZoomed ident)
        pure row {Window.name = name, Window.layout = layout, Window.zoomed = zoomed}
      panes <- forM (G.graphPanes before) $ \row -> do
        let ident = Field.project Field.PaneId row
        title <- decoded Field.PaneTitle (R.PaneTitle ident)
        command <- decoded Field.PaneCommand (R.PaneCommand ident)
        path <- decoded Field.PanePath (R.PanePath ident)
        x <- decoded Field.PaneCursorX (R.PaneCursorX ident)
        y <- decoded Field.PaneCursorY (R.PaneCursorY ident)
        count <- decoded Field.PaneModeCount (R.PaneModeCount ident)
        mode <- decoded Field.PaneMode (R.PaneMode ident)
        pure row {G.title = title, G.currentCommand = command, G.currentPath = path,
          G.cursorX = x, G.cursorY = y, G.modeCount = count, G.mode = mode}
      links <- forM (G.graphLinks before) $ \row -> do
        flags <- decoded Field.LinkFlags (R.LinkFlags (Field.project Field.LinkSession row) row.index)
        pure row {G.flags = flags}
      checkpoint
      after <- topology
      when (before /= after) (throwIO CaptureChanged)
      graph <- either (const (throwIO CaptureChanged)) pure
        (G.assembleEntityGraph generation sessions windows panes links)
      evaluate (force graph)

withinDeadline :: NFData value => R.Runtime -> R.ServerHandle -> Int
  -> (IORef (Maybe R.ReadReceipt) -> Word64 -> IO value) -> IO (Word64, Word64, value)
withinDeadline = withinDeadlineUpTo 10000000

withinDeadlineUpTo :: NFData value => Int -> R.Runtime -> R.ServerHandle -> Int
  -> (IORef (Maybe R.ReadReceipt) -> Word64 -> IO value) -> IO (Word64, Word64, value)
withinDeadlineUpTo limit runtime client duration action = mask $ \restore -> do
  when (duration < 1 || duration > limit) (throwIO (InvalidCaptureDeadline duration))
  receipt <- newIORef Nothing
  let annotate (ExceptionWithContext context (problem :: SomeException)) = do
        current <- readIORef receipt
        let selected = case current of
              Just value -> Just value
              Nothing -> listToMaybe (Context.getExceptionAnnotations @R.ReadReceipt context)
            annotated = case selected of
              Nothing -> context
              Just !value ->
                let !recovery = CaptureRecovery runtime client value
                in Context.addExceptionAnnotation recovery context
            -- The scheduled read can publish expiration before the outer timer fires.
            failure = case fromException problem of
              Just R.ReadExpired -> toException CaptureDeadline
              _ -> problem
        rethrowIO (ExceptionWithContext annotated failure)
  catchNoPropagate (restore (timed receipt)) annotate
  where
    timed receipt = do
      started <- getMonotonicTimeNSec
      let delta = fromIntegral duration * 1000
      when (started > maxBound - delta) (throwIO R.ReadClockOverflow)
      let deadline = started + delta
      left <- remaining deadline
      completed <- timeout left (action receipt deadline >>= evaluate . force)
      graph <- maybe (throwIO CaptureDeadline) pure completed
      ended <- getMonotonicTimeNSec
      when (ended >= deadline) (throwIO CaptureDeadline)
      pure (started, ended, graph)

owned :: R.Runtime -> IORef (Maybe R.ReadReceipt) -> IO (R.Request value) -> IO value
owned runtime receipt start = mask $ \restore -> do
  writeIORef receipt Nothing
  request <- catchNoPropagate start $ \problem@(ExceptionWithContext context (_ :: SomeException)) -> do
    -- System.Timeout consumes its private exception. Copy correlation before
    -- that conversion, including when start never returns a Request.
    case Context.getExceptionAnnotations @R.ReadReceipt context of
      current : _ -> current `seq` writeIORef receipt (Just current)
      [] -> pure ()
    rethrowIO problem
  let !current = R.readReceipt request
  writeIORef receipt (Just current)
  response <- restore (R.awaitRead request) `onException` R.cancelRead runtime request
  case response of
    R.ReadValue value -> pure value
    R.ReadUnavailable _ (Just problem) -> throwIO problem
    R.ReadUnavailable outcome Nothing -> throwIO (CaptureReadUnavailable outcome)

remaining :: Word64 -> IO Int
remaining deadline = do
  now <- getMonotonicTimeNSec
  when (now >= deadline) (throwIO CaptureDeadline)
  pure (fromIntegral ((deadline - now + 999) `div` 1000))
