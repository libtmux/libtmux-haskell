{-# LANGUAGE ForeignFunctionInterface #-}
-- | Internal OS seam for daemon ownership primitives (pidfd, socket anchor,
-- removal watches, lock probes, and descriptor operations).
--
-- Linux implements these through @cbits/owned-socket.c@ and
-- @cbits/process.c@. Future Unix ports can supply another 'DaemonBackend'
-- without pushing raw FFI imports back into "LibTmux.Internal.OwnedServer".
module LibTmux.Internal.Process.Backend
  ( DaemonBackend (..)
  , linuxDaemonBackend
  , cPeerPidfd
  , cAnchor
  , cDaemonFeatures
  , cWatchStart
  , cWatchRemovals
  , cWatchDrain
  , cLockHeld
  , cPoll
  , cDup
  ) where

import Foreign.C.String (CString)
import Foreign.C.Types (CInt (..))
import LibTmux.Internal.Process.Native qualified as N

-- | Host primitives required to pin, observe, signal, and retire a daemon.
data DaemonBackend = DaemonBackend
  { peerPidfd :: !(CString -> IO CInt)
  , openAnchor :: !(CString -> IO CInt)
  , daemonFeatures :: !(IO CInt)
  , watchStart :: !(CString -> IO CInt)
  , watchRemovals :: !(CString -> IO CInt)
  , watchDrain :: !(CInt -> IO CInt)
  , lockHeld :: !(CString -> IO CInt)
  , pollFd :: !(CInt -> CInt -> IO CInt)
  , dupFd :: !(CInt -> IO CInt)
  , signalPidfd :: !(CInt -> CInt -> IO CInt)
  , closeFd :: !(CInt -> IO ())
  }

-- No call here blocks: the connect is nonblocking, the lock probe is a
-- try-lock, poll only classifies with a zero timeout, and every wait is an
-- event registration under a Haskell deadline, which works in the non-threaded
-- RTS too.
foreign import ccall safe "libtmux_process_peer_pidfd" cPeerPidfd :: CString -> IO CInt
foreign import ccall safe "libtmux_process_anchor" cAnchor :: CString -> IO CInt
foreign import ccall unsafe "libtmux_process_daemon_features" cDaemonFeatures :: IO CInt
foreign import ccall unsafe "libtmux_process_watch_start" cWatchStart :: CString -> IO CInt
foreign import ccall unsafe "libtmux_process_watch_removals" cWatchRemovals :: CString -> IO CInt
foreign import ccall unsafe "libtmux_process_watch_drain" cWatchDrain :: CInt -> IO CInt
foreign import ccall unsafe "libtmux_process_lock_held" cLockHeld :: CString -> IO CInt
foreign import ccall unsafe "libtmux_process_poll" cPoll :: CInt -> CInt -> IO CInt
foreign import ccall unsafe "libtmux_process_dup" cDup :: CInt -> IO CInt

-- | Linux pidfd/subreaper implementation backed by @cbits/@.
linuxDaemonBackend :: DaemonBackend
linuxDaemonBackend = DaemonBackend
  { peerPidfd = cPeerPidfd
  , openAnchor = cAnchor
  , daemonFeatures = cDaemonFeatures
  , watchStart = cWatchStart
  , watchRemovals = cWatchRemovals
  , watchDrain = cWatchDrain
  , lockHeld = cLockHeld
  , pollFd = cPoll
  , dupFd = cDup
  , signalPidfd = N.cSignal
  , closeFd = N.close
  }
