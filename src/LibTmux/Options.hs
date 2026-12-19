{-# LANGUAGE RoleAnnotations #-}
-- | Discover options and hooks from tmux's released option tables, and target
-- built-in options with compile-time scope and value types.
-- Use 'LibTmux.Server.serverCapabilities' for the connected daemon.
module LibTmux.Options
  ( OptionScope (..), OptionKind (..), OptionShape (..)
  , OptionInfo (..), HookInfo (..)
  , knownOptions, lookupOption, knownHooks, lookupHook
  , OptionTarget (..), OptionLookup (..), OptionValue (..), OptionError (..)
    -- * Typed option tokens
  , ServerOnly, SessionOnly, WindowOnly, WindowOrPane, AnyOptionScope
  , OptionChoice (..), OptionKey, optionKeyName
  , encodeTypedOption, decodeTypedOption
  , ServerStore (..), SessionStore (..), WindowStore (..), PaneStore (..)
  , OptionTargetFor (..)
  , userOption
    -- * Built-in server options
  , optBufferLimit, optDefaultTerminal, optEscapeTime, optFocusEvents
    -- * Built-in session options
  , optBaseIndex, optHistoryLimit, optMouse, optRenumberWindows
  , optStatusLeft, optStatusRight, optStatusPosition, optStatus
  , optDetachOnDestroy
    -- * Built-in window options
  , optAggressiveResize, optAutomaticRename, optModeKeys, optPaneBaseIndex
    -- * Built-in window and pane options
  , optAllowRename, optRemainOnExit, optSynchronizePanes
  ) where

import Data.ByteString (ByteString)
import Data.Char (isAlphaNum, isAscii)
import Data.Int (Int64)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Text qualified as Text
import LibTmux.Internal.Capabilities (Capabilities, daemonVersion)
import LibTmux.Internal.OptionTable
  ( Definition (..), OptionScope (..), OptionKind (..), OptionShape (..), definitions )
import LibTmux.Snapshot (PaneRef, SessionRef, WindowRef)
import LibTmux.Version (TmuxVersion, parseVersion)

-- | The definition in the selected release. 'optionSince' is the first
-- qualified release of the current availability period.
data OptionInfo = OptionInfo
  { optionName :: !Text
  , optionKind :: !OptionKind
  , optionScopes :: ![OptionScope]
  , optionShape :: !OptionShape
  , optionChoices :: ![Text]
  , optionSince :: !TmuxVersion
  }
  deriving stock (Eq, Show)

-- | An event with native command-array storage and its permitted scopes.
data HookInfo = HookInfo
  { hookName :: !Text
  , hookScopes :: ![OptionScope]
  , hookSince :: !TmuxVersion
  }
  deriving stock (Eq, Show)

-- | A store selected explicitly for option and hook operations. A window's
-- options belong to the physical window and are shared by all of its links.
-- There is no global pane store. Hooks do not use 'ServerOptions'.
data OptionTarget
  = ServerOptions
  | GlobalSessionOptions
  | SessionOptionsAt !SessionRef
  | GlobalWindowOptions
  | WindowOptionsAt !WindowRef
  | PaneOptionsAt !PaneRef
  deriving stock (Eq, Show)

-- | Read the selected store, or follow its native inheritance chain.
data OptionLookup = LocalOption | EffectiveOption
  deriving stock (Eq, Show)

-- | A scalar value checked against its native definition. Strings are
-- literal bytes. Keys, colours, styles and commands use tmux spelling.
-- Replies contain the spelling tmux reports, which may normalize supplied
-- values. Read values omit a Show instance to avoid logging stored strings.
data OptionValue
  = StringValue !ByteString
  | NumberValue !Int64
  | KeyValue !ByteString
  | ColourValue !ByteString
  | FlagValue !Bool
  | ChoiceValue !Text
  | CommandValue !ByteString
  | StyleValue !ByteString
  | ColourStringValue !ByteString
  deriving stock (Eq)

-- | Refusal before an option or hook command is admitted.
data OptionError
  = UnknownOption !Text
  | ExpectedScalarOption !Text
  | ExpectedArrayOption !Text
  | UnknownHook !Text
  | WrongSettingScope !Text !OptionScope
  | WrongOptionKind !Text !OptionKind
  | UnknownOptionChoice !Text
  | InvalidUserOptionName !Text
  | HookIndexOutOfRange
  | ArrayIndexOutOfRange
  deriving stock (Eq, Show)

-- | Phantom scope tag for server-only built-in options.
data ServerOnly

-- | Phantom scope tag for session-only built-in options.
data SessionOnly

-- | Phantom scope tag for window-only built-in options.
data WindowOnly

-- | Phantom scope tag for options accepted by both window and pane stores.
data WindowOrPane

-- | Phantom scope tag for user options (@\@name@), accepted by every store.
data AnyOptionScope

-- | Choice spelling for a typed choice option. Runtime membership is still
-- verified against the connected daemon's option table before dispatch.
newtype OptionChoice = OptionChoice { choiceText :: Text }
  deriving stock (Eq, Ord, Show)

data OptionCodec value where
  StringCodec :: OptionCodec ByteString
  NumberCodec :: OptionCodec Int64
  FlagCodec :: OptionCodec Bool
  ChoiceCodec :: OptionCodec OptionChoice

-- | Opaque scope- and value-typed option token. Nominal roles prevent
-- @coerce@ from forging a different scope or value type.
type role OptionKey nominal nominal
data OptionKey scope value = OptionKey !Text !(OptionCodec value)

-- | Native tmux option name carried by a typed token.
optionKeyName :: OptionKey scope value -> Text
optionKeyName (OptionKey name _) = name

-- | Encode a typed value into the dynamic 'OptionValue' representation.
encodeTypedOption :: OptionKey scope value -> value -> OptionValue
encodeTypedOption (OptionKey _ codec) value = case codec of
  StringCodec -> StringValue value
  NumberCodec -> NumberValue value
  FlagCodec -> FlagValue value
  ChoiceCodec -> ChoiceValue value.choiceText

-- | Decode a dynamic 'OptionValue' matching this token's value codec.
decodeTypedOption :: OptionKey scope value -> OptionValue -> Maybe value
decodeTypedOption (OptionKey _ codec) value = case (codec, value) of
  (StringCodec, StringValue bytes) -> Just bytes
  (NumberCodec, NumberValue number) -> Just number
  (FlagCodec, FlagValue flag) -> Just flag
  (ChoiceCodec, ChoiceValue text) -> Just (OptionChoice text)
  _ -> Nothing

-- | Server option store for typed option operations.
data ServerStore = ServerStore
  deriving stock (Eq, Show)

-- | Global or exact-session option store for typed option operations.
data SessionStore
  = GlobalSessionStore
  | SessionStoreAt !SessionRef
  deriving stock (Eq, Show)

-- | Global or exact-window option store for typed option operations.
data WindowStore
  = GlobalWindowStore
  | WindowStoreAt !WindowRef
  deriving stock (Eq, Show)

-- | Exact-pane option store for typed option operations.
newtype PaneStore = PaneStoreAt PaneRef
  deriving stock (Eq, Show)

-- | Witness that @target@ is a valid tmux store for options in @scope@.
class OptionTargetFor scope target where
  toOptionTarget :: OptionKey scope value -> target -> OptionTarget

instance OptionTargetFor ServerOnly ServerStore where
  toOptionTarget _ ServerStore = ServerOptions

instance OptionTargetFor SessionOnly SessionStore where
  toOptionTarget _ GlobalSessionStore = GlobalSessionOptions
  toOptionTarget _ (SessionStoreAt ref) = SessionOptionsAt ref

instance OptionTargetFor WindowOnly WindowStore where
  toOptionTarget _ GlobalWindowStore = GlobalWindowOptions
  toOptionTarget _ (WindowStoreAt ref) = WindowOptionsAt ref

instance OptionTargetFor WindowOrPane WindowStore where
  toOptionTarget _ GlobalWindowStore = GlobalWindowOptions
  toOptionTarget _ (WindowStoreAt ref) = WindowOptionsAt ref

instance OptionTargetFor WindowOrPane PaneStore where
  toOptionTarget _ (PaneStoreAt ref) = PaneOptionsAt ref

instance OptionTargetFor AnyOptionScope ServerStore where
  toOptionTarget _ ServerStore = ServerOptions

instance OptionTargetFor AnyOptionScope SessionStore where
  toOptionTarget _ GlobalSessionStore = GlobalSessionOptions
  toOptionTarget _ (SessionStoreAt ref) = SessionOptionsAt ref

instance OptionTargetFor AnyOptionScope WindowStore where
  toOptionTarget _ GlobalWindowStore = GlobalWindowOptions
  toOptionTarget _ (WindowStoreAt ref) = WindowOptionsAt ref

instance OptionTargetFor AnyOptionScope PaneStore where
  toOptionTarget _ (PaneStoreAt ref) = PaneOptionsAt ref

instance OptionTargetFor AnyOptionScope OptionTarget where
  toOptionTarget _ = id

-- | Construct a typed user option key (@\@name@) usable in any store.
userOption :: Text -> Either OptionError (OptionKey AnyOptionScope ByteString)
userOption name
  | Just suffix <- Text.stripPrefix "@" name
  , not (Text.null suffix)
  , Text.all valid suffix = Right (OptionKey name StringCodec)
  | otherwise = Left (InvalidUserOptionName name)
  where
    valid char = isAscii char && (isAlphaNum char || char `elem` ("-_." :: String))

-- | @buffer-limit@ (server, integer).
optBufferLimit :: OptionKey ServerOnly Int64
optBufferLimit = OptionKey "buffer-limit" NumberCodec

-- | @default-terminal@ (server, bytes).
optDefaultTerminal :: OptionKey ServerOnly ByteString
optDefaultTerminal = OptionKey "default-terminal" StringCodec

-- | @escape-time@ (server, integer).
optEscapeTime :: OptionKey ServerOnly Int64
optEscapeTime = OptionKey "escape-time" NumberCodec

-- | @focus-events@ (server, flag).
optFocusEvents :: OptionKey ServerOnly Bool
optFocusEvents = OptionKey "focus-events" FlagCodec

-- | @base-index@ (session, integer).
optBaseIndex :: OptionKey SessionOnly Int64
optBaseIndex = OptionKey "base-index" NumberCodec

-- | @history-limit@ (session, integer).
optHistoryLimit :: OptionKey SessionOnly Int64
optHistoryLimit = OptionKey "history-limit" NumberCodec

-- | @mouse@ (session, flag).
optMouse :: OptionKey SessionOnly Bool
optMouse = OptionKey "mouse" FlagCodec

-- | @renumber-windows@ (session, flag).
optRenumberWindows :: OptionKey SessionOnly Bool
optRenumberWindows = OptionKey "renumber-windows" FlagCodec

-- | @status-left@ (session, bytes).
optStatusLeft :: OptionKey SessionOnly ByteString
optStatusLeft = OptionKey "status-left" StringCodec

-- | @status-right@ (session, bytes).
optStatusRight :: OptionKey SessionOnly ByteString
optStatusRight = OptionKey "status-right" StringCodec

-- | @status-position@ (session, choice).
optStatusPosition :: OptionKey SessionOnly OptionChoice
optStatusPosition = OptionKey "status-position" ChoiceCodec

-- | @status@ (session, choice).
optStatus :: OptionKey SessionOnly OptionChoice
optStatus = OptionKey "status" ChoiceCodec

-- | @detach-on-destroy@ (session, choice).
optDetachOnDestroy :: OptionKey SessionOnly OptionChoice
optDetachOnDestroy = OptionKey "detach-on-destroy" ChoiceCodec

-- | @aggressive-resize@ (window, flag).
optAggressiveResize :: OptionKey WindowOnly Bool
optAggressiveResize = OptionKey "aggressive-resize" FlagCodec

-- | @automatic-rename@ (window, flag).
optAutomaticRename :: OptionKey WindowOnly Bool
optAutomaticRename = OptionKey "automatic-rename" FlagCodec

-- | @mode-keys@ (window, choice).
optModeKeys :: OptionKey WindowOnly OptionChoice
optModeKeys = OptionKey "mode-keys" ChoiceCodec

-- | @pane-base-index@ (window, integer).
optPaneBaseIndex :: OptionKey WindowOnly Int64
optPaneBaseIndex = OptionKey "pane-base-index" NumberCodec

-- | @allow-rename@ (window or pane, flag).
optAllowRename :: OptionKey WindowOrPane Bool
optAllowRename = OptionKey "allow-rename" FlagCodec

-- | @remain-on-exit@ (window or pane, choice).
optRemainOnExit :: OptionKey WindowOrPane OptionChoice
optRemainOnExit = OptionKey "remain-on-exit" ChoiceCodec

-- | @synchronize-panes@ (window or pane, flag).
optSynchronizePanes :: OptionKey WindowOrPane Bool
optSynchronizePanes = OptionKey "synchronize-panes" FlagCodec

-- | List built-in options by name. The catalogue uses the latest pinned
-- release at or below the daemon's version, from 3.3a onward.
knownOptions :: Capabilities -> [OptionInfo]
knownOptions capabilities =
  mapMaybe (lookupOption capabilities) (Map.keys catalogue)

-- | Look up a canonical built-in option name in the selected catalogue.
lookupOption :: Capabilities -> Text -> Maybe OptionInfo
lookupOption capabilities name = case definitionAt capabilities name of
  Just (since, Option kind scopes shape choices) ->
    Just (OptionInfo name kind scopes shape choices since)
  _ -> Nothing

-- | List the known hooks by event name, with the same version selection as
-- 'knownOptions'.
knownHooks :: Capabilities -> [HookInfo]
knownHooks capabilities = mapMaybe (lookupHook capabilities) (Map.keys catalogue)

-- | Look up the event's canonical name. Removed or unknown hooks are absent.
lookupHook :: Capabilities -> Text -> Maybe HookInfo
lookupHook capabilities name = case definitionAt capabilities name of
  Just (since, Hook scopes) -> Just (HookInfo name scopes since)
  _ -> Nothing

type History = [(TmuxVersion, Maybe (TmuxVersion, Definition))]

catalogue :: Map Text History
catalogue = Map.fromList
  [(name, mapMaybe versioned history) | (name, history) <- definitions]
  where
    versioned (release, entry) = do
      parsed <- either (const Nothing) Just (parseVersion release)
      resolved <- case entry of
        Nothing -> Just Nothing
        Just (since, definition) -> do
          parsedSince <- either (const Nothing) Just (parseVersion since)
          pure (Just (parsedSince, definition))
      pure (parsed, resolved)

definitionAt :: Capabilities -> Text -> Maybe (TmuxVersion, Definition)
definitionAt capabilities name = do
  history <- Map.lookup name catalogue
  let released = takeWhile ((<= daemonVersion capabilities) . fst) history
  foldl' (\_ (_, definition) -> definition) Nothing released
