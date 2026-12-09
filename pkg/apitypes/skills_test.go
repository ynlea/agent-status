package apitypes

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func TestSkillValidationHelpers(t *testing.T) {
	if !ValidSkillSlug("code-review") || !ValidSkillSlug("go_lint1") || !ValidSkillSlug("a") {
		t.Fatalf("expected valid skill slugs to pass")
	}
	for _, bad := range []string{"", ".", "..", "synced", ".system", ".trash", ".staging", "-bad", "UpperCase", "a/b", "a\\b", strings.Repeat("a", 65)} {
		if ValidSkillSlug(bad) {
			t.Fatalf("expected invalid skill slug %q to fail", bad)
		}
	}

	if !ValidSkillScope(SkillScopeGlobal) || !ValidSkillScope(SkillScopeDeviceLocal) || !ValidSkillScope(SkillScopeProject) {
		t.Fatalf("expected valid scopes to pass")
	}
	if ValidSkillScope("unknown") {
		t.Fatalf("expected unknown scope to fail")
	}

	if NormalizeSkillDeployMode("") != SkillDeployModeAuto || NormalizeSkillDeployMode("COPY") != SkillDeployModeCopy {
		t.Fatalf("unexpected NormalizeSkillDeployMode behavior")
	}
	for _, m := range []string{"", "auto", "symlink", "junction", "copy"} {
		if !ValidSkillDeployMode(m) {
			t.Fatalf("expected deploy mode %q to be valid", m)
		}
	}
	if ValidSkillDeployMode("hardlink") {
		t.Fatalf("expected unsupported deploy mode hardlink to fail")
	}

	for _, a := range []string{SkillConflictActionKeepLocal, SkillConflictActionAdoptToHub, SkillConflictActionSnapshotAndOverwrite} {
		if !ValidSkillConflictAction(a) {
			t.Fatalf("expected conflict action %q to be valid", a)
		}
	}
	if ValidSkillConflictAction("force_delete") {
		t.Fatalf("expected unknown conflict action to fail")
	}

	defaults := DefaultSkillSettings()
	if defaults.DefaultDeployMode != SkillDeployModeAuto || defaults.AutoCheckUpdates || !defaults.BlockHighRiskByDefault {
		t.Fatalf("unexpected DefaultSkillSettings: %+v", defaults)
	}
	if defaults.MaxBundleCompressedBytes != SkillDefaultMaxCompressedBytes || defaults.MaxBundleFileCount != SkillDefaultMaxFileCount {
		t.Fatalf("unexpected default bundle limits: %+v", defaults)
	}
}

func TestSkillCommandsAndStagesRegistered(t *testing.T) {
	skillCmds := []string{
		CommandTypeSkillScan,
		CommandTypeSkillImportCommit,
		CommandTypeSkillPreviewApply,
		CommandTypeSkillFetchSource,
		CommandTypeSkillReadFile,
		CommandTypeSkillResolveConflict,
		CommandTypeSkillCheckUpdates,
		CommandTypeSkillListSnapshots,
		CommandTypeSkillRestoreSnapshot,
	}
	for _, cmd := range skillCmds {
		if !ValidMonitorCommandType(cmd) {
			t.Fatalf("skill command %q must be accepted by ValidMonitorCommandType", cmd)
		}
		if !ValidCommandType(cmd) {
			t.Fatalf("skill command %q must be accepted by ValidCommandType", cmd)
		}
	}

	stages := []string{
		CommandStageFetching,
		CommandStageAuditing,
		CommandStageUnpacking,
		CommandStageSyncing,
	}
	for _, stage := range stages {
		if !ValidCommandProgressStage(stage) {
			t.Fatalf("skill stage %q must be accepted by ValidCommandProgressStage", stage)
		}
	}
	if ValidCommandProgressStage("unknown_stage") {
		t.Fatalf("unexpected acceptance of unknown stage")
	}

	if WSSkillConfigUpdated != "skill_config_updated" || WSSkillStatusUpdated != "skill_status_updated" {
		t.Fatalf("unexpected skill WS event constants: %q %q", WSSkillConfigUpdated, WSSkillStatusUpdated)
	}
}

func TestSkillCommandPayloadBackwardCompatAndRoundTrip(t *testing.T) {
	p := CommandPayload{TargetVersion: "v1.0.0"}
	raw, err := json.Marshal(p)
	if err != nil {
		t.Fatalf("marshal empty skill command payload: %v", err)
	}
	if strings.Contains(string(raw), `"skill"`) {
		t.Fatalf("expected skill field to be omitted when nil: %s", string(raw))
	}

	p.Skill = &SkillCommandPayload{
		SkillID:        "code-review",
		ClientID:       "claude-code",
		RelativePath:   "scripts/check.sh",
		MaxBytes:       SkillReadFileMaxBytes,
		ConflictAction: SkillConflictActionSnapshotAndOverwrite,
	}
	raw, err = json.Marshal(p)
	if err != nil {
		t.Fatalf("marshal populated skill command payload: %v", err)
	}
	var decoded CommandPayload
	if err := json.Unmarshal(raw, &decoded); err != nil {
		t.Fatalf("unmarshal command payload: %v", err)
	}
	if decoded.Skill == nil || decoded.Skill.SkillID != "code-review" || decoded.Skill.ConflictAction != SkillConflictActionSnapshotAndOverwrite {
		t.Fatalf("unexpected decoded skill payload: %+v", decoded.Skill)
	}

	env := SkillConfigSyncEnvelope{
		Version:     3,
		ConfigHash:  "abc123",
		MachineID:   "m1",
		GeneratedAt: time.Unix(1700000000, 0).UTC(),
		Settings:    DefaultSkillSettings(),
		Skills: []SkillRecord{
			{
				ID:           "pdf",
				Slug:         "pdf",
				Name:         "pdf",
				Description:  "PDF helper",
				Scope:        SkillScopeGlobal,
				Enabled:      true,
				BundleSHA256: "deadbeef",
				TreeSHA256:   "cafebabe",
				Extensions:   map[string]any{"disabled": false, "custom": "ok"},
			},
		},
		Assignments: []SkillAssignment{
			{SkillID: "pdf", ClientID: "claude-code", Enabled: true},
		},
	}
	envRaw, err := json.Marshal(env)
	if err != nil {
		t.Fatalf("marshal sync envelope: %v", err)
	}
	var envOut SkillConfigSyncEnvelope
	if err := json.Unmarshal(envRaw, &envOut); err != nil {
		t.Fatalf("unmarshal sync envelope: %v", err)
	}
	if envOut.Version != 3 || len(envOut.Skills) != 1 || envOut.Skills[0].Slug != "pdf" {
		t.Fatalf("unexpected decoded sync envelope: %+v", envOut)
	}
}
