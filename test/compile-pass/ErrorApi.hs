{-# LANGUAGE OverloadedStrings #-}

module ErrorApi where

import Control.Exception (ExceptionWithContext (..))
import LibTmux.Error qualified as Error
import LibTmux.Id qualified as Id
import LibTmux.Query qualified as Q
import LibTmux.Server qualified as Server

handleOperational :: IO a -> IO (Either String a)
handleOperational action = Server.tryTmux action >>= \case
  Right value -> pure (Right value)
  Left (ExceptionWithContext _ failure) -> case failure of
    Error.ControlFailed err -> pure (Left (show err))
    Error.ProgramFailed err -> pure (Left (show err))
    Error.CapabilityFailed err -> pure (Left (show err))
    other -> pure (Left (show other))

combinePure :: Either Id.IdError a -> (a -> Either Q.CardinalityError b) -> Either Error.DomainError b
combinePure first step = do
  value <- Error.liftDomain first
  Error.liftDomain (step value)
