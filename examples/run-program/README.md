<!-- libtmux-logo -->
<div align="center">
  <picture>
    <source srcset="../../assets/logo.svg" type="image/svg+xml">
    <img src="../../assets/logo.png" width="128" height="128" alt="libtmux for Haskell">
  </picture>
</div>
<!-- /libtmux-logo -->

# Run one program

[Main.hs](Main.hs) checks daemon capability, passes literal argv including `;`
and `$HOME` through `runProgram`, and prints the exact exit code.

Run from the repository root with tmux 3.8 or newer on `PATH`, Linux 6.9
process-group pidfds and Bash timed reads.

```console
$ cabal run --verbose=0 run-program
```

The example retires its private daemon automatically.
[Expected output](expected.stdout) · [Program guide](../../docs/programs.md)
