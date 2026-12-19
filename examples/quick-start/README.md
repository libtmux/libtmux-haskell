<!-- libtmux-logo -->
<div align="center">
  <picture>
    <source srcset="../../assets/logo.svg" type="image/svg+xml">
    <img src="../../assets/logo.png" width="128" height="128" alt="libtmux for Haskell">
  </picture>
</div>
<!-- /libtmux-logo -->

# Private server quick start

[Main.hs](Main.hs) starts an isolated daemon, runs a command, waits for output,
captures the screen, and retires the daemon on exit.

Run from the repository root.

```console
$ cabal run --verbose=0 quick-start
```

Compare the result with [expected.stdout](expected.stdout).
