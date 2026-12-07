#!/usr/bin/env node
/**
 * 对上游 PC2005-cloud/dsh-pet（MIT 协议）打包应用施加最小补丁：
 * 1. src/app/main.ts：调用既有 writeStandaloneRuntime() 落盘 standalone-runtime.json（含 pid/port/token），
 *    并在 will-quit 时安全清理；向 startRouter 注入 onShutdown 回调。
 * 2. src/app/router.ts：支持已鉴权的 POST /shutdown 优雅停机，并放宽 requestTimeout 至 30s 避免长轮询撞超时。
 * 3. runtime/electron-helper/sprite/menu.js：将「轻芽」注册的右键快捷项直接置顶到主菜单，不再深藏在「更多」子菜单里。
 *
 * 用法：node scripts/dsh-pet/apply-patch.mjs <path-to-dsh-pet-package-dir>
 */
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';

const targetArg = process.argv[2];
if (!targetArg) {
  console.error('用法：node scripts/dsh-pet/apply-patch.mjs <dsh-pet 包目录>');
  process.exit(2);
}

const pkgDir = resolve(targetArg);
const mainPath = join(pkgDir, 'src', 'app', 'main.ts');
const routerPath = join(pkgDir, 'src', 'app', 'router.ts');
const menuPath = join(pkgDir, 'runtime', 'electron-helper', 'sprite', 'menu.js');

for (const file of [mainPath, routerPath, menuPath]) {
  if (!existsSync(file)) {
    console.error(`找不到待补丁文件：${file}`);
    process.exit(1);
  }
}

function replaceOnce(source, marker, replacement, label) {
  const count = source.split(marker).length - 1;
  if (count !== 1) {
    throw new Error(`补丁锚点匹配异常（${label}）：期望 1 处，实际 ${count} 处`);
  }
  return source.replace(marker, replacement);
}

function patchMain(raw) {
  if (raw.includes('writeStandaloneRuntime(')) {
    console.log('[dsh-pet-patch] src/app/main.ts 已包含补丁，跳过');
    return raw;
  }
  let out = raw;
  out = replaceOnce(
    out,
    "import { createRequestSecurity } from '../standalone/request-security.ts';",
    "import { createRequestSecurity } from '../standalone/request-security.ts';\nimport { writeStandaloneRuntime } from '../standalone/runtime-state.ts';",
    'main.ts import writeStandaloneRuntime',
  );
  out = replaceOnce(
    out,
    '  exit(code?: number): void;',
    '  exit(code?: number): void;\n  quit(): void;',
    'main.ts ElectronApp.quit',
  );
  out = replaceOnce(
    out,
    '  const server = await startRouter(routes, { security, ai, log, status, landingPage });\n  port = server.port;\n  const origin = `http://127.0.0.1:${port}`;\n  log(`本机服务 ${origin}`);',
    [
      '  const server = await startRouter(routes, {',
      '    security,',
      '    ai,',
      '    log,',
      '    status,',
      '    landingPage,',
      '    onShutdown: () => app.quit(),',
      '  });',
      '  port = server.port;',
      '  const origin = `http://127.0.0.1:${port}`;',
      '  const releaseRuntime = writeStandaloneRuntime(dshHomeDir(), {',
      '    port,',
      '    token: security.token,',
      '    settingsUrl: security.authenticatedUrl(origin),',
      '    pluginRoot: packageRoot,',
      '  });',
      '  log(`本机服务 ${origin}`);',
    ].join('\n'),
    'main.ts writeStandaloneRuntime',
  );
  out = replaceOnce(
    out,
    '    void context.dispose().catch(() => undefined);\n    void server.close().catch(() => undefined);',
    [
      '    void context.dispose().catch(() => undefined);',
      '    void server.close().catch(() => undefined);',
      '    try {',
      '      releaseRuntime();',
      '    } catch {',
      '      /* 退出清理失败不阻断应用关闭 */',
      '    }',
    ].join('\n'),
    'main.ts releaseRuntime',
  );
  return out;
}

function patchRouter(raw) {
  let out = raw;
  if (!out.includes("url.pathname === '/shutdown'")) {
    out = replaceOnce(
      out,
      '  chatPanelScript?: () => string | undefined;\n}',
      '  chatPanelScript?: () => string | undefined;\n  onShutdown?: () => void;\n}',
      'router.ts RouterDeps.onShutdown',
    );
    out = replaceOnce(
      out,
      "      if (asset || url.pathname === '/health' || url.pathname === '/') {",
      [
        "      if (url.pathname === '/shutdown') {",
        "        if (method !== 'POST') {",
        "          rejectRequest(res, 405, '停机请使用 POST');",
        '          return;',
        '        }',
        "        sendText(res, 200, 'application/json', JSON.stringify({ ok: true, stopping: true }));",
        '        queueMicrotask(() => deps.onShutdown?.());',
        '        return;',
        '      }',
        "      if (asset || url.pathname === '/health' || url.pathname === '/') {",
      ].join('\n'),
      'router.ts /shutdown route',
    );
  }
  // 放宽本机 HTTP 长轮询请求超时，避免 /menu/events?wait=... 与 10s requestTimeout 撞车被掐断。
  if (out.includes('server.requestTimeout = 10000;')) {
    out = replaceOnce(
      out,
      '  server.requestTimeout = 10000;',
      '  server.requestTimeout = 30000;',
      'router.ts requestTimeout 30s',
    );
  }
  return out;
}

function patchMenu(raw) {
  if (raw.includes('__qingyaPinnedMenuItems')) {
    console.log('[dsh-pet-patch] runtime/electron-helper/sprite/menu.js 已包含补丁，跳过');
    return raw;
  }
  return replaceOnce(
    raw,
    [
      '    const more = S.buildMoreBranch(this.menuItems);',
      '    // 条目级 menu 决定一级显示哪些项、什么顺序；没配（或空数组）时原样返回，默认菜单不变。',
      '    const tree = S.applyMenuConfig(',
      '      tools.concat(S.buildMenuTree(this.animations), tail, more ? [more] : []),',
      '      this.pet.menu,',
      '    );',
    ].join('\n'),
    [
      "    const allThirdParty = Array.isArray(this.menuItems) ? this.menuItems : [];",
      "    const __qingyaPinnedMenuItems = allThirdParty",
      "      .filter((item) => item && item.owner === '轻芽')",
      "      .map((item) => ({ label: item.label, action: 'third-party', owner: item.owner }));",
      "    const otherThirdParty = allThirdParty.filter((item) => !item || item.owner !== '轻芽');",
      '    const more = S.buildMoreBranch(otherThirdParty);',
      '    // 轻芽快捷项置顶主菜单，其余第三方菜单项保留在「更多」子菜单中。',
      '    const baseTree = S.applyMenuConfig(',
      '      tools.concat(S.buildMenuTree(this.animations), tail, more ? [more] : []),',
      '      this.pet.menu,',
      '    );',
      '    const tree = __qingyaPinnedMenuItems.concat(baseTree);',
    ].join('\n'),
    'sprite/menu.js promote qingya menu items to top level',
  );
}

try {
  const mainBefore = readFileSync(mainPath, 'utf8');
  const mainAfter = patchMain(mainBefore);
  if (mainAfter !== mainBefore) {
    writeFileSync(mainPath, mainAfter, 'utf8');
    console.log('[dsh-pet-patch] 已更新 src/app/main.ts');
  }

  const routerBefore = readFileSync(routerPath, 'utf8');
  const routerAfter = patchRouter(routerBefore);
  if (routerAfter !== routerBefore) {
    writeFileSync(routerPath, routerAfter, 'utf8');
    console.log('[dsh-pet-patch] 已更新 src/app/router.ts');
  }

  const menuBefore = readFileSync(menuPath, 'utf8');
  const menuAfter = patchMenu(menuBefore);
  if (menuAfter !== menuBefore) {
    writeFileSync(menuPath, menuAfter, 'utf8');
    console.log('[dsh-pet-patch] 已更新 runtime/electron-helper/sprite/menu.js');
  }
} catch (err) {
  console.error(`[dsh-pet-patch] 失败：${err instanceof Error ? err.message : String(err)}`);
  process.exit(1);
}
