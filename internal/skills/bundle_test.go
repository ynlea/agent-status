package skills

import (
	"archive/tar"
	"archive/zip"
	"bytes"
	"compress/gzip"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"testing"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func buildTestTarGz(t *testing.T, entries []struct {
	hdr  tar.Header
	body []byte
}) []byte {
	t.Helper()
	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gz)
	for _, e := range entries {
		h := e.hdr
		if h.Typeflag == 0 {
			h.Typeflag = tar.TypeReg
		}
		if h.Typeflag == tar.TypeReg {
			h.Size = int64(len(e.body))
		}
		if h.Mode == 0 {
			h.Mode = 0o644
		}
		if err := tw.WriteHeader(&h); err != nil {
			t.Fatal(err)
		}
		if len(e.body) > 0 {
			if _, err := tw.Write(e.body); err != nil {
				t.Fatal(err)
			}
		}
	}
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	if err := gz.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func buildTestZip(t *testing.T, entries []struct {
	name string
	mode os.FileMode
	body []byte
}) []byte {
	t.Helper()
	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	for _, e := range entries {
		hdr := &zip.FileHeader{
			Name:   e.name,
			Method: zip.Deflate,
		}
		mode := e.mode
		if mode == 0 {
			mode = 0o644
		}
		hdr.SetMode(mode)
		w, err := zw.CreateHeader(hdr)
		if err != nil {
			t.Fatal(err)
		}
		if len(e.body) > 0 {
			if _, err := w.Write(e.body); err != nil {
				t.Fatal(err)
			}
		}
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func TestPackAndUnpackTarGzDeterministicAndPreservesExecBit(t *testing.T) {
	src := t.TempDir()
	if err := os.MkdirAll(filepath.Join(src, "scripts"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(src, "SKILL.md"), []byte("---\nname: demo\ndescription: test\n---\nHello\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	scriptPath := filepath.Join(src, "scripts", "run.sh")
	if err := os.WriteFile(scriptPath, []byte("#!/bin/sh\necho hi\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	// 添加应被排除的文件，确认不会进入归档
	if err := os.WriteFile(filepath.Join(src, ".DS_Store"), []byte("ignore"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(src, apitypes.SkillTrackedManifestFilename), []byte("{}"), 0o644); err != nil {
		t.Fatal(err)
	}

	b1, meta1, err := PackTarGzBytes(src, nil)
	if err != nil {
		t.Fatalf("PackTarGzBytes #1 failed: %v", err)
	}
	b2, meta2, err := PackTarGzBytes(src, nil)
	if err != nil {
		t.Fatalf("PackTarGzBytes #2 failed: %v", err)
	}
	if !bytes.Equal(b1, b2) || meta1.SHA256 != meta2.SHA256 || meta1.TreeSHA256 != meta2.TreeSHA256 {
		t.Fatalf("expected deterministic tar.gz output and identical hashes")
	}
	if meta1.FileCount != 2 {
		t.Fatalf("expected 2 packed files, got %d", meta1.FileCount)
	}

	dst := t.TempDir()
	unpacked, err := UnpackArchiveBytes(b1, dst, nil)
	if err != nil {
		t.Fatalf("UnpackArchiveBytes failed: %v", err)
	}
	if unpacked.SHA256 != meta1.SHA256 || unpacked.TreeSHA256 != meta1.TreeSHA256 {
		t.Fatalf("unpacked meta mismatch: got (%s,%s) want (%s,%s)", unpacked.SHA256, unpacked.TreeSHA256, meta1.SHA256, meta1.TreeSHA256)
	}

	if runtime.GOOS != "windows" {
		st, err := os.Stat(filepath.Join(dst, "scripts", "run.sh"))
		if err != nil {
			t.Fatal(err)
		}
		if st.Mode().Perm() != 0o755 {
			t.Fatalf("expected executable script mode 0755, got %o", st.Mode().Perm())
		}
		stMD, err := os.Stat(filepath.Join(dst, "SKILL.md"))
		if err != nil {
			t.Fatal(err)
		}
		if stMD.Mode().Perm() != 0o644 {
			t.Fatalf("expected SKILL.md mode 0644, got %o", stMD.Mode().Perm())
		}
	}
}

func TestUnpackTarGzSecurityBlocks(t *testing.T) {
	cases := []struct {
		name    string
		hdr     tar.Header
		wantErr error
	}{
		{name: "tar_slip_parent", hdr: tar.Header{Name: "../escape.txt", Typeflag: tar.TypeReg}, wantErr: ErrPathTraversal},
		{name: "tar_slip_nested", hdr: tar.Header{Name: "a/b/../../../escape.txt", Typeflag: tar.TypeReg}, wantErr: ErrPathTraversal},
		{name: "tar_abs_unix", hdr: tar.Header{Name: "/etc/passwd", Typeflag: tar.TypeReg}, wantErr: ErrPathTraversal},
		{name: "tar_abs_windows_drive", hdr: tar.Header{Name: `C:\Windows\evil.txt`, Typeflag: tar.TypeReg}, wantErr: ErrPathTraversal},
		{name: "tar_unc", hdr: tar.Header{Name: `\\server\share\evil.txt`, Typeflag: tar.TypeReg}, wantErr: ErrPathTraversal},
		{name: "tar_nested_drive", hdr: tar.Header{Name: "sub/C:/evil.txt", Typeflag: tar.TypeReg}, wantErr: ErrPathTraversal},
		{name: "tar_symlink", hdr: tar.Header{Name: "link", Typeflag: tar.TypeSymlink, Linkname: "/etc/passwd"}, wantErr: ErrSymlinkBlocked},
		{name: "tar_hardlink", hdr: tar.Header{Name: "hlink", Typeflag: tar.TypeLink, Linkname: "SKILL.md"}, wantErr: ErrHardlinkBlocked},
		{name: "tar_char_device", hdr: tar.Header{Name: "devnull", Typeflag: tar.TypeChar}, wantErr: ErrSpecialFileBlocked},
		{name: "tar_block_device", hdr: tar.Header{Name: "sda", Typeflag: tar.TypeBlock}, wantErr: ErrSpecialFileBlocked},
		{name: "tar_fifo", hdr: tar.Header{Name: "pipe", Typeflag: tar.TypeFifo}, wantErr: ErrSpecialFileBlocked},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			body := []byte("payload")
			if tc.hdr.Typeflag != tar.TypeReg {
				body = nil
			}
			raw := buildTestTarGz(t, []struct {
				hdr  tar.Header
				body []byte
			}{{hdr: tc.hdr, body: body}})

			_, err := UnpackTarGz(bytes.NewReader(raw), t.TempDir(), nil)
			if !errors.Is(err, tc.wantErr) {
				t.Fatalf("case %s: got err=%v, want %v", tc.name, err, tc.wantErr)
			}
		})
	}
}

func TestUnpackZipSecurityBlocksAndStripSingleRoot(t *testing.T) {
	cases := []struct {
		name    string
		entry   string
		mode    os.FileMode
		wantErr error
	}{
		{name: "zip_slip_parent", entry: "../evil.txt", mode: 0o644, wantErr: ErrPathTraversal},
		{name: "zip_slip_backslash", entry: `foo\..\..\evil.txt`, mode: 0o644, wantErr: ErrPathTraversal},
		{name: "zip_abs_path", entry: "/tmp/evil.txt", mode: 0o644, wantErr: ErrPathTraversal},
		{name: "zip_drive_prefix", entry: "D:/evil.txt", mode: 0o644, wantErr: ErrPathTraversal},
		{name: "zip_nul_byte", entry: "SKILL.md\x00.txt", mode: 0o644, wantErr: ErrPathTraversal},
		{name: "zip_symlink", entry: "link.sh", mode: os.ModeSymlink | 0o777, wantErr: ErrSymlinkBlocked},
		{name: "zip_fifo", entry: "fifo", mode: os.ModeNamedPipe | 0o644, wantErr: ErrSpecialFileBlocked},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			raw := buildTestZip(t, []struct {
				name string
				mode os.FileMode
				body []byte
			}{{name: tc.entry, mode: tc.mode, body: []byte("x")}})

			_, err := UnpackZip(bytes.NewReader(raw), int64(len(raw)), t.TempDir(), nil)
			if !errors.Is(err, tc.wantErr) {
				t.Fatalf("case %s: got err=%v, want %v", tc.name, err, tc.wantErr)
			}
		})
	}

	// 验证合法 zip 支持 StripSingleRootDir 且剥离 setuid/world-writable 危险位
	goodZip := buildTestZip(t, []struct {
		name string
		mode os.FileMode
		body []byte
	}{
		{name: "repo-main/SKILL.md", mode: 0o666, body: []byte("---\nname: demo\ndescription: ok\n---\n")},
		{name: "repo-main/scripts/run.sh", mode: os.ModeSetuid | 0o777, body: []byte("#!/bin/sh\necho ok\n")},
		{name: "repo-main/.agent-status-skill.json", mode: 0o644, body: []byte(`{"spoof":true}`)},
	})
	dst := t.TempDir()
	meta, err := UnpackArchiveBytes(goodZip, dst, &BundleOptions{StripSingleRootDir: true})
	if err != nil {
		t.Fatalf("UnpackArchiveBytes valid zip failed: %v", err)
	}
	if meta.FileCount != 2 {
		t.Fatalf("expected 2 files (excluding spoofed manifest), got %d", meta.FileCount)
	}
	if _, err := os.Stat(filepath.Join(dst, "SKILL.md")); err != nil {
		t.Fatalf("expected stripped SKILL.md at root: %v", err)
	}
	if _, err := os.Stat(filepath.Join(dst, apitypes.SkillTrackedManifestFilename)); !os.IsNotExist(err) {
		t.Fatalf("spoofed tracked manifest must never be unpacked")
	}
	if runtime.GOOS != "windows" {
		st, err := os.Stat(filepath.Join(dst, "scripts", "run.sh"))
		if err != nil {
			t.Fatal(err)
		}
		if st.Mode()&os.ModeSetuid != 0 || st.Mode().Perm() != 0o755 {
			t.Fatalf("expected safe mode 0755 without setuid, got %v", st.Mode())
		}
	}
}

func TestUnpackEnforcesSizeAndFileCountLimits(t *testing.T) {
	// 1. Gzip 解压炸弹阻断（小压缩包解压后超限）
	bombPayload := bytes.Repeat([]byte("A"), 200*1024)
	bombTarGz := buildTestTarGz(t, []struct {
		hdr  tar.Header
		body []byte
	}{{hdr: tar.Header{Name: "big.txt", Typeflag: tar.TypeReg}, body: bombPayload}})

	_, err := UnpackTarGz(bytes.NewReader(bombTarGz), t.TempDir(), &BundleOptions{
		MaxCompressedBytes:   1 << 20,
		MaxUncompressedBytes: 32 * 1024,
		MaxFileCount:         10,
	})
	if !errors.Is(err, ErrUncompressedTooLarge) {
		t.Fatalf("expected ErrUncompressedTooLarge for gzip bomb, got %v", err)
	}

	// 2. 压缩体积超限阻断
	_, err = UnpackTarGz(bytes.NewReader(bombTarGz), t.TempDir(), &BundleOptions{
		MaxCompressedBytes:   64,
		MaxUncompressedBytes: 1 << 20,
		MaxFileCount:         10,
	})
	if !errors.Is(err, ErrArchiveTooLarge) {
		t.Fatalf("expected ErrArchiveTooLarge, got %v", err)
	}

	// 3. 文件数超限阻断（zip 与 tar.gz）
	var many []struct {
		name string
		mode os.FileMode
		body []byte
	}
	for i := 0; i < 6; i++ {
		many = append(many, struct {
			name string
			mode os.FileMode
			body []byte
		}{name: filepath.ToSlash(filepath.Join("f", string(rune('a'+i))+".txt")), mode: 0o644, body: []byte("ok")})
	}
	manyZip := buildTestZip(t, many)
	_, err = UnpackZip(bytes.NewReader(manyZip), int64(len(manyZip)), t.TempDir(), &BundleOptions{
		MaxCompressedBytes:   1 << 20,
		MaxUncompressedBytes: 1 << 20,
		MaxFileCount:         5,
	})
	if !errors.Is(err, ErrTooManyFiles) {
		t.Fatalf("expected ErrTooManyFiles, got %v", err)
	}

	// 4. Zip 解压炸弹阻断
	zipBomb := buildTestZip(t, []struct {
		name string
		mode os.FileMode
		body []byte
	}{{name: "bomb.txt", mode: 0o644, body: bombPayload}})
	_, err = UnpackZip(bytes.NewReader(zipBomb), int64(len(zipBomb)), t.TempDir(), &BundleOptions{
		MaxCompressedBytes:   1 << 20,
		MaxUncompressedBytes: 32 * 1024,
		MaxFileCount:         10,
	})
	if !errors.Is(err, ErrUncompressedTooLarge) {
		t.Fatalf("expected ErrUncompressedTooLarge for zip bomb, got %v", err)
	}

	// 5. 打包时源目录含软链必须阻断
	srcWithLink := t.TempDir()
	_ = os.WriteFile(filepath.Join(srcWithLink, "SKILL.md"), []byte("hi"), 0o644)
	if err := os.Symlink("/etc/hosts", filepath.Join(srcWithLink, "evil-link")); err == nil {
		if _, _, err := PackTarGzBytes(srcWithLink, nil); !errors.Is(err, ErrSymlinkBlocked) {
			t.Fatalf("expected PackTarGzBytes to block symlink in source dir, got %v", err)
		}
	}

	// 6. 目标目录已预埋逃逸软链时解包必须拒绝穿越写入，且绝不能在外部创建中间子目录
	outside := t.TempDir()
	trapDest := t.TempDir()
	if err := os.Symlink(outside, filepath.Join(trapDest, "scripts")); err == nil {
		goodTar := buildTestTarGz(t, []struct {
			hdr  tar.Header
			body []byte
		}{
			{hdr: tar.Header{Name: "scripts/nested/sub", Typeflag: tar.TypeDir}, body: nil},
			{hdr: tar.Header{Name: "scripts/nested/sub/pwn.sh", Typeflag: tar.TypeReg}, body: []byte("echo pwn")},
		})
		if _, err := UnpackTarGz(bytes.NewReader(goodTar), trapDest, nil); !errors.Is(err, ErrSymlinkBlocked) {
			t.Fatalf("expected ErrSymlinkBlocked when unpacking through pre-existing escaping dir symlink, got %v", err)
		}
		if _, err := os.Lstat(filepath.Join(outside, "nested")); !os.IsNotExist(err) {
			t.Fatalf("expected no subdirectory created inside symlink target outside root, err=%v", err)
		}
	}

	// 7. 被排除的 .git/* 条目累计解压字节数也计入 MaxUncompressedBytes，阻断隐藏条目解压炸弹
	excludedChunk := bytes.Repeat([]byte("Z"), 20*1024)
	excludedBombTar := buildTestTarGz(t, []struct {
		hdr  tar.Header
		body []byte
	}{
		{hdr: tar.Header{Name: ".git/objects/pack1", Typeflag: tar.TypeReg}, body: excludedChunk},
		{hdr: tar.Header{Name: ".git/objects/pack2", Typeflag: tar.TypeReg}, body: excludedChunk},
		{hdr: tar.Header{Name: "SKILL.md", Typeflag: tar.TypeReg}, body: []byte("ok")},
	})
	_, err = UnpackTarGz(bytes.NewReader(excludedBombTar), t.TempDir(), &BundleOptions{
		MaxCompressedBytes:   1 << 20,
		MaxUncompressedBytes: 32 * 1024,
		MaxFileCount:         10,
	})
	if !errors.Is(err, ErrUncompressedTooLarge) {
		t.Fatalf("expected ErrUncompressedTooLarge for cumulative excluded .git/* decompression bomb, got %v", err)
	}
}
