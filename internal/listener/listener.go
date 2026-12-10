// Package listener opens the listener an lchat process serves on: a TCP
// address, or a unix socket when the router fronts it.
package listener

import (
	"fmt"
	"net"
	"os"
	"time"
)

// Open returns the process's listener. With socketPath set it serves on a unix
// domain socket (how the router fronts an instance — see docs/instance-router.md);
// otherwise it's a TCP listener on addr (the standalone default). A stale socket
// left by a crashed process is removed first (but a socket another process is
// still serving on refuses to start), and the socket is chmod 0600 so only the
// router (same user) can dial it. The string is the address for logs.
func Open(addr, socketPath string) (net.Listener, string, error) {
	if socketPath == "" {
		ln, err := net.Listen("tcp", addr)
		return ln, addr, err
	}
	// Don't clobber a live socket: only a stale one (nothing listening) is removed.
	if c, err := net.DialTimeout("unix", socketPath, 200*time.Millisecond); err == nil {
		c.Close()
		return nil, "", fmt.Errorf("socket %s is already in use by another process", socketPath)
	}
	if err := os.Remove(socketPath); err != nil && !os.IsNotExist(err) {
		return nil, "", fmt.Errorf("remove stale socket %s: %w", socketPath, err)
	}
	ln, err := net.Listen("unix", socketPath)
	if err != nil {
		return nil, "", err
	}
	if err := os.Chmod(socketPath, 0o600); err != nil {
		ln.Close()
		return nil, "", fmt.Errorf("chmod socket %s: %w", socketPath, err)
	}
	return ln, "unix:" + socketPath, nil
}
