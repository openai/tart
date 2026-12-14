package integration_test

import (
	"context"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

func TestServeRestart(t *testing.T) {
	// Keep the socket path below the macOS Unix socket path limit.
	home, err := os.MkdirTemp("/tmp", "tart-serve-")
	require.NoError(t, err)
	t.Cleanup(func() { os.RemoveAll(home) })
	t.Setenv("TART_HOME", home)
	path := filepath.Join(home, "api.sock")
	client := &http.Client{
		Timeout: time.Second,
		Transport: &http.Transport{
			DisableKeepAlives: true,
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, "unix", path)
			},
		},
	}

	// A supervisor restart must be able to bind the same path again.
	for _, sig := range []syscall.Signal{syscall.SIGTERM, syscall.SIGINT} {
		ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, "tart", "serve", "--socket", path)
		cmd.Stderr = os.Stderr
		require.NoError(t, cmd.Start())
		t.Cleanup(func() {
			if cmd.ProcessState == nil {
				cancel()
				cmd.Wait()
			}
		})
		require.Eventually(t, func() bool {
			resp, err := client.Get("http://localhost/v1/status")
			if err != nil {
				return false
			}
			resp.Body.Close()
			return resp.StatusCode == http.StatusOK
		}, 10*time.Second, 50*time.Millisecond)

		require.NoError(t, cmd.Process.Signal(sig))
		err := cmd.Wait()
		require.NoFileExists(t, path, "socket left behind after %v", sig)
		require.NoError(t, err)
	}
}
