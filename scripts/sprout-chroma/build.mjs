#!/usr/bin/env node
/**
 * 轻芽手绘水彩素材绿幕抠图入口：
 * 直接复用 couple-kitchen 的光学软边绿幕引擎（Node.js + sharp + pngquant），
 * 将 2x2 绿幕图板切分、保色抠图、生成三底色验收拼图，并压缩输出 256px 透明 PNG 到 mobile/assets/sprout/。
 *
 * 用法：
 *   node scripts/sprout-chroma/build.mjs --work-dir <工作目录> [--only 01-base-stages] [--overwrite]
 */

import { existsSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const scriptDir = dirname(fileURLToPath(import.meta.url))
const repoRoot = resolve(scriptDir, '..', '..')
const defaultEngine = resolve(repoRoot, '..', 'couple-kitchen', 'scripts', 'lib', 'chroma-workflow.mjs')
const enginePath = process.env.CHROMA_WORKFLOW_ENGINE
  ? resolve(process.env.CHROMA_WORKFLOW_ENGINE)
  : defaultEngine

if (!existsSync(enginePath)) {
  console.error(`Chroma workflow engine not found: ${enginePath}`)
  console.error('Set CHROMA_WORKFLOW_ENGINE or keep couple-kitchen beside agent-status.')
  process.exit(1)
}

const { parseChromaCliArgs, runChromaWorkflow } = await import(pathToFileURL(enginePath).href)

const cli = parseChromaCliArgs(process.argv.slice(2))
const workDir = cli.workDir ? resolve(cli.workDir) : scriptDir
const manifestPath = cli.manifest ? resolve(cli.manifest) : join(scriptDir, 'theme-assets.manifest.json')
const runtimeDir = cli.runtimeDir
  ? resolve(cli.runtimeDir)
  : join(repoRoot, 'mobile', 'assets', 'sprout')

const report = await runChromaWorkflow({
  ...cli,
  theme: 'qingya-sprout',
  workDir,
  manifest: manifestPath,
  runtime: true,
  runtimeDir,
})

console.log(
  JSON.stringify(
    {
      theme: report.theme,
      processedEntries: report.processedEntries,
      processedAssets: report.processedAssets,
      warningCount: report.warningCount,
      warnings: report.warnings,
      previews: report.previews,
      runtime: report.runtime
        ? {
            dir: runtimeDir,
            count: report.runtime.count,
            totalKiB: report.runtime.totalKiB,
          }
        : null,
    },
    null,
    2,
  ),
)
