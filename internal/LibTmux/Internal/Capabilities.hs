-- | Internal daemon-capability registry shared across "LibTmux.Options",
-- "LibTmux.Internal.Scope", and the public "LibTmux.Capabilities" module.
module LibTmux.Internal.Capabilities
  ( Capability (..), CapabilityInfo (..), CapabilityHandling (..)
  , Capabilities
  , capabilitiesFor, daemonVersion, capabilityInfo, capabilityRegistry
  , supports, breakPaneDefaultNameQuirk, capabilityManifest, haskellCapabilityManifest
  , quote
  ) where

import Data.Text (Text)
import Data.Text qualified as Text
import LibTmux.Internal.Version (TmuxVersion, mkRelease, renderVersion)
import Numeric (showHex)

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
capabilityInfo selected = case selected of
  ManagedPrograms -> program "program-execution" ["withProgram", "runProgram", "terminateProgram"] ["new-session", "wait-for -E"]
  ProgramInput -> program "program-input" ["sendProgramInput"] ["send-keys -H", "wait-for -E"]
  RenderedScreen -> program "program-screen" ["readProgramScreen"] ["capture-pane", "save-buffer", "wait-for -E"]
  ProgramExitEvents -> program "program-exit" ["waitProgram", "waitProgramFor"] ["wait-for -E", "pane-died", "window-unlinked", "window-layout-changed"]
  RawBufferPasteFlag -> entry "paste-buffer-no-vis" (mkRelease 3 7 Nothing) Fallback ["pasteBuffer", "pasteBufferWith"] ["paste-buffer -S"]
  ExactBufferDelete -> entry "exact-buffer-delete" (mkRelease 3 4 Nothing) Refuse ["deleteBuffer", "deleteBufferWith"] ["delete-buffer -b"]
  ControlNotifications -> entry "control-notifications" (mkRelease 3 2 Nothing) Refuse ["withControl", "waitForPane", "waitForPaneState"] ["attach-session -f"]
  where
    program key = entry key (mkRelease 3 8 Nothing) Refuse
    entry = CapabilityInfo selected

-- | One claim in the shared @libtmux-capabilities/1@ vocabulary. Its fields
-- carry a prefix because Haddock cannot link a field name that two records
-- in one module share, and the 'CapabilityInfo' documentation links its own.
data SharedClaim = SharedClaim
  { claimId :: !Text
  , claimName :: !Text
  , claimSummary :: !Text
  , claimSince :: !TmuxVersion
  , claimHandling :: !CapabilityHandling
  , claimError :: !Text
  , claimApis :: ![Text]
  , claimCommands :: ![(Text, [Text])]
  }

-- | The shared claims this port publishes. Each takes its release and
-- handling from the registry rows its refusals read, so a claim cannot name
-- another release than the one the library checks.
sharedClaims :: [SharedClaim]
sharedClaims =
  [ claimed "program-argv" "Literal program arguments"
      "Start a program from an executable and literal arguments, a lone executable included, with no shell reading them. Requires tmux 3.8, local Linux 6.9 process-group pidfds (LibTmux.Program.ProgramHostUnsupported), procfs, and Bash (LibTmux.Program.ProgramBootstrapUnavailable)."
      ManagedPrograms []
      ["LibTmux.Program.programOptions", "LibTmux.Server.withProgram", "LibTmux.Server.runProgram"]
      [("new-session", [])]
  , gated "program-owned" "Owned programs"
      "Run a program in a session the call creates, wait for its exit status or signal, read a bounded screen, end it on request and remove only what the call created. Requires tmux 3.8, local Linux 6.9 process-group pidfds (LibTmux.Program.ProgramHostUnsupported), procfs, and Bash (LibTmux.Program.ProgramBootstrapUnavailable)."
      ManagedPrograms [ProgramInput, RenderedScreen, ProgramExitEvents]
      [("wait-for", ["-E", "-F", "-l", "-w"])]
  , gated "pane-exit-event" "Pane exit events"
      "Wait for an owned program's pane to exit through an event waiter armed before the program starts, with no timer and no hook. Requires an owned program started on tmux 3.8 with local Linux 6.9 process-group pidfds (LibTmux.Program.ProgramHostUnsupported), procfs, and Bash (LibTmux.Program.ProgramBootstrapUnavailable)."
      ProgramExitEvents [] [("wait-for", ["-E", "-F", "-l"])]
  ]
  where
    -- A claim that lists every operation of its registry rows.
    gated key title sentence primary others = claimed key title sentence primary others
      (concatMap (map exported . (.apis) . capabilityInfo) (primary : others))
    claimed key title sentence primary others =
      let info = capabilityInfo primary
      in SharedClaim key title sentence (foldr (max . (.since) . capabilityInfo) info.since others)
           info.handling "LibTmux.Capabilities.CapabilityUnavailable"
    -- Registry rows name an operation alone; the shared manifest adds the
    -- module that exports it.
    exported operation
      | operation `elem` ["withProgram", "runProgram"] = "LibTmux.Server." <> operation
      | otherwise = "LibTmux.Program." <> operation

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

-- | The shared @libtmux-capabilities/1@ manifest: the admission floor and
-- this port's claims in that vocabulary. 'capabilityRegistry' reports every
-- Haskell operation, including the ones the shared vocabulary does not name,
-- and 'supports' checks the connected daemon's release. The unit suite checks
-- the packaged @capabilities.json@ against this value byte for byte.
capabilityManifest :: Text
capabilityManifest = Text.unlines
  [ "{"
  , "  \"schema\": \"libtmux-capabilities/1\","
  , "  \"port\": \"haskell\","
  , "  \"floor\": {\"minimum\": \"3.3a\"},"
  , "  \"capabilities\": ["
  , Text.intercalate ",\n" (map renderClaim sharedClaims)
  , "  ],"
  , "  \"workarounds\": []"
  , "}"
  ]
  where
    renderClaim claim = Text.intercalate "\n"
      [ "    {"
      , "      \"id\": " <> quote claim.claimId <> ","
      , "      \"name\": " <> quote claim.claimName <> ","
      , "      \"summary\": " <> quote claim.claimSummary <> ","
      , "      \"since\": " <> quote (renderVersion claim.claimSince) <> ","
      , "      \"handling\": " <> quote (handlingText claim.claimHandling) <> ","
      , "      \"error\": " <> quote claim.claimError <> ","
      , "      \"apis\": " <> array claim.claimApis <> ","
      , "      \"commands\": [" <> Text.intercalate ", " (map renderCommand claim.claimCommands) <> "]"
      , "    }"
      ]
    renderCommand (command, flags) = "{\"command\": " <> quote command
      <> (if null flags then "" else ", \"flags\": " <> array flags) <> "}"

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
    renderCapability info = Text.intercalate "\n"
      [ "    {"
      , "      \"identifier\": " <> quote info.identifier <> ","
      , "      \"since\": " <> quote (renderVersion info.since) <> ","
      , "      \"handling\": " <> quote (handlingText info.handling) <> ","
      , "      \"apis\": " <> array info.apis <> ","
      , "      \"commands\": " <> array info.commands
      , "    }"
      ]

-- | A JSON string. The quotation mark, the backslash and every character
-- below U+0020 are escaped, each once.
quote :: Text -> Text
quote value = "\"" <> Text.concatMap escape value <> "\""
  where
    escape character
      | character == '"' = "\\\""
      | character == '\\' = "\\\\"
      | character == '\n' = "\\n"
      | character < ' ' = "\\u" <> Text.justifyRight 4 '0' (Text.pack (showHex (fromEnum character) ""))
      | otherwise = Text.singleton character

array :: [Text] -> Text
array values = "[" <> Text.intercalate ", " (map quote values) <> "]"

handlingText :: CapabilityHandling -> Text
handlingText Refuse = "refuse"
handlingText Fallback = "fallback"
