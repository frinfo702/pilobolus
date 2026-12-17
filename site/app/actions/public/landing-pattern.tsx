import { clientEntry, ref } from 'remix/component'

const clamp = (v: number, lo: number, hi: number) => Math.min(hi, Math.max(lo, v))
const mix = (a: number, b: number, t: number) => a + (b - a) * t
const smoothstep = (a: number, b: number, x: number) => {
  const t = clamp((x - a) / (b - a), 0, 1)
  return t * t * (3 - 2 * t)
}

// ---------- deterministic noise ----------

function hash2(x: number, y: number, seed: number) {
  let h = Math.imul(x | 0, 374761393) ^ Math.imul(y | 0, 668265263) ^ Math.imul(seed | 0, 1274126177)
  h = Math.imul(h ^ (h >>> 13), 1274126177)
  h ^= h >>> 16
  return (h >>> 0) / 4294967295
}

function valueNoise(x: number, y: number, seed: number) {
  const xi = Math.floor(x)
  const yi = Math.floor(y)
  const xf = x - xi
  const yf = y - yi
  const u = xf * xf * (3 - 2 * xf)
  const v = yf * yf * (3 - 2 * yf)
  const a = hash2(xi, yi, seed)
  const b = hash2(xi + 1, yi, seed)
  const c = hash2(xi, yi + 1, seed)
  const d = hash2(xi + 1, yi + 1, seed)
  return mix(mix(a, b, u), mix(c, d, u), v)
}

function fbm(x: number, y: number, octaves: number, seed: number) {
  let sum = 0
  let amp = 0.5
  let norm = 0
  let fx = x
  let fy = y
  for (let i = 0; i < octaves; i++) {
    sum += valueNoise(fx, fy, seed + i * 17) * amp
    norm += amp
    amp *= 0.5
    fx = fx * 2.03 + 11.7
    fy = fy * 2.03 + 7.3
  }
  return sum / norm
}

// ---------- ornamental trellis ----------

const INK = '#e9e1cd'
const CREAM = [233, 225, 205]

function makeTile(T: number) {
  const tile = document.createElement('canvas')
  tile.width = T
  tile.height = T
  const c = tile.getContext('2d')!
  c.strokeStyle = INK
  c.fillStyle = INK
  c.lineCap = 'round'
  c.lineJoin = 'round'

  const R = 0.49 * T
  const off = 0.2 * T
  const r = R - off
  const q = (off + Math.sqrt(2 * r * r - off * off)) / 2
  const a = Math.atan2(q - off, q)
  const b = Math.atan2(q, q - off)
  const lw = Math.max(2.6, T * 0.086)

  const quatrefoil = (cx: number, cy: number) => {
    c.save()
    c.translate(cx, cy)
    c.lineWidth = lw
    c.beginPath()
    c.moveTo(q, -q)
    c.arc(0, -off, r, -a, a - Math.PI, true)
    c.arc(-off, 0, r, b - Math.PI, -Math.PI - b, true)
    c.arc(0, off, r, Math.PI - a, a, true)
    c.arc(off, 0, r, b, -b, true)
    c.closePath()
    c.stroke()

    // Cloud-collar curls tucked into each corner of the cell.
    const d = Math.SQRT2 * q
    const rStart = T * 0.084
    const rEnd = T * 0.026
    const centerX = d - rStart
    const steps = 24
    c.lineWidth = lw * 0.62
    for (let k = 0; k < 4; k++) {
      c.save()
      c.rotate(Math.PI / 4 + (k * Math.PI) / 2)
      c.beginPath()
      for (let i = 0; i <= steps; i++) {
        const t = i / steps
        const theta = t * Math.PI * 2.5
        const rr = mix(rStart, rEnd, t)
        const x = centerX + Math.cos(theta) * rr
        const y = Math.sin(theta) * rr
        if (i === 0) c.moveTo(x, y)
        else c.lineTo(x, y)
      }
      c.stroke()
      c.restore()
    }
    c.restore()
  }

  const rosette = (cx: number, cy: number) => {
    c.save()
    c.translate(cx, cy)
    for (let k = 0; k < 8; k++) {
      const ang = (k * Math.PI) / 4 + Math.PI / 8
      const radial = T * (k % 2 === 0 ? 0.096 : 0.081)
      c.save()
      c.rotate(ang)
      c.beginPath()
      c.ellipse(radial, 0, T * 0.046, T * 0.025, 0, 0, Math.PI * 2)
      c.fill()
      c.restore()
    }
    for (let k = 0; k < 8; k++) {
      const ang = (k * Math.PI) / 4
      c.beginPath()
      c.arc(Math.cos(ang) * T * 0.152, Math.sin(ang) * T * 0.152, T * 0.017, 0, Math.PI * 2)
      c.fill()
    }
    c.beginPath()
    c.arc(0, 0, T * 0.03, 0, Math.PI * 2)
    c.fill()
    c.restore()
  }

  const clover = (cx: number, cy: number) => {
    c.save()
    c.translate(cx, cy)
    c.rotate(Math.PI / 4)
    for (let k = 0; k < 4; k++) {
      c.save()
      c.rotate((k * Math.PI) / 2)
      c.beginPath()
      c.ellipse(T * 0.054, 0, T * 0.045, T * 0.031, 0, 0, Math.PI * 2)
      c.fill()
      c.restore()
    }
    c.beginPath()
    c.arc(0, 0, T * 0.02, 0, Math.PI * 2)
    c.fill()
    c.restore()
  }

  // Cell centres sit on the tile corners; the tile repeats seamlessly.
  for (let iy = 0; iy <= 1; iy++) {
    for (let ix = 0; ix <= 1; ix++) {
      quatrefoil(ix * T, iy * T)
      rosette(ix * T, iy * T)
    }
  }
  clover(T / 2, T / 2)
  clover(T / 2, 0)
  clover(T / 2, T)
  clover(0, T / 2)
  clover(T, T / 2)

  return tile
}

function drawStrip(
  rctx: CanvasRenderingContext2D,
  dpr: number,
  stripL: number,
  stripR: number,
  stageH: number,
  S: number,
) {
  rctx.save()
  rctx.scale(dpr, dpr)
  rctx.strokeStyle = INK
  rctx.fillStyle = INK
  rctx.lineCap = 'round'
  rctx.lineJoin = 'round'

  const lw = clamp(S * 0.052, 3.2, 6)
  const x0 = stripL + lw * 0.7
  const x1 = stripR - lw * 0.7
  const midX = (x0 + x1) / 2

  rctx.lineWidth = lw
  for (const x of [x0, x1]) {
    rctx.beginPath()
    rctx.moveTo(x, -lw)
    rctx.lineTo(x, stageH + lw)
    rctx.stroke()
  }

  const step = Math.max(16, S * 0.46)
  const inner = Math.max(4, (x1 - x0) / 2 - lw)
  let index = 0
  for (let y = step * 0.35; y < stageH + step; y += step * 0.5) {
    rctx.save()
    rctx.translate(midX, y)
    if (index % 2 === 0) {
      const rr = Math.min(inner * 0.78, step * 0.24)
      rctx.lineWidth = lw * 0.72
      rctx.beginPath()
      rctx.moveTo(0, -rr)
      rctx.lineTo(rr * 0.85, 0)
      rctx.lineTo(0, rr)
      rctx.lineTo(-rr * 0.85, 0)
      rctx.closePath()
      rctx.stroke()
      rctx.beginPath()
      rctx.arc(0, 0, lw * 0.48, 0, Math.PI * 2)
      rctx.fill()
    } else {
      rctx.beginPath()
      rctx.arc(0, 0, lw * 0.5, 0, Math.PI * 2)
      rctx.fill()
    }
    rctx.restore()
    index++
  }
  rctx.restore()
}

// ---------- visible-region field ----------

const BLOBS: Array<[number, number, number, number, number]> = [
  // cx, cy, rx, ry, weight
  [0.1, 0.8, 0.24, 0.52, 1.1],
  [0.29, 0.72, 0.22, 0.46, 1.06],
  [0.47, 0.8, 0.24, 0.42, 1.04],
  [0.65, 0.7, 0.22, 0.44, 1.06],
  [0.84, 0.78, 0.22, 0.48, 1.1],
  [0.97, 0.64, 0.16, 0.38, 1.0],
  [0.5, 1.12, 0.62, 0.38, 1.08],
  [0.18, 0.42, 0.13, 0.22, 1.0],
  [0.56, 0.36, 0.14, 0.24, 1.0],
  [0.86, 0.4, 0.12, 0.22, 0.98],
]

const BITES: Array<[number, number, number, number, number]> = [
  // cx, cy, rx, ry, strength
  [0.12, 0.02, 0.11, 0.13, 0.9],
  [0.36, 0.16, 0.12, 0.17, 0.95],
  [0.5, 0.56, 0.085, 0.12, 0.78],
  [0.72, 0.22, 0.13, 0.18, 0.95],
  [0.92, 0.14, 0.1, 0.16, 0.9],
  [0.27, 0.54, 0.07, 0.1, 0.68],
  [0.8, 0.84, 0.06, 0.08, 0.55],
  [0.02, 0.36, 0.08, 0.16, 0.75],
]

function rawField(u: number, v: number, aspect: number, su0: number, su1: number) {
  let f = -1
  for (const [cx, cy, rx, ry, w] of BLOBS) {
    const dx = (u - cx) / rx
    const dy = (v - cy) / ry
    const val = w * (1 - dx * dx - dy * dy)
    if (val > f) f = val
  }
  for (const [cx, cy, rx, ry, w] of BITES) {
    const dx = (u - cx) / rx
    const dy = (v - cy) / ry
    const d = 1 - dx * dx - dy * dy
    if (d > 0) f -= w * d * 2.2
  }

  const n = fbm(u * aspect * 2.4, v * 2.4, 4, 31) - 0.5
  const n2 = fbm(u * aspect * 6.5, v * 6.5, 3, 57) - 0.5
  f += n * 2.7 + n2 * 1.0

  const edge = 0.004
  const inStrip =
    smoothstep(su0 - edge, su0 + edge * 0.4, u) *
    (1 - smoothstep(su1 - edge * 0.4, su1 + edge, u))
  if (inStrip > 0) {
    const stripTop = smoothstep(0.0, 0.025, v + n2 * 0.04)
    const sf = (inStrip * 3.1 + n * 2.2 + n2 * 1.1 - 0.25) * stripTop
    if (sf > f) f = sf
  }
  return f
}

// ---------- mount ----------

function mountPattern(canvas: HTMLCanvasElement, signal: AbortSignal) {
  const context = canvas.getContext('2d')
  if (!context) return
  const ctx: CanvasRenderingContext2D = context

  let lastSig = ''
  let frame = 0

  function paint() {
    frame = 0
    if (signal.aborted) return
    const rect = canvas.getBoundingClientRect()
    const W = Math.round(rect.width)
    const H = Math.round(rect.height)
    if (W < 32 || H < 32) return
    const dpr = clamp(window.devicePixelRatio || 1, 1, 1.75)
    const sig = `${W}|${H}|${dpr}`
    if (sig === lastSig) return
    lastSig = sig

    const Wd = Math.max(1, Math.round(W * dpr))
    const Hd = Math.max(1, Math.round(H * dpr))
    canvas.width = Wd
    canvas.height = Hd

    const stageH = H
    const aspect = W / stageH
    const S = clamp(W * 0.046, 46, 64)
    const stripL = Math.max(12, W * 0.016)
    const stripR = stripL + clamp(S * 0.44, 24, 48)
    const mainLeft = stripR + clamp(S * 0.12, 7, 12)

    // Draw the trellis at half resolution, then upscale: the softening is the
    // first pass of the hand-tufted wear the mask pass finishes below.
    const halfW = Math.max(1, Math.round(Wd / 2))
    const halfH = Math.max(1, Math.round(Hd / 2))
    const half = document.createElement('canvas')
    half.width = halfW
    half.height = halfH
    const hctx = half.getContext('2d')!
    const T2 = Math.max(22, Math.round((S * dpr) / 2))
    const tile = makeTile(T2)
    const X0h = (mainLeft * dpr) / 2
    const txh = X0h + T2 / 2
    const tyh = (((Hd / 2 - T2 / 2) % T2) + T2) % T2
    hctx.save()
    hctx.translate(txh, tyh)
    hctx.fillStyle = hctx.createPattern(tile, 'repeat')!
    hctx.fillRect(-T2 / 2, -tyh, halfW - X0h + T2 / 2, halfH + tyh)
    hctx.restore()
    drawStrip(hctx, dpr / 2, stripL, stripR, stageH, S)

    ctx.clearRect(0, 0, Wd, Hd)
    ctx.imageSmoothingEnabled = true
    ctx.imageSmoothingQuality = 'high'
    ctx.drawImage(half, 0, 0, Wd, Hd)

    // coarse region field + fine detail grids
    const gw = 150
    const gh = 88
    const fw = gw + 1
    const field = new Float32Array(fw * (gh + 1))
    const su0 = stripL / W
    const su1 = stripR / W
    for (let j = 0; j <= gh; j++) {
      const v = j / gh
      for (let i = 0; i <= gw; i++) {
        field[j * fw + i] = rawField(i / gw, v, aspect, su0, su1)
      }
    }

    const dw = Math.ceil(W / 3)
    const dh = Math.ceil(stageH / 3)
    const dfw = dw + 1
    const detailA = new Float32Array(dfw * (dh + 1))
    const detailB = new Float32Array(dfw * (dh + 1))
    for (let j = 0; j <= dh; j++) {
      const v = j / dh
      for (let i = 0; i <= dw; i++) {
        const u = i / dw
        detailA[j * dfw + i] = fbm(u * aspect * 9.5, v * 9.5, 3, 91)
        detailB[j * dfw + i] = fbm(u * aspect * 26, v * 26, 3, 137)
      }
    }

    const img = ctx.getImageData(0, 0, Wd, Hd)
    const data = img.data
    for (let py = 0; py < Hd; py++) {
      const v = (py + 0.5) / Hd
      const fy = v * gh
      const jy = Math.min(gh - 1, fy | 0)
      const tf = fy - jy
      const dy = v * dh
      const djy = Math.min(dh - 1, dy | 0)
      const tdf = dy - djy
      const rowF = jy * fw
      const rowF2 = rowF + fw
      const rowD = djy * dfw
      const rowD2 = rowD + dfw
      const rowBase = py * Wd * 4

      for (let px = 0; px < Wd; px++) {
        const idx = rowBase + px * 4
        const a = data[idx + 3]

        if (a === 0) {
          // Sparse tuft flecks: loose pile scattered over the dark cloth.
          if ((px & 1) === 0 && (py & 1) === 0 && hash2(px >> 1, py >> 1, 41) > 0.993) {
            const u = (px + 0.5) / Wd
            const fx = u * gw
            const ix = Math.min(gw - 1, fx | 0)
            const tx2 = fx - ix
            const f0 = mix(field[rowF + ix], field[rowF + ix + 1], tx2)
            const f1 = mix(field[rowF2 + ix], field[rowF2 + ix + 1], tx2)
            const f = mix(f0, f1, tf)
            const dx = u * dw
            const dix = Math.min(dw - 1, dx | 0)
            const tdx = dx - dix
            const da0 = mix(detailA[rowD + dix], detailA[rowD + dix + 1], tdx)
            const da1 = mix(detailA[rowD2 + dix], detailA[rowD2 + dix + 1], tdx)
            const da = mix(da0, da1, tdf)
            const total = f + (da - 0.5) * 1.4
            if (total > 0.32 && hash2(px, py, 61) > 0.2) {
              const grain = hash2(px, py, 29)
              const shade = (hash2(px, py, 13) - 0.5) * 14
              data[idx] = clamp(CREAM[0] + shade, 0, 255)
              data[idx + 1] = clamp(CREAM[1] + shade * 0.85, 0, 255)
              data[idx + 2] = clamp(CREAM[2] + shade * 0.6, 0, 255)
              data[idx + 3] = Math.round(110 + grain * 120)
            }
          }
          continue
        }

        const u = (px + 0.5) / Wd
        const fx = u * gw
        const ix = Math.min(gw - 1, fx | 0)
        const tx2 = fx - ix
        const f0 = mix(field[rowF + ix], field[rowF + ix + 1], tx2)
        const f1 = mix(field[rowF2 + ix], field[rowF2 + ix + 1], tx2)
        const f = mix(f0, f1, tf)

        const dx = u * dw
        const dix = Math.min(dw - 1, dx | 0)
        const tdx = dx - dix
        const da0 = mix(detailA[rowD + dix], detailA[rowD + dix + 1], tdx)
        const da1 = mix(detailA[rowD2 + dix], detailA[rowD2 + dix + 1], tdx)
        const da = mix(da0, da1, tdf)
        const total = f + (da - 0.5) * 1.4
        if (total <= -0.015) {
          data[idx + 3] = 0
          continue
        }
        const cov = smoothstep(-0.015, 0.045, total)

        const db0 = mix(detailB[rowD + dix], detailB[rowD + dix + 1], tdx)
        const db1 = mix(detailB[rowD2 + dix], detailB[rowD2 + dix + 1], tdx)
        const db = mix(db0, db1, tdf)
        const h = hash2(px, py, 13)
        const rough = (a / 255) * 2.0 + (db - 0.5) * 2.2 + (h - 0.5) * 1.15
        const ink = smoothstep(0.7, 0.88, rough)
        if (ink <= 0) {
          data[idx + 3] = 0
          continue
        }

        const grain = hash2(px, py, 29)
        const alpha = clamp(cov * ink * (0.85 + 0.15 * grain), 0, 1)
        const shade = (db - 0.5) * 26 + (h - 0.5) * 10
        data[idx] = clamp(CREAM[0] + shade, 0, 255)
        data[idx + 1] = clamp(CREAM[1] + shade * 0.85, 0, 255)
        data[idx + 2] = clamp(CREAM[2] + shade * 0.6, 0, 255)
        data[idx + 3] = Math.round(alpha * 255)
      }
    }

    ctx.putImageData(img, 0, 0)
    if (canvas.dataset.ready !== '1') canvas.dataset.ready = '1'
  }

  function schedule() {
    if (signal.aborted || frame) return
    frame = requestAnimationFrame(paint)
  }

  const ro = new ResizeObserver(schedule)
  ro.observe(canvas)
  window.addEventListener('resize', schedule, { passive: true, signal })
  signal.addEventListener('abort', () => {
    if (frame) cancelAnimationFrame(frame)
    ro.disconnect()
  })
  schedule()
}

export const LandingPattern = clientEntry(import.meta.url, function LandingPattern() {
  return () => (
    <canvas
      class="landing-pattern"
      data-landing-pattern=""
      aria-hidden="true"
      mix={ref((node, signal) => {
        if (node instanceof HTMLCanvasElement) mountPattern(node, signal)
      })}
    />
  )
})
