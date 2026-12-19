-- | Capture tmux state in IO and process detached observations with ordinary
-- Haskell collections. Start a private daemon with 'withOwnedServer' or
-- borrow one with 'withServer'. Navigation and field access from
-- "LibTmux.Snapshot" perform no external operations.
-- 'renameSession', 'renameWindow' and 'setPaneTitle' act on explicit references
-- in IO; detached observations change only when acquired again with 'capture'.
-- 'createSession', 'createWindow' and 'splitPane' return historical identities;
-- "LibTmux.Creation" describes their options and explicit link context.
-- 'lookupPaneOccurrence' resolves that context for 'movePane', 'joinPane'
-- and 'breakPane'. Capture again to confirm the pane's placement.
-- 'resizePane' and 'resizeWindow' request absolute cells through checked
-- 'Resize' values. Capture again for actual geometry.
--
-- "LibTmux.Server" documents scopes. Import "LibTmux.Recovery" to inspect
-- and resume retained operations. Typed IDs,
-- checked dimensions and release admission have their own pure modules.
-- "LibTmux.Query" provides qualified typed descriptions over the same
-- snapshots; query source names are separate from collection access here.
module LibTmux
  ( module LibTmux.Capabilities
  , module LibTmux.Control
  , module LibTmux.Creation
  , module LibTmux.Server
  , module LibTmux.Program
  , module LibTmux.Snapshot
  , module LibTmux.Environment
  , DomainError (..), ToDomainError (..), liftDomain
  , module LibTmux.Id
  , module LibTmux.Options
  , module LibTmux.Pane
  , module LibTmux.Value
  , module LibTmux.Version
  ) where

import LibTmux.Capabilities
import LibTmux.Control
import LibTmux.Creation
import LibTmux.Environment
import LibTmux.Error (DomainError (..), ToDomainError (..), liftDomain)
import LibTmux.Id
import LibTmux.Options
import LibTmux.Pane
import LibTmux.Server
import LibTmux.Program
  ( Program, ProgramOptions, programOptions
  , ProgramExit (..), StartFailure (..), StartPhase (..)
  , ProgramScreen (..), ProgramResult (..), ProgramError (..)
  , sendProgramInput, readProgramScreen, waitProgram, waitProgramFor, terminateProgram
  )
import LibTmux.Snapshot
import LibTmux.Value
import LibTmux.Version
