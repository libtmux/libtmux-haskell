-- | Bounded pane text and pane state wait loops for "LibTmux.Server".
module LibTmux.Internal.Server.Wait
  ( PaneMatch (..), PaneWaitOptions (..), defaultPaneWait, PaneWaitResult (..), waitForText
  , PaneState (..), PaneStateWaitOptions (..), defaultPaneStateWait
  , PaneStateWaitResult (..), waitForPane, waitForPaneState
  ) where

import Control.Concurrent.STM (atomically, readTVar)
import Control.Exception
  ( Exception, ExceptionWithContext (..), SomeAsyncException, SomeException
  , catchNoPropagate, evaluate, finally, fromException, mask, rethrowIO, throwIO
  )
import Control.Exception.Context qualified as Context
import Control.Monad (when)
import Data.Maybe (fromMaybe, isJust, listToMaybe)
import Data.Text qualified as Text
import Data.Time.Clock (NominalDiffTime)
import Foreign.C.Error (eCONNREFUSED)
import GHC.Clock (getMonotonicTimeNSec)
import LibTmux.Capabilities qualified as Capabilities
import LibTmux.Creation qualified as Creation
import LibTmux.Internal.Capture (CaptureRecovery)
import LibTmux.Internal.Capture qualified as C
import LibTmux.Internal.Control (ControlOptions (..))
import LibTmux.Internal.Control qualified as Control
import LibTmux.Internal.Graph qualified as G
import LibTmux.Internal.OwnedServer qualified as Owned
import LibTmux.Internal.Process qualified as P
import LibTmux.Internal.Process.Native qualified as N
import LibTmux.Internal.Runtime qualified as R
import LibTmux.Internal.Scope
  ( ConfigurationProblem (..), TimeoutKind (..), TmuxException (..), operational )
import LibTmux.Internal.Server.Core
  ( Server (..), captureFor, checkTarget, limitedDuration, limitedDurationUpTo, serverCapabilities, withControlFor )
import LibTmux.Internal.Server.PaneOps (PaneText (..), decodePaneText, paneCaptureErrors)
import LibTmux.Internal.SocketPin qualified as Pin
import LibTmux.Pane (PaneCaptureOptions (..), defaultPaneCapture)
import LibTmux.Snapshot (PaneRef, Snapshot)
import LibTmux.Snapshot qualified as Snapshot
import System.Timeout (timeout)

-- | Presence can match the first capture. Freshness compares observed
-- non-overlapping occurrences against a capture taken before input. Use the
-- same exact pane, row range and rendering in both observations.
data PaneMatch = Presence | FreshSince !PaneText

-- | Configure a text wait on the selected range and rendering.
-- Exceeding 'waitRpcTimeout' on any single capture or liveness read ends the
-- wait immediately as 'PaneTextTimedOut' with any retained recovery owner.
data PaneWaitOptions = PaneWaitOptions
  { waitTimeout :: !NominalDiffTime -- ^ Whole wait in seconds, positive and at most 300.
  , waitRpcTimeout :: !NominalDiffTime -- ^ Per-command RPC deadline in seconds, positive and at most 10.
  , waitCapture :: !PaneCaptureOptions
  , waitMatch :: !PaneMatch
  }

-- | Wait up to one second total (with a two-second per-RPC cap) for text in
-- the visible, plain screen.
defaultPaneWait :: PaneWaitOptions
defaultPaneWait = PaneWaitOptions 1 2 defaultPaneCapture Presence

-- | The last complete capture is available on timeout and pane exit, if a
-- capture completed. A deadline inside a native read may retain its owner.
data PaneWaitResult
  = PaneTextMatched !PaneText
  | PaneTextTimedOut !(Maybe PaneText) !(Maybe CaptureRecovery)
  | PaneTextExited !(Maybe PaneText)

-- | Observe a nonempty, case-sensitive substring in an exact pane. The first
-- capture runs immediately. After a nonmatch, check liveness and wait up to
-- 100 ms before the next capture. 'waitTimeout' bounds the whole wait (up to
-- 300 s); 'waitRpcTimeout' caps each individual read (up to 10 s), ending the
-- wait as 'PaneTextTimedOut' if a single read expires.
--
-- A fresh match requires absence followed by presence or an additional
-- occurrence. Moving a match and repainting identical text provide no new
-- evidence. A match can include terminal echo. Cancellation preserves its
-- exception class and any in-flight t'LibTmux.Recovery.CaptureRecovery'.
waitForText :: Server -> PaneRef -> PaneWaitOptions -> Text.Text -> IO PaneWaitResult
waitForText server@(Server runtime handle executable _ _ _) pane@(G.PaneRef generation ident) options needle =
  operational $ do
    checkTarget server generation
    when (Text.null needle) (throwIO (InvalidConfiguration EmptyPaneWaitText))
    duration <- limitedDurationUpTo PaneWaitTimeout 300 options.waitTimeout
    rpcDuration <- limitedDuration WaitRpcTimeout options.waitRpcTimeout
    let settings = options.waitCapture
        captured = PaneText pane settings
    baseline <- case options.waitMatch of
      Presence -> pure 0
      FreshSince (PaneText other previous contents)
        | other == pane && previous.rows == settings.rows && previous.rendering == settings.rendering ->
            pure (Text.count needle contents)
        | otherwise ->
            throwIO (InvalidConfiguration PaneWaitBaselineMismatch)
    result <- paneCaptureErrors settings $
      C.waitForPaneText runtime handle executable duration rpcDuration ident settings (decodePaneText settings) needle baseline
    pure $ case result of
      C.TextMatched matched -> PaneTextMatched (captured matched)
      C.TextPaneEnded latest -> PaneTextExited (captured <$> latest)
      C.TextWaitExpired latest recovery -> PaneTextTimedOut (captured <$> latest) recovery

-- | Observe a physical pane or its focus in a specific session's window slot.
data PaneState
  = PaneDead   -- ^ tmux retained the pane after its process exited.
  | PaneAbsent -- ^ The pane no longer exists in this daemon generation.
  | PaneActive -- ^ The slot is selected in its session and the pane is active in that window.
  deriving stock (Eq, Show)

-- | A whole-wait deadline, per-RPC deadline cap, and owned control stream capacity.
-- Exceeding 'stateRpcTimeout' on any single capture or control attach ends the
-- wait immediately as 'PaneStateTimedOut' with any retained recovery owner.
data PaneStateWaitOptions = PaneStateWaitOptions
  { stateTimeout :: !NominalDiffTime -- ^ Whole wait in seconds, positive and at most 300.
  , stateRpcTimeout :: !NominalDiffTime -- ^ Per-command RPC deadline in seconds, positive and at most 10.
  , stateEventCapacity :: !Int -- ^ Control events in flight, from 1 through 128.
  }
  deriving stock (Eq, Show)

-- | Allow one second total, a two-second per-RPC cap, and 32 pending notifications.
defaultPaneStateWait :: PaneStateWaitOptions
defaultPaneStateWait = PaneStateWaitOptions 1 2 32

-- | A match includes the snapshot that established it. Other outcomes carry
-- the most recent complete snapshot, if available. A failed read can retain
-- a recovery owner independently of the control client.
data PaneStateWaitResult
  = PaneStateMatched !Snapshot
  | PaneStateTimedOut !(Maybe Snapshot) !(Maybe CaptureRecovery)
  | PaneStateDaemonLost !(Maybe Snapshot) !(Maybe CaptureRecovery)
  | PaneStateObserverEnded !Control.ControlEnd !(Maybe Snapshot) !(Maybe CaptureRecovery)
  deriving stock (Show)

-- | Observe an exact pane without sending it input. For 'PaneActive' the
-- link must be current in the session named by the slot. For 'PaneDead' and
-- 'PaneAbsent' the slot's session anchors the observer, and the observation
-- covers the whole daemon. Both references must belong to this Server.
--
-- Check the state immediately and again after attaching. Control notifications
-- wake the waiter, which confirms state in a fresh capture. Bounded rechecks
-- cover silent changes such as a retained pane dying or window links swapping.
-- This is a level observation and cannot recover a state that has already
-- changed back. Attach hooks can run just as with 'LibTmux.Server.withControl'.
--
-- One monotonic deadline covers attachment, observation, and waiting. Scope
-- retirement has its own cleanup budget. Cancellation preserves the incoming
-- exception and any retained owners in its context.
waitForPaneState :: Server -> Creation.WindowSlot -> PaneRef -> PaneState
  -> PaneStateWaitOptions -> IO PaneStateWaitResult
waitForPaneState server slot pane state =
  waitForPane server slot pane (paneStateMatches slot pane state)

-- | Observe a caller-supplied predicate over fresh snapshots anchored on the
-- given session slot. Both @slot@ and @pane@ are generation-checked before
-- attaching; the predicate receives the full t'LibTmux.Snapshot.Snapshot' and
-- exceptions it throws keep their original exception class. Shares the same
-- control-backed wakeup, monotonic whole deadline (up to 300 s), per-RPC cap
-- (up to 10 s; expiring a single capture or attach ends the wait as
-- 'PaneStateTimedOut'), and recovery guarantees as 'waitForPaneState'.
waitForPane :: Server -> Creation.WindowSlot -> PaneRef -> (Snapshot -> Bool)
  -> PaneStateWaitOptions -> IO PaneStateWaitResult
waitForPane server@(Server _ handle _ _ _ _) (Creation.WindowSlot session _) pane predicate options =
  unwrapPredicate $ operational $ do
    let G.SessionRef sessionGeneration _ = session
        G.PaneRef paneGeneration _ = pane
        observerOptions = Control.defaultControlOptions {eventCapacity = options.stateEventCapacity}
        evalPredicate snapshot = catchNoPropagate (evaluate (predicate snapshot)) $
          \original@(ExceptionWithContext _ (err :: SomeException)) ->
            if isJust (fromException @SomeAsyncException err)
              then rethrowIO original
              else throwIO (PredicateFailure err)
    checkTarget server sessionGeneration
    checkTarget server paneGeneration
    either throwIO pure (Capabilities.requireCapability (serverCapabilities server) Capabilities.ControlNotifications)
    Control.validateControlOptions observerOptions
    duration <- limitedDurationUpTo PaneStateWaitTimeout 300 options.stateTimeout
    rpcDuration <- limitedDuration WaitRpcTimeout options.stateRpcTimeout
    start <- getMonotonicTimeNSec
    let budget = fromIntegral duration * 1000
        remaining = do
          elapsed <- subtract start <$> getMonotonicTimeNSec
          pure (fromIntegral ((budget - min budget elapsed + 999) `div` 1000))
        observedEnd = maybe (pure Nothing) (atomically . Control.controlEnd)
        knownEnd previous recovery = \case
          Just Control.ControlOverflow -> Just (PaneStateObserverEnded Control.ControlOverflow previous recovery)
          Just reason | Control.isDaemonExit reason -> Just (PaneStateDaemonLost previous recovery)
          _ -> Nothing
        timedOut observer previous recovery = do
          ended <- observedEnd observer
          pure (fromMaybe (PaneStateTimedOut previous recovery) (knownEnd previous recovery ended))
        captureNext observer previous = do
          left <- remaining
          if left == 0 then Left <$> timedOut observer previous Nothing else
            catchNoPropagate (Right <$> captureFor server (min left rpcDuration)) $
              \original@(ExceptionWithContext context failure) ->
                if isJust (fromException @SomeAsyncException failure) then rethrowIO original else do
                  let recovery = listToMaybe (Context.getExceptionAnnotations @CaptureRecovery context)
                  ended <- observedEnd observer
                  case knownEnd previous recovery ended of
                    Just terminal -> pure (Left terminal)
                    Nothing -> case fromException failure of
                      Just C.CaptureDeadline -> pure (Left (PaneStateTimedOut previous recovery))
                      _ | Just (_ :: R.ReadError) <- fromException failure -> do
                        leftAfterRead <- remaining
                        stopped <- listenerStopped (min 50 (div leftAfterRead 1000))
                        if stopped then pure (Left (PaneStateDaemonLost previous recovery))
                        else rethrowIO original
                      _ -> rethrowIO original
        confirm observer previous accept = captureNext observer previous >>= \case
          Left failure -> pure failure
          Right snapshot -> do
            left <- remaining
            if left == 0 then do
              ended <- observedEnd observer
              matched <- case ended of
                Just Control.ControlOverflow -> pure False
                Just reason | Control.isDaemonExit reason -> pure False
                _ -> evalPredicate snapshot
              pure $ case Control.decideWaitDeadline ended matched of
                Control.DeadlineOverflow ->
                  PaneStateObserverEnded Control.ControlOverflow (Just snapshot) Nothing
                Control.DeadlineDaemonLost ->
                  PaneStateDaemonLost (Just snapshot) Nothing
                Control.DeadlineMatched -> PaneStateMatched snapshot
                Control.DeadlineTimedOut -> PaneStateTimedOut (Just snapshot) Nothing
            else accept snapshot
        finish previous reason
          | Just terminal <- knownEnd previous Nothing (Just reason) = pure terminal
          | otherwise = do
              stopped <- listenerStopped 0
              if stopped then pure (PaneStateDaemonLost previous Nothing) else
                confirm Nothing previous $ \fresh -> do
                  matched <- evalPredicate fresh
                  pure (if matched then PaneStateMatched fresh else PaneStateObserverEnded reason (Just fresh) Nothing)
        observe stream previous = confirm (Just stream) previous $ \fresh -> do
          ended <- atomically (Control.controlEnd stream)
          case knownEnd (Just fresh) Nothing ended of
            Just terminal -> pure terminal
            Nothing -> do
              matched <- evalPredicate fresh
              if matched then pure (PaneStateMatched fresh)
              else case ended of
                Just reason -> finish (Just fresh) reason
                Nothing -> do
                  left <- remaining
                  let interval = min left 100000
                  if interval == 0 then timedOut (Just stream) (Just fresh) Nothing else
                    timeout interval (atomically (Control.awaitControlWake stream)) >>= \case
                      Just (Left reason) -> finish (Just fresh) reason
                      Just (Right ()) -> observe stream (Just fresh)
                      Nothing | interval == left -> timedOut (Just stream) (Just fresh) Nothing
                      Nothing -> observe stream (Just fresh)
        attach previous = do
          left <- remaining
          if left == 0 then timedOut Nothing previous Nothing else
            catchNoPropagate (withControlFor server (min left rpcDuration) session observerOptions (\stream -> observe stream previous)) $
              \original@(ExceptionWithContext context failure) ->
                if not (null (Control.controlRecoveries context)) then rethrowIO original else
                  case failure of
                    Control.ControlAttachTimedOut -> timedOut Nothing previous Nothing
                    Control.ControlAttachEnded reason -> finish previous reason
                    Control.ControlAttachRejected -> confirm Nothing previous $ \fresh -> do
                      matched <- evalPredicate fresh
                      if matched then pure (PaneStateMatched fresh) else rethrowIO original
                    _ -> rethrowIO original
    confirm Nothing Nothing $ \initial -> do
      matched <- evalPredicate initial
      if matched then pure (PaneStateMatched initial) else attach (Just initial)
  where
    listenerStopped graceMillis = mask $ \restore -> do
      closed <- atomically (readTVar (R.serverPool handle).closing)
      if closed then pure False else Owned.peerPidfd (Pin.pinPath (R.serverPin handle)) >>= \case
        Left code -> pure (code == N.errno eCONNREFUSED)
        Right fd -> restore (Owned.awaitExit fd graceMillis) `finally` N.close fd

newtype PredicateFailure = PredicateFailure SomeException
  deriving stock (Show)

instance Exception PredicateFailure

unwrapPredicate :: IO a -> IO a
unwrapPredicate action = catchNoPropagate action $ \original@(ExceptionWithContext context problem) ->
  case problem of
    OperationFailed inner
      | Just (PredicateFailure cause) <- fromException inner ->
          rethrowIO (ExceptionWithContext context cause)
    _ -> rethrowIO original

paneStateMatches :: Creation.WindowSlot -> PaneRef -> PaneState -> Snapshot -> Bool
paneStateMatches slot pane state snapshot = case state of
  PaneDead -> either (const False) (.dead) (Snapshot.lookupPane snapshot pane)
  PaneAbsent -> case Snapshot.lookupPane snapshot pane of
    Left (Snapshot.MissingPane _) -> True
    _ -> False
  PaneActive -> case Snapshot.lookupPaneOccurrence snapshot slot pane of
    Right occurrence -> occurrence.pane.active && occurrence.link.active
    Left _ -> False
