import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

bool get supportsLocalNativePathPicker =>
    !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

String _cleanPickedPath(String raw) {
  var p = raw.trim();
  if (p.isEmpty) return '';
  if (p.length > 1 && (p.endsWith('/') || p.endsWith(r'\'))) {
    // 保留根目录 "/" 与 Windows 盘符根 "C:\"
    if (!(Platform.isWindows && RegExp(r'^[A-Za-z]:\\$').hasMatch(p))) {
      p = p.substring(0, p.length - 1);
    }
  }
  return p;
}

Future<String?> _tryProcess(String executable, List<String> args) async {
  try {
    final res = await Process.run(
      executable,
      args,
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    if (res.exitCode != 0) return null;
    final out = _cleanPickedPath('${res.stdout}');
    return out.isEmpty ? null : out;
  } catch (_) {
    return null;
  }
}

Future<String?> pickLocalDirectoryImpl({
  String dialogTitle = '选择目录',
}) async {
  if (!supportsLocalNativePathPicker) return null;
  final safeTitle = dialogTitle.replaceAll('"', '').replaceAll("'", '');

  if (Platform.isWindows) {
    final script = '''
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
Add-Type -AssemblyName System.Windows.Forms
\$dlg = New-Object System.Windows.Forms.FolderBrowserDialog
\$dlg.Description = '$safeTitle'
\$dlg.ShowNewFolderButton = \$true
if (\$dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
  Write-Output \$dlg.SelectedPath
}
''';
    return _tryProcess('powershell', [
      '-NoProfile',
      '-STA',
      '-Command',
      script,
    ]);
  }

  if (Platform.isMacOS) {
    return _tryProcess('osascript', [
      '-e',
      'POSIX path of (choose folder with prompt "$safeTitle")',
    ]);
  }

  if (Platform.isLinux) {
    final zenity = await _tryProcess('zenity', [
      '--file-selection',
      '--directory',
      '--title=$safeTitle',
    ]);
    if (zenity != null) return zenity;
    final home = Platform.environment['HOME'] ?? '.';
    final kdialog = await _tryProcess('kdialog', [
      '--getexistingdirectory',
      home,
      '--title',
      safeTitle,
    ]);
    if (kdialog != null) return kdialog;
    return _tryProcess('yad', [
      '--file',
      '--directory',
      '--title=$safeTitle',
    ]);
  }

  return null;
}

Future<String?> pickLocalArchiveFileImpl({
  String dialogTitle = '选择技能归档包',
}) async {
  if (!supportsLocalNativePathPicker) return null;
  final safeTitle = dialogTitle.replaceAll('"', '').replaceAll("'", '');

  if (Platform.isWindows) {
    final script = '''
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
Add-Type -AssemblyName System.Windows.Forms
\$dlg = New-Object System.Windows.Forms.OpenFileDialog
\$dlg.Title = '$safeTitle'
\$dlg.Filter = 'Skill Archives (*.zip;*.tar.gz;*.tgz)|*.zip;*.tar.gz;*.tgz|All Files (*.*)|*.*'
if (\$dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
  Write-Output \$dlg.FileName
}
''';
    return _tryProcess('powershell', [
      '-NoProfile',
      '-STA',
      '-Command',
      script,
    ]);
  }

  if (Platform.isMacOS) {
    return _tryProcess('osascript', [
      '-e',
      'POSIX path of (choose file with prompt "$safeTitle")',
    ]);
  }

  if (Platform.isLinux) {
    final zenity = await _tryProcess('zenity', [
      '--file-selection',
      '--title=$safeTitle',
      '--file-filter=*.zip *.tar.gz *.tgz',
    ]);
    if (zenity != null) return zenity;
    final home = Platform.environment['HOME'] ?? '.';
    return _tryProcess('kdialog', [
      '--getopenfilename',
      home,
      '*.zip *.tar.gz *.tgz',
      '--title',
      safeTitle,
    ]);
  }

  return null;
}
