{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeApplications #-}

module Main (main) where

import Control.Concurrent.Async (asyncThreadId, wait, withAsync)
import Control.Concurrent.MVar
import Control.Exception
import Control.Monad (unless)
import Data.ByteString.Char8 qualified as Bytes
import LibTmux qualified as Tmux
import LibTmux.Capabilities qualified as Cap
import LibTmux.Creation qualified as Creation
import LibTmux.Program qualified as Program
import System.Exit (die)
import System.OsString.Posix qualified as Os

main :: IO ()
main = Tmux.withOwnedServer Tmux.defaultOwnedServerConfig $ \server -> do
  unless (Cap.supports (Tmux.serverCapabilities server) Cap.ManagedPrograms)
    (die "This example requires connected tmux 3.8 or newer")
  _ <- Tmux.createSession server Creation.defaultSessionOptions
    { Creation.name = Just "bystander"
    , Creation.process = Creation.shellCommand "exec /bin/cat -"
    }
  before <- Tmux.capture server
  -- The exit status carries the result: the last read of an exited pane can
  -- miss the end of what its program wrote.
  let same = "[ \"$1\" = 'literal ; $HOME' ] && exit 7"
  result <- Tmux.runProgram server
    (settings "/bin/sh" ["-c", same, "app", "literal ; $HOME"])
  require (result.programExit == Program.ProgramExited 7) "argv changed"
  putStrLn ("exit: " <> show result.programExit)
  putStrLn "literal argv: True"

  let echo = "IFS= read -r line; printf 'received:%s\\n' \"$line\"; read -r end"
  Tmux.withProgram
    server
    (settings "/bin/sh" ["-c", echo]) {Program.executionTimeout = Just 10}
    $ \program -> do
      observing <- newEmptyMVar
      withAsync
        (try @AsyncException
          (putMVar observing () >> Program.waitProgram program))
        $ \observer -> do
          takeMVar observing
          throwTo (asyncThreadId observer) ThreadKilled
          cancelled <- wait observer
          require
            (cancelled == Left ThreadKilled)
            "observation did not report cancellation"
      Program.sendProgramInput program "literal ; $HOME\n"
      -- Read the screen while the program still runs, then let it exit.
      shown program "received:literal ; $HOME"
      Program.sendProgramInput program "\n"
      Program.waitProgram program >>= \status ->
        require
          (status == Program.ProgramExited 0)
          "interactive exit changed"
  putStrLn "cancelled observation: True"
  putStrLn "interactive retry: True"

  entered <- newEmptyMVar
  expired <- try @Program.ProgramError (Tmux.withProgram server
    (settings "/bin/sh" ["-c", "trap '' HUP TERM; exec /bin/cat -"])
      {Program.executionTimeout = Just 0.5} $ \program ->
        putMVar entered () >> Program.waitProgram program)
  started <- tryTakeMVar entered
  require
    (started == Just () && expired == Left Program.ProgramTimedOut)
    "owning deadline did not clean up active work"
  putStrLn "owning deadline: True"
  after <- Tmux.capture server
  require
    (map (.ref) (Tmux.sessions before) == map (.ref) (Tmux.sessions after)
      && map (.ref) (Tmux.panes before) == map (.ref) (Tmux.panes after))
    "borrowed resources changed"
  putStrLn "borrowed resources preserved: True"

settings :: String -> [String] -> Program.ProgramOptions
settings file args =
  Program.programOptions
    (Os.fromBytestring (Bytes.pack file))
    (map (Os.fromBytestring . Bytes.pack) args)

-- Read the screen until it shows the text; the owning deadline bounds it.
shown :: Program.Program -> Bytes.ByteString -> IO ()
shown program expected = do
  output <- Program.readProgramScreen program
  unless
    (expected `Bytes.isInfixOf` output.screenBytes)
    (shown program expected)

require :: Bool -> String -> IO ()
require condition message = unless condition (die message)
