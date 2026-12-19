# Share a Runtime across independent Server scopes

[`withRuntime`](../src/LibTmux/Server.hs) gives several components one
resource and cleanup owner. Open each endpoint with
[`withServerIn`](../src/LibTmux/Server.hs). Closing one Server scope releases
only that handle; the others keep working under the shared limits.

The program opens two handles to a private daemon and checks their lifetimes.
Run from a checkout.

```console
$ cabal run --verbose=0 shared-runtime
```

<!-- example: shared-runtime -->
```haskell
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Share Runtime resources while keeping Server lifetimes independent.
module Main (main) where

import Control.Exception (ExceptionWithContext (..))
import Control.Monad (forM_, unless)
import Data.Text qualified as Text
import LibTmux qualified as Tmux
import LibTmux.Creation qualified as Creation

main :: IO ()
main = do
  snapshot <- Tmux.withOwnedServer Tmux.defaultOwnedServerConfig $ \owned -> do
    _ <- Tmux.createSession owned Creation.defaultSessionOptions
      {Creation.process = Creation.ShellCommand "exec /bin/cat -"}
    initial <- Tmux.capture owned
    let config = Tmux.serverConfig (Tmux.serverInfo initial).socketPath
    Tmux.withRuntime $ \runtime ->
      Tmux.withServerIn runtime config $ \outer -> do
        first <- Tmux.capture outer
        closed <- Tmux.withServerIn runtime config $ \inner -> do
          unless (Tmux.serverGeneration inner /= Tmux.serverGeneration outer) $
            fail "independent handles shared a connection generation"
          captured <- Tmux.capture inner
          case Tmux.panes captured of
            pane : _ ->
              unless
                (Tmux.lookupPane first pane.ref == Left Tmux.ForeignGeneration)
                $ fail "a reference crossed independent handle generations"
            [] -> fail "the owned example fixture has no pane"
          pure inner
        Tmux.tryTmux (Tmux.capture closed) >>= \case
          Left (ExceptionWithContext _ Tmux.ServerClosed) -> pure ()
          Left problem ->
            fail
              ("closed handle returned an unexpected error: " <> show problem)
          Right _ -> fail "the inner handle remained open after its scope"
        Tmux.capture outer
  putStrLn "independent handles: verified"
  putStrLn "closed inner handle: rejected"
  putStrLn $ "outer capture panes: " <> show (length (Tmux.panes snapshot))
  forM_ (Tmux.panes snapshot) $ \pane -> do
    window <- either (fail . show) pure (Tmux.lookupWindow snapshot pane.window)
    putStrLn $ "detached pane "
      <> Text.unpack (Tmux.renderPaneId (Tmux.paneId pane.ref))
      <> " belongs to "
      <> Text.unpack (Tmux.renderWindowId (Tmux.windowId window.ref))
```

The program checks that:

- References stay connection-scoped.
- The inner handle closes.
- The outer handle still captures.
- Up to three ordinary captures can run concurrently in the shared 128 MiB
  budget (28 MiB construction credit plus retained and child envelopes).
- Detached navigation works after the whole Runtime closes.

<!-- example-output: shared-runtime -->
```text
independent handles: verified
closed inner handle: rejected
outer capture panes: 1
detached pane %0 belongs to @0
```

## Use the installed package

To build the program on its own, use this project, which pins the source
revision that provides the shared Runtime API, and its package file:

<!-- example-project: shared-runtime -->
```cabal
packages: .
index-state: 2026-11-06T00:00:00Z

source-repository-package
  type: git
  location: https://github.com/libtmux/libtmux-haskell
  tag: 4f60b832f5303f9221251b199e86b5d928757943
```

<!-- example-package: shared-runtime -->
```cabal
cabal-version: 3.12
name: libtmux-shared-runtime
version: 0.0.0
build-type: Simple
license: MIT
extra-doc-files: README.md

executable shared-runtime
  main-is: Main.hs
  default-language: GHC2024
  ghc-options: -Wall -Werror
  build-depends:
    base >=4.20 && <4.23,
    libtmux-haskell ^>=0.0.1.0,
    text >=2.1.1 && <2.2
```

[Installation](installation.md) covers the compiler and host setup.

## Scope and recovery

- Every adoption has its own generation, even for the same daemon. A reference
  from one handle does not target another handle's observations.
- Closing the Runtime also closes handles that application tasks still hold.
  You own your worker lifetimes.
- Adopting after the Runtime closes raises `RuntimeClosed`.
- Closing either kind of scope leaves the tmux daemon running.

Limits belong to the Runtime:

- It admits up to three concurrent complete captures inside its 128 MiB budget
  (28 MiB construction credit plus ~4.00 MiB retained and ~4.25 MiB child
  envelopes, ~36.25 MiB per active capture and ~108.75 MiB for three, inside
  the ~119.75 MiB ordinary limit). A fourth concurrent attempt is rejected
  synchronously at admission with an operational capacity error (4 × ~32.00 MiB
  parent reservations exceed ~119.75 MiB).
- For wider concurrency, capture sequentially or use separate Runtimes for
  separate capacity. See [performance](performance.md) for the measured
  workload.

Recovery:

- Catch with [`tryTmux`](../src/LibTmux/Server.hs) to keep the exception
  context. Import [`LibTmux.Recovery`](../src/LibTmux/Recovery.hs) for
  `cleanupRecoveries`, which returns the remaining owners.
- Inspect, retry, wait and detach act on the one responsibility you select.
- A failed adoption can hold an owner before it returns a Server. Recovering it
  does not close neighboring handles.
- Nested scopes can contribute overlapping owners. Inspect and resume each.
- An explicit cleanup wait has no deadline. Cancelling it keeps the owner.
- Detaching releases no native resource and proves no daemon-side completion.

More: [capture recovery](capture.md#errors-and-recovery) and the
[process contract](https://github.com/libtmux/libtmux-haskell/blob/master/docs/contracts/process.md#public-scope-outcomes) for the error and
cancellation policy.
