-- | Environment, scalar option, typed option, array option, and hook
-- operations for "LibTmux.Server".
module LibTmux.Internal.Server.Settings
  ( getEnvironment, setEnvironment, setEnvironmentWith
  , markEnvironmentRemoved, markEnvironmentRemovedWith, unsetEnvironment, unsetEnvironmentWith
  , readOption, setOption, setOptionWith, unsetOption, unsetOptionWith
  , readTypedOption, setTypedOption, setTypedOptionWith, unsetTypedOption, unsetTypedOptionWith
  , readOptionArray, setOptionArrayIndex, setOptionArrayIndexWith
  , appendOptionArray, appendOptionArrayWith
  , unsetOptionArrayIndex, unsetOptionArrayIndexWith
  , readHook, setHook, setHookWith, unsetHook, unsetHookWith
  ) where

import Control.Exception (ExceptionWithContext (..), catchNoPropagate, rethrowIO, throwIO)
import Control.Monad (unless, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as Bytes
import Data.ByteString.Char8 qualified as Ascii
import Data.Int (Int64)
import Data.Text qualified as Text
import Data.Text.Encoding qualified as Utf8
import Data.Word (Word32)
import LibTmux.Capabilities qualified as Capabilities
import LibTmux.Environment (EnvironmentEntry (..), EnvironmentScope (..), EnvironmentVisibility)
import LibTmux.Id (SessionId)
import LibTmux.Internal.Capture qualified as C
import LibTmux.Internal.Command qualified as Command
import LibTmux.Internal.Graph qualified as G
import LibTmux.Internal.Process qualified as P
import LibTmux.Internal.Runtime qualified as R
import LibTmux.Internal.Scope
  ( ConfigurationProblem (..), ObservationProblem (..), TmuxException (..), operational )
import LibTmux.Internal.Server.Core
  ( MutationOptions, Server (..), checkTarget, defaultMutationOptions, mutate, serverCapabilities, serverGeneration )
import LibTmux.Options
  ( HookInfo (..), OptionError (..), OptionInfo (..), OptionKind (..)
  , OptionLookup (..), OptionScope (..), OptionShape (..), OptionTarget (..), OptionValue (..)
  )
import LibTmux.Options qualified as Options
import LibTmux.Snapshot (Generation)

-- | Look up one name in the selected tmux environment. A removal marker and
-- an empty value are present entries. A missing name returns 'Nothing'. A
-- missing session raises 'EnvironmentReadRejected'. Bytes stay literal.
-- The Server capture deadline covers ordinary and hidden value observations.
getEnvironment :: Server -> EnvironmentScope -> ByteString -> IO (Maybe EnvironmentEntry)
getEnvironment server@(Server runtime handle executable duration _ _) scope name = operational $ do
  let (generation, target) = environmentTarget server scope
  checkTarget server generation
  (_, _, (visibility, reply)) <- catchNoPropagate
    (C.captureEnvironmentWith runtime handle executable duration target name) $
      \original@(ExceptionWithContext context problem) -> case problem of
        R.InvalidCommandOperands invalid ->
          rethrowIO (ExceptionWithContext context (InvalidConfiguration (InvalidReadArgument invalid)))
        _ -> rethrowIO original
  case reply of
    Command.ControlDataRejected diagnostic
      | diagnostic == "unknown variable: " <> name <> "\n" -> pure Nothing
      | otherwise -> throwIO (EnvironmentReadRejected diagnostic)
    Command.ControlDataHookFailed diagnostic -> throwIO (EnvironmentReadHookFailed diagnostic)
    Command.ControlDataExceedsLimit -> throwIO (InvalidObservation (EnvironmentReplyTooLarge P.streamLimitBytes))
    Command.ControlData bytes ->
      case Bytes.stripSuffix "\n" bytes of
        Just row | row == "-" <> name -> pure (Just (EnvironmentRemoved visibility))
        Just row | Just value <- Bytes.stripPrefix (name <> "=") row ->
          pure (Just (EnvironmentValue visibility (Bytes.copy value)))
        _ -> throwIO (InvalidObservation EnvironmentEntryMissing)

-- | Set a literal value with explicit visibility. The name cannot be empty
-- or contain NUL or @=@. Values cannot contain NUL. An empty value is valid.
setEnvironment :: Server -> EnvironmentScope -> ByteString -> EnvironmentVisibility -> ByteString -> IO ()
setEnvironment = setEnvironmentWith defaultMutationOptions

-- | 'setEnvironment' with an explicit deadline.
setEnvironmentWith :: MutationOptions -> Server -> EnvironmentScope -> ByteString
  -> EnvironmentVisibility -> ByteString -> IO ()
setEnvironmentWith options server scope name visibility value =
  changeEnvironment options server scope name (Command.SetVariable visibility value)

-- | Store a removal marker. tmux preserves the visibility of an existing
-- entry and uses visible for a new marker.
markEnvironmentRemoved :: Server -> EnvironmentScope -> ByteString -> IO ()
markEnvironmentRemoved = markEnvironmentRemovedWith defaultMutationOptions

-- | 'markEnvironmentRemoved' with an explicit deadline.
markEnvironmentRemovedWith :: MutationOptions -> Server -> EnvironmentScope -> ByteString -> IO ()
markEnvironmentRemovedWith options server scope name =
  changeEnvironment options server scope name Command.MarkVariableRemoved

-- | Erase an entry from the selected table. Unsetting a session entry lets
-- later processes inherit the global value, when one exists.
unsetEnvironment :: Server -> EnvironmentScope -> ByteString -> IO ()
unsetEnvironment = unsetEnvironmentWith defaultMutationOptions

-- | 'unsetEnvironment' with an explicit deadline.
unsetEnvironmentWith :: MutationOptions -> Server -> EnvironmentScope -> ByteString -> IO ()
unsetEnvironmentWith options server scope name =
  changeEnvironment options server scope name Command.UnsetVariable

changeEnvironment :: MutationOptions -> Server -> EnvironmentScope -> ByteString -> Command.EnvironmentChange -> IO ()
changeEnvironment options server scope name change =
  let (generation, target) = environmentTarget server scope
  in mutate options server generation (Command.ChangeEnvironment target name change)

environmentTarget :: Server -> EnvironmentScope -> (Generation, Maybe SessionId)
environmentTarget server GlobalEnvironment = (serverGeneration server, Nothing)
environmentTarget _ (SessionEnvironment (G.SessionRef generation session)) = (generation, Just session)

-- | Read a scalar option from an explicit store. A missing value is
-- 'Nothing'. A present empty string is a 'StringValue' with zero bytes.
-- Use 'EffectiveOption' to include an inherited value. Replies are
-- bounded to 64 KiB and contain only the primary command's data.
readOption :: Server -> OptionTarget -> OptionLookup -> Text.Text -> IO (Maybe OptionValue)
readOption server target lookupMode name = do
  let (generation, destination, scope) = optionTarget server target
  checkTarget server generation
  (kind, choices) <- validateOption server scope name
  value <- readSetting server generation destination name (Command.ReadScalar (lookupMode == EffectiveOption))
  traverse (\bytes -> case Bytes.stripSuffix "\n" bytes >>= decodeOption kind choices of
    Just decoded -> pure decoded
    Nothing -> throwIO (InvalidObservation (OptionReplyTypeMismatch name))) value

-- | Replace one scalar option. Built-in names and types must match the
-- catalogue and selected scope. A user option starts with an at sign, followed
-- by ASCII letters, digits, hyphens, underscores or dots. Use 'readOption'
-- to observe tmux's stored value.
setOption :: Server -> OptionTarget -> Text.Text -> OptionValue -> IO ()
setOption = setOptionWith defaultMutationOptions

-- | 'setOption' with an explicit deadline. Native checks apply to option
-- values such as a key name, colour, numeric range or command.
setOptionWith :: MutationOptions -> Server -> OptionTarget -> Text.Text -> OptionValue -> IO ()
setOptionWith options server target name value = do
  let (generation, destination, scope) = optionTarget server target
      (actual, operand) = encodeOption value
  checkTarget server generation
  (expected, choices) <- validateOption server scope name
  unless (actual == expected) (throwIO (InvalidSetting (WrongOptionKind name expected)))
  case value of
    ChoiceValue choice | choice `notElem` choices -> throwIO (InvalidSetting (UnknownOptionChoice name))
    _ -> pure ()
  mutate options server generation (Command.ChangeSetting destination (Utf8.encodeUtf8 name) (Command.SetOptionValue operand))

-- | Remove a local scalar override. For built-ins in a global or server
-- store, tmux restores its default.
unsetOption :: Server -> OptionTarget -> Text.Text -> IO ()
unsetOption = unsetOptionWith defaultMutationOptions

-- | 'unsetOption' with an explicit deadline.
unsetOptionWith :: MutationOptions -> Server -> OptionTarget -> Text.Text -> IO ()
unsetOptionWith options server target name = do
  let (generation, destination, scope) = optionTarget server target
  checkTarget server generation
  _ <- validateOption server scope name
  mutate options server generation (Command.ChangeSetting destination (Utf8.encodeUtf8 name) Command.UnsetOptionValue)

-- | Read a built-in array option as sparse @(index, bytes)@ pairs.
-- Returns 'Nothing' when no local override exists, and @Just []@ when the
-- store reports an empty array. Replies are bounded to 64 KiB.
readOptionArray :: Server -> OptionTarget -> OptionLookup -> Text.Text -> IO (Maybe [(Word32, ByteString)])
readOptionArray server target lookupMode name = do
  let (generation, destination, scope) = optionTarget server target
  checkTarget server generation
  validateArrayOption server scope name
  value <- readSetting server generation destination name (Command.ReadArrayListing (lookupMode == EffectiveOption))
  traverse (either (throwIO . InvalidObservation) pure . parseArrayListing name) value

-- | Set one numeric index of a built-in array option.
setOptionArrayIndex :: Server -> OptionTarget -> Text.Text -> Word32 -> ByteString -> IO ()
setOptionArrayIndex = setOptionArrayIndexWith defaultMutationOptions

-- | 'setOptionArrayIndex' with an explicit deadline. Indices range from 0 to
-- 2147483647.
setOptionArrayIndexWith :: MutationOptions -> Server -> OptionTarget -> Text.Text -> Word32 -> ByteString -> IO ()
setOptionArrayIndexWith options server target name index value = do
  let (generation, destination, scope) = optionTarget server target
  checkTarget server generation
  validateArrayOption server scope name
  when (index > 2147483647) (throwIO (InvalidSetting ArrayIndexOutOfRange))
  mutate options server generation
    (Command.ChangeSetting destination (Utf8.encodeUtf8 name) (Command.SetOptionArrayElement index value))

-- | Append one element to a built-in array option using @set-option -a@.
-- On sparse arrays, tmux assigns the lowest unused index.
appendOptionArray :: Server -> OptionTarget -> Text.Text -> ByteString -> IO ()
appendOptionArray = appendOptionArrayWith defaultMutationOptions

-- | 'appendOptionArray' with an explicit deadline.
appendOptionArrayWith :: MutationOptions -> Server -> OptionTarget -> Text.Text -> ByteString -> IO ()
appendOptionArrayWith options server target name value = do
  let (generation, destination, scope) = optionTarget server target
  checkTarget server generation
  validateArrayOption server scope name
  mutate options server generation
    (Command.ChangeSetting destination (Utf8.encodeUtf8 name) (Command.AppendOptionArrayElement value))

-- | Unset one numeric index of a built-in array option.
unsetOptionArrayIndex :: Server -> OptionTarget -> Text.Text -> Word32 -> IO ()
unsetOptionArrayIndex = unsetOptionArrayIndexWith defaultMutationOptions

-- | 'unsetOptionArrayIndex' with an explicit deadline. Indices range from 0 to
-- 2147483647.
unsetOptionArrayIndexWith :: MutationOptions -> Server -> OptionTarget -> Text.Text -> Word32 -> IO ()
unsetOptionArrayIndexWith options server target name index = do
  let (generation, destination, scope) = optionTarget server target
  checkTarget server generation
  validateArrayOption server scope name
  when (index > 2147483647) (throwIO (InvalidSetting ArrayIndexOutOfRange))
  mutate options server generation
    (Command.ChangeSetting destination (Utf8.encodeUtf8 name) (Command.UnsetOptionArrayElement index))

-- | Read one built-in event's local hook as tmux serializes it, preserving
-- keys, order and line endings. 'Nothing' means no local hook. The native
-- empty-hook record, when present, contains the event name. The reply is
-- bounded to 64 KiB.
readHook :: Server -> OptionTarget -> Text.Text -> IO (Maybe ByteString)
readHook server target name = do
  let (generation, destination, scope) = optionTarget server target
  checkTarget server generation
  validateHook server scope name
  readSetting server generation destination name Command.ReadHookListing

-- | Set one numeric entry of a built-in event. The operand is tmux command
-- source, parsed when the daemon registers it. Other indices stay in place.
setHook :: Server -> OptionTarget -> Text.Text -> Word32 -> ByteString -> IO ()
setHook = setHookWith defaultMutationOptions

-- | 'setHook' with an explicit deadline. Indices range from 0 to
-- 2147483647 across the supported catalogue releases.
setHookWith :: MutationOptions -> Server -> OptionTarget -> Text.Text -> Word32 -> ByteString -> IO ()
setHookWith options server target name index source = do
  let (generation, destination, scope) = optionTarget server target
  checkTarget server generation
  validateHook server scope name
  when (index > 2147483647) (throwIO (InvalidSetting HookIndexOutOfRange))
  mutate options server generation (Command.ChangeSetting destination (Utf8.encodeUtf8 name) (Command.SetHookEntry index source))

-- | Remove the local override for an event, including every entry.
-- A local hook can inherit its parent's entries again.
unsetHook :: Server -> OptionTarget -> Text.Text -> IO ()
unsetHook = unsetHookWith defaultMutationOptions

-- | 'unsetHook' with an explicit deadline.
unsetHookWith :: MutationOptions -> Server -> OptionTarget -> Text.Text -> IO ()
unsetHookWith options server target name = do
  let (generation, destination, scope) = optionTarget server target
  checkTarget server generation
  validateHook server scope name
  mutate options server generation (Command.ChangeSetting destination (Utf8.encodeUtf8 name) Command.UnsetHookEntry)

optionTarget :: Server -> OptionTarget -> (Generation, Command.OptionDestination, OptionScope)
optionTarget server = \case
  ServerOptions -> global Command.ServerDestination ServerScope
  GlobalSessionOptions -> global Command.GlobalSessionDestination SessionScope
  SessionOptionsAt (G.SessionRef generation ident) -> (generation, Command.SessionDestination ident, SessionScope)
  GlobalWindowOptions -> global Command.GlobalWindowDestination WindowScope
  WindowOptionsAt (G.WindowRef generation ident) -> (generation, Command.WindowDestination ident, WindowScope)
  PaneOptionsAt (G.PaneRef generation ident) -> (generation, Command.PaneDestination ident, PaneScope)
  where
    global destination scope = (serverGeneration server, destination, scope)

validateOption :: Server -> OptionScope -> Text.Text -> IO (OptionKind, [Text.Text])
validateOption server scope name
  | "@" `Text.isPrefixOf` name = do
      _ <- either (throwIO . InvalidSetting) pure (Options.userOption name)
      pure (StringKind, [])
  | otherwise = do
      capabilities <- settingCatalogue server
      info <- maybe (throwIO (InvalidSetting (UnknownOption name))) pure (Options.lookupOption capabilities name)
      validateSettingScope name scope info.optionScopes
      unless (info.optionShape == Scalar) (throwIO (InvalidSetting (ExpectedScalarOption name)))
      pure (info.optionKind, info.optionChoices)

validateArrayOption :: Server -> OptionScope -> Text.Text -> IO ()
validateArrayOption server scope name = do
  capabilities <- settingCatalogue server
  info <- maybe (throwIO (InvalidSetting (UnknownOption name))) pure (Options.lookupOption capabilities name)
  validateSettingScope name scope info.optionScopes
  unless (info.optionShape == Array) (throwIO (InvalidSetting (ExpectedArrayOption name)))

validateHook :: Server -> OptionScope -> Text.Text -> IO ()
validateHook server scope name = do
  capabilities <- settingCatalogue server
  info <- maybe (throwIO (InvalidSetting (UnknownHook name))) pure (Options.lookupHook capabilities name)
  validateSettingScope name scope info.hookScopes

validateSettingScope :: Text.Text -> OptionScope -> [OptionScope] -> IO ()
validateSettingScope name scope allowed =
  unless (scope `elem` allowed) (throwIO (InvalidSetting (WrongSettingScope name scope)))

settingCatalogue :: Server -> IO Capabilities.Capabilities
settingCatalogue = pure . serverCapabilities

-- | Read a built-in or user option using a compile-time scope- and value-typed
-- t'LibTmux.Options.OptionKey'. Delegates to 'readOption' and preserves all runtime
-- hook, size, and missing-scope semantics.
readTypedOption :: Options.OptionTargetFor scope target
  => Server -> target -> OptionLookup -> Options.OptionKey scope value -> IO (Maybe value)
readTypedOption server target mode key = do
  raw <- readOption server (Options.toOptionTarget key target) mode (Options.optionKeyName key)
  case raw of
    Nothing -> pure Nothing
    Just value -> maybe
      (throwIO (InvalidObservation (OptionReplyTypeMismatch (Options.optionKeyName key))))
      (pure . Just)
      (Options.decodeTypedOption key value)

-- | Set a built-in or user option using a compile-time scope- and value-typed
-- t'LibTmux.Options.OptionKey'.
setTypedOption :: Options.OptionTargetFor scope target
  => Server -> target -> Options.OptionKey scope value -> value -> IO ()
setTypedOption = setTypedOptionWith defaultMutationOptions

-- | 'setTypedOption' with an explicit mutation deadline.
setTypedOptionWith :: Options.OptionTargetFor scope target
  => MutationOptions -> Server -> target -> Options.OptionKey scope value -> value -> IO ()
setTypedOptionWith options server target key value =
  setOptionWith options server (Options.toOptionTarget key target)
    (Options.optionKeyName key) (Options.encodeTypedOption key value)

-- | Unset a built-in or user option using a compile-time scope-typed
-- t'LibTmux.Options.OptionKey'.
unsetTypedOption :: Options.OptionTargetFor scope target
  => Server -> target -> Options.OptionKey scope value -> IO ()
unsetTypedOption = unsetTypedOptionWith defaultMutationOptions

-- | 'unsetTypedOption' with an explicit mutation deadline.
unsetTypedOptionWith :: Options.OptionTargetFor scope target
  => MutationOptions -> Server -> target -> Options.OptionKey scope value -> IO ()
unsetTypedOptionWith options server target key =
  unsetOptionWith options server (Options.toOptionTarget key target) (Options.optionKeyName key)

readSetting :: Server -> Generation -> Command.OptionDestination -> Text.Text
  -> Command.SettingRead -> IO (Maybe ByteString)
readSetting server@(Server runtime handle executable duration _ _) generation destination name request = operational $ do
  checkTarget server generation
  let nativeName = Utf8.encodeUtf8 name
  reply <- C.captureSettingWith runtime handle executable duration destination nativeName request
  case reply of
    Command.ControlData bytes -> pure (if Bytes.null bytes then Nothing else Just bytes)
    Command.ControlDataExceedsLimit -> throwIO (SettingReadTooLarge Command.settingReadLimit)
    Command.ControlDataHookFailed diagnostic -> throwIO (SettingReadHookFailed diagnostic)
    Command.ControlDataRejected diagnostic
      | "@" `Bytes.isPrefixOf` nativeName && diagnostic == "invalid option: " <> nativeName <> "\n" -> pure Nothing
      | otherwise -> throwIO (SettingReadRejected diagnostic)

parseArrayListing :: Text.Text -> ByteString -> Either ObservationProblem [(Word32, ByteString)]
parseArrayListing name raw
  | raw == nativeName <> "\n" = Right []
  | otherwise = do
      trimmed <- maybe (Left mismatch) Right (Bytes.stripSuffix "\n" raw)
      traverse parseLine (Bytes.split 10 trimmed)
  where
    nativeName = Utf8.encodeUtf8 name
    mismatch = OptionReplyTypeMismatch name
    prefix = nativeName <> "["
    parseLine line = do
      rest <- maybe (Left mismatch) Right (Bytes.stripPrefix prefix line)
      let (indexBytes, afterIndex) = Bytes.break (== 93) rest
      encoded <- maybe (Left mismatch) Right $
        case Bytes.stripPrefix "]* " afterIndex of
          Just value -> Just value
          Nothing -> Bytes.stripPrefix "] " afterIndex
      index <- parseIndex indexBytes
      decoded <- maybe (Left mismatch) Right (Command.unescapeTmuxArg encoded)
      pure (index, decoded)
    parseIndex bytes
      | Just (first, _) <- Bytes.uncons bytes
      , bytes == "0" || first /= 48
      , Bytes.all (\b -> b >= 48 && b <= 57) bytes
      , Just (value, "") <- Ascii.readInteger bytes
      , value >= 0 && value <= 2147483647 = Right (fromInteger value)
      | otherwise = Left mismatch

encodeOption :: OptionValue -> (OptionKind, ByteString)
encodeOption = \case
  StringValue bytes -> (StringKind, bytes)
  NumberValue number -> (NumberKind, Ascii.pack (show number))
  KeyValue bytes -> (KeyKind, bytes)
  ColourValue bytes -> (ColourKind, bytes)
  FlagValue flag -> (FlagKind, if flag then "on" else "off")
  ChoiceValue choice -> (ChoiceKind, Utf8.encodeUtf8 choice)
  CommandValue bytes -> (CommandKind, bytes)
  StyleValue bytes -> (StyleKind, bytes)
  ColourStringValue bytes -> (ColourStringKind, bytes)

decodeOption :: OptionKind -> [Text.Text] -> ByteString -> Maybe OptionValue
decodeOption kind choices bytes = case kind of
  StringKind -> Just (StringValue bytes)
  NumberKind -> case Ascii.readInteger (Bytes.take 20 bytes) of
    Just (number, "") | Bytes.length bytes <= 20
      , number >= toInteger (minBound :: Int64), number <= toInteger (maxBound :: Int64) ->
          Just (NumberValue (fromInteger number))
    _ -> Nothing
  KeyKind -> Just (KeyValue bytes)
  ColourKind -> Just (ColourValue bytes)
  FlagKind -> case bytes of
    "on" -> Just (FlagValue True)
    "off" -> Just (FlagValue False)
    _ -> Nothing
  ChoiceKind -> ChoiceValue <$> lookup bytes [(Utf8.encodeUtf8 choice, choice) | choice <- choices]
  CommandKind -> Just (CommandValue bytes)
  StyleKind -> Just (StyleValue bytes)
  ColourStringKind -> Just (ColourStringValue bytes)
