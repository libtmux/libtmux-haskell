{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import Control.Monad (unless)
import Data.ByteString.Char8 qualified as Bytes
import LibTmux qualified as Tmux
import LibTmux.Capabilities qualified as Cap
import LibTmux.Program qualified as Program
import System.Exit (die)
import System.OsString.Posix qualified as Os

main :: IO ()
main = Tmux.withOwnedServer Tmux.defaultOwnedServerConfig $ \server -> do
  unless (Cap.supports (Tmux.serverCapabilities server) Cap.ManagedPrograms)
    (die "This example requires connected tmux 3.8 or newer")
  let check = "[ \"$1\" = 'literal ; $HOME' ] && exit 7"
      opts = Program.programOptions
        (Os.fromBytestring "/bin/sh")
        (map (Os.fromBytestring . Bytes.pack)
          ["-c", check, "app", "literal ; $HOME"])
  result <- Tmux.runProgram server opts
  unless (result.programExit == Program.ProgramExited 7)
    (die ("unexpected exit: " <> show result.programExit))
  putStrLn ("exit: " <> show result.programExit)
