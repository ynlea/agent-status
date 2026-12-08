import 'dart:convert';

import 'mcp_models.dart';

/// 从剪贴板或粘贴文本中识别出的单个 MCP 服务配置草稿。
class ParsedMcpServiceSnippet {
  const ParsedMcpServiceSnippet({
    required this.id,
    required this.title,
    required this.transport,
    required this.sourceFormat,
    this.url = '',
    this.headers = const {},
    this.command = '',
    this.args = const [],
    this.cwd = '',
    this.env = const {},
  });

  final String id;
  final String title;
  final String transport;
  final String sourceFormat; // JSON | TOML | CLI | URL
  final String url;
  final Map<String, String> headers;
  final String command;
  final List<String> args;
  final String cwd;
  final Map<String, String> env;

  String get summaryEndpoint {
    if (transport == kMCPTransportStdio) {
      return args.isEmpty ? command : '$command ${args.join(' ')}';
    }
    return url;
  }
}

/// 解析结果：支持一次粘贴包含多个服务时返回全部候选项，供用户点选。
class McpSnippetParseResult {
  const McpSnippetParseResult({
    this.items = const [],
    this.error,
  });

  final List<ParsedMcpServiceSnippet> items;
  final String? error;

  bool get ok => items.isNotEmpty && error == null;
}

/// 将任意名称或包名规范化为合法的 MCP 服务标识 slug。
String slugifyMcpId(String raw) {
  var s = raw.trim().toLowerCase();
  if (s.startsWith('@') && s.contains('/')) {
    s = s.substring(s.indexOf('/') + 1);
  }
  for (final prefix in const ['mcp-server-', 'server-', 'mcp_server_']) {
    if (s.startsWith(prefix) && s.length > prefix.length) {
      s = s.substring(prefix.length);
      break;
    }
  }
  final cleaned = s
      .replaceAll(RegExp(r'[^a-z0-9_-]+'), '-')
      .replaceAll(RegExp(r'-{2,}'), '-')
      .replaceAll(RegExp(r'^[-_]+|[-_]+$'), '');
  if (cleaned.isEmpty) return '';
  final truncated = cleaned.length > 48 ? cleaned.substring(0, 48) : cleaned;
  return validMcpSlug(truncated) ? truncated : '';
}

/// 支持引号与转义的轻量命令行分词器（兼容 npx / uvx / claude mcp add）。
List<String> splitShellCommand(String raw) {
  final out = <String>[];
  final buf = StringBuffer();
  String? quote;
  var escaping = false;
  var hasToken = false;

  for (var i = 0; i < raw.length; i++) {
    final ch = raw[i];
    if (escaping) {
      buf.write(ch);
      escaping = false;
      hasToken = true;
      continue;
    }
    if (ch == r'\' && quote != "'") {
      escaping = true;
      hasToken = true;
      continue;
    }
    if (quote != null) {
      if (ch == quote) {
        quote = null;
      } else {
        buf.write(ch);
      }
      hasToken = true;
      continue;
    }
    if (ch == '"' || ch == "'") {
      quote = ch;
      hasToken = true;
      continue;
    }
    if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n') {
      if (hasToken) {
        out.add(buf.toString());
        buf.clear();
        hasToken = false;
      }
      continue;
    }
    buf.write(ch);
    hasToken = true;
  }
  if (hasToken) {
    out.add(buf.toString());
  }
  return out;
}

/// 万能配置片段识别入口：自动兼容标准 JSON/JSONC、无外层括号片段、Codex TOML、
/// `claude mcp add`、`npx/uvx` 启动命令与远程 URL。
McpSnippetParseResult parseMcpServiceSnippets(String input) {
  final cleaned = _stripCodeFences(input).trim();
  if (cleaned.isEmpty) {
    return const McpSnippetParseResult(error: '请先粘贴 JSON、TOML、启动命令或服务地址');
  }

  // 1. 优先尝试 JSON / JSONC（含无外层花括号的 "name": { ... } 片段）
  final looksLikeJson = cleaned.startsWith('{') ||
      cleaned.startsWith('"') ||
      cleaned.startsWith('//') ||
      cleaned.startsWith('/*');
  if (looksLikeJson) {
    final jsonRes = _tryParseJson(cleaned);
    if (jsonRes.ok) return jsonRes;
    // 若明确以 { 开头却解析失败，直接返回友好的 JSON 错误信息
    if (cleaned.startsWith('{')) {
      return jsonRes;
    }
  }

  // 2. Codex / 标准 TOML 片段（含 [mcp_servers.xxx]）
  if (cleaned.contains('[mcp_servers') ||
      RegExp(r'^\s*(command|url)\s*=', multiLine: true).hasMatch(cleaned)) {
    final tomlRes = _tryParseToml(cleaned);
    if (tomlRes.ok) return tomlRes;
  }

  // 3. 裸 URL（单行 http:// 或 https://）
  if (!cleaned.contains('\n') &&
      !cleaned.contains(' ') &&
      (cleaned.startsWith('https://') || cleaned.startsWith('http://'))) {
    final uri = Uri.tryParse(cleaned);
    if (uri != null && uri.host.isNotEmpty) {
      final isSse = uri.path.toLowerCase().endsWith('/sse');
      final derived = _deriveIdFromUri(uri);
      return McpSnippetParseResult(
        items: [
          ParsedMcpServiceSnippet(
            id: derived,
            title: derived,
            transport: isSse ? kMCPTransportSSE : kMCPTransportStreamableHTTP,
            sourceFormat: 'URL',
            url: cleaned,
          ),
        ],
      );
    }
  }

  // 4. CLI 命令行（claude mcp add ... / npx ... / uvx ... / python3 ... 等）
  final cliRes = _tryParseCli(cleaned);
  if (cliRes.ok) return cliRes;

  // 5. 兜底再试一次 JSON（例如前面有说明文字包着 JSON）
  final firstBrace = cleaned.indexOf('{');
  final lastBrace = cleaned.lastIndexOf('}');
  if (firstBrace >= 0 && lastBrace > firstBrace) {
    final sub = cleaned.substring(firstBrace, lastBrace + 1);
    final fallback = _tryParseJson(sub);
    if (fallback.ok) return fallback;
  }

  return const McpSnippetParseResult(
    error: '未识别到有效的 MCP 配置，支持 JSON / TOML / npx 命令或远程地址',
  );
}

/// 将当前表单内容格式化为标准 `mcpServers` JSON 片段，支持表单与 JSON 双向同步。
String formatMcpServiceAsJson({
  required String id,
  required String transport,
  required String url,
  required Map<String, String> headers,
  required String command,
  required List<String> args,
  required String cwd,
  required Map<String, String> env,
}) {
  final key = id.trim().isEmpty ? 'my-service' : id.trim();
  final body = <String, dynamic>{};
  if (transport == kMCPTransportStdio) {
    body['command'] = command.trim();
    if (args.isNotEmpty) {
      body['args'] = args;
    }
    if (cwd.trim().isNotEmpty) {
      body['cwd'] = cwd.trim();
    }
    if (env.isNotEmpty) {
      body['env'] = env;
    }
  } else {
    body['type'] = transport == kMCPTransportSSE ? 'sse' : 'http';
    body['url'] = url.trim();
    if (headers.isNotEmpty) {
      body['headers'] = headers;
    }
  }
  const encoder = JsonEncoder.withIndent('  ');
  return encoder.convert({
    'mcpServers': {key: body},
  });
}

String _stripCodeFences(String raw) {
  final trimmed = raw.trim();
  final fenceMatch = RegExp(
    r'^```[a-zA-Z0-9_-]*\s*\n([\s\S]*?)\n?```$',
  ).firstMatch(trimmed);
  if (fenceMatch != null) {
    return fenceMatch.group(1) ?? trimmed;
  }
  return trimmed;
}

/// 剥离 JSONC 注释（`//`、`/* */`）与尾随逗号，严格保留字符串字面量内的 `//`。
String _normalizeJsonc(String input) {
  final buf = StringBuffer();
  var inString = false;
  var escaping = false;
  var i = 0;

  while (i < input.length) {
    final ch = input[i];
    if (inString) {
      buf.write(ch);
      if (escaping) {
        escaping = false;
      } else if (ch == r'\') {
        escaping = true;
      } else if (ch == '"') {
        inString = false;
      }
      i++;
      continue;
    }
    if (ch == '"') {
      inString = true;
      buf.write(ch);
      i++;
      continue;
    }
    if (ch == '/' && i + 1 < input.length && input[i + 1] == '/') {
      i += 2;
      while (i < input.length && input[i] != '\n') {
        i++;
      }
      continue;
    }
    if (ch == '/' && i + 1 < input.length && input[i + 1] == '*') {
      i += 2;
      while (i + 1 < input.length &&
          !(input[i] == '*' && input[i + 1] == '/')) {
        i++;
      }
      i = (i + 2 <= input.length) ? i + 2 : input.length;
      continue;
    }
    buf.write(ch);
    i++;
  }

  // 清除对象/数组闭合前的尾随逗号
  final noComments = buf.toString();
  final out = StringBuffer();
  inString = false;
  escaping = false;
  for (var j = 0; j < noComments.length; j++) {
    final ch = noComments[j];
    if (inString) {
      out.write(ch);
      if (escaping) {
        escaping = false;
      } else if (ch == r'\') {
        escaping = true;
      } else if (ch == '"') {
        inString = false;
      }
      continue;
    }
    if (ch == '"') {
      inString = true;
      out.write(ch);
      continue;
    }
    if (ch == ',') {
      var k = j + 1;
      while (k < noComments.length &&
          (noComments[k] == ' ' ||
              noComments[k] == '\t' ||
              noComments[k] == '\r' ||
              noComments[k] == '\n')) {
        k++;
      }
      if (k < noComments.length &&
          (noComments[k] == '}' || noComments[k] == ']')) {
        continue;
      }
    }
    out.write(ch);
  }
  return out.toString().trim();
}

McpSnippetParseResult _tryParseJson(String raw) {
  var normalized = _normalizeJsonc(raw);
  if (normalized.endsWith(',')) {
    normalized = normalized.substring(0, normalized.length - 1).trim();
  }
  // 支持用户直接复制 "github": { "command": "npx", ... } 片段而漏掉外层花括号
  if (!normalized.startsWith('{') &&
      normalized.startsWith('"') &&
      normalized.contains(':')) {
    normalized = '{$normalized}';
  }

  dynamic decoded;
  try {
    decoded = jsonDecode(normalized);
  } catch (_) {
    return const McpSnippetParseResult(error: 'JSON 语法不完整，请检查引号或括号');
  }
  if (decoded is! Map) {
    return const McpSnippetParseResult(error: '配置片段需为 JSON 对象');
  }
  final root = decoded.cast<String, dynamic>();
  final items = <ParsedMcpServiceSnippet>[];

  void parseMapEntries(Map<String, dynamic> map) {
    for (final entry in map.entries) {
      if (entry.value is! Map) continue;
      final item = _parseServiceObject(
        (entry.value as Map).cast<String, dynamic>(),
        fallbackName: entry.key,
        sourceFormat: 'JSON',
      );
      if (item != null) items.add(item);
    }
  }

  if (root['mcpServers'] is Map) {
    parseMapEntries((root['mcpServers'] as Map).cast<String, dynamic>());
  } else if (root['mcp'] is Map && (root['mcp'] as Map)['servers'] is Map) {
    parseMapEntries(
      ((root['mcp'] as Map)['servers'] as Map).cast<String, dynamic>(),
    );
  } else if (root['servers'] is Map) {
    parseMapEntries((root['servers'] as Map).cast<String, dynamic>());
  } else if (_looksLikeSingleServiceDef(root)) {
    final item = _parseServiceObject(root, sourceFormat: 'JSON');
    if (item != null) items.add(item);
  } else {
    parseMapEntries(root);
  }

  if (items.isEmpty) {
    return const McpSnippetParseResult(
      error: '未识别到 command 或 url 字段，请检查配置结构',
    );
  }
  return McpSnippetParseResult(items: items);
}

bool _looksLikeSingleServiceDef(Map<String, dynamic> map) {
  return map.containsKey('command') ||
      map.containsKey('url') ||
      map.containsKey('httpUrl') ||
      map.containsKey('serverUrl') ||
      map.containsKey('baseUrl');
}

ParsedMcpServiceSnippet? _parseServiceObject(
  Map<String, dynamic> def, {
  String fallbackName = '',
  required String sourceFormat,
}) {
  final rawName = '${def['name'] ?? def['title'] ?? fallbackName}'.trim();
  final rawUrl =
      '${def['url'] ?? def['httpUrl'] ?? def['serverUrl'] ?? def['baseUrl'] ?? ''}'
          .trim();
  var cmd = '${def['command'] ?? ''}'.trim();
  final rawType = '${def['type'] ?? def['transport'] ?? ''}'.trim().toLowerCase();

  var args = <String>[];
  final rawArgs = def['args'];
  if (rawArgs is List) {
    args = [
      for (final a in rawArgs)
        if ('$a'.trim().isNotEmpty) '$a'.trim(),
    ];
  } else if (rawArgs is String && rawArgs.trim().isNotEmpty) {
    args = splitShellCommand(rawArgs);
  }
  // 若 command 里带了完整命令且 args 为空，自动拆分
  if (cmd.contains(' ') && args.isEmpty) {
    final parts = splitShellCommand(cmd);
    if (parts.length > 1) {
      cmd = parts.first;
      args = parts.sublist(1);
    }
  }

  final cwd = '${def['cwd'] ?? ''}'.trim();
  final env = <String, String>{};
  if (def['env'] is Map) {
    for (final e in (def['env'] as Map).entries) {
      final k = '${e.key}'.trim();
      if (k.isNotEmpty) env[k] = '${e.value}';
    }
  }

  final headers = <String, String>{};
  final rawHeaders = def['headers'] ?? def['http_headers'] ?? def['httpHeaders'];
  if (rawHeaders is Map) {
    for (final e in rawHeaders.entries) {
      final k = '${e.key}'.trim();
      if (k.isNotEmpty) headers[k] = '${e.value}';
    }
  }
  final bearerVar = '${def['bearer_token_env_var'] ?? ''}'.trim();
  if (bearerVar.isNotEmpty && !headers.containsKey('Authorization')) {
    headers['Authorization'] = 'Bearer \${secret:$bearerVar}';
  }

  if (cmd.isNotEmpty && (rawType.isEmpty || rawType == 'stdio')) {
    final derivedId = _pickBestId(
      rawName: rawName,
      cmd: cmd,
      args: args,
    );
    return ParsedMcpServiceSnippet(
      id: derivedId,
      title: rawName.isNotEmpty ? rawName : derivedId,
      transport: kMCPTransportStdio,
      sourceFormat: sourceFormat,
      command: cmd,
      args: args,
      cwd: cwd,
      env: env,
    );
  }

  if (rawUrl.isNotEmpty) {
    final uri = Uri.tryParse(rawUrl);
    final isSse = rawType == 'sse' ||
        (rawType.isEmpty &&
            uri != null &&
            uri.path.toLowerCase().endsWith('/sse'));
    final derivedId = _pickBestId(rawName: rawName, uri: uri);
    return ParsedMcpServiceSnippet(
      id: derivedId,
      title: rawName.isNotEmpty ? rawName : derivedId,
      transport: isSse ? kMCPTransportSSE : kMCPTransportStreamableHTTP,
      sourceFormat: sourceFormat,
      url: rawUrl,
      headers: headers,
    );
  }

  return null;
}

McpSnippetParseResult _tryParseToml(String raw) {
  final servers = <String, Map<String, dynamic>>{};
  var currentServer = '';
  var currentSubTable = ''; // '' | 'env' | 'headers'

  Map<String, dynamic> ensureServer(String name) =>
      servers.putIfAbsent(name, () => <String, dynamic>{});

  for (final rawLine in raw.split('\n')) {
    final line = _stripTomlComment(rawLine).trim();
    if (line.isEmpty) continue;

    final secMatch = RegExp(r'^\[(.+)\]$').firstMatch(line);
    if (secMatch != null) {
      final path = secMatch.group(1)!.trim();
      final parts = _splitTomlPath(path);
      if (parts.length >= 2 && parts[0] == 'mcp_servers') {
        currentServer = parts[1];
        ensureServer(currentServer);
        if (parts.length >= 3) {
          final sub = parts[2].toLowerCase();
          if (sub == 'env') {
            currentSubTable = 'env';
          } else if (sub == 'http_headers' || sub == 'headers') {
            currentSubTable = 'headers';
          } else {
            currentSubTable = '';
          }
        } else {
          currentSubTable = '';
        }
      } else {
        currentServer = '';
        currentSubTable = '';
      }
      continue;
    }

    final eq = line.indexOf('=');
    if (eq <= 0) continue;
    final key = _unquoteTomlString(line.substring(0, eq).trim());
    final valRaw = line.substring(eq + 1).trim();
    if (key.isEmpty) continue;

    final targetName = currentServer.isEmpty ? 'mcp-service' : currentServer;
    final srv = ensureServer(targetName);

    if (currentSubTable == 'env' || currentSubTable == 'headers') {
      final bucket =
          (srv[currentSubTable] as Map<String, dynamic>?) ?? <String, dynamic>{};
      bucket[key] = _parseTomlValue(valRaw);
      srv[currentSubTable] = bucket;
    } else {
      final parsed = _parseTomlValue(valRaw);
      if (key == 'http_headers' || key == 'headers') {
        if (parsed is Map) srv['headers'] = parsed;
      } else {
        srv[key] = parsed;
      }
    }
  }

  final items = <ParsedMcpServiceSnippet>[];
  for (final e in servers.entries) {
    final item = _parseServiceObject(
      e.value,
      fallbackName: e.key == 'mcp-service' ? '' : e.key,
      sourceFormat: 'TOML',
    );
    if (item != null) items.add(item);
  }
  if (items.isEmpty) {
    return const McpSnippetParseResult(error: '未识别到有效的 TOML MCP 配置');
  }
  return McpSnippetParseResult(items: items);
}

String _stripTomlComment(String line) {
  var inSingle = false;
  var inDouble = false;
  var escaping = false;
  for (var i = 0; i < line.length; i++) {
    final ch = line[i];
    if (escaping) {
      escaping = false;
      continue;
    }
    if (ch == r'\' && inDouble) {
      escaping = true;
      continue;
    }
    if (ch == '"' && !inSingle) {
      inDouble = !inDouble;
    } else if (ch == "'" && !inDouble) {
      inSingle = !inSingle;
    } else if (ch == '#' && !inSingle && !inDouble) {
      return line.substring(0, i);
    }
  }
  return line;
}

List<String> _splitTomlPath(String path) {
  final parts = <String>[];
  final buf = StringBuffer();
  String? quote;
  for (var i = 0; i < path.length; i++) {
    final ch = path[i];
    if (quote != null) {
      if (ch == quote) {
        quote = null;
      } else {
        buf.write(ch);
      }
      continue;
    }
    if (ch == '"' || ch == "'") {
      quote = ch;
      continue;
    }
    if (ch == '.') {
      if (buf.isNotEmpty) {
        parts.add(buf.toString().trim());
        buf.clear();
      }
      continue;
    }
    buf.write(ch);
  }
  if (buf.isNotEmpty) {
    parts.add(buf.toString().trim());
  }
  return parts;
}

String _unquoteTomlString(String raw) {
  final s = raw.trim();
  if (s.length >= 2 &&
      ((s.startsWith('"') && s.endsWith('"')) ||
          (s.startsWith("'") && s.endsWith("'")))) {
    return s.substring(1, s.length - 1);
  }
  return s;
}

dynamic _parseTomlValue(String raw) {
  final s = raw.trim();
  if (s.startsWith('[') && s.endsWith(']')) {
    final inner = s.substring(1, s.length - 1).trim();
    if (inner.isEmpty) return <String>[];
    final items = <String>[];
    final buf = StringBuffer();
    String? quote;
    for (var i = 0; i < inner.length; i++) {
      final ch = inner[i];
      if (quote != null) {
        if (ch == quote) {
          quote = null;
        } else {
          buf.write(ch);
        }
        continue;
      }
      if (ch == '"' || ch == "'") {
        quote = ch;
        continue;
      }
      if (ch == ',') {
        final v = _unquoteTomlString(buf.toString());
        if (v.isNotEmpty) items.add(v);
        buf.clear();
        continue;
      }
      buf.write(ch);
    }
    final last = _unquoteTomlString(buf.toString());
    if (last.isNotEmpty) items.add(last);
    return items;
  }
  if (s.startsWith('{') && s.endsWith('}')) {
    final inner = s.substring(1, s.length - 1).trim();
    final map = <String, dynamic>{};
    if (inner.isEmpty) return map;
    for (final part in inner.split(',')) {
      final eq = part.indexOf('=');
      if (eq <= 0) continue;
      final k = _unquoteTomlString(part.substring(0, eq).trim());
      final v = _unquoteTomlString(part.substring(eq + 1).trim());
      if (k.isNotEmpty) map[k] = v;
    }
    return map;
  }
  return _unquoteTomlString(s);
}

McpSnippetParseResult _tryParseCli(String raw) {
  var line = raw.replaceAll('\\\r\n', ' ').replaceAll('\\\n', ' ').trim();
  if (line.contains('\n')) {
    // 若多行中某行是 claude mcp add 或 npx/uvx，取该行
    final lines = line
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty && !e.startsWith('#'))
        .toList();
    if (lines.isEmpty) {
      return const McpSnippetParseResult(error: '空命令行');
    }
    line = lines.first;
  }
  if (line.startsWith(r'$ ')) {
    line = line.substring(2).trim();
  }
  final tokens = splitShellCommand(line);
  if (tokens.isEmpty) {
    return const McpSnippetParseResult(error: '空命令行');
  }

  // 支持 `claude mcp add ...`
  if (tokens.length >= 4 &&
      tokens[0].toLowerCase() == 'claude' &&
      tokens[1].toLowerCase() == 'mcp' &&
      tokens[2].toLowerCase() == 'add') {
    var transport = '';
    final env = <String, String>{};
    final headers = <String, String>{};
    final positional = <String>[];
    var afterDoubleDash = false;
    final cmdTokens = <String>[];

    for (var i = 3; i < tokens.length; i++) {
      final tok = tokens[i];
      if (afterDoubleDash) {
        cmdTokens.add(tok);
        continue;
      }
      if (tok == '--') {
        afterDoubleDash = true;
        continue;
      }
      if ((tok == '-t' || tok == '--transport') && i + 1 < tokens.length) {
        transport = tokens[++i].toLowerCase();
        continue;
      }
      if ((tok == '-s' || tok == '--scope') && i + 1 < tokens.length) {
        i++;
        continue;
      }
      if ((tok == '-e' || tok == '--env') && i + 1 < tokens.length) {
        final kv = tokens[++i];
        final eq = kv.indexOf('=');
        if (eq > 0) {
          env[kv.substring(0, eq).trim()] = kv.substring(eq + 1);
        }
        continue;
      }
      if ((tok == '-H' || tok == '--header') && i + 1 < tokens.length) {
        final hv = tokens[++i];
        final sep = hv.contains(':') ? hv.indexOf(':') : hv.indexOf('=');
        if (sep > 0) {
          headers[hv.substring(0, sep).trim()] = hv.substring(sep + 1).trim();
        }
        continue;
      }
      if (tok.startsWith('-')) continue;
      positional.add(tok);
    }

    if (positional.isEmpty) {
      return const McpSnippetParseResult(error: '未识别到服务名或地址');
    }
    final name = positional.first;
    final rest = [...positional.skip(1), ...cmdTokens];
    if (rest.isNotEmpty &&
        (rest.first.startsWith('http://') ||
            rest.first.startsWith('https://') ||
            transport == 'http' ||
            transport == 'sse')) {
      final url = rest.first;
      final isSse = transport == 'sse' ||
          url.toLowerCase().endsWith('/sse');
      final id = slugifyMcpId(name);
      return McpSnippetParseResult(
        items: [
          ParsedMcpServiceSnippet(
            id: id,
            title: name,
            transport: isSse ? kMCPTransportSSE : kMCPTransportStreamableHTTP,
            sourceFormat: 'CLI',
            url: url,
            headers: headers,
          ),
        ],
      );
    }
    if (rest.isNotEmpty) {
      final id = slugifyMcpId(name);
      return McpSnippetParseResult(
        items: [
          ParsedMcpServiceSnippet(
            id: id,
            title: name,
            transport: kMCPTransportStdio,
            sourceFormat: 'CLI',
            command: rest.first,
            args: rest.sublist(1),
            env: env,
          ),
        ],
      );
    }
  }

  // 支持直接粘贴 npx / uvx / bunx / pnpx / node / python / python3 / deno 启动命令
  const knownLaunchers = {
    'npx',
    'uvx',
    'uv',
    'bunx',
    'pnpx',
    'node',
    'python',
    'python3',
    'deno',
    'go',
  };
  final head = tokens.first.toLowerCase();
  if (knownLaunchers.contains(head) && tokens.length >= 2) {
    final args = tokens.sublist(1);
    final id = _pickBestId(rawName: '', cmd: tokens.first, args: args);
    return McpSnippetParseResult(
      items: [
        ParsedMcpServiceSnippet(
          id: id,
          title: id,
          transport: kMCPTransportStdio,
          sourceFormat: 'CLI',
          command: tokens.first,
          args: args,
        ),
      ],
    );
  }

  return const McpSnippetParseResult(error: '未识别到有效的 MCP 命令');
}

String _pickBestId({
  required String rawName,
  String cmd = '',
  List<String> args = const [],
  Uri? uri,
}) {
  if (rawName.isNotEmpty) {
    final s = slugifyMcpId(rawName);
    if (s.isNotEmpty) return s;
  }
  if (uri != null) {
    final s = _deriveIdFromUri(uri);
    if (s.isNotEmpty) return s;
  }
  for (final arg in args) {
    if (arg.startsWith('-')) continue;
    final s = slugifyMcpId(arg);
    if (s.isNotEmpty) return s;
  }
  return slugifyMcpId(cmd);
}

String _deriveIdFromUri(Uri uri) {
  final hostParts = uri.host
      .toLowerCase()
      .split('.')
      .where((p) => p.isNotEmpty && p != 'www' && p != 'mcp' && p != 'api')
      .toList();
  if (hostParts.isNotEmpty &&
      hostParts.first != '127' &&
      hostParts.first != 'localhost') {
    final s = slugifyMcpId(hostParts.first);
    if (s.isNotEmpty) return s;
  }
  final segs = uri.pathSegments
      .where((p) => p.isNotEmpty && p.toLowerCase() != 'mcp' && p.toLowerCase() != 'sse')
      .toList();
  if (segs.isNotEmpty) {
    final s = slugifyMcpId(segs.last);
    if (s.isNotEmpty) return s;
  }
  return '';
}
