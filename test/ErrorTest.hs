module ErrorTest (tests) where

import Control.Exception
  ( AsyncException (ThreadKilled), Exception, ExceptionWithContext (..)
  , throwIO, tryWithContext
  )
import Control.Exception.Annotation (ExceptionAnnotation)
import Control.Exception.Context qualified as Context
import LibTmux.Capabilities qualified as Cap
import LibTmux.Environment qualified as Env
import LibTmux.Error qualified as Error
import LibTmux.Id qualified as Id
import LibTmux.Options qualified as Opt
import LibTmux.Query qualified as Q
import LibTmux.Server qualified as Server
import LibTmux.Snapshot qualified as Snap
import LibTmux.Snapshot.Fixture qualified as Fix
import LibTmux.Value qualified as Val
import LibTmux.Version qualified as Ver
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit

data Tag = Tag String
  deriving stock (Eq, Show)

instance ExceptionAnnotation Tag

data AppError = AppError String
  deriving stock (Eq, Show)

instance Exception AppError

tests :: TestTree
tests = testGroup "unified error hierarchy"
  [ testCase "tryTmux catches ControlError, ProgramError and CapabilityError with context" $ do
      ver <- either (fail . show) pure (Ver.parseVersion "3.4")
      let cErr = Error.InvalidControlCapacity 0
          pErr = Error.InvalidProgramOptions "bad"
          kErr = Error.CapabilityUnavailable Cap.ManagedPrograms ver
      expectCaught cErr (\case Error.ControlFailed e -> e == cErr; _ -> False)
      expectCaught pErr (\case Error.ProgramFailed e -> e == pErr; _ -> False)
      expectCaught kErr (\case Error.CapabilityFailed e -> e == kErr; _ -> False)

  , testCase "narrow catches match only their own subtype and keep annotations" $ do
      ver <- either (fail . show) pure (Ver.parseVersion "3.4")
      let cErr = Error.InvalidControlCapacity 0
          pErr = Error.InvalidProgramOptions "bad"
          kErr = Error.CapabilityUnavailable Cap.ManagedPrograms ver
      tryWithContext @Error.ControlError (annotatedThrow (Tag "c") cErr) >>= \case
        Left (ExceptionWithContext ctx actual) -> do
          actual @?= cErr
          Context.getExceptionAnnotations @Tag ctx @?= [Tag "c"]
        Right () -> assertFailure "narrow ControlError catch missed"
      tryWithContext @Error.ProgramError (annotatedThrow (Tag "p") pErr) >>= \case
        Left (ExceptionWithContext ctx actual) -> do
          actual @?= pErr
          Context.getExceptionAnnotations @Tag ctx @?= [Tag "p"]
        Right () -> assertFailure "narrow ProgramError catch missed"
      tryWithContext @Error.CapabilityError (annotatedThrow (Tag "k") kErr) >>= \case
        Left (ExceptionWithContext ctx actual) -> do
          actual @?= kErr
          Context.getExceptionAnnotations @Tag ctx @?= [Tag "k"]
        Right () -> assertFailure "narrow CapabilityError catch missed"
      -- Sibling narrow catches must not intercept another subtype.
      tryWithContext @Error.TmuxException
        (tryWithContext @Error.ControlError (throwIO pErr :: IO ())) >>= \case
          Left (ExceptionWithContext _ (Error.ProgramFailed actual)) -> actual @?= pErr
          other -> assertFailure ("sibling catch interfered: " <> show other)
      tryWithContext @Error.TmuxException
        (tryWithContext @Error.ProgramError (throwIO kErr :: IO ())) >>= \case
          Left (ExceptionWithContext _ (Error.CapabilityFailed actual)) -> actual @?= kErr
          other -> assertFailure ("sibling catch interfered: " <> show other)

  , testCase "tryTmux lets async and application exceptions propagate" $ do
      tryWithContext @AsyncException (Server.tryTmux (throwIO ThreadKilled)) >>= \case
        Left (ExceptionWithContext _ actual) -> actual @?= ThreadKilled
        Right _ -> assertFailure "tryTmux swallowed ThreadKilled"
      tryWithContext @AppError (Server.tryTmux (throwIO (AppError "boom"))) >>= \case
        Left (ExceptionWithContext _ actual) -> actual @?= AppError "boom"
        Right _ -> assertFailure "tryTmux swallowed AppError"

  , testCase "liftDomain lifts all nine pure error types" $ do
      ver <- either (fail . show) pure (Ver.parseVersion "3.4")
      sid <- either (fail . show) pure (Id.parseSessionId "$0")
      let idErr = Id.InvalidId '$' "bad"
          valErr = Val.NonPositiveDimension 0
          verErr = Ver.UnsupportedVersion ver
          lookErr = Snap.MissingSession (Fix.sessionRef (Fix.fixtureOrigin "t") sid)
          qryErr = Q.FieldUnavailable "missing"
          cardErr = Q.NoMatches
          optErr = Opt.HookIndexOutOfRange
          fixErr = Fix.InvalidGraph "duplicate"
          envErr = Env.EmptyTmuxEnv
      Error.liftDomain (Left idErr :: Either Id.IdError ()) @?= Left (Error.IdFailure idErr)
      Error.liftDomain (Left valErr :: Either Val.ValueError ()) @?= Left (Error.ValueFailure valErr)
      Error.liftDomain (Left verErr :: Either Ver.VersionError ()) @?= Left (Error.VersionFailure verErr)
      Error.liftDomain (Left lookErr :: Either Snap.LookupError ()) @?= Left (Error.LookupFailure lookErr)
      Error.liftDomain (Left qryErr :: Either Q.QueryError ()) @?= Left (Error.QueryFailure qryErr)
      Error.liftDomain (Left cardErr :: Either Q.CardinalityError ()) @?= Left (Error.CardinalityFailure cardErr)
      Error.liftDomain (Left optErr :: Either Opt.OptionError ()) @?= Left (Error.OptionFailure optErr)
      Error.liftDomain (Left fixErr :: Either Fix.FixtureError ()) @?= Left (Error.FixtureFailure fixErr)
      Error.liftDomain (Left envErr :: Either Env.TmuxEnvError ()) @?= Left (Error.TmuxEnvFailure envErr)
      Error.liftDomain (Right (42 :: Int) :: Either Id.IdError Int) @?= Right 42
      Error.liftDomain (Left (Error.IdFailure idErr) :: Either Error.DomainError ()) @?= Left (Error.IdFailure idErr)
  ]
  where
    annotatedThrow :: Exception e => Tag -> e -> IO ()
    annotatedThrow tag err =
      throwIO (ExceptionWithContext (Context.addExceptionAnnotation tag Context.emptyExceptionContext) err)

    expectCaught :: (Exception e, Show e) => e -> (Error.TmuxException -> Bool) -> Assertion
    expectCaught err predicate = do
      Server.tryTmux (annotatedThrow (Tag "ctx") err) >>= \case
        Left (ExceptionWithContext ctx actual) -> do
          assertBool ("unexpected TmuxException: " <> show actual) (predicate actual)
          Context.getExceptionAnnotations @Tag ctx @?= [Tag "ctx"]
        Right () -> assertFailure ("tryTmux missed " <> show err)
