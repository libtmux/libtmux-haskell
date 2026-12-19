-- | Unified operational exception hierarchy and optional pure domain-error
-- adapter.
--
-- All library-originated operational failures — t'TmuxException',
-- t'ControlError', t'ProgramError', and t'CapabilityError' — live under
-- t'TmuxException'. 'tryTmux' catches every one of them while preserving
-- 'Control.Exception.ExceptionWithContext' and recovery annotations. Narrow
-- handlers (@try \@ControlError@, @try \@ProgramError@,
-- @try \@CapabilityError@) catch only their own subtype. Asynchronous
-- exceptions and user callback exceptions propagate untouched.
--
-- Pure validation and query functions keep their narrow @Either@ error types.
-- Call 'liftDomain' when composing several pure checks under one
-- t'DomainError'.
module LibTmux.Error
  ( -- * Operational exceptions
    TmuxException (..)
  , ControlError (..)
  , ProgramError (..)
  , CapabilityError (..)
  , ConfigurationProblem (..)
  , TimeoutKind (..)
  , ObservationProblem (..)
  , ArgumentError (..)
  , tryTmux
    -- * Pure domain-error adapter
  , DomainError (..)
  , ToDomainError (..)
  , liftDomain
  ) where

import LibTmux.Environment (TmuxEnvError)
import LibTmux.Id (IdError)
import LibTmux.Internal.Command (ArgumentError (..))
import LibTmux.Internal.Scope
  ( CapabilityError (..), ConfigurationProblem (..), ControlError (..)
  , ObservationProblem (..), ProgramError (..), TimeoutKind (..), TmuxException (..)
  )
import LibTmux.Options (OptionError)
import LibTmux.Query (CardinalityError, QueryError)
import LibTmux.Server (tryTmux)
import LibTmux.Snapshot (LookupError)
import LibTmux.Snapshot.Fixture (FixtureError)
import LibTmux.Value (ValueError)
import LibTmux.Version (VersionError)

-- | Unified sum of the library's pure validation, lookup, query, cardinality,
-- option, and fixture errors. Existing functions retain their narrow @Either@
-- return types; use 'liftDomain' to combine them explicitly.
data DomainError
  = IdFailure !IdError
  | ValueFailure !ValueError
  | VersionFailure !VersionError
  | LookupFailure !LookupError
  | QueryFailure !QueryError
  | CardinalityFailure !CardinalityError
  | OptionFailure !OptionError
  | FixtureFailure !FixtureError
  | TmuxEnvFailure !TmuxEnvError
  deriving stock (Eq, Show)

-- | Embed a narrow pure library error into t'DomainError'.
class ToDomainError e where
  toDomainError :: e -> DomainError

instance ToDomainError DomainError where
  toDomainError = id

instance ToDomainError IdError where
  toDomainError = IdFailure

instance ToDomainError ValueError where
  toDomainError = ValueFailure

instance ToDomainError VersionError where
  toDomainError = VersionFailure

instance ToDomainError LookupError where
  toDomainError = LookupFailure

instance ToDomainError QueryError where
  toDomainError = QueryFailure

instance ToDomainError CardinalityError where
  toDomainError = CardinalityFailure

instance ToDomainError OptionError where
  toDomainError = OptionFailure

instance ToDomainError FixtureError where
  toDomainError = FixtureFailure

instance ToDomainError TmuxEnvError where
  toDomainError = TmuxEnvFailure

-- | Lift a narrow pure @Either@ result into @Either DomainError@.
liftDomain :: ToDomainError e => Either e a -> Either DomainError a
liftDomain = either (Left . toDomainError) Right
