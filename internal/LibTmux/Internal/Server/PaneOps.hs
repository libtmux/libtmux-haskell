-- | Entity creation, renaming, window links, layout, relocation, resizing,
-- swapping, removal, buffers, pane input, and pane capture operations.
module LibTmux.Internal.Server.PaneOps
  ( createSession, createSessionWith, createWindow, createWindowWith
  , splitPane, splitPaneWith, splitOccurrence, splitOccurrenceWith
  , renameSession, renameSessionWith, renameWindow, renameWindowWith, setPaneTitle, setPaneTitleWith
  , linkWindow, linkWindowWith, unlinkWindow, unlinkWindowWith
  , selectWindowLink, selectWindowLinkWith, selectLink, selectLinkWith
  , selectExactPane, selectExactPaneWith, selectOccurrence, selectOccurrenceWith
  , NamedLayout (..), selectLayout, selectLayoutWith
  , movePane, movePaneWith, joinPane, joinPaneWith, breakPane, breakPaneWith
  , resizePane, resizePaneWith, resizePaneRelative, resizePaneRelativeWith
  , togglePaneZoom, togglePaneZoomWith
  , resizeWindow, resizeWindowWith
  , swapPane, swapPaneWith, swapWindow, swapWindowWith
  , killSession, killSessionWith, killWindow, killWindowWith, killPane, killPaneWith
  , BufferInfo (..), loadBuffer, loadBufferWith, readBuffer, listBuffers
  , deleteBuffer, deleteBufferWith, pasteBuffer, pasteBufferWith
  , PaneInput (..), sendKeys, sendKeysWith
  , PaneText (..), capturePane, paneText, paneCaptureErrors, decodePaneText
  ) where

import Control.Exception (ExceptionWithContext (..), catchNoPropagate, rethrowIO, throwIO)
import Control.Monad (unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as Bytes
import Data.ByteString.Char8 qualified as Ascii
import Data.List.NonEmpty (NonEmpty)
import Data.Text qualified as Text
import Data.Text.Encoding qualified as Utf8
import LibTmux.Capabilities qualified as Capabilities
import LibTmux.Creation qualified as Creation
import LibTmux.Internal.Buffer qualified as Buffer
import LibTmux.Internal.Capture qualified as C
import LibTmux.Internal.Command (NamedLayout (..))
import LibTmux.Internal.Command qualified as Command
import LibTmux.Internal.Graph qualified as G
import LibTmux.Internal.Mutation qualified as M
import LibTmux.Internal.Process qualified as P
import LibTmux.Internal.Relocation qualified as Relocation
import LibTmux.Internal.Runtime qualified as R
import LibTmux.Internal.Scope
  ( ConfigurationProblem (..), ObservationProblem (..), TmuxException (..), operational )
import LibTmux.Internal.Server.Core
  ( MutationOptions, Server (..), checkTarget, create, defaultMutationOptions
  , mutate, mutateTargets, mutationDuration, serverCapabilities, serverGeneration )
import LibTmux.Pane (PaneCaptureOptions (..), PasteNewlines)
import LibTmux.Snapshot (PaneRef, SessionRef, TmuxText, WindowRef)
import LibTmux.Snapshot qualified as Snapshot
import LibTmux.Value (Dimension, Resize, ResizeDirection)

-- | Create a detached session through this pinned Server. Start from
-- 'LibTmux.Creation.defaultSessionOptions'. The result contains actual created refs,
-- not observed records; capture again before inspecting the new graph.
-- After-hooks may already have renamed or destroyed these targets.
createSession :: Server -> Creation.SessionOptions -> IO Creation.CreatedSession
createSession = createSessionWith defaultMutationOptions

-- | Create with one 'LibTmux.Server.timeout' covering caller-context acquisition, admission
-- and completion. 'MutationAppliedWithErrors', cancellation and timeout may
-- retain a t'LibTmux.Recovery.CreationRecovery' with known IDs. A missing receipt proves no
-- absence. Creation never retries and never starts a replacement daemon.
-- Oversized options raise 'InvalidMutationArgument' before admission. A caller
-- environment beyond the native launch budget raises 'InvalidConfiguration'
-- without admitting an operation.
createSessionWith :: MutationOptions -> Server -> Creation.SessionOptions -> IO Creation.CreatedSession
createSessionWith options server settings = create options server [] (Command.NewSession settings)

-- | Create a window at an explicit session placement. The default options
-- request no selection and refuse an occupied slot. tmux prints the actual
-- session, index, window and pane before after-hooks. Capture again to observe
-- geometry and liveness; hooks may already have removed the new entities.
createWindow :: Server -> Creation.WindowPlacement -> Creation.WindowOptions -> IO Creation.CreatedWindow
createWindow = createWindowWith defaultMutationOptions

-- | 'createWindow' with one deadline covering caller context, admission and
-- completion. Generation checks precede dispatch. Insertion and replacement
-- can affect existing links before a later failure; no rollback or replay is
-- promised. See 'LibTmux.Recovery.creationReceipt' for known IDs after uncertain completion.
createWindowWith :: MutationOptions -> Server -> Creation.WindowPlacement -> Creation.WindowOptions -> IO Creation.CreatedWindow
createWindowWith options server placement settings =
  let (generation, target) = lower placement
  in create options server [generation] (Command.NewWindow target settings)
  where
    lower (Creation.NextFree (G.SessionRef generation session)) = (generation, Command.NextFree session)
    lower (Creation.At slot) = at Command.At slot
    lower (Creation.Before slot) = at Command.Before slot
    lower (Creation.After slot) = at Command.After slot
    at constructor (Creation.WindowSlot (G.SessionRef generation session) index) =
      (generation, constructor session index)

-- | Split one explicit pane in an exact session/index link. The slot must
-- contain that pane's physical window when tmux executes the command; an
-- inactive pane stays the target. No ambient active-pane lookup occurs.
-- The result records the new pane and its historical execution context.
splitPane :: Server -> Creation.WindowSlot -> PaneRef -> Creation.SplitOptions -> IO Creation.CreatedPane
splitPane = splitPaneWith defaultMutationOptions

-- | 'splitPane' with one deadline. Both references must belong to this Server
-- generation. Missing panes and mismatched link occupants are native
-- 'MutationRejected' outcomes. Invalid sizes fail before admission. Geometry
-- is a request subject to native constraints; observe it through 'LibTmux.Server.capture'.
-- Cancellation, hook errors and timeout retain the common t'LibTmux.Recovery.CreationRecovery'.
splitPaneWith :: MutationOptions -> Server -> Creation.WindowSlot -> PaneRef -> Creation.SplitOptions -> IO Creation.CreatedPane
splitPaneWith options server (Creation.WindowSlot (G.SessionRef slotGeneration session) index)
    (G.PaneRef generation pane) settings =
  create options server [slotGeneration, generation] (Command.SplitPane session index pane settings)

-- | Split an observed t'LibTmux.Snapshot.PaneOccurrence' directly using its link slot
-- and physical pane reference.
splitOccurrence :: Server -> Snapshot.PaneOccurrence -> Creation.SplitOptions -> IO Creation.CreatedPane
splitOccurrence = splitOccurrenceWith defaultMutationOptions

-- | 'splitOccurrence' with an explicit deadline.
splitOccurrenceWith :: MutationOptions -> Server -> Snapshot.PaneOccurrence -> Creation.SplitOptions
  -> IO Creation.CreatedPane
splitOccurrenceWith options server occurrence =
  splitPaneWith options server (Snapshot.occurrenceSlot occurrence) occurrence.pane.ref

-- | Rename the session targeted by a reference from this Server generation.
-- The name is literal text. Earlier t'LibTmux.Snapshot.Snapshot' values keep their old names;
-- call 'LibTmux.Server.capture' for a new observation. Use 'renameSessionWith' for a deadline.
renameSession :: Server -> SessionRef -> Text.Text -> IO ()
renameSession = renameSessionWith defaultMutationOptions

-- | 'renameSession' with an explicit 'LibTmux.Server.timeout'. A known primary rejection raises
-- 'MutationRejected'; an applied command with a failed hook raises
-- 'MutationAppliedWithErrors'. Neither result implies rollback.
renameSessionWith :: MutationOptions -> Server -> SessionRef -> Text.Text -> IO ()
renameSessionWith options server (G.SessionRef generation ident) label =
  mutate options server generation (Command.RenameSession ident label)

-- | Rename one physical window across all its session links. The label retains
-- bytes through t'TmuxText'; tmux may reject names its release does not accept.
-- Format-looking text stays literal. See 'renameWindowWith' for a deadline.
renameWindow :: Server -> WindowRef -> TmuxText -> IO ()
renameWindow = renameWindowWith defaultMutationOptions

-- | 'renameWindow' with an explicit deadline. Success confirms the primary
-- command's response, not completion of background jobs started by hooks.
-- 'LibTmux.Server.capture' observes the current label; existing snapshots remain detached.
renameWindowWith :: MutationOptions -> Server -> WindowRef -> TmuxText -> IO ()
renameWindowWith options server (G.WindowRef generation ident) label =
  mutate options server generation (Command.RenameWindow ident label)

-- | Set the literal title of a pane from this Server generation. The pane's
-- application can replace it later. Use 'setPaneTitleWith' for a deadline.
setPaneTitle :: Server -> PaneRef -> Text.Text -> IO ()
setPaneTitle = setPaneTitleWith defaultMutationOptions

-- | 'setPaneTitle' with an explicit deadline. Missing panes fail with
-- 'MutationRejected'. Foreign and offline references fail with 'InvalidTarget'
-- before dispatch. No mutation retries after cancellation or timeout.
setPaneTitleWith :: MutationOptions -> Server -> PaneRef -> Text.Text -> IO ()
setPaneTitleWith options server (G.PaneRef generation ident) label =
  mutate options server generation (Command.SetPaneTitle ident label)

-- | Link the current occupant of the first slot at the second slot. Both
-- slots belong to this Server generation. The destination must be vacant.
-- Existing links remain and the new link starts unselected.
linkWindow :: Server -> Creation.WindowSlot -> Creation.WindowSlot -> IO ()
linkWindow = linkWindowWith defaultMutationOptions

-- | 'linkWindow' with an explicit deadline. Session groups can propagate a
-- link to their members. Capture the graph again for current indices.
linkWindowWith :: MutationOptions -> Server -> Creation.WindowSlot -> Creation.WindowSlot -> IO ()
linkWindowWith options server (Creation.WindowSlot (G.SessionRef fromGeneration source) sourceIndex)
    (Creation.WindowSlot (G.SessionRef toGeneration destination) destinationIndex) =
  mutateTargets options server [fromGeneration, toGeneration]
    (Command.LinkWindow source sourceIndex destination destinationIndex)

-- | Remove one exact window link. tmux refuses removal of the physical
-- window's last link. Session groups can propagate removal to their members.
unlinkWindow :: Server -> Creation.WindowSlot -> IO ()
unlinkWindow = unlinkWindowWith defaultMutationOptions

-- | 'unlinkWindow' with an explicit deadline.
unlinkWindowWith :: MutationOptions -> Server -> Creation.WindowSlot -> IO ()
unlinkWindowWith options server (Creation.WindowSlot (G.SessionRef generation session) index) =
  mutate options server generation (Command.UnlinkWindow session index)

-- | Select the link at the requested session and index, including one of
-- several links to the same physical window. Observe selection with 'LibTmux.Server.capture'.
selectWindowLink :: Server -> Creation.WindowSlot -> IO ()
selectWindowLink = selectWindowLinkWith defaultMutationOptions

-- | 'selectWindowLink' with an explicit deadline.
selectWindowLinkWith :: MutationOptions -> Server -> Creation.WindowSlot -> IO ()
selectWindowLinkWith options server (Creation.WindowSlot (G.SessionRef generation session) index) =
  mutate options server generation (Command.SelectWindowLink session index)

-- | Select an observed t'LibTmux.Snapshot.WindowLink' directly using its slot.
selectLink :: Server -> Snapshot.WindowLink -> IO ()
selectLink = selectLinkWith defaultMutationOptions

-- | 'selectLink' with an explicit deadline. Checks both @link.session@ and
-- @link.window@ generations before dispatching.
selectLinkWith :: MutationOptions -> Server -> Snapshot.WindowLink -> IO ()
selectLinkWith options server link = operational $ do
  let G.WindowRef windowGeneration _ = link.window
  checkTarget server windowGeneration
  selectWindowLinkWith options server (Snapshot.linkSlot link)

-- | Select an exact pane through the given window link. tmux rejects a pane
-- that no longer belongs to the link's current window.
selectExactPane :: Server -> Creation.WindowSlot -> PaneRef -> IO ()
selectExactPane = selectExactPaneWith defaultMutationOptions

-- | 'selectExactPane' with an explicit deadline. Both targets belong to the
-- same Server generation.
selectExactPaneWith :: MutationOptions -> Server -> Creation.WindowSlot -> PaneRef -> IO ()
selectExactPaneWith options server (Creation.WindowSlot (G.SessionRef slotGeneration session) index)
    (G.PaneRef generation pane) =
  mutateTargets options server [slotGeneration, generation] (Command.SelectExactPane session index pane)

-- | Select an observed t'LibTmux.Snapshot.PaneOccurrence' directly using its link slot
-- and physical pane reference.
selectOccurrence :: Server -> Snapshot.PaneOccurrence -> IO ()
selectOccurrence = selectOccurrenceWith defaultMutationOptions

-- | 'selectOccurrence' with an explicit deadline.
selectOccurrenceWith :: MutationOptions -> Server -> Snapshot.PaneOccurrence -> IO ()
selectOccurrenceWith options server occurrence =
  selectExactPaneWith options server (Snapshot.occurrenceSlot occurrence) occurrence.pane.ref

-- | Apply a named layout to the physical window at the given slot. All links
-- to that window see the resulting layout. tmux can unzoom it.
selectLayout :: Server -> Creation.WindowSlot -> NamedLayout -> IO ()
selectLayout = selectLayoutWith defaultMutationOptions

-- | 'selectLayout' with an explicit deadline. Capture the window again to
-- observe its resulting pane geometry.
selectLayoutWith :: MutationOptions -> Server -> Creation.WindowSlot -> NamedLayout -> IO ()
selectLayoutWith options server (Creation.WindowSlot (G.SessionRef generation session) index) layout =
  mutate options server generation (Command.SelectLayout session index layout)

-- | Move a running pane relative to a destination pane in another window.
-- Both occurrences must still name their exact session/index links. Native
-- movement of the last pane removes the source window and all its links.
movePane :: Server -> Snapshot.PaneOccurrence -> Snapshot.PaneOccurrence -> Creation.PaneMoveOptions
  -> IO Creation.PaneRelocationReceipt
movePane = movePaneWith defaultMutationOptions

-- | Move with an explicit mutation deadline. The receipt describes primary
-- acceptance. Capture again to verify placement and the effects of hooks.
-- An ambiguous result retains recovery and is never retried automatically.
movePaneWith :: MutationOptions -> Server -> Snapshot.PaneOccurrence -> Snapshot.PaneOccurrence
  -> Creation.PaneMoveOptions -> IO Creation.PaneRelocationReceipt
movePaneWith = transferPane Command.Move

-- | Run native @join-pane@ with the same contextual guards as 'movePane'.
joinPane :: Server -> Snapshot.PaneOccurrence -> Snapshot.PaneOccurrence -> Creation.PaneMoveOptions
  -> IO Creation.PaneRelocationReceipt
joinPane = joinPaneWith defaultMutationOptions

-- | Join with an explicit mutation deadline.
joinPaneWith :: MutationOptions -> Server -> Snapshot.PaneOccurrence -> Snapshot.PaneOccurrence
  -> Creation.PaneMoveOptions -> IO Creation.PaneRelocationReceipt
joinPaneWith = transferPane Command.Join

transferPane :: Command.PaneTransfer -> MutationOptions -> Server -> Snapshot.PaneOccurrence
  -> Snapshot.PaneOccurrence -> Creation.PaneMoveOptions -> IO Creation.PaneRelocationReceipt
transferPane operation options server@(Server runtime handle executable _ _ _) source target placement = operational $ do
  from <- exactRelocationTarget server source
  to <- exactRelocationTarget server target
  duration <- mutationDuration options
  let destination = Creation.WindowSlot target.link.session target.link.index
  Relocation.performRelocation P.defaultHooks duration runtime handle executable
    (Command.TransferPane operation from to placement)
    (Relocation.MoveTo source.pane.ref destination target.link.window)

-- | Break out a running pane into a vacant slot without requesting selection.
-- A multi-pane source produces a new window. A sole pane transfers the
-- specified source link, leaving its other links attached to the same window.
-- Capture the requested slot to distinguish those outcomes.
breakPane :: Server -> Snapshot.PaneOccurrence -> Creation.WindowSlot -> IO Creation.PaneRelocationReceipt
breakPane = breakPaneWith defaultMutationOptions

-- | Break out with an explicit mutation deadline. Some releases omit the
-- printed link or print another link to the same destination window.
-- An interrupted command can retain relocation evidence in "LibTmux.Recovery".
breakPaneWith :: MutationOptions -> Server -> Snapshot.PaneOccurrence -> Creation.WindowSlot
  -> IO Creation.PaneRelocationReceipt
breakPaneWith options server@(Server runtime handle executable _ available _) source
    destination@(Creation.WindowSlot (G.SessionRef generation session) index) = operational $ do
  from <- exactRelocationTarget server source
  checkTarget server generation
  duration <- mutationDuration options
  let brokenDefaultName = Capabilities.breakPaneDefaultNameQuirk available
  Relocation.performRelocation P.defaultHooks duration runtime handle executable
    (Command.BreakPane from session index brokenDefaultName)
    (Relocation.BreakTo source.pane.ref destination)

exactRelocationTarget :: Server -> Snapshot.PaneOccurrence -> IO Command.PaneTarget
exactRelocationTarget server occurrence = do
  let G.SessionRef sessionGeneration session = occurrence.link.session
      G.WindowRef windowGeneration window = occurrence.link.window
      G.PaneRef paneGeneration pane = occurrence.pane.ref
  mapM_ (checkTarget server) [sessionGeneration, windowGeneration, paneGeneration]
  unless (occurrence.pane.window == occurrence.link.window) (throwIO InvalidTarget)
  pure (Command.PaneTarget session occurrence.link.index window pane)

-- | Request an absolute width, height, or both for this exact physical pane.
-- Build a 'Resize' from checked dimensions. The native layout can clamp sizes
-- or change neighboring panes, and resizing can unzoom its window. The result
-- confirms command processing; use 'LibTmux.Server.capture' for actual geometry. Existing
-- snapshots stay detached. No active-pane lookup or implicit selection occurs.
resizePane :: Server -> PaneRef -> Resize -> IO ()
resizePane = resizePaneWith defaultMutationOptions

-- | 'resizePane' with an explicit 'LibTmux.Server.timeout'. Every axis must be at most 10000
-- cells; the full request is checked before admission, including combined
-- dimensions. Invalid sizes raise 'InvalidMutationArgument' without unzooming
-- or partially resizing. Native errors, cancellation and uncertain completion
-- retain the ordinary t'LibTmux.Recovery.MutationRecovery' and never cause automatic replay.
resizePaneWith :: MutationOptions -> Server -> PaneRef -> Resize -> IO ()
resizePaneWith options server (G.PaneRef generation ident) size =
  mutate options server generation (Command.ResizePane ident size)

-- | Adjust a pane's size relative to its current geometry along one direction.
resizePaneRelative :: Server -> PaneRef -> ResizeDirection -> Dimension -> IO ()
resizePaneRelative = resizePaneRelativeWith defaultMutationOptions

-- | 'resizePaneRelative' with an explicit deadline. Adjustments above 10000
-- cells raise 'InvalidMutationArgument' before dispatch.
resizePaneRelativeWith :: MutationOptions -> Server -> PaneRef -> ResizeDirection -> Dimension -> IO ()
resizePaneRelativeWith options server (G.PaneRef generation ident) direction amount =
  mutate options server generation (Command.ResizePaneRelative ident direction amount)

-- | Toggle zoom state on the window containing this exact pane.
togglePaneZoom :: Server -> PaneRef -> IO ()
togglePaneZoom = togglePaneZoomWith defaultMutationOptions

-- | 'togglePaneZoom' with an explicit deadline.
togglePaneZoomWith :: MutationOptions -> Server -> PaneRef -> IO ()
togglePaneZoomWith options server (G.PaneRef generation ident) =
  mutate options server generation (Command.TogglePaneZoom ident)

-- | Request an absolute width, height, or both for one physical window across
-- all its links. This sets tmux's window-size option to manual. An omitted
-- axis retains its native extent; layout constraints determine actual cells.
-- 'LibTmux.Server.capture' observes the result separately. No session or active-window lookup
-- chooses a different target.
resizeWindow :: Server -> WindowRef -> Resize -> IO ()
resizeWindow = resizeWindowWith defaultMutationOptions

-- | 'resizeWindow' with one deadline and generation checks before dispatch.
-- All supplied dimensions must fit 1 through 10000 cells. Validation precedes
-- any native effects or manual-size option changes. Missing targets raise
-- 'MutationRejected'; a following hook error can retain an applied resize.
-- Cancellation keeps its exception class and correlated t'LibTmux.Recovery.MutationRecovery'.
resizeWindowWith :: MutationOptions -> Server -> WindowRef -> Resize -> IO ()
resizeWindowWith options server (G.WindowRef generation ident) size =
  mutate options server generation (Command.ResizeWindow ident size)

-- | Swap two distinct physical panes without changing active-pane focus.
swapPane :: Server -> PaneRef -> PaneRef -> IO ()
swapPane = swapPaneWith defaultMutationOptions

-- | 'swapPane' with an explicit deadline.
swapPaneWith :: MutationOptions -> Server -> PaneRef -> PaneRef -> IO ()
swapPaneWith options server (G.PaneRef fromGen source) (G.PaneRef toGen destination) =
  mutateTargets options server [fromGen, toGen] (Command.SwapPane source destination)

-- | Swap two distinct window slots without moving selection between indices.
swapWindow :: Server -> Creation.WindowSlot -> Creation.WindowSlot -> IO ()
swapWindow = swapWindowWith defaultMutationOptions

-- | 'swapWindow' with an explicit deadline.
swapWindowWith :: MutationOptions -> Server -> Creation.WindowSlot -> Creation.WindowSlot -> IO ()
swapWindowWith options server
    (Creation.WindowSlot (G.SessionRef fromGen source) sourceIndex)
    (Creation.WindowSlot (G.SessionRef toGen destination) destinationIndex) =
  mutateTargets options server [fromGen, toGen]
    (Command.SwapWindow source sourceIndex destination destinationIndex)

-- | Remove a session from this Server generation. A window linked from
-- another session survives. Use 'killSessionWith' to choose a deadline.
killSession :: Server -> SessionRef -> IO ()
killSession = killSessionWith defaultMutationOptions

-- | 'killSession' with an explicit deadline. tmux may exit when its last
-- session closes. Observe the daemon separately.
killSessionWith :: MutationOptions -> Server -> SessionRef -> IO ()
killSessionWith options server (G.SessionRef generation ident) =
  mutate options server generation (Command.KillSession ident)

-- | Remove a physical window across all its links. tmux closes sessions
-- left without windows. Use 'killWindowWith' to choose a deadline.
killWindow :: Server -> WindowRef -> IO ()
killWindow = killWindowWith defaultMutationOptions

-- | 'killWindow' with an explicit deadline. Missing windows raise
-- 'MutationRejected'. Foreign and offline references raise 'InvalidTarget'.
killWindowWith :: MutationOptions -> Server -> WindowRef -> IO ()
killWindowWith options server (G.WindowRef generation ident) =
  mutate options server generation (Command.KillWindow ident)

-- | Remove one physical pane. Removing the last pane also closes its
-- window. Use 'killPaneWith' to choose a deadline.
killPane :: Server -> PaneRef -> IO ()
killPane = killPaneWith defaultMutationOptions

-- | 'killPane' with an explicit deadline. Success confirms the native
-- removal command. Observe descendant process exit separately.
killPaneWith :: MutationOptions -> Server -> PaneRef -> IO ()
killPaneWith options server (G.PaneRef generation ident) =
  mutate options server generation (Command.KillPane ident)

-- | Metadata for one named tmux paste buffer returned by 'listBuffers'.
data BufferInfo = BufferInfo
  { bufferName :: !ByteString
  , bufferSize :: !Integer
  , bufferCreated :: !Integer
  }
  deriving stock (Eq, Show)

-- | Load up to 64 KiB of raw bytes into an exact named tmux buffer. NUL
-- and invalid UTF-8 are data. Empty input leaves the existing buffer alone.
loadBuffer :: Server -> ByteString -> ByteString -> IO ()
loadBuffer = loadBufferWith defaultMutationOptions

-- | 'loadBuffer' with an explicit deadline.
loadBufferWith :: MutationOptions -> Server -> ByteString -> ByteString -> IO ()
loadBufferWith options server@(Server runtime handle executable _ _ _) name bytes = operational $ do
  checkTarget server (serverGeneration server)
  when (Bytes.length bytes > Buffer.byteLimit) (throwIO (BufferTooLarge Buffer.byteLimit))
  duration <- mutationDuration options
  M.performRequests duration runtime handle $ \remaining await ->
    Buffer.withInput bytes $ \file -> do
      left <- remaining
      await (R.mutateWith P.defaultHooks left runtime handle executable (Command.LoadBuffer name file))
        >>= M.checkMutationReply

-- | Read up to 64 KiB of the exact named buffer, preserving trailing line
-- feeds and arbitrary bytes. An oversized buffer raises 'BufferTooLarge'.
-- A missing buffer raises 'MutationRejected'. Hooks do not supply buffer data.
readBuffer :: Server -> ByteString -> IO ByteString
readBuffer server@(Server runtime handle executable duration _ _) name = operational $ do
  checkTarget server (serverGeneration server)
  M.performRequests duration runtime handle $ \remaining await ->
    R.withReadBudget runtime (fromIntegral (2 * Buffer.byteLimit + 8192)) $ do
      result <- Buffer.readOutput $ \pipe -> do
        left <- remaining
        await (R.mutateWith P.defaultHooks left runtime handle executable (Command.SaveBuffer name pipe))
          >>= M.checkMutationReply
      maybe (throwIO (BufferTooLarge Buffer.byteLimit)) pure result

-- | List named tmux paste buffers with their size and creation timestamp.
-- Replies are bounded to 64 KiB.
listBuffers :: Server -> IO [BufferInfo]
listBuffers server@(Server runtime handle executable duration _ _) = operational $ do
  checkTarget server (serverGeneration server)
  reply <- C.captureListBuffersWith runtime handle executable duration
  case reply of
    Command.ControlData bytes -> either (throwIO . InvalidObservation) pure (parseBufferListing bytes)
    Command.ControlDataExceedsLimit -> throwIO (BufferTooLarge Command.settingReadLimit)
    Command.ControlDataHookFailed diagnostic -> throwIO (MutationAppliedWithErrors diagnostic)
    Command.ControlDataRejected diagnostic -> throwIO (MutationRejected diagnostic)

parseBufferListing :: ByteString -> Either ObservationProblem [BufferInfo]
parseBufferListing raw
  | Bytes.null raw = Right []
  | otherwise = do
      trimmed <- maybe (Left InvalidBufferListing) Right (Bytes.stripSuffix "\n" raw)
      traverse parseLine (Bytes.split 10 trimmed)
  where
    parseLine line = do
      let (sizeBytes, afterSize) = Bytes.break (== 32) line
      rest1 <- maybe (Left InvalidBufferListing) Right (Bytes.stripPrefix " " afterSize)
      let (createdBytes, afterCreated) = Bytes.break (== 32) rest1
      name <- maybe (Left InvalidBufferListing) Right (Bytes.stripPrefix " " afterCreated)
      size <- parseNonNeg sizeBytes
      created <- parseNonNeg createdBytes
      if Bytes.null name then Left InvalidBufferListing else Right (BufferInfo name size created)
    parseNonNeg bytes
      | Just (first, _) <- Bytes.uncons bytes
      , bytes == "0" || first /= 48
      , Bytes.all (\b -> b >= 48 && b <= 57) bytes
      , Just (value, "") <- Ascii.readInteger bytes
      , value >= 0 = Right value
      | otherwise = Left InvalidBufferListing

-- | Delete an exact named paste buffer. Requires tmux 3.4 or newer
-- ('LibTmux.Capabilities.ExactBufferDelete'); older releases fall back to
-- deleting the top buffer when the requested name is absent.
deleteBuffer :: Server -> ByteString -> IO ()
deleteBuffer = deleteBufferWith defaultMutationOptions

-- | 'deleteBuffer' with an explicit deadline.
deleteBufferWith :: MutationOptions -> Server -> ByteString -> IO ()
deleteBufferWith options server name = operational $ do
  checkTarget server (serverGeneration server)
  either throwIO pure (Capabilities.requireCapability (serverCapabilities server) Capabilities.ExactBufferDelete)
  mutate options server (serverGeneration server) (Command.DeleteBuffer name)

-- | Paste the current bytes of a named buffer into the exact pane. The
-- newline policy controls line feeds. Observe the pane separately for proof
-- of application input or output.
pasteBuffer :: Server -> PaneRef -> ByteString -> PasteNewlines -> IO ()
pasteBuffer = pasteBufferWith defaultMutationOptions

-- | 'pasteBuffer' with an explicit deadline. Availability of the native raw
-- byte flag comes from the pinned daemon's capabilities.
pasteBufferWith :: MutationOptions -> Server -> PaneRef -> ByteString -> PasteNewlines -> IO ()
pasteBufferWith options server (G.PaneRef generation pane) name newlines =
  let rawFlag = Capabilities.supports (serverCapabilities server) Capabilities.RawBufferPasteFlag
  in mutate options server generation (Command.PasteBuffer pane name newlines rawFlag)

-- | Input to an exact pane. Literal text bypasses key-name lookup.
-- 'NamedKeys' accepts tmux key names such as @Enter@ or @C-c@ in order.
-- The type omits a Show instance so logging does not disclose pane input.
data PaneInput
  = LiteralText !Text.Text
  | NamedKeys !(NonEmpty Text.Text)
  deriving stock (Eq)

-- | Send literal text or named keys to a pane from this Server generation.
-- The command never appends Enter. Success confirms tmux processed the
-- request. Application response can be observed separately.
sendKeys :: Server -> PaneRef -> PaneInput -> IO ()
sendKeys = sendKeysWith defaultMutationOptions

-- | 'sendKeys' with one deadline for validation, submission and completion.
-- tmux validates every key name before input is sent. An invalid name raises
-- 'InvalidMutationArgument' without typing any part of the sequence.
sendKeysWith :: MutationOptions -> Server -> PaneRef -> PaneInput -> IO ()
sendKeysWith options server (G.PaneRef generation ident) input =
  mutate options server generation $ case input of
    LiteralText text -> Command.SendPaneText ident text
    NamedKeys names -> Command.SendPaneKeys ident names

-- | A detached pane observation. It retains its target, range and rendering
-- with the text. Use 'paneText' to read the content.
data PaneText = PaneText !PaneRef !PaneCaptureOptions !Text.Text
  deriving stock (Eq)

-- | Read the pane's visible rows or an explicit range from the pinned daemon.
-- Blank rows and line endings are retained. ANSI rendering uses tmux's
-- escape sequences. The Server capture deadline covers the request.
-- Oversized text raises 'PaneTextTooLarge'. A missing target raises
-- 'PaneCaptureRejected'. A failed after-hook raises 'PaneCaptureHookFailed'.
-- Earlier captures stay readable.
capturePane :: Server -> PaneRef -> PaneCaptureOptions -> IO PaneText
capturePane server@(Server runtime handle executable duration _ _) pane@(G.PaneRef generation ident) options =
  operational $ do
    checkTarget server generation
    (_, _, reply) <- paneCaptureErrors options
      (C.capturePaneWith runtime handle executable duration ident options)
    PaneText pane options <$> decodePaneText options reply

paneCaptureErrors :: PaneCaptureOptions -> IO a -> IO a
paneCaptureErrors options action = catchNoPropagate action $ \original@(ExceptionWithContext context problem) ->
  case problem of
    R.InvalidCommandOperands invalid ->
      rethrowIO (ExceptionWithContext context (InvalidConfiguration (InvalidReadArgument invalid)))
    R.InvalidCommandReply Command.ReplyTooLarge ->
      rethrowIO (ExceptionWithContext context (PaneTextTooLarge options.byteLimit))
    _ -> rethrowIO original

decodePaneText :: PaneCaptureOptions -> Command.ControlDataReply -> IO Text.Text
decodePaneText options = \case
  Command.ControlDataExceedsLimit -> throwIO (PaneTextTooLarge options.byteLimit)
  Command.ControlDataHookFailed diagnostic -> throwIO (PaneCaptureHookFailed diagnostic)
  Command.ControlDataRejected diagnostic -> throwIO (PaneCaptureRejected diagnostic)
  Command.ControlData bytes ->
    either (const (throwIO (InvalidObservation PaneTextInvalidUtf8)))
      pure (Utf8.decodeUtf8' bytes)

-- | Read the captured Unicode text without contacting tmux.
paneText :: PaneText -> Text.Text
paneText (PaneText _ _ text) = text
