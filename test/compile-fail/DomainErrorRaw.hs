module DomainErrorRaw where

import LibTmux.Error (DomainError, liftDomain)

rejected :: Either String Int -> Either DomainError Int
rejected = liftDomain
