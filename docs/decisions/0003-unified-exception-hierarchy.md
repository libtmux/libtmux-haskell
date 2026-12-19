# 0003: Unified exception hierarchy and `DomainError`

Status: Accepted (2026-12-18)

## Context

Callers previously had to install separate handlers for `TmuxException`,
`ControlError`, `ProgramError`, and `CapabilityError`. For example,
`tryTmux` did not catch `InvalidControlCapacity 0` from `withControl`. Pure
APIs also exposed nine distinct `Either` error types (`IdError`, `ValueError`,
`LookupError`, `QueryError`, `CardinalityError`, `OptionError`,
`CapabilityError`, `TmuxEnvError`, `TmuxEnvFailure`), forcing boilerplate
sum types in small applications.

## Decision

1. Nest `ControlError`, `ProgramError`, and `CapabilityError` under the
   root `TmuxException` exception hierarchy via GHC extensible exceptions
   (`toException`/`fromException` through `TmuxException` constructors).
   - `tryTmux` catches every library-originated operational failure while
     preserving `ExceptionWithContext` and recovery annotations.
   - Narrow `catch` / `try` handlers still match individual subtypes.
   - Async exceptions and caller-callback exceptions propagate untouched.
2. Add `LibTmux.Error` with `DomainError`, `ToDomainError`, and `liftDomain`
   to collapse pure domain failures into one `Either DomainError a` value
   without removing any narrow `Either` return type.

## Consequences

- Applications can handle all operational failures through one `tryTmux`
  boundary or match narrowly when recovery differs.
- Small scripts can compose pure validators with `liftDomain`, while strict
  callers keep exact domain error types.
