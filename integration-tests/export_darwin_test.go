package integration_test

import (
	"bytes"
	"crypto/rand"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestExportOverwriteConfirmation(t *testing.T) {
	for _, tt := range []struct {
		name      string
		input     string
		overwrite bool
	}{
		{name: "EOF"},
		{name: "empty line", input: "\n"},
		{name: "no", input: "no\n"},
		{name: "yes", input: "yes\n", overwrite: true},
	} {
		t.Run(tt.name, func(t *testing.T) {
			home := t.TempDir()
			t.Setenv("TART_HOME", home)
			t.Setenv("TART_NO_AUTO_PRUNE", "1")
			createSyntheticVM(t, home, "source", "92:81:b5:ab:39:37")

			directory := t.TempDir()
			destination := filepath.Join(directory, "source.tvm")
			original := []byte("existing archive")
			if err := os.WriteFile(destination, original, 0600); err != nil {
				t.Fatal(err)
			}

			cmd := exec.CommandContext(t.Context(), "tart", "export", "source")
			cmd.Dir = directory
			cmd.Stdin = strings.NewReader(tt.input)
			output, err := cmd.CombinedOutput()
			if err != nil {
				t.Fatalf("export: %v: %s", err, output)
			}
			if !strings.Contains(string(output), "are you sure you want to overwrite it?") {
				t.Fatalf("expected overwrite confirmation: %s", output)
			}
			if strings.Contains(string(output), "exporting...") != tt.overwrite {
				t.Fatalf("unexpected export behavior: %s", output)
			}

			current, err := os.ReadFile(destination)
			if err != nil {
				t.Fatal(err)
			}
			info, err := os.Stat(destination)
			require.NoError(t, err)
			assert.Equal(t, os.FileMode(0600), info.Mode().Perm())
			changed := !bytes.Equal(original, current)
			if changed != tt.overwrite {
				t.Fatalf("destination changed = %t, want %t", changed, tt.overwrite)
			}
		})
	}
}

func TestExportWriteFailure(t *testing.T) {
	home := t.TempDir()
	t.Setenv("TART_HOME", home)
	source := createSyntheticVM(t, home, "source", "92:81:b5:ab:39:37")
	// Keep the archive below one compression block but above the file limit.
	disk := make([]byte, 64*1024)
	rand.Read(disk)
	require.NoError(t, os.WriteFile(filepath.Join(source, "disk.img"), disk, 0600))

	for _, name := range []string{"new", "overwrite"} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			path := filepath.Join(dir, "backup.tvm")
			original := []byte("previous backup")
			if name == "overwrite" {
				require.NoError(t, os.WriteFile(path, original, 0600))
			}

			// Fail the final flush with EFBIG instead of killing Tart with SIGXFSZ.
			cmd := exec.CommandContext(t.Context(), "/bin/sh", "-ec",
				`trap '' XFSZ; ulimit -f 4; exec tart export source "$1"`, "sh", path)
			var stderr bytes.Buffer
			cmd.Stderr = &stderr
			err := cmd.Run()
			require.NotNil(t, cmd.ProcessState, "could not start Tart: %v", err)
			assert.Equal(t, 1, cmd.ProcessState.ExitCode())
			assert.Equal(t, "VM export failed: writing "+path+": ioError\n", stderr.String())

			entries, err := os.ReadDir(dir)
			require.NoError(t, err)
			if name == "new" {
				assert.Empty(t, entries)
				return
			}
			assert.Len(t, entries, 1)
			got, err := os.ReadFile(path)
			require.NoError(t, err)
			assert.Equal(t, original, got)
		})
	}
}
