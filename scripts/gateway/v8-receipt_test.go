package codex

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"testing"
)

// Compiled as an overlay of upstream 8.1.6, never into either application.
func TestOrneticRestoredReceipt(t *testing.T) {
	dir := os.Getenv("ORNETIC_SYNTHETIC_AUTH")
	if filepath.Base(dir) != "synthetic" {
		t.Fatal("the isolated Swift export is required")
	}
	raw, err := os.ReadFile(filepath.Join(dir, "o.json"))
	var stored CodexTokenStorage
	if err != nil || json.Unmarshal(raw, &stored) != nil || stored.Type != "codex" || stored.RefreshToken != "fixture-refresh-1" {
		t.Fatal("the exported credential is not readable by v8")
	}
	original := ReadSIWCSystemState
	t.Cleanup(func() { ReadSIWCSystemState = original })
	ReadSIWCSystemState = func(context.Context) ([]byte, error) {
		return []byte("Current System Capabilities are: Graphics Network"), nil
	}
	calls := 0
	auth := &CodexAuth{refreshJournal: &FileRefreshJournal{Dir: dir},
		httpClient: &http.Client{Transport: roundTripFunc(func(*http.Request) (*http.Response, error) {
			calls++
			return nil, errors.New("network not allowed")
		})}}
	const old = "fixture-refresh-0"
	g, err := auth.RefreshTokens(context.Background(), old)
	if err != nil || calls != 0 || g == nil || g.AccessToken != stored.AccessToken || g.RefreshToken != stored.RefreshToken ||
		g.Email != stored.Email || g.AccountID != stored.AccountID || g.Expire != stored.Expire {
		t.Fatal("v8 did not recover the exact exported generation locally")
	}
	// A surviving claim with no confirmed response must also be honored by the incumbent.
	if err := os.Remove(filepath.Join(dir, ".codex-refresh", refreshGrantKey(ClientID, old), "receipt")); err != nil {
		t.Fatal("missing fixture receipt")
	}
	if _, err := auth.RefreshTokens(context.Background(), old); !IsRefreshOutcomeUnknown(err) || calls != 0 {
		t.Fatal("v8 failed to quarantine an uncertain generation")
	}
}
