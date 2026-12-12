#!/usr/bin/env node
/**
 * 轻芽温室 V3 素材后处理工具：
 * 1. 复用 couple-kitchen 的光学柔边绿幕抠图引擎提取 512px 高清透明 RGBA PNG；
 * 2. 净株植物自动定位茎底落点并校准到画布底部中心基准线 (0.50, 0.928)；
 * 3. 花盆统一落地基线，并按标定椭圆前盆沿弧线无损切分出 `pot_<slug>_front.png` 前盆沿遮挡层。
 */

import { mkdirSync } from 'node:fs'
import { dirname, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const scriptDir = dirname(fileURLToPath(import.meta.url))
const repoRoot = resolve(scriptDir, '..', '..')
const chromaEngine = process.env.CHROMA_WORKFLOW_ENGINE
  ? resolve(process.env.CHROMA_WORKFLOW_ENGINE)
  : resolve(repoRoot, '..', 'couple-kitchen', 'scripts', 'lib', 'chroma-workflow.mjs')
const sharpHelper = resolve(dirname(chromaEngine), 'sharp.mjs')

const { matteChromaKeyRaw } = await import(pathToFileURL(chromaEngine).href)
const { getSharp } = await import(pathToFileURL(sharpHelper).href)
const sharp = getSharp()

export const V3_POT_RIM_SPECS = {
  terracotta: { soilCenterX: 0.50, soilCenterY: 0.275, leftX: 0.165, rightX: 0.835, cornerY: 0.242, archDrop: 0.084, featherPx: 2.2 },
  wicker:     { soilCenterX: 0.50, soilCenterY: 0.300, leftX: 0.140, rightX: 0.860, cornerY: 0.268, archDrop: 0.084, featherPx: 2.2 },
  obsidian:   { soilCenterX: 0.50, soilCenterY: 0.245, leftX: 0.185, rightX: 0.815, cornerY: 0.212, archDrop: 0.083, featherPx: 2.2 },
  porcelain:  { soilCenterX: 0.50, soilCenterY: 0.258, leftX: 0.205, rightX: 0.795, cornerY: 0.222, archDrop: 0.086, featherPx: 2.2 },
  celadon:    { soilCenterX: 0.50, soilCenterY: 0.242, leftX: 0.215, rightX: 0.785, cornerY: 0.212, archDrop: 0.066, featherPx: 2.2 },
  glass:      { soilCenterX: 0.50, soilCenterY: 0.515, leftX: 0.268, rightX: 0.732, cornerY: 0.205, archDrop: 0.072, featherPx: 2.2, translucentGlass: true },
  astral:       { soilCenterX: 0.50, soilCenterY: 0.242, leftX: 0.250, rightX: 0.750, cornerY: 0.208, archDrop: 0.080, featherPx: 2.2 },
  moss_stone:   { soilCenterX: 0.52, soilCenterY: 0.482, leftX: 0.165, rightX: 0.865, cornerY: 0.445, archDrop: 0.093, featherPx: 2.2 },
  cn_zisha:     { soilCenterX: 0.50, soilCenterY: 0.252, leftX: 0.125, rightX: 0.875, cornerY: 0.278, archDrop: 0.014, featherPx: 2.2 },
  cn_geyao:     { soilCenterX: 0.50, soilCenterY: 0.275, leftX: 0.120, rightX: 0.880, cornerY: 0.262, archDrop: 0.068, featherPx: 2.2 },
  cn_junyao:    { soilCenterX: 0.50, soilCenterY: 0.272, leftX: 0.115, rightX: 0.885, cornerY: 0.254, archDrop: 0.072, featherPx: 2.2 },
  cn_tihong:    { soilCenterX: 0.50, soilCenterY: 0.236, leftX: 0.180, rightX: 0.820, cornerY: 0.226, archDrop: 0.056, featherPx: 2.2 },
  cn_cloisonne: { soilCenterX: 0.50, soilCenterY: 0.260, leftX: 0.140, rightX: 0.860, cornerY: 0.246, archDrop: 0.064, featherPx: 2.2 },
}

export function findOpaqueBounds(rgba, width, height, alphaThreshold = 16) {
  let minX = width
  let minY = height
  let maxX = -1
  let maxY = -1
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      if (rgba[(y * width + x) * 4 + 3] >= alphaThreshold) {
        if (x < minX) minX = x
        if (x > maxX) maxX = x
        if (y < minY) minY = y
        if (y > maxY) maxY = y
      }
    }
  }
  if (maxX < minX || maxY < minY) {
    throw new Error('No opaque pixels found after chroma-key extraction')
  }
  return { minX, minY, maxX, maxY, w: maxX - minX + 1, h: maxY - minY + 1 }
}

export function findBottomStemCenterX(rgba, width, height, bounds, alphaThreshold = 28) {
  const bandH = Math.max(4, Math.round(bounds.h * 0.035))
  const startY = Math.max(bounds.minY, bounds.maxY - bandH)
  const xs = []
  for (let y = startY; y <= bounds.maxY; y++) {
    for (let x = bounds.minX; x <= bounds.maxX; x++) {
      if (rgba[(y * width + x) * 4 + 3] >= alphaThreshold) xs.push(x)
    }
  }
  if (xs.length === 0) return (bounds.minX + bounds.maxX) / 2
  xs.sort((a, b) => a - b)
  return xs[Math.floor(xs.length / 2)]
}

export async function extractNormalizedAsset({
  srcPath,
  outPath,
  kind = 'icon',
  preset = 'illustration',
  size = 512,
  baselineY = 0.93,
  maxContentRatio = 0.86,
  potMaxWidthRatio = 0.84,
  potMaxHeightRatio = 0.80,
}) {
  const { data, info } = await sharp(srcPath).ensureAlpha().raw().toBuffer({ resolveWithObject: true })
  const matted = matteChromaKeyRaw(data, info.width, info.height, preset)
  const bounds = findOpaqueBounds(matted.data, info.width, info.height, 14)

  const pad = 2
  const cropLeft = Math.max(0, bounds.minX - pad)
  const cropTop = Math.max(0, bounds.minY - pad)
  const cropRight = Math.min(info.width - 1, bounds.maxX + pad)
  const cropBottom = Math.min(info.height - 1, bounds.maxY + pad)
  const cropW = cropRight - cropLeft + 1
  const cropH = cropBottom - cropTop + 1

  const croppedPng = await sharp(matted.data, {
    raw: { width: info.width, height: info.height, channels: 4 },
  })
    .extract({ left: cropLeft, top: cropTop, width: cropW, height: cropH })
    .png()
    .toBuffer()

  let targetW, targetH, offsetX, offsetY
  if (kind === 'plant') {
    const stemSrcX = findBottomStemCenterX(matted.data, info.width, info.height, bounds)
    const relStemX = (stemSrcX - cropLeft) / cropW
    const maxH = Math.round(size * Math.min(maxContentRatio, baselineY - 0.04))
    const maxHalfSpan = Math.max(relStemX, 1 - relStemX)
    const maxW = Math.min(Math.round(size * maxContentRatio), Math.floor((size * 0.46) / Math.max(0.5, maxHalfSpan)))
    const scale = Math.min(maxW / cropW, maxH / cropH)
    targetW = Math.max(1, Math.round(cropW * scale))
    targetH = Math.max(1, Math.round(cropH * scale))
    offsetX = Math.max(8, Math.min(size - targetW - 8, Math.round(size * 0.5 - relStemX * targetW)))
    offsetY = Math.max(6, Math.round(size * baselineY - targetH))
  } else if (kind === 'pot') {
    const scale = Math.min(Math.round(size * potMaxWidthRatio) / cropW, Math.round(size * potMaxHeightRatio) / cropH)
    targetW = Math.max(1, Math.round(cropW * scale))
    targetH = Math.max(1, Math.round(cropH * scale))
    offsetX = Math.round((size - targetW) / 2)
    offsetY = Math.max(6, Math.round(size * baselineY - targetH))
  } else {
    const scale = Math.min(Math.round(size * maxContentRatio) / cropW, Math.round(size * maxContentRatio) / cropH)
    targetW = Math.max(1, Math.round(cropW * scale))
    targetH = Math.max(1, Math.round(cropH * scale))
    offsetX = Math.round((size - targetW) / 2)
    offsetY = Math.round((size - targetH) / 2)
  }

  const resizedBuf = await sharp(croppedPng).resize(targetW, targetH, { kernel: sharp.kernel.lanczos3 }).ensureAlpha().png().toBuffer()
  mkdirSync(dirname(outPath), { recursive: true })
  await sharp({
    create: { width: size, height: size, channels: 4, background: { r: 0, g: 0, b: 0, alpha: 0 } },
  })
    .composite([{ input: resizedBuf, left: offsetX, top: offsetY }])
    .png({ compressionLevel: 9 })
    .toFile(outPath)

  return { outPath, size, kind }
}

export async function slicePotFrontRim({ potPath, frontOutPath, rimSpec }) {
  const { data, info } = await sharp(potPath).ensureAlpha().raw().toBuffer({ resolveWithObject: true })
  const { width, height } = info
  const leftX = rimSpec.leftX * width
  const rightX = rimSpec.rightX * width
  const halfW = Math.max(1, (rightX - leftX) / 2)
  const midX = (leftX + rightX) / 2
  const cornerY = rimSpec.cornerY * height
  const archDrop = rimSpec.archDrop * height
  const feather = rimSpec.featherPx ?? 2.2
  const rimThick = 0.030 * height
  const soilY = (rimSpec.soilCenterY ?? 0.515) * height

  const frontLipY = (x) => {
    const u = (x - midX) / halfW
    if (Math.abs(u) >= 1) return cornerY
    return cornerY + archDrop * Math.sqrt(Math.max(0, 1 - u * u))
  }

  const out = Buffer.alloc(data.length)
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const idx = (y * width + x) * 4
      const origA = data[idx + 3]
      if (origA === 0) continue
      const cutY = frontLipY(x)
      const delta = y - cutY
      let factor = 0
      if (delta >= feather / 2) factor = 1
      else if (delta > -feather / 2) factor = (delta + feather / 2) / feather
      if (factor <= 0) continue

      if (rimSpec.translucentGlass && y > cutY + rimThick && y < soilY) {
        const lum = (data[idx] * 0.299 + data[idx + 1] * 0.587 + data[idx + 2] * 0.114) / 255
        const normX = Math.abs((x - midX) / halfW)
        const edgeBoost = normX > 0.75 ? 0.55 : 0.0
        const specBoost = lum > 0.85 ? (lum - 0.85) * 3.0 : 0.0
        const tRim = Math.min(1, (y - (cutY + rimThick)) / 10)
        const tSoil = Math.min(1, (soilY - y) / 14)
        const glassA = Math.min(0.95, 0.26 + edgeBoost + specBoost)
        factor *= 1.0 - Math.min(tRim, tSoil) * (1.0 - glassA)
      }

      out[idx] = data[idx]
      out[idx + 1] = data[idx + 1]
      out[idx + 2] = data[idx + 2]
      out[idx + 3] = Math.round(origA * Math.max(0, Math.min(1, factor)))
    }
  }

  mkdirSync(dirname(frontOutPath), { recursive: true })
  await sharp(out, { raw: { width, height, channels: 4 } }).png({ compressionLevel: 9 }).toFile(frontOutPath)
  return { frontOutPath }
}
