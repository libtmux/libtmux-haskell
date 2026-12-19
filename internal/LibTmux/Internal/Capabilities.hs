-- | Internal daemon-capability registry shared across "LibTmux.Options",
-- "LibTmux.Internal.Scope", and the public "LibTmux.Capabilities" module.
module LibTmux.Internal.Capabilities
  ( Capability (..), CapabilityInfo (..), CapabilityHandling (..)
  , Capabilities
  , capabilitiesFor, daemonVersion, capabilityInfo, capabilityRegistry
  , supports, breakPaneDefaultNameQuirk, capabilityManifest, haskellCapabilityManifest
  ) where

import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Text qualified as Text
import LibTmux.Internal.Version (TmuxVersion, mkRelease, renderVersion)

-- | Individually discoverable daemon operations and command flags.
data Capability
  = ManagedPrograms | ProgramInput | RenderedScreen | ProgramExitEvents | RawBufferPasteFlag
  | ExactBufferDelete | ControlNotifications
  deriving stock (Eq, Ord, Enum, Bounded, Show)

-- | Refuse the operation or use an older native behavior below its floor.
data CapabilityHandling = Refuse | Fallback
  deriving stock (Eq, Show)

-- | One canonical feature requirement and its behavior below 'since'.
data CapabilityInfo = CapabilityInfo
  { capability :: !Capability
  , identifier :: !Text
  , since :: !TmuxVersion
  , handling :: !CapabilityHandling
  , apis :: ![Text]
  , commands :: ![Text]
  }
  deriving stock (Eq, Show)

-- | A release supplied by the caller, or observed from the pinned daemon by
-- 'LibTmux.Server.serverCapabilities'. A client executable's release is irrelevant.
newtype Capabilities = Capabilities TmuxVersion
  deriving stock (Eq, Show)

-- | Evaluate the registry against a supplied version without external effects.
capabilitiesFor :: TmuxVersion -> Capabilities
capabilitiesFor = Capabilities

-- | The release against which these capabilities were evaluated.
daemonVersion :: Capabilities -> TmuxVersion
daemonVersion (Capabilities version) = version

-- | The daemon-dependent requirements read by runtime gates. Program input
-- and screen observation share the program lifetime contract, which requires
-- tmux 3.8 event waits.
capabilityRegistry :: [CapabilityInfo]
capabilityRegistry = map capabilityInfo [minBound .. maxBound]

-- | The authoritative requirement for an operation.
capabilityInfo :: Capability -> CapabilityInfo
capabilityInfo = fst . registryEntry

registryEntry :: Capability -> (CapabilityInfo, Maybe Text)
registryEntry selected = case selected of
  ManagedPrograms -> program "program-execution" ["withProgram", "runProgram", "terminateProgram"] ["new-session", "wait-for -E"]
  ProgramInput -> program "program-input" ["sendProgramInput"] ["send-keys -H", "wait-for -E"]
  RenderedScreen -> program "program-screen" ["readProgramScreen"] ["capture-pane", "save-buffer", "wait-for -E"]
  ProgramExitEvents -> program "program-exit" ["waitProgram", "waitProgramFor"] ["wait-for -E", "pane-died", "window-unlinked", "window-layout-changed"]
  RawBufferPasteFlag -> entry "paste-buffer-no-vis" (mkRelease 3 7 Nothing) Fallback ["pasteBuffer", "pasteBufferWith"] ["paste-buffer -S"]
  ExactBufferDelete -> entry "exact-buffer-delete" (mkRelease 3 4 Nothing) Refuse ["deleteBuffer", "deleteBufferWith"] ["delete-buffer -b"]
  ControlNotifications -> entry "control-notifications" (mkRelease 3 2 Nothing) Refuse ["withControl", "waitForPane", "waitForPaneState"] ["attach-session -f"]
  where
    program key = entry key (mkRelease 3 8 Nothing) Refuse
    entry key minimumRelease policy publicApis nativeCommands =
      (CapabilityInfo selected key minimumRelease policy publicApis nativeCommands, Nothing)

-- | Whether this complete operation is available. This is a version check;
-- host process-group support and endpoint liveness are checked separately.
supports :: Capabilities -> Capability -> Bool
supports available selected = daemonVersion available >= (capabilityInfo selected).since

-- | tmux 3.7 has an inverted default window-name check in @break-pane@, so
-- compilation omits @-n pane@ when @window_panes == 1@ and passes @-n pane@
-- when @window_panes /= 1@.
breakPaneDefaultNameQuirk :: Capabilities -> Bool
breakPaneDefaultNameQuirk available =
  daemonVersion available == mkRelease 3 7 Nothing

-- | The shared @libtmux-capabilities/1@ projection of the runtime registry.
-- Its vocabulary currently names none of this port's gated operations, so
-- both claim arrays are empty. 'capabilityRegistry' still reports every
-- Haskell operation and 'supports' checks the connected daemon's release.
-- The unit suite checks the packaged @capabilities.json@ against this value.
capabilityManifest :: Text
capabilityManifest = "{\n  \"schema\": \"libtmux-capabilities/1\",\n  \"port\": \"haskell\",\n"
  <> "  \"floor\": {\"minimum\": \"3.3a\"},\n  \"capabilities\": ["
  <> Text.intercalate ", " shared <> "],\n  \"workarounds\": []\n}\n"
  where
    shared = mapMaybe (snd . registryEntry . (.capability)) capabilityRegistry

-- | Machine-readable JSON projection of the complete Haskell capability
-- registry and release quirks. Unlike 'capabilityManifest' (the shared
-- @libtmux-capabilities/1@ projection), this lists every gated Haskell
-- operation. The unit suite verifies @docs/capabilities-haskell.json@ matches
-- this value byte for byte.
haskellCapabilityManifest :: Text
haskellCapabilityManifest = Text.unlines
  [ "{"
  , "  \"schema\": \"libtmux-haskell.capabilities/1\","
  , "  \"port\": \"haskell\","
  , "  \"floor\": \"3.3a\","
  , "  \"capabilities\": ["
  , Text.intercalate ",\n" (map renderCapability capabilityRegistry)
  , "  ],"
  , "  \"quirks\": ["
  , "    {"
  , "      \"identifier\": \"break-pane-default-name\","
  , "      \"versions\": [\"3.7\"],"
  , "      \"predicate\": \"breakPaneDefaultNameQuirk\","
  , "      \"note\": \"tmux 3.7 has an inverted default window-name check in break-pane; compilation omits -n pane when window_panes == 1 and passes -n pane when window_panes /= 1\""
  , "    }"
  , "  ]"
  , "}"
  ]
  where
    quote value = "\"" <> Text.replace "\\" "\\\\" (Text.replace "\"" "\\\"" value) <> "\""
    array values = "[" <> Text.intercalate ", " (map quote values) <> "]"
    handlingText Refuse = "refuse"
    handlingText Fallback = "fallback"
    renderCapability info = Text.intercalate "\n"
      [ "    {"
      , "      \"identifier\": " <> quote info.identifier <> ","
      , "      \"since\": " <> quote (renderVersion info.since) <> ","
      , "      \"handling\": " <> quote (handlingText info.handling) <> ","
      , "      \"apis\": " <> array info.apis <> ","
      , "      \"commands\": " <> array info.commands
      , "    }"
      ]
