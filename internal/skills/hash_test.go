package skills

import (
	"errors"
	"os"
	"path/filepath"
	"testing"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestHashDirCRLFNormalizationAndExclusions(t *testing.T) {
	dirLF := t.TempDir()
	dirCRLF := t.TempDir()

	writeFile := func(root, rel string, data []byte) {
		t.Helper()
		full := filepath.Join(root, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, data, 0o644); err != nil {
			t.Fatal(err)
		}
	}

	// LF 目录
	writeFile(dirLF, "SKILL.md", []byte("---\nname: demo\ndescription: hi\n---\nHello\nWorld\n"))
	writeFile(dirLF, "scripts/run.sh", []byte("#!/bin/sh\necho ok\n"))
	writeFile(dirLF, "assets/img.bin", []byte{0x00, 0x01, '\r', '\n', 0xff, 0xfe})

	// CRLF 目录 + 应被自动忽略的噪声文件（.git / __pycache__ / .DS_Store / .agent-status-skill.json）
	writeFile(dirCRLF, "SKILL.md", []byte("---\r\nname: demo\r\ndescription: hi\r\n---\r\nHello\r\nWorld\r\n"))
	writeFile(dirCRLF, "scripts/run.sh", []byte("#!/bin/sh\r\necho ok\r\n"))
	writeFile(dirCRLF, "assets/img.bin", []byte{0x00, 0x01, '\r', '\n', 0xff, 0xfe})
	writeFile(dirCRLF, ".git/HEAD", []byte("ref: refs/heads/main\n"))
	writeFile(dirCRLF, "scripts/__pycache__/run.cpython-312.pyc", []byte{0x00, 0x42})
	writeFile(dirCRLF, ".DS_Store", []byte("junk"))
	writeFile(dirCRLF, "scripts/.DS_Store", []byte("junk2"))
	writeFile(dirCRLF, apitypes.SkillTrackedManifestFilename, []byte(`{"managed_by":"agent-status"}`))

	hLF, err := HashDir(dirLF)
	if err != nil {
		t.Fatalf("HashDir LF failed: %v", err)
	}
	hCRLF, err := HashDir(dirCRLF)
	if err != nil {
		t.Fatalf("HashDir CRLF failed: %v", err)
	}

	if hLF.TreeSHA256 != hCRLF.TreeSHA256 {
		t.Fatalf("expected identical tree hash across LF and CRLF + excluded noise:\nLF:   %s\nCRLF: %s", hLF.TreeSHA256, hCRLF.TreeSHA256)
	}
	if hCRLF.FileCount != 3 {
		t.Fatalf("expected 3 included files, got %d (%+v)", hCRLF.FileCount, hCRLF.Files)
	}
	// 验证文件按 UTF-8 相对路径排序：SKILL.md < assets/img.bin < scripts/run.sh
	if hCRLF.Files[0].Path != "SKILL.md" || hCRLF.Files[1].Path != "assets/img.bin" || hCRLF.Files[2].Path != "scripts/run.sh" {
		t.Fatalf("unexpected sorted file order: %+v", hCRLF.Files)
	}
	if !hCRLF.Files[1].IsBinary || hCRLF.Files[0].IsBinary {
		t.Fatalf("unexpected binary detection flags: %+v", hCRLF.Files)
	}

	// 验证 HashFiles 与 HashDir 完全一致
	memHash, err := HashFiles(map[string][]byte{
		"scripts/run.sh":                      []byte("#!/bin/sh\r\necho ok\r\n"),
		"SKILL.md":                            []byte("---\nname: demo\ndescription: hi\n---\nHello\nWorld\n"),
		"assets/img.bin":                      {0x00, 0x01, '\r', '\n', 0xff, 0xfe},
		apitypes.SkillTrackedManifestFilename: []byte(`{"ignored":true}`),
	})
	if err != nil {
		t.Fatalf("HashFiles failed: %v", err)
	}
	if memHash != hLF.TreeSHA256 {
		t.Fatalf("HashFiles mismatch: got %s want %s", memHash, hLF.TreeSHA256)
	}

	// 验证二进制文件的 \r\n 不会被破坏性改写为 \n
	writeFile(dirCRLF, "assets/img.bin", []byte{0x00, 0x01, '\n', 0xff, 0xfe})
	hBinChanged, err := HashDir(dirCRLF)
	if err != nil {
		t.Fatalf("HashDir binary changed failed: %v", err)
	}
	if hBinChanged.TreeSHA256 == hLF.TreeSHA256 {
		t.Fatalf("expected binary file byte difference to change tree hash")
	}
}

func TestHashDirRejectsSymlinkEscape(t *testing.T) {
	outside := t.TempDir()
	secretPath := filepath.Join(outside, "secret.txt")
	if err := os.WriteFile(secretPath, []byte("top-secret"), 0o600); err != nil {
		t.Fatal(err)
	}

	skillDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(skillDir, "SKILL.md"), []byte("---\nname: x\ndescription: y\n---\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(secretPath, filepath.Join(skillDir, "leak.txt")); err != nil {
		t.Skipf("symlink unavailable: %v", err)
	}

	_, err := HashDir(skillDir)
	if !errors.Is(err, ErrSymlinkEscape) {
		t.Fatalf("expected ErrSymlinkEscape, got %v", err)
	}
}
