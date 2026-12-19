-- | Start, observe and change a tmux daemon through a scoped handle.
--
-- A t'Server' represents one adoption of one endpoint. 'withOwnedServer'
-- starts and retires a private daemon. 'withServer' borrows a daemon and
-- releases its socket pin, native command clients and cleanup workers when
-- the scope closes. The tmux noun @Client@ refers to detached observations in
-- "LibTmux.Snapshot".
-- 'withRuntime' and 'withServerIn' give several handles shared resource limits
-- and independent Server scopes.
--
-- 'capture' returns fully decoded, validated values. Field access and graph
-- navigation are pure. Captures use an observation interval, not an atomic
-- transaction over tmux and operating-system state.
-- 'createSession', 'createWindow' and 'splitPane' return historical identities.
-- 'renameSession', 'renameWindow' and 'setPaneTitle' update generation-bound
-- targets. 'killServer', 'killSession', 'killWindow' and 'killPane' retire
-- their targets. Capture again to observe their effects.
--
-- Operational failures use t'TmuxException', which includes
-- t'LibTmux.Control.ControlError', t'LibTmux.Program.ProgramError' and
-- t'LibTmux.Capabilities.CapabilityError' as subtypes. 'tryTmux' catches the
-- whole hierarchy; see "LibTmux.Error" for the unified exception view and the
-- pure t'LibTmux.Error.DomainError' adapter.
-- Cancellation and callback failures keep their original exception class.
-- Use "LibTmux.Recovery" to inspect retained owners after incomplete cleanup.
module LibTmux.Server
  ( -- * Open and observe
    Server, ServerConfig (..), serverConfig, serverConfigFromText, serverConfigFromEnv
  , withServer, capture, serverGeneration, serverCapabilities
  , withControl
  , OwnedServerConfig (..), defaultOwnedServerConfig, withOwnedServer
    -- * Mutation deadlines
  , MutationOptions (..), defaultMutationOptions
    -- * Raw command execution
  , RawCommandOptions (..), defaultRawCommandOptions, runCommand, runCommandWith
    -- * Session, window and pane creation
  , createSession, createSessionWith
  , createWindow, createWindowWith, splitPane, splitPaneWith, splitOccurrence, splitOccurrenceWith
    -- * Owned terminal applications
  , withProgram, runProgram
    -- * Rename and title
  , renameSession, renameSessionWith, renameWindow, renameWindowWith, setPaneTitle, setPaneTitleWith
    -- * Environment
  , getEnvironment, setEnvironment, setEnvironmentWith
  , markEnvironmentRemoved, markEnvironmentRemovedWith, unsetEnvironment, unsetEnvironmentWith
    -- * Option and hook stores
  , readOption, setOption, setOptionWith, unsetOption, unsetOptionWith
  , readTypedOption, setTypedOption, setTypedOptionWith, unsetTypedOption, unsetTypedOptionWith
  , readOptionArray, setOptionArrayIndex, setOptionArrayIndexWith
  , appendOptionArray, appendOptionArrayWith
  , unsetOptionArrayIndex, unsetOptionArrayIndexWith
  , readHook, setHook, setHookWith, unsetHook, unsetHookWith
    -- * Window links, selection and layout
  , linkWindow, linkWindowWith, unlinkWindow, unlinkWindowWith
  , selectWindowLink, selectWindowLinkWith, selectLink, selectLinkWith
  , selectExactPane, selectExactPaneWith, selectOccurrence, selectOccurrenceWith
  , NamedLayout (..), selectLayout, selectLayoutWith
    -- * Pane relocation and swapping
  , movePane, movePaneWith, joinPane, joinPaneWith, breakPane, breakPaneWith
  , swapPane, swapPaneWith, swapWindow, swapWindowWith
    -- * Absolute and relative geometry
  , resizePane, resizePaneWith, resizePaneRelative, resizePaneRelativeWith
  , togglePaneZoom, togglePaneZoomWith
  , resizeWindow, resizeWindowWith
    -- * Remove a target
  , killServer, killSession, killSessionWith, killWindow, killWindowWith, killPane, killPaneWith
    -- * Named paste buffers
  , BufferInfo (..), loadBuffer, loadBufferWith, readBuffer, listBuffers
  , deleteBuffer, deleteBufferWith, pasteBuffer, pasteBufferWith
    -- * Pane input
  , PaneInput (..), sendKeys, sendKeysWith
    -- * Pane text
  , PaneText, capturePane, paneText
  , PaneWaitOptions (..), defaultPaneWait, PaneMatch (..), PaneWaitResult (..), waitForText
    -- * Pane state
  , PaneState (..), PaneStateWaitOptions (..), defaultPaneStateWait
  , PaneStateWaitResult (..), waitForPane, waitForPaneState
    -- * Shared ownership
  , Runtime, withRuntime, withServerIn
    -- * Operational failures
  , TmuxException (..), ConfigurationProblem (..), TimeoutKind (..), ObservationProblem (..)
  , ArgumentError (..), tryTmux
  ) where

import LibTmux.Internal.Command (ArgumentError (..), NamedLayout (..))
import LibTmux.Internal.Scope
  ( ConfigurationProblem (..), ObservationProblem (..), TimeoutKind (..), TmuxException (..) )
import LibTmux.Internal.Server.Core
  ( MutationOptions (..), OwnedServerConfig (..), RawCommandOptions (..)
  , Runtime, Server, ServerConfig (..)
  , capture, defaultMutationOptions, defaultOwnedServerConfig, defaultRawCommandOptions
  , killServer, runCommand, runCommandWith, runProgram
  , serverCapabilities, serverConfig, serverConfigFromEnv, serverConfigFromText, serverGeneration, tryTmux
  , withControl, withOwnedServer, withProgram, withRuntime, withServer, withServerIn
  )
import LibTmux.Internal.Server.PaneOps
  ( BufferInfo (..), PaneInput (..), PaneText
  , breakPane, breakPaneWith, capturePane
  , createSession, createSessionWith, createWindow, createWindowWith
  , deleteBuffer, deleteBufferWith
  , joinPane, joinPaneWith
  , killPane, killPaneWith, killSession, killSessionWith, killWindow, killWindowWith
  , linkWindow, linkWindowWith, listBuffers, loadBuffer, loadBufferWith
  , movePane, movePaneWith, paneText, pasteBuffer, pasteBufferWith, readBuffer
  , renameSession, renameSessionWith, renameWindow, renameWindowWith
  , resizePane, resizePaneRelative, resizePaneRelativeWith, resizePaneWith
  , resizeWindow, resizeWindowWith
  , selectExactPane, selectExactPaneWith, selectLayout, selectLayoutWith, selectLink, selectLinkWith
  , selectOccurrence, selectOccurrenceWith
  , selectWindowLink, selectWindowLinkWith, sendKeys, sendKeysWith, setPaneTitle, setPaneTitleWith
  , splitOccurrence, splitOccurrenceWith, splitPane, splitPaneWith, swapPane, swapPaneWith, swapWindow, swapWindowWith
  , togglePaneZoom, togglePaneZoomWith, unlinkWindow, unlinkWindowWith
  )
import LibTmux.Internal.Server.Settings
  ( appendOptionArray, appendOptionArrayWith
  , getEnvironment, markEnvironmentRemoved, markEnvironmentRemovedWith
  , readHook, readOption, readOptionArray, readTypedOption
  , setEnvironment, setEnvironmentWith, setHook, setHookWith
  , setOption, setOptionArrayIndex, setOptionArrayIndexWith, setOptionWith
  , setTypedOption, setTypedOptionWith
  , unsetEnvironment, unsetEnvironmentWith, unsetHook, unsetHookWith
  , unsetOption, unsetOptionArrayIndex, unsetOptionArrayIndexWith, unsetOptionWith
  , unsetTypedOption, unsetTypedOptionWith
  )
import LibTmux.Internal.Server.Wait
  ( PaneMatch (..), PaneState (..), PaneStateWaitOptions (..), PaneStateWaitResult (..)
  , PaneWaitOptions (..), PaneWaitResult (..)
  , defaultPaneStateWait, defaultPaneWait, waitForPane, waitForPaneState, waitForText
  )
