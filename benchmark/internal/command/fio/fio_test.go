package fio

import (
	"encoding/json"
	"github.com/stretchr/testify/require"
	"testing"
)

func TestBandwidth(t *testing.T) {
	var job Job
	require.NoError(t, json.Unmarshal([]byte(`{
		"read": {"bw": 0, "bw_bytes": 512},
		"write": {"bw": 455111, "bw_bytes": 466033777}
	}`), &job))
	require.Equal(t, "512 B/s", job.Read.bandwidth())
	require.Equal(t, "466 MB/s", job.Write.bandwidth())
}

func TestBandwidthWithoutBytes(t *testing.T) {
	var stats Stats
	require.NoError(t, json.Unmarshal([]byte(`{"bw": 102400}`), &stats))
	require.Equal(t, "105 MB/s", stats.bandwidth())
}
