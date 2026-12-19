<!-- libtmux-logo -->
<div align="center">
  <picture>
    <source srcset="../../assets/logo.svg" type="image/svg+xml">
    <img src="../../assets/logo.png" width="128" height="128" alt="libtmux for Haskell">
  </picture>
</div>
<!-- /libtmux-logo -->

# Connect to an existing server

[Main.hs](Main.hs) borrows a running daemon through `withServer`, captures its
snapshot, and prints the active pane ID without closing the daemon.

Run from the repository root.

```console
$ cabal run --verbose=0 existing-server
```

Compare the result with [expected.stdout](expected.stdout).
