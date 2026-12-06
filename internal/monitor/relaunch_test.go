package monitor

import "testing"

func TestIsSupervisedDetection(t *testing.T) {
	t.Setenv(EnvSupervised, "")
	t.Setenv("INVOCATION_ID", "")
	if IsSupervised() {
		t.Fatalf("expected unsupervised when no env set")
	}

	t.Setenv(EnvSupervised, "1")
	if !IsSupervised() {
		t.Fatalf("expected supervised when %s=1", EnvSupervised)
	}

	t.Setenv(EnvSupervised, "true")
	if !IsSupervised() {
		t.Fatalf("expected supervised when %s=true", EnvSupervised)
	}

	t.Setenv(EnvSupervised, "")
	t.Setenv("INVOCATION_ID", "abc123")
	if !IsSupervised() {
		t.Fatalf("expected supervised when INVOCATION_ID is set")
	}
	if !NeedsNonZeroExitForRestart() {
		t.Fatalf("expected NeedsNonZeroExitForRestart when only INVOCATION_ID is set")
	}

	t.Setenv(EnvSupervised, "1")
	if NeedsNonZeroExitForRestart() {
		t.Fatalf("expected NeedsNonZeroExitForRestart=false when %s=1", EnvSupervised)
	}
}
