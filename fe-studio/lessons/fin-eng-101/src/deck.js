/* FE Studio lesson runtime: navigation, handwritten annotations, widgets, quiz, pen. */
(function () {
  'use strict'

  const SVG_NS = 'http://www.w3.org/2000/svg'
  const slides = Array.from(document.querySelectorAll('.slide'))
  const total = slides.length
  const stage = document.getElementById('stage')
  const wrap = document.getElementById('stageWrap')
  const viewport = document.getElementById('viewport')
  const canvas = document.getElementById('penLayer')
  const ctx = canvas.getContext('2d')

  const $ = (sel, root = document) => root.querySelector(sel)
  const $$ = (sel, root = document) => Array.from(root.querySelectorAll(sel))

  const state = {
    current: 0,
    revealed: new Array(total).fill(0),
    visited: new Set(),
    annosOn: true,
    penMode: null,
    penColor: '#d24a3d',
    penSize: 3.2,
    drawings: {},
    opt: 'call',
    quiz: [null, null, null],
    booted: false,
  }

  const INK = {
    red: '#d24a3d',
    blue: '#2f66b0',
    green: '#1c7a5c',
    ink: '#22304a',
    yellow: '#ffd95a',
  }

  /* ------------------------------------------------------------------ */
  /* Handwritten annotation definitions (step = one reveal).            */
  /* Shapes may point at a live DOM element with ref; text uses stage    */
  /* coordinates, 1280 x 720.                                            */
  /* ------------------------------------------------------------------ */
  const ANNOTATIONS = {
    0: [
      [
        { t: 'ul', ref: '#coverFirst', color: 'red', padX: 10, off: 4 },
        { t: 'text', x: 470, y: 336, s: 'むずかしくない！', color: 'red', size: 30, rot: -4 },
      ],
      [
        { t: 'ell', ref: '#coverHands', color: 'blue', pad: 9 },
        { t: 'text', x: 86, y: 612, s: 'スライダーは、あとで何度でも動かせます', color: 'blue', size: 27, rot: -1.5 },
      ],
      [
        { t: 'text', x: 86, y: 654, s: '今日のゴールは、右上の付箋。', color: 'red', size: 26, rot: -1 },
        { t: 'arr', x1: 640, y1: 640, x2: 960, y2: 545, color: 'red' },
      ],
    ],
    1: [
      [
        { t: 'ul', ref: '[data-title="今日の地図"] .shead h1', color: 'red', padX: 6, off: 4 },
        { t: 'text', x: 64, y: 560, s: 'まずは 01→02→03 の順で十分。', color: 'red', size: 28, rot: -1.5 },
      ],
      [
        { t: 'ell', ref: '[data-go="10"]', color: 'blue', pad: 8 },
        { t: 'text', x: 456, y: 458, s: '最後に3問で腕だめし', color: 'blue', size: 25, rot: -1.2 },
      ],
      [
        { t: 'text', x: 64, y: 628, s: '6つは別々じゃない。全部「時間」と「ばらつき」につながる。', color: 'blue', size: 25, rot: -1 },
      ],
    ],
    2: [
      [
        { t: 'ell', ref: '#pvWord', color: 'red', pad: 4 },
        { t: 'text', x: 810, y: 176, s: '時間を「値段」に翻訳する', color: 'red', size: 26, rot: -2 },
      ],
      [
        { t: 'ul', ref: '#pvFormula', color: 'blue', padX: 8, off: -4 },
        { t: 'text', x: 64, y: 178, s: '割る数が大きいほど、現在価値は小さい', color: 'blue', size: 25, rot: -1.2 },
      ],
      [
        { t: 'ell', ref: '#pvRout', color: 'red', pad: 8 },
        { t: 'text', x: 690, y: 646, s: 'r を上げると、PV は下がる', color: 'red', size: 27, rot: -1.2 },
      ],
    ],
    3: [
      [
        { t: 'ul', ref: '#npvLead', color: 'red', padX: 3, off: 7 },
        { t: 'text', x: 64, y: 178, s: '0 が分かれ目。プラスなら GO', color: 'red', size: 26, rot: -1.5 },
      ],
      [
        { t: 'ell', ref: '#npvIrr', color: 'blue', pad: 4 },
        { t: 'text', x: 64, y: 640, s: 'IRR = NPV が 0 になる割引率', color: 'blue', size: 26, rot: -1.2 },
      ],
      [
        { t: 'text', x: 700, y: 640, s: 'r が上がると、将来の +40 は目減りする', color: 'red', size: 26, rot: -1 },
      ],
    ],
    4: [
      [
        { t: 'ul', ref: '#riskWord', color: 'red', padX: 4, off: 2 },
        { t: 'text', x: 64, y: 178, s: 'σ = 平均からのぶれ幅', color: 'red', size: 26, rot: -1.5 },
      ],
      [
        { t: 'box', ref: '#riskSdCard', color: 'red', pad: 4 },
        { t: 'text', x: 1022, y: 174, s: 'ここがリスク！', color: 'red', size: 27, rot: -3 },
      ],
      [
        { t: 'text', x: 64, y: 640, s: '不況が深いほど、σ は大きくなる', color: 'blue', size: 26, rot: -1.2 },
      ],
    ],
    5: [
      [
        { t: 'ul', ref: '#divKey', color: 'red', padX: 4, off: 2 },
        { t: 'text', x: 64, y: 648, s: '同じリターンを狙って、リスクだけ下げる', color: 'red', size: 25, rot: -1.4 },
      ],
      [
        { t: 'ell', ref: '#divRhoout', color: 'blue', pad: 8 },
        { t: 'text', x: 720, y: 178, s: 'ρ を動かすと、曲線が変わる', color: 'blue', size: 26, rot: -1.8 },
      ],
      [
        { t: 'text', x: 700, y: 652, s: 'ρ = −1 なら σ をほぼ 0 にできる（この例）', color: 'blue', size: 24, rot: -0.8 },
      ],
    ],
    6: [
      [
        { t: 'ell', ref: '#betaSym', color: 'red', pad: 8 },
        { t: 'text', x: 706, y: 176, s: '市場が +1% 動くと、平均 β% 動く', color: 'red', size: 25, rot: -1.5 },
      ],
      [
        { t: 'box', ref: '.beta-chip[data-beta="1.26"]', color: 'blue', pad: 2 },
        { t: 'text', x: 64, y: 178, s: 'β は過去のデータから推定する', color: 'blue', size: 25, rot: -1.2 },
      ],
    ],
    7: [
      [
        { t: 'ell', ref: '#bondWord', color: 'red', pad: 4 },
        { t: 'text', x: 708, y: 176, s: 'y↑ なら P↓（シーソー）', color: 'red', size: 26, rot: -1.5 },
      ],
      [
        { t: 'box', ref: '#bondPriceCard', color: 'blue', pad: 5 },
        { t: 'text', x: 64, y: 642, s: '利回り = クーポンなら、額面通り（パー）', color: 'blue', size: 25, rot: -1.2 },
      ],
      [
        { t: 'text', x: 700, y: 648, s: '曲線が右下がり = 金利と価格は逆方向', color: 'blue', size: 24, rot: -0.8 },
      ],
    ],
    8: [
      [
        { t: 'text', x: 64, y: 630, s: 'デュレーション = 傾き。凸性 = カーブの補正', color: 'red', size: 26, rot: -1.2 },
      ],
      [
        { t: 'ell', ref: '#durConv', color: 'red', pad: 8 },
        { t: 'text', x: 700, y: 590, s: '凸性まで入れると、ほぼ一致！', color: 'red', size: 27, rot: -1.2 },
      ],
      [
        { t: 'box', ref: '.slide[data-title="デュレーション"] .kpi:nth-child(1)', color: 'blue', pad: 4 },
        { t: 'text', x: 64, y: 176, s: 'デュレーションは「平均回収期間」でもある', color: 'blue', size: 25, rot: -1.2 },
      ],
    ],
    9: [
      [
        { t: 'box', ref: '#optMaxLossBox', color: 'red', pad: 4 },
        { t: 'text', x: 64, y: 630, s: '買い手の損失は、プレミアムまで', color: 'red', size: 25, rot: -1.2 },
      ],
      [
        { t: 'text', x: 64, y: 178, s: '折れ線のカドが、行使価格 K', color: 'blue', size: 25, rot: -1.2 },
      ],
      [
        { t: 'ell', ref: '#optBE', color: 'blue', pad: 5 },
        { t: 'text', x: 420, y: 178, s: '損益分岐点が、黒字と赤字の境目', color: 'red', size: 24, rot: -1.2 },
      ],
    ],
    10: [
      [
        { t: 'text', x: 64, y: 646, s: '迷ったら、前のスライドへ戻ってOK', color: 'red', size: 26, rot: -1.2 },
      ],
      [
        { t: 'ul', ref: '#quizScore', color: 'blue', padX: 4, off: 4 },
        { t: 'text', x: 64, y: 176, s: '3問そろったら、人に説明できるかチェック', color: 'blue', size: 25, rot: -1.2 },
      ],
    ],
    11: [
      [
        { t: 'ul', ref: '#summaryKey', color: 'red', padX: 5, off: -8 },
        { t: 'text', x: 64, y: 628, s: '説明できて、はじめて身につく', color: 'red', size: 28, rot: -1.2 },
      ],
      [
        { t: 'text', x: 720, y: 175, s: '次の一歩は、45分ラボ', color: 'blue', size: 26, rot: -1.5 },
      ],
    ],
  }

  /* ------------------------------------------------------------------ */
  /* Small utilities                                                     */
  /* ------------------------------------------------------------------ */
  function mulberry32(seed) {
    let a = seed >>> 0
    return function () {
      a |= 0
      a = (a + 0x6d2b79f5) | 0
      let t = Math.imul(a ^ (a >>> 15), 1 | a)
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296
    }
  }

  function svgEl(tag, attrs) {
    const el = document.createElementNS(SVG_NS, tag)
    if (attrs) {
      for (const [k, v] of Object.entries(attrs)) {
        if (k === 'text') el.textContent = v
        else el.setAttribute(k, String(v))
      }
    }
    return el
  }

  function fmtPct(v, digits = 0, signed = false) {
    const s = Math.abs(v).toFixed(digits) + '%'
    if (v < 0) return '−' + s
    return signed && v > 0 ? '+' + s : s
  }

  function fmtSignedMoney(v) {
    const abs = Math.abs(v)
    const body = Number.isInteger(abs) ? abs.toFixed(0) : abs.toFixed(2)
    if (v > 0) return '+$' + body
    if (v < 0) return '−$' + body
    return '$0'
  }

  function clamp(v, lo, hi) {
    return Math.max(lo, Math.min(hi, v))
  }

  /* ------------------------------------------------------------------ */
  /* Handwritten ink rendering                                           */
  /* ------------------------------------------------------------------ */
  function rectOf(sel) {
    const slide = slides[state.current]
    let el = null
    try {
      el = slide.querySelector(sel)
    } catch {
      el = null
    }
    if (!el) return null
    const sr = stage.getBoundingClientRect()
    const r = el.getBoundingClientRect()
    const scale = sr.width / 1280 || 1
    return {
      x: (r.left - sr.left) / scale,
      y: (r.top - sr.top) / scale,
      w: r.width / scale,
      h: r.height / scale,
    }
  }

  function edgePoint(rect, toward) {
    const cx = rect.x + rect.w / 2
    const cy = rect.y + rect.h / 2
    const dx = toward[0] - cx
    const dy = toward[1] - cy
    if (Math.abs(dx) < 1e-6 && Math.abs(dy) < 1e-6) return [cx, cy]
    const sx = dx === 0 ? Infinity : (rect.w / 2) / Math.abs(dx)
    const sy = dy === 0 ? Infinity : (rect.h / 2) / Math.abs(dy)
    const s = Math.min(sx, sy)
    return [cx + dx * s, cy + dy * s]
  }

  function roughLine(x1, y1, x2, y2, rnd, amp = 1.7) {
    const dx = x2 - x1
    const dy = y2 - y1
    const len = Math.hypot(dx, dy) || 1
    const steps = Math.max(3, Math.round(len / 26))
    const nx = -dy / len
    const ny = dx / len
    let d = 'M ' + x1.toFixed(1) + ' ' + y1.toFixed(1)
    for (let i = 1; i <= steps; i++) {
      const t = i / steps
      const off = i === steps ? 0 : (rnd() - 0.5) * 2 * amp
      d += ' L ' + (x1 + dx * t + nx * off).toFixed(1) + ' ' + (y1 + dy * t + ny * off).toFixed(1)
    }
    return d
  }

  function roughWave(x1, x2, y, rnd) {
    const len = Math.abs(x2 - x1)
    const steps = Math.max(6, Math.round(len / 9))
    let d = ''
    for (let i = 0; i <= steps; i++) {
      const t = i / steps
      const x = x1 + (x2 - x1) * t
      const wave = Math.sin(t * Math.PI * Math.max(3, Math.round(len / 22))) * 1.6
      const py = y + wave + (rnd() - 0.5) * 1.6
      d += (i === 0 ? 'M ' : ' L ') + x.toFixed(1) + ' ' + py.toFixed(1)
    }
    return d
  }

  function roughEllipse(cx, cy, rx, ry, rnd) {
    const pts = []
    const start = -0.18 + rnd() * 0.2
    const total = Math.PI * 2 * 1.045
    const n = 46
    for (let i = 0; i <= n; i++) {
      const a = start + (total * i) / n
      const wob = 1 + (rnd() - 0.5) * 0.045
      pts.push((cx + Math.cos(a) * rx * wob).toFixed(1) + ' ' + (cy + Math.sin(a) * ry * wob).toFixed(1))
    }
    return 'M ' + pts.join(' L ')
  }

  function addStroke(group, d, color, width, opacity, delayMs, dashed) {
    const path = svgEl('path', { d, class: 'stroke' })
    path.style.stroke = color
    path.style.strokeWidth = width
    if (opacity !== undefined) path.style.opacity = opacity
    if (dashed) {
      path.style.strokeDasharray = '0.018 0.022'
      path.style.strokeDashoffset = '0'
      path.style.transition = 'none'
    } else {
      path.setAttribute('pathLength', '1')
    }
    path.style.setProperty('--delay', delayMs + 'ms')
    group.appendChild(path)
  }

  function addText(group, item, color, index) {
    const size = item.size || 26
    const lines = String(item.s || '').split('\n')
    const text = svgEl('text', { class: 'anno-text' })
    text.setAttribute('font-size', size)
    text.setAttribute('fill', color)
    text.setAttribute('text-anchor', item.anchor || 'start')
    const x = item.x || 0
    const y = item.y || 0
    const rot = item.rot || 0
    if (rot) text.setAttribute('transform', 'rotate(' + rot + ' ' + x + ' ' + y + ')')
    lines.forEach((line, i) => {
      const tspan = svgEl('tspan', { x, dy: i === 0 ? 0 : size * 1.28 })
      tspan.textContent = line
      if (i === 0) text.setAttribute('y', y)
      text.appendChild(tspan)
    })
    text.style.setProperty('--delay', 240 + index * 90 + 'ms')
    group.appendChild(text)
  }

  function buildAnnotations(slideIdx) {
    const slide = slides[slideIdx]
    if (slide.dataset.annosBuilt === '1') return
    const specs = ANNOTATIONS[slideIdx] || []
    const svg = svgEl('svg', { class: 'anno-layer', viewBox: '0 0 1280 720', preserveAspectRatio: 'none' })
    svg.setAttribute('aria-label', '先生の手書きメモ')
    let seed = 1000 + slideIdx * 97
    specs.forEach((stepItems, stepIndex) => {
      const group = svgEl('g', { class: 'anno-step', 'data-step': String(stepIndex + 1) })
      let textIndex = 0
      let shapeIndex = 0
      stepItems.forEach((item) => {
        seed += 13
        const rnd = mulberry32(seed)
        const color = INK[item.color || 'red'] || item.color || INK.red
        const delay = shapeIndex * 80
        if (item.t === 'text') {
          addText(group, item, color, textIndex)
          textIndex += 1
          return
        }
        if (item.t === 'ul' || item.t === 'hl' || item.t === 'ell' || item.t === 'box') {
          const rect = rectOf(item.ref)
          if (!rect) return
          if (item.t === 'ul') {
            const padX = item.padX === undefined ? 6 : item.padX
            const off = item.off === undefined ? 8 : item.off
            addStroke(group, roughWave(rect.x - padX, rect.x + rect.w + padX, rect.y + rect.h + off, rnd), color, item.width || 2.7, 1, delay)
          } else if (item.t === 'hl') {
            const padX = item.padX === undefined ? 4 : item.padX
            const cy = rect.y + rect.h / 2 + (item.dy || 0)
            addStroke(group, roughWave(rect.x - padX, rect.x + rect.w + padX, cy, rnd), color, item.width || 24, 0.42, delay)
          } else if (item.t === 'ell') {
            const pad = item.pad === undefined ? 8 : item.pad
            const cx = rect.x + rect.w / 2
            const cy = rect.y + rect.h / 2
            const rx = rect.w / 2 + pad + (item.padX || 0)
            const ry = rect.h / 2 + pad + (item.padY || 0)
            addStroke(group, roughEllipse(cx, cy, rx, ry, rnd), color, item.width || 2.7, 1, delay)
            addStroke(group, roughEllipse(cx + 1, cy - 1, rx + 2, ry + 1.5, rnd), color, item.width || 2.2, 0.55, delay + 160)
          } else {
            const pad = item.pad === undefined ? 6 : item.pad
            const x1 = rect.x - pad
            const y1 = rect.y - pad
            const x2 = rect.x + rect.w + pad
            const y2 = rect.y + rect.h + pad
            addStroke(group, roughLine(x1, y1, x2, y1, rnd), color, 2.6, 1, delay)
            addStroke(group, roughLine(x2, y1, x2, y2, rnd), color, 2.6, 1, delay + 70)
            addStroke(group, roughLine(x2, y2, x1, y2, rnd), color, 2.6, 1, delay + 140)
            addStroke(group, roughLine(x1, y2, x1, y1, rnd), color, 2.6, 1, delay + 210)
          }
          shapeIndex += 1
          return
        }
        if (item.t === 'arr') {
          let x1 = item.x1
          let y1 = item.y1
          let x2 = item.x2
          let y2 = item.y2
          if (item.from || item.to) {
            const fromRect = item.from ? rectOf(item.from) : null
            const toRect = item.to ? rectOf(item.to) : null
            if (fromRect && toRect) {
              const sc = [fromRect.x + fromRect.w / 2, fromRect.y + fromRect.h / 2]
              const tc = [toRect.x + toRect.w / 2, toRect.y + toRect.h / 2]
              const start = edgePoint(fromRect, tc)
              const end = edgePoint(toRect, sc)
              x1 = start[0]
              y1 = start[1]
              x2 = end[0]
              y2 = end[1]
            }
          }
          if (![x1, y1, x2, y2].every((v) => Number.isFinite(v))) return
          const dx = x2 - x1
          const dy = y2 - y1
          const len = Math.hypot(dx, dy) || 1
          const nx = -dy / len
          const ny = dx / len
          const bend = (rnd() - 0.5) * 10
          const cxp = (x1 + x2) / 2 + nx * bend
          const cyp = (y1 + y2) / 2 + ny * bend
          addStroke(group, 'M ' + x1.toFixed(1) + ' ' + y1.toFixed(1) + ' Q ' + cxp.toFixed(1) + ' ' + cyp.toFixed(1) + ' ' + x2.toFixed(1) + ' ' + y2.toFixed(1), color, 2.7, 1, delay)
          const ang = Math.atan2(y2 - cyp, x2 - cxp)
          const head = 15
          const a1 = ang + Math.PI - 0.42
          const a2 = ang + Math.PI + 0.42
          addStroke(group, 'M ' + x2.toFixed(1) + ' ' + y2.toFixed(1) + ' L ' + (x2 + Math.cos(a1) * head).toFixed(1) + ' ' + (y2 + Math.sin(a1) * head).toFixed(1), color, 2.7, 1, delay + 240)
          addStroke(group, 'M ' + x2.toFixed(1) + ' ' + y2.toFixed(1) + ' L ' + (x2 + Math.cos(a2) * head).toFixed(1) + ' ' + (y2 + Math.sin(a2) * head).toFixed(1), color, 2.7, 1, delay + 280)
          shapeIndex += 1
        }
      })
      svg.appendChild(group)
    })
    slide.appendChild(svg)
    slide.dataset.annosBuilt = '1'
  }

  function ensureAnnotations(slideIdx) {
    const slide = slides[slideIdx]
    if (slide.dataset.annosBuilt === '1') return
    const specs = ANNOTATIONS[slideIdx] || []
    if (specs.length === 0) {
      slide.dataset.annosBuilt = '1'
      return
    }
    buildAnnotations(slideIdx)
  }

  function applyReveal() {
    const slide = slides[state.current]
    const n = state.revealed[state.current] || 0
    $$('.anno-step', slide).forEach((g) => {
      g.classList.toggle('on', Number(g.dataset.step) <= n)
    })
  }

  function rebuildAnnotations() {
    // Inline text positions depend on the final font metrics. Drop every
    // measured layer and rebuild the visible slide once the fonts are ready.
    slides.forEach((slide) => {
      const layer = slide.querySelector('.anno-layer')
      if (layer) layer.remove()
      delete slide.dataset.annosBuilt
    })
    ensureAnnotations(state.current)
    applyReveal()
  }

  /* ------------------------------------------------------------------ */
  /* Stage fit, chrome, navigation                                       */
  /* ------------------------------------------------------------------ */
  function fit() {
    const availW = Math.max(320, viewport.clientWidth - 24)
    const availH = Math.max(200, viewport.clientHeight - 16)
    const s = Math.max(0.2, Math.min(availW / 1280, availH / 720))
    wrap.style.width = 1280 * s + 'px'
    wrap.style.height = 720 * s + 'px'
    stage.style.transform = 'scale(' + s + ')'
  }

  function buildDots() {
    const host = document.getElementById('dots')
    host.innerHTML = ''
    slides.forEach((slide, i) => {
      const b = document.createElement('button')
      b.type = 'button'
      b.className = 'dot'
      b.dataset.dot = String(i)
      b.title = i + 1 + '. ' + (slide.dataset.title || '')
      b.setAttribute('aria-label', 'スライド ' + (i + 1) + '：' + (slide.dataset.title || ''))
      b.addEventListener('click', () => show(i))
      host.appendChild(b)
    })
  }

  const nextBtn = document.getElementById('nextBtn')
  const prevBtn = document.getElementById('prevBtn')
  const hint = document.getElementById('hint')
  const counter = document.getElementById('counter')
  const memoCount = document.getElementById('memoCount')
  const annosBtn = document.getElementById('annosBtn')

  function updateChrome() {
    const idx = state.current
    const n = (ANNOTATIONS[idx] || []).length
    const r = state.revealed[idx] || 0
    counter.textContent = idx + 1 + ' / ' + total
    memoCount.textContent = n ? 'メモ ' + r + ' / ' + n : ''
    const remaining = state.annosOn && r < n
    if (remaining) {
      nextBtn.textContent = 'メモを表示 →'
      nextBtn.setAttribute('aria-label', '次の手書きメモを表示')
      nextBtn.disabled = false
      hint.textContent = '→ を押すと先生の手書きメモが1つずつ出ます（あと ' + (n - r) + ' 個）'
    } else if (idx < total - 1) {
      nextBtn.textContent = '次のスライド →'
      nextBtn.setAttribute('aria-label', '次のスライドへ')
      nextBtn.disabled = false
      hint.textContent = '次のスライドへ。カードやスライダーも触ってみよう。'
    } else {
      nextBtn.textContent = '完了'
      nextBtn.setAttribute('aria-label', '最後のスライドです')
      nextBtn.disabled = true
      hint.textContent = '最後まで読めました。人に説明できるか、確かめてみよう。'
    }
    prevBtn.disabled = idx === 0
    $$('.dot').forEach((d, i) => {
      d.classList.toggle('current', i === idx)
      d.classList.toggle('visited', state.visited.has(i) && i !== idx)
    })
    annosBtn.textContent = state.annosOn ? 'メモ ON' : 'メモ OFF'
    annosBtn.setAttribute('aria-pressed', String(state.annosOn))
    stage.classList.toggle('annos-off', !state.annosOn)
  }

  function show(idx, opts) {
    idx = clamp(Math.round(idx), 0, total - 1)
    if (opts && opts.keepPen !== true) setPenMode(null)
    state.current = idx
    state.visited.add(idx)
    slides.forEach((s, i) => s.classList.toggle('active', i === idx))
    ensureAnnotations(idx)
    applyReveal()
    redrawInk()
    updateChrome()
    try {
      const url = new URL(window.location.href)
      url.searchParams.set('slide', String(idx + 1))
      window.history.replaceState(null, '', url)
    } catch {
      /* file:// or sandboxed history: deep links are optional */
    }
  }

  function advance() {
    const idx = state.current
    const n = (ANNOTATIONS[idx] || []).length
    const r = state.revealed[idx] || 0
    if (state.annosOn && r < n) {
      state.revealed[idx] = r + 1
      ensureAnnotations(idx)
      applyReveal()
      updateChrome()
      return
    }
    if (idx < total - 1) show(idx + 1)
  }

  function retreat() {
    if (state.current > 0) show(state.current - 1)
  }

  nextBtn.addEventListener('click', advance)
  prevBtn.addEventListener('click', retreat)
  annosBtn.addEventListener('click', () => {
    state.annosOn = !state.annosOn
    updateChrome()
  })

  /* ------------------------------------------------------------------ */
  /* Pen layer: student handwriting, stored in localStorage              */
  /* ------------------------------------------------------------------ */
  const penPalette = document.getElementById('penPalette')
  const penBtn = document.getElementById('penBtn')
  const eraserBtn = document.getElementById('eraserBtn')
  const clearBtn = document.getElementById('clearBtn')
  let activeStroke = null

  function loadDrawings() {
    try {
      const raw = window.localStorage.getItem('fe101-drawings')
      const parsed = raw ? JSON.parse(raw) : {}
      if (parsed && typeof parsed === 'object') {
        for (const [k, v] of Object.entries(parsed)) {
          if (Array.isArray(v)) state.drawings[k] = v
        }
      }
    } catch {
      /* storage can be unavailable on file://; drawing still works in memory */
    }
  }

  function saveDrawings() {
    try {
      window.localStorage.setItem('fe101-drawings', JSON.stringify(state.drawings))
    } catch {
      /* ignore */
    }
  }

  function strokesForCurrent() {
    if (!state.drawings[state.current]) state.drawings[state.current] = []
    return state.drawings[state.current]
  }

  function redrawInk() {
    ctx.clearRect(0, 0, 1280, 720)
    const list = state.drawings[state.current] || []
    for (const stroke of list) {
      const pts = stroke.points || []
      if (!pts.length) continue
      ctx.strokeStyle = stroke.color
      ctx.fillStyle = stroke.color
      ctx.lineWidth = stroke.size || 3
      ctx.lineCap = 'round'
      ctx.lineJoin = 'round'
      if (pts.length === 1) {
        ctx.beginPath()
        ctx.arc(pts[0][0], pts[0][1], (stroke.size || 3) / 2, 0, Math.PI * 2)
        ctx.fill()
        continue
      }
      ctx.beginPath()
      ctx.moveTo(pts[0][0], pts[0][1])
      for (let i = 1; i < pts.length; i++) ctx.lineTo(pts[i][0], pts[i][1])
      ctx.stroke()
    }
  }

  function stagePoint(e) {
    const r = stage.getBoundingClientRect()
    return [((e.clientX - r.left) / r.width) * 1280, ((e.clientY - r.top) / r.height) * 720]
  }

  function eraseAt(x, y) {
    const list = strokesForCurrent()
    const before = list.length
    const radius = 16
    const kept = list.filter((stroke) => !(stroke.points || []).some((p) => Math.hypot(p[0] - x, p[1] - y) < radius))
    if (kept.length !== before) {
      state.drawings[state.current] = kept
      redrawInk()
    }
  }

  function setPenMode(mode) {
    state.penMode = state.penMode === mode ? null : mode
    const on = !!state.penMode
    canvas.style.pointerEvents = on ? 'auto' : 'none'
    stage.classList.toggle('pen-mode', state.penMode === 'pen')
    stage.classList.toggle('erase-mode', state.penMode === 'erase')
    penPalette.hidden = state.penMode !== 'pen'
    penBtn.classList.toggle('active', state.penMode === 'pen')
    penBtn.setAttribute('aria-pressed', String(state.penMode === 'pen'))
    eraserBtn.classList.toggle('active', state.penMode === 'erase')
    eraserBtn.setAttribute('aria-pressed', String(state.penMode === 'erase'))
  }

  penBtn.addEventListener('click', () => setPenMode('pen'))
  eraserBtn.addEventListener('click', () => setPenMode('erase'))
  clearBtn.addEventListener('click', () => {
    state.drawings[state.current] = []
    redrawInk()
    saveDrawings()
  })
  $$('.pen-swatch').forEach((sw) => {
    sw.addEventListener('click', () => {
      state.penColor = sw.dataset.color || INK.red
      $$('.pen-swatch').forEach((x) => x.classList.toggle('active', x === sw))
    })
  })

  canvas.addEventListener('pointerdown', (e) => {
    if (!state.penMode) return
    e.preventDefault()
    try {
      canvas.setPointerCapture(e.pointerId)
    } catch {
      /* ignore */
    }
    const [x, y] = stagePoint(e)
    if (state.penMode === 'erase') {
      eraseAt(x, y)
      return
    }
    activeStroke = { color: state.penColor, size: state.penSize, points: [[x, y]] }
    strokesForCurrent().push(activeStroke)
    redrawInk()
  })
  canvas.addEventListener('pointermove', (e) => {
    if (!state.penMode) return
    const [x, y] = stagePoint(e)
    if (state.penMode === 'erase') {
      if (e.buttons) eraseAt(x, y)
      return
    }
    if (!activeStroke) return
    const last = activeStroke.points[activeStroke.points.length - 1]
    if (Math.hypot(x - last[0], y - last[1]) < 1.5) return
    activeStroke.points.push([x, y])
    redrawInk()
  })
  function endStroke() {
    if (activeStroke) {
      activeStroke = null
      saveDrawings()
    } else if (state.penMode === 'erase') {
      saveDrawings()
    }
  }
  window.addEventListener('pointerup', endStroke)
  window.addEventListener('pointercancel', endStroke)

  function undoStroke() {
    const list = strokesForCurrent()
    if (list.length === 0) return
    list.pop()
    redrawInk()
    saveDrawings()
  }

  /* ------------------------------------------------------------------ */
  /* Overview panel                                                      */
  /* ------------------------------------------------------------------ */
  const overview = document.getElementById('overview')
  const ovPanel = $('.ov-panel', overview)
  const ovGrid = document.getElementById('ovGrid')

  function buildOverview() {
    ovGrid.innerHTML = ''
    slides.forEach((slide, i) => {
      const b = document.createElement('button')
      b.type = 'button'
      b.className = 'ov-card'
      b.dataset.go = String(i)
      const num = document.createElement('span')
      num.className = 'ov-num'
      num.textContent = String(i + 1).padStart(2, '0')
      const title = document.createElement('span')
      title.className = 'ov-title'
      title.textContent = slide.dataset.title || ''
      const sub = document.createElement('span')
      sub.className = 'ov-sub'
      sub.textContent = slide.dataset.sub || ''
      b.append(num, title, sub)
      ovGrid.appendChild(b)
    })
  }

  function openOverview() {
    buildOverview()
    $$('.ov-card', ovGrid).forEach((b, i) => b.classList.toggle('current', i === state.current))
    overview.classList.add('open')
    overview.setAttribute('aria-hidden', 'false')
    const close = $('#ovClose', overview)
    if (close) close.focus()
  }

  function closeOverview() {
    overview.classList.remove('open')
    overview.setAttribute('aria-hidden', 'true')
  }

  document.getElementById('overviewBtn').addEventListener('click', openOverview)
  document.getElementById('ovClose').addEventListener('click', closeOverview)
  overview.addEventListener('click', (e) => {
    if (e.target === overview) closeOverview()
  })

  document.getElementById('fullBtn').addEventListener('click', () => {
    try {
      if (document.fullscreenElement) document.exitFullscreen()
      else document.documentElement.requestFullscreen()
    } catch {
      /* ignore */
    }
  })

  document.addEventListener('click', (e) => {
    const go = e.target.closest ? e.target.closest('[data-go]') : null
    if (!go) return
    const idx = Number(go.dataset.go)
    if (!Number.isFinite(idx)) return
    show(idx)
    if (go.closest('#overview')) closeOverview()
  })

  document.addEventListener('keydown', (e) => {
    if (e.defaultPrevented) return
    if (e.metaKey || e.ctrlKey || e.altKey) {
      if ((e.metaKey || e.ctrlKey) && !e.shiftKey && String(e.key).toLowerCase() === 'z') {
        if (state.penMode) {
          e.preventDefault()
          undoStroke()
        }
      }
      return
    }
    const tag = (e.target && e.target.tagName ? e.target.tagName : '').toLowerCase()
    if (tag === 'input' || tag === 'textarea' || tag === 'select') return
    if (overview.classList.contains('open')) {
      if (e.key === 'Escape') {
        e.preventDefault()
        closeOverview()
      }
      return
    }
    if (e.key === 'ArrowRight' || e.key === 'PageDown' || (e.key === ' ' && tag !== 'button')) {
      e.preventDefault()
      advance()
      return
    }
    if (e.key === 'ArrowLeft' || e.key === 'PageUp') {
      e.preventDefault()
      retreat()
      return
    }
    if (e.key === 'Home') {
      e.preventDefault()
      show(0)
      return
    }
    if (e.key === 'End') {
      e.preventDefault()
      show(total - 1)
      return
    }
    if (e.key === 'Escape') {
      if (state.penMode) {
        e.preventDefault()
        setPenMode(null)
      }
      return
    }
    const k = String(e.key).toLowerCase()
    if (k === 'p') setPenMode('pen')
    else if (k === 'e') setPenMode('erase')
    else if (k === 'o') openOverview()
    else if (k === 'a') {
      state.annosOn = !state.annosOn
      updateChrome()
    } else if (k === 'f') {
      try {
        if (document.fullscreenElement) document.exitFullscreen()
        else document.documentElement.requestFullscreen()
      } catch {
        /* ignore */
      }
    }
  })

  /* ------------------------------------------------------------------ */
  /* Widgets: charts and sliders                                         */
  /* ------------------------------------------------------------------ */
  const pvR = $('#pvR')
  const pvN = $('#pvN')
  function renderPV() {
    const r = Number(pvR.value) / 100
    const n = Number(pvN.value)
    const pv = 100 / Math.pow(1 + r, n)
    const fv = 100 * Math.pow(1 + r, n)
    $('#pvRout').textContent = (r * 100).toFixed(1) + '%'
    $('#pvNout').textContent = n + '年'
    $('#pvChartR').textContent = (r * 100).toFixed(1)
    $('#pvValue').textContent = pv.toFixed(1)
    $('#pvFuture').textContent = '今の100万円 → ' + n + '年後 ' + fv.toFixed(1) + '万円'
    $('#pvCalc').textContent = '100 ÷ (1 + ' + (r * 100).toFixed(1) + '%)^' + n + ' = ' + pv.toFixed(1) + '万円'
    renderPVChart(r, n, pv)
  }
  function renderPVChart(r, n, pv) {
    const W = 560
    const H = 170
    const L = 46
    const R = 14
    const T = 20
    const B = 26
    const x = (i) => L + ((W - L - R) * i) / 30
    const y = (v) => T + ((H - T - B) * (100 - v)) / 100
    const pts = []
    for (let i = 0; i <= 30; i++) pts.push([x(i), y(100 / Math.pow(1 + r, i))])
    const line = pts.map((p, i) => (i ? 'L' : 'M') + p[0].toFixed(1) + ' ' + p[1].toFixed(1)).join(' ')
    const area = line + ' L ' + x(30).toFixed(1) + ' ' + y(0).toFixed(1) + ' L ' + x(0).toFixed(1) + ' ' + y(0).toFixed(1) + ' Z'
    let out = ''
    ;[0, 50, 100].forEach((v) => {
      out += '<line class="grid" x1="' + L + '" x2="' + (W - R) + '" y1="' + y(v) + '" y2="' + y(v) + '"/>'
      out += '<text class="tick" x="' + (L - 8) + '" y="' + (y(v) + 4) + '" text-anchor="end">' + v + '</text>'
    })
    ;[0, 10, 20, 30].forEach((i) => {
      out += '<text class="tick" x="' + x(i) + '" y="' + (H - 8) + '" text-anchor="middle">' + i + '</text>'
    })
    const mx = x(n)
    const my = y(pv)
    out += '<path class="area" d="' + area + '"/>'
    out += '<path class="curve" d="' + line + '"/>'
    out += '<line class="marker-line" x1="' + mx + '" x2="' + mx + '" y1="' + my + '" y2="' + y(0) + '"/>'
    out += '<line class="marker-line" x1="' + L + '" x2="' + mx + '" y1="' + my + '" y2="' + my + '"/>'
    out += '<circle class="marker" cx="' + mx + '" cy="' + my + '" r="5.5"/>'
    out += '<text class="axlabel" x="' + L + '" y="12">現在価値（万円）</text>'
    $('#pvChart').innerHTML = out
  }
  pvR.addEventListener('input', renderPV)
  pvN.addEventListener('input', renderPV)

  const npvR = $('#npvR')
  function npvAt(r) {
    return -100 + 40 / (1 + r) + 40 / Math.pow(1 + r, 2) + 40 / Math.pow(1 + r, 3)
  }
  const IRR = (function () {
    let lo = 0
    let hi = 1
    for (let i = 0; i < 60; i++) {
      const mid = (lo + hi) / 2
      if (npvAt(mid) > 0) lo = mid
      else hi = mid
    }
    return (lo + hi) / 2
  })()
  function renderNPVTimeline(r) {
    const W = 560
    const H = 160
    const y0 = 82
    const xs = [96, 226, 356, 486]
    const flows = [-100, 40, 40, 40]
    const labels = ['今', '1年後', '2年後', '3年後']
    let out = '<text x="36" y="20" font-size="12" fill="#7d8490">キャッシュフロー（万円）</text>'
    out += '<text x="36" y="' + (y0 + 32) + '" font-size="11" fill="#8a8a8a">割引後</text>'
    out += '<line class="axis" x1="36" y1="' + y0 + '" x2="' + (W - 16) + '" y2="' + y0 + '"/>'
    flows.forEach((f, i) => {
      const x = xs[i]
      const disc = i === 0 ? f : f / Math.pow(1 + r, i)
      const good = f > 0
      out += '<circle cx="' + x + '" cy="' + y0 + '" r="6" fill="' + (good ? '#1c7a5c' : '#d24a3d') + '"/>'
      out += '<text x="' + x + '" y="' + (y0 - 16) + '" text-anchor="middle" font-size="16" font-weight="700" fill="' + (good ? '#1c7a5c' : '#d24a3d') + '">' + (f > 0 ? '+' : '') + f + '</text>'
      out += '<text x="' + x + '" y="' + (y0 + 32) + '" text-anchor="middle" font-size="14" font-family="var(--hand)" fill="#4f5968">' + (disc >= 0 ? '+' : '') + disc.toFixed(1) + '</text>'
      out += '<text x="' + x + '" y="' + (y0 + 54) + '" text-anchor="middle" font-size="11" fill="#8b8b8b">t = ' + i + '（' + labels[i] + '）</text>'
    })
    $('#npvTimeline').innerHTML = out
  }
  function renderNPV() {
    const r = Number(npvR.value) / 100
    const npv = npvAt(r)
    const el = $('#npvValue')
    el.textContent = (npv >= 0 ? '+' : '−') + Math.abs(npv).toFixed(1)
    el.dataset.sign = npv > 0.05 ? 'pos' : npv < -0.05 ? 'neg' : ''
    if (!el.dataset.sign) el.removeAttribute('data-sign')
    $('#npvRout').textContent = (r * 100).toFixed(1) + '%'
    const verdict = $('#npvVerdict')
    if (npv > 0.5) {
      verdict.textContent = 'NPV > 0：割引率 r を上回る'
      verdict.className = 'verdict'
    } else if (npv < -0.5) {
      verdict.textContent = 'NPV < 0：割引率 r に届かない'
      verdict.className = 'verdict neg'
    } else {
      verdict.textContent = 'ほぼ 0：ほぼ採算ライン'
      verdict.className = 'verdict mid'
    }
    const f1 = 40 / (1 + r)
    const f2 = 40 / Math.pow(1 + r, 2)
    const f3 = 40 / Math.pow(1 + r, 3)
    $('#npvCalcLine').textContent = 'r = ' + (r * 100).toFixed(1) + '% のとき：−100 + ' + f1.toFixed(1) + ' + ' + f2.toFixed(1) + ' + ' + f3.toFixed(1) + ' = ' + (npv >= 0 ? '+' : '−') + Math.abs(npv).toFixed(1)
    renderNPVTimeline(r)
  }
  npvR.addEventListener('input', renderNPV)
  $('#npvIrr').textContent = (IRR * 100).toFixed(1) + '%'

  const riskBad = $('#riskBad')
  const RISK_P = [0.3, 0.5, 0.2]
  function renderRisk() {
    const bad = Number(riskBad.value)
    const p = RISK_P
    const r = [0.3, 0.1, bad / 100]
    let mean = 0
    for (let i = 0; i < 3; i++) mean += p[i] * r[i]
    let variance = 0
    for (let i = 0; i < 3; i++) variance += p[i] * Math.pow(r[i] - mean, 2)
    const sd = Math.sqrt(variance)
    const sharpe = sd > 1e-9 ? (mean - 0.02) / sd : null
    $('#riskBadOut').textContent = fmtPct(bad, 0, true)
    const cell = $('#badRetCell')
    cell.textContent = fmtPct(bad, 0, true)
    cell.className = 'num ' + (bad >= 0 ? 'pos' : 'neg')
    $('#riskER').textContent = (mean * 100).toFixed(1)
    $('#riskSD').textContent = (sd * 100).toFixed(1)
    $('#riskSharpe').textContent = sharpe === null ? '—' : sharpe.toFixed(2)
    renderRiskChart([0.3, 0.1, bad / 100], mean)
  }
  function renderRiskChart(r, mean) {
    const W = 560
    const H = 280
    const L = 42
    const R = 18
    const T = 24
    const B = 36
    const ymin = -45
    const ymax = 45
    const y = (v) => T + ((H - T - B) * (ymax - v)) / (ymax - ymin)
    const labels = ['好況', '普通', '不況']
    const probs = ['30%', '50%', '20%']
    let out = ''
    ;[-40, -20, 0, 20, 40].forEach((v) => {
      out += '<line class="' + (v === 0 ? 'zero' : 'grid') + '" x1="' + L + '" x2="' + (W - R) + '" y1="' + y(v) + '" y2="' + y(v) + '"/>'
      out += '<text class="tick" x="' + (L - 8) + '" y="' + (y(v) + 4) + '" text-anchor="end">' + (v > 0 ? '+' : v < 0 ? '−' : '') + Math.abs(v) + '%</text>'
    })
    out += '<line class="axis" x1="' + L + '" x2="' + L + '" y1="' + T + '" y2="' + (H - B) + '"/>'
    const xs = [140, 280, 420]
    r.forEach((v, i) => {
      const pct = v * 100
      const x = xs[i]
      const w = 64
      const yv = y(pct)
      const top = Math.min(yv, y(0))
      const h = Math.max(2, Math.abs(yv - y(0)))
      out += '<rect x="' + (x - w / 2) + '" y="' + top + '" width="' + w + '" height="' + h + '" rx="7" fill="' + (pct >= 0 ? 'rgba(28,122,92,.82)' : 'rgba(210,74,61,.86)') + '"/>'
      out += '<text x="' + x + '" y="' + (pct >= 0 ? yv - 8 : yv + 18) + '" text-anchor="middle" font-size="16" font-weight="800" fill="' + (pct >= 0 ? '#176247' : '#a4372b') + '">' + fmtPct(pct, 0, true) + '</text>'
      out += '<text x="' + x + '" y="' + (H - 12) + '" text-anchor="middle" font-size="12.5" fill="#5a6472" font-weight="700">' + labels[i] + '（' + probs[i] + '）</text>'
    })
    const my = y(mean * 100)
    out += '<line x1="' + L + '" x2="' + (W - R) + '" y1="' + my + '" y2="' + my + '" stroke="#b77900" stroke-width="2" stroke-dasharray="6 5"/>'
    out += '<text x="' + (W - R) + '" y="' + (my - 7) + '" text-anchor="end" font-size="13" font-weight="800" fill="#9a6500">E[R] = ' + (mean * 100).toFixed(1) + '%</text>'
    out += '<text class="axlabel" x="' + L + '" y="14">リターン（年率）</text>'
    $('#riskChart').innerHTML = out
  }
  riskBad.addEventListener('input', renderRisk)

  const divW = $('#divW')
  const divRho = $('#divRho')
  function portStats(w, rho) {
    const er = w * 8 + (1 - w) * 4
    const variance = Math.pow(w * 20, 2) + Math.pow((1 - w) * 10, 2) + 2 * w * (1 - w) * rho * 20 * 10
    return { er, sd: Math.sqrt(Math.max(0, variance)) }
  }
  function renderDiv() {
    const w = Number(divW.value) / 100
    const rho = Number(divRho.value)
    const cur = portStats(w, rho)
    $('#divWout').textContent = Math.round(w * 100) + '%'
    $('#divRhoout').textContent = rho.toFixed(1)
    $('#divER').textContent = cur.er.toFixed(1)
    $('#divSD').textContent = cur.sd.toFixed(1)
    renderDivChart(w, rho, cur)
  }
  function renderDivChart(w, rho, cur) {
    const W = 560
    const H = 340
    const L = 52
    const R = 18
    const T = 22
    const B = 42
    const xmax = 24
    const ymin = 2
    const ymax = 10
    const x = (v) => L + ((W - L - R) * v) / xmax
    const y = (v) => T + ((H - T - B) * (ymax - v)) / (ymax - ymin)
    let out = ''
    ;[2, 4, 6, 8, 10].forEach((v) => {
      out += '<line class="grid" x1="' + L + '" x2="' + (W - R) + '" y1="' + y(v) + '" y2="' + y(v) + '"/>'
      out += '<text class="tick" x="' + (L - 8) + '" y="' + (y(v) + 4) + '" text-anchor="end">' + v + '%</text>'
    })
    ;[0, 5, 10, 15, 20].forEach((v) => {
      out += '<line class="grid" x1="' + x(v) + '" x2="' + x(v) + '" y1="' + T + '" y2="' + (H - B) + '"/>'
      out += '<text class="tick" x="' + x(v) + '" y="' + (H - B + 18) + '" text-anchor="middle">' + v + '%</text>'
    })
    out += '<line class="axis" x1="' + L + '" x2="' + L + '" y1="' + T + '" y2="' + (H - B) + '"/>'
    out += '<line class="axis" x1="' + L + '" x2="' + (W - R) + '" y1="' + (H - B) + '" y2="' + (H - B) + '"/>'
    const pts = []
    for (let i = 0; i <= 100; i++) {
      const wi = i / 100
      const p = portStats(wi, rho)
      pts.push([x(p.sd), y(p.er)])
    }
    const line = pts.map((p, i) => (i ? 'L' : 'M') + p[0].toFixed(1) + ' ' + p[1].toFixed(1)).join(' ')
    out += '<path class="curve" d="' + line + '"/>'
    out += '<circle class="marker blue" cx="' + x(20) + '" cy="' + y(8) + '" r="6.5"/>'
    out += '<circle class="marker green" cx="' + x(10) + '" cy="' + y(4) + '" r="6.5"/>'
    out += '<text x="' + (x(20) + 9) + '" y="' + (y(8) - 8) + '" font-size="14" font-weight="800" fill="#2f66b0">A</text>'
    out += '<text x="' + (x(10) + 9) + '" y="' + (y(4) + 16) + '" font-size="14" font-weight="800" fill="#1c7a5c">B</text>'
    out += '<line class="marker-line" x1="' + x(cur.sd) + '" x2="' + x(cur.sd) + '" y1="' + y(cur.er) + '" y2="' + (H - B) + '"/>'
    out += '<line class="marker-line" x1="' + L + '" x2="' + x(cur.sd) + '" y1="' + y(cur.er) + '" y2="' + y(cur.er) + '"/>'
    out += '<circle class="marker" cx="' + x(cur.sd) + '" cy="' + y(cur.er) + '" r="7"/>'
    out += '<text class="axlabel" x="' + L + '" y="14">期待リターン（年率）</text>'
    out += '<text class="axlabel" x="' + (W - R) + '" y="' + (H - 8) + '" text-anchor="end">リスク σ（年率）</text>'
    $('#divChart').innerHTML = out
  }
  divW.addEventListener('input', renderDiv)
  divRho.addEventListener('input', renderDiv)

  const betaSlider = $('#betaSlider')
  function renderCapm() {
    const beta = Number(betaSlider.value)
    const er = 2 + beta * 6
    $('#betaOut').textContent = beta.toFixed(2)
    $('#capmER').textContent = er.toFixed(1)
    $('#capmCalc').textContent = '2% + ' + beta.toFixed(2) + ' × 6% = ' + er.toFixed(1) + '%'
    renderCapmChart(beta, er)
    $$('.beta-chip').forEach((chip) => chip.classList.toggle('active', Math.abs(Number(chip.dataset.beta) - beta) < 0.005))
  }
  function renderCapmChart(beta, er) {
    const W = 560
    const H = 330
    const L = 50
    const R = 16
    const T = 24
    const B = 42
    const x = (v) => L + ((W - L - R) * v) / 2
    const y = (v) => T + ((H - T - B) * (16 - v)) / 16
    let out = ''
    ;[0, 4, 8, 12, 16].forEach((v) => {
      out += '<line class="' + (v === 0 ? 'axis' : 'grid') + '" x1="' + L + '" x2="' + (W - R) + '" y1="' + y(v) + '" y2="' + y(v) + '"/>'
      out += '<text class="tick" x="' + (L - 8) + '" y="' + (y(v) + 4) + '" text-anchor="end">' + v + '%</text>'
    })
    ;[0, 0.5, 1, 1.5, 2].forEach((v) => {
      out += '<line class="grid" x1="' + x(v) + '" x2="' + x(v) + '" y1="' + T + '" y2="' + (H - B) + '"/>'
      out += '<text class="tick" x="' + x(v) + '" y="' + (H - B + 18) + '" text-anchor="middle">' + v.toFixed(1) + '</text>'
    })
    out += '<line class="axis" x1="' + L + '" x2="' + L + '" y1="' + T + '" y2="' + (H - B) + '"/>'
    out += '<line class="curve" x1="' + x(0) + '" y1="' + y(2) + '" x2="' + x(2) + '" y2="' + y(14) + '"/>'
    out += '<line class="marker-line" x1="' + x(beta) + '" x2="' + x(beta) + '" y1="' + y(er) + '" y2="' + (H - B) + '"/>'
    out += '<line class="marker-line" x1="' + L + '" x2="' + x(beta) + '" y1="' + y(er) + '" y2="' + y(er) + '"/>'
    out += '<circle class="marker" cx="' + x(beta) + '" cy="' + y(er) + '" r="6.5"/>'
    out += '<text class="axlabel" x="' + (W - R - 6) + '" y="' + (H - B - 12) + '" text-anchor="end" font-size="12" fill="#7d8490">切片 = r_f = 2%</text>'
    out += '<text class="axlabel" x="' + L + '" y="14">必要リターン（年率）</text>'
    out += '<text class="axlabel" x="' + (W - R) + '" y="' + (H - 8) + '" text-anchor="end">ベータ β</text>'
    $('#capmChart').innerHTML = out
  }
  betaSlider.addEventListener('input', renderCapm)
  $$('.beta-chip').forEach((chip) => {
    chip.addEventListener('click', () => {
      betaSlider.value = chip.dataset.beta
      renderCapm()
    })
  })

  function bondPrice(y) {
    const face = 1000
    const c = (face * 0.05) / 2
    const n = 20
    const iy = y / 2
    let p = 0
    for (let t = 1; t <= n; t++) p += c / Math.pow(1 + iy, t)
    p += face / Math.pow(1 + iy, n)
    return p
  }
  const bondY = $('#bondY')
  function renderBond() {
    const y = Number(bondY.value) / 100
    const price = bondPrice(y)
    const delta = (price / 1000 - 1) * 100
    $('#bondYout').textContent = (y * 100).toFixed(2) + '%'
    $('#bondPrice').textContent = price.toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 })
    const el = $('#bondDelta')
    el.textContent = (delta >= 0 ? '+' : '−') + Math.abs(delta).toFixed(2)
    if (Math.abs(delta) < 0.005) el.removeAttribute('data-sign')
    else el.dataset.sign = delta > 0 ? 'pos' : 'neg'
    renderBondChart(y, price)
  }
  function renderBondChart(y, price) {
    const W = 560
    const H = 360
    const L = 54
    const R = 16
    const T = 24
    const B = 44
    const ymin = 600
    const ymax = 1450
    const x = (v) => L + ((W - L - R) * (v - 0.01)) / 0.09
    const yy = (v) => T + ((H - T - B) * (ymax - v)) / (ymax - ymin)
    let out = ''
    ;[600, 800, 1000, 1200, 1400].forEach((v) => {
      out += '<line class="grid" x1="' + L + '" x2="' + (W - R) + '" y1="' + yy(v) + '" y2="' + yy(v) + '"/>'
      out += '<text class="tick" x="' + (L - 8) + '" y="' + (yy(v) + 4) + '" text-anchor="end">$' + v + '</text>'
    })
    ;[0.02, 0.04, 0.06, 0.08, 0.1].forEach((v) => {
      out += '<line class="grid" x1="' + x(v) + '" x2="' + x(v) + '" y1="' + T + '" y2="' + (H - B) + '"/>'
      out += '<text class="tick" x="' + x(v) + '" y="' + (H - B + 18) + '" text-anchor="middle">' + (v * 100).toFixed(0) + '%</text>'
    })
    out += '<line class="axis" x1="' + L + '" x2="' + L + '" y1="' + T + '" y2="' + (H - B) + '"/>'
    out += '<line class="axis" x1="' + L + '" x2="' + (W - R) + '" y1="' + (H - B) + '" y2="' + (H - B) + '"/>'
    out += '<line class="marker-line" x1="' + L + '" x2="' + (W - R) + '" y1="' + yy(1000) + '" y2="' + yy(1000) + '" stroke="#b79d6b"/>'
    out += '<text x="' + (W - R) + '" y="' + (yy(1000) - 6) + '" text-anchor="end" font-size="11.5" fill="#9b8863">額面 $1,000</text>'
    const pts = []
    for (let i = 0; i <= 90; i++) {
      const v = 0.01 + (0.09 * i) / 90
      pts.push([x(v), yy(bondPrice(v))])
    }
    const line = pts.map((p, i) => (i ? 'L' : 'M') + p[0].toFixed(1) + ' ' + p[1].toFixed(1)).join(' ')
    out += '<path class="area" d="' + line + ' L ' + x(0.1).toFixed(1) + ' ' + (H - B) + ' L ' + x(0.01).toFixed(1) + ' ' + (H - B) + ' Z"/>'
    out += '<path class="curve" d="' + line + '"/>'
    out += '<line class="marker-line" x1="' + x(y) + '" x2="' + x(y) + '" y1="' + yy(price) + '" y2="' + (H - B) + '"/>'
    out += '<circle class="marker" cx="' + x(y) + '" cy="' + yy(price) + '" r="6.5"/>'
    out += '<text class="axlabel" x="' + L + '" y="14">価格（$）</text>'
    out += '<text class="axlabel" x="' + (W - R) + '" y="' + (H - 8) + '" text-anchor="end">利回り（年率）</text>'
    $('#bondChart').innerHTML = out
  }
  bondY.addEventListener('input', renderBond)

  const durDy = $('#durDy')
  const BOND_REF = { mod: 7.7945811428, conv: 73.6287314266 }
  function renderDuration() {
    const dy = Number(durDy.value)
    const y = 0.05 + dy / 10000
    const exact = bondPrice(y)
    const only = 1000 * (1 - BOND_REF.mod * (dy / 10000))
    const conv = 1000 * (1 - BOND_REF.mod * (dy / 10000) + 0.5 * BOND_REF.conv * Math.pow(dy / 10000, 2))
    $('#durDyOut').textContent = dy > 0 ? '+' + dy + 'bp' : dy < 0 ? '−' + Math.abs(dy) + 'bp' : '0bp'
    $('#durNewYield').textContent = (y * 100).toFixed(2) + '%'
    $('#durExact').textContent = '$' + exact.toFixed(2)
    $('#durOnly').textContent = '$' + only.toFixed(2)
    $('#durConv').textContent = '$' + conv.toFixed(2)
    const vals = [exact, only, conv]
    const lo = Math.min.apply(null, vals) - 8
    const hi = Math.max.apply(null, vals) + 8
    const pct = (v) => clamp(((v - lo) / (hi - lo)) * 100, 8, 100)
    $('#durBarExact').style.width = pct(exact) + '%'
    $('#durBarOnly').style.width = pct(only) + '%'
    $('#durBarConv').style.width = pct(conv) + '%'
    const e1 = only - exact
    const e2 = conv - exact
    $('#durErrOnly').textContent = '誤差 ' + (e1 >= 0 ? '+' : '−') + '$' + Math.abs(e1).toFixed(2) + (e1 < 0 ? '（過小評価）' : '')
    $('#durErrConv').textContent = '誤差 ' + (e2 >= 0 ? '+' : '−') + '$' + Math.abs(e2).toFixed(2)
  }
  durDy.addEventListener('input', renderDuration)

  const OPT = {
    call: {
      label: 'コール買い',
      K: 100,
      premium: 8,
      be: 108,
      profit: (S) => Math.max(S - 100, 0) - 8,
      maxLoss: '$8',
      maxLossNote: 'プレミアムが上限',
      formula: 'コール買い：損益 = max(S − 100, 0) − 8',
      note: 'K = 行使価格 100、プレミアム 8。1株あたり・満期時点。',
      ymin: -14,
      ymax: 46,
      yticks: [-10, 0, 10, 20, 30, 40],
    },
    put: {
      label: 'プット買い',
      K: 100,
      premium: 6,
      be: 94,
      profit: (S) => Math.max(100 - S, 0) - 6,
      maxLoss: '$6',
      maxLossNote: 'プレミアムが上限',
      formula: 'プット買い：損益 = max(100 − S, 0) − 6',
      note: 'K = 行使価格 100、プレミアム 6。1株あたり・満期時点。',
      ymin: -14,
      ymax: 48,
      yticks: [-10, 0, 10, 20, 30, 40],
    },
    shortcall: {
      label: 'コール売り',
      K: 100,
      premium: 8,
      be: 108,
      profit: (S) => 8 - Math.max(S - 100, 0),
      maxLoss: '無制限',
      maxLossNote: '株価が上がるほど損失が増える',
      formula: 'コール売り：損益 = 8 − max(S − 100, 0)',
      note: 'K = 行使価格 100、受け取るプレミアム 8。1株あたり・満期時点。',
      ymin: -46,
      ymax: 14,
      yticks: [-40, -30, -20, -10, 0, 10],
    },
  }
  const optS = $('#optS')
  function renderOption() {
    const opt = OPT[state.opt] || OPT.call
    const S = Number(optS.value)
    const pl = opt.profit(S)
    $$('.opt-tabs .pill').forEach((b) => {
      const on = b.dataset.opt === state.opt
      b.classList.toggle('active', on)
      b.setAttribute('aria-pressed', String(on))
    })
    $('#optSout').textContent = '$' + S
    const plEl = $('#optPL')
    plEl.textContent = fmtSignedMoney(pl)
    plEl.dataset.sign = pl > 0.005 ? 'pos' : pl < -0.005 ? 'neg' : ''
    if (!plEl.dataset.sign) plEl.removeAttribute('data-sign')
    $('#optBE').textContent = '$' + opt.be
    $('#optMaxLoss').textContent = opt.maxLoss
    $('#optMaxLossNote').textContent = opt.maxLossNote
    $('#optMaxLossBox').classList.toggle('bad', state.opt === 'shortcall')
    $('#optFormula').textContent = opt.formula
    $('#optPremNote').textContent = opt.note
    renderOptionChart(opt, S, pl)
  }
  function renderOptionChart(opt, S, pl) {
    const W = 700
    const H = 250
    const L = 52
    const R = 18
    const T = 20
    const B = 36
    const x = (v) => L + ((W - L - R) * (v - 50)) / 100
    const y = (v) => T + ((H - T - B) * (opt.ymax - v)) / (opt.ymax - opt.ymin)
    let out = ''
    opt.yticks.forEach((v) => {
      out += '<line class="' + (v === 0 ? 'zero' : 'grid') + '" x1="' + L + '" x2="' + (W - R) + '" y1="' + y(v) + '" y2="' + y(v) + '"/>'
      out += '<text class="tick" x="' + (L - 8) + '" y="' + (y(v) + 4) + '" text-anchor="end">' + (v > 0 ? '+' : v < 0 ? '−' : '') + Math.abs(v) + '</text>'
    })
    ;[50, 75, 100, 125, 150].forEach((v) => {
      out += '<line class="grid" x1="' + x(v) + '" x2="' + x(v) + '" y1="' + T + '" y2="' + (H - B) + '"/>'
      out += '<text class="tick" x="' + x(v) + '" y="' + (H - B + 18) + '" text-anchor="middle">$' + v + '</text>'
    })
    out += '<line class="axis" x1="' + L + '" x2="' + L + '" y1="' + T + '" y2="' + (H - B) + '"/>'
    out += '<line class="axis" x1="' + L + '" x2="' + (W - R) + '" y1="' + (H - B) + '" y2="' + (H - B) + '"/>'
    out += '<line class="marker-line" x1="' + x(opt.K) + '" x2="' + x(opt.K) + '" y1="' + T + '" y2="' + (H - B) + '"/>'
    out += '<text x="' + (x(opt.K) - 5) + '" y="' + (T + 12) + '" text-anchor="end" font-size="11.5" fill="#8f8672">K = $' + opt.K + '</text>'
    const pts = []
    for (let v = 50; v <= 150; v += 1) pts.push([x(v), y(opt.profit(v))])
    const line = pts.map((p, i) => (i ? 'L' : 'M') + p[0].toFixed(1) + ' ' + p[1].toFixed(1)).join(' ')
    out += '<path class="curve" d="' + line + '"/>'
    if (opt.be >= 50 && opt.be <= 150) {
      out += '<line class="marker-line" x1="' + x(opt.be) + '" x2="' + x(opt.be) + '" y1="' + y(0) + '" y2="' + (H - B) + '"/>'
      out += '<text x="' + (x(opt.be) + 6) + '" y="' + (y(0) - 9) + '" font-size="12" font-weight="700" fill="#d24a3d">損益分岐点 $' + opt.be + '</text>'
    }
    out += '<line class="marker-line" x1="' + x(S) + '" x2="' + x(S) + '" y1="' + y(pl) + '" y2="' + (H - B) + '"/>'
    out += '<circle class="marker" cx="' + x(S) + '" cy="' + y(pl) + '" r="6.5"/>'
    out += '<text class="axlabel" x="' + L + '" y="13">満期の損益（$ / 株）</text>'
    out += '<text class="axlabel" x="' + (W - R) + '" y="' + (H - 8) + '" text-anchor="end">満期の株価 S（$）</text>'
    $('#optChart').innerHTML = out
  }
  optS.addEventListener('input', renderOption)
  $$('.opt-tabs .pill').forEach((b) => {
    b.addEventListener('click', () => {
      state.opt = b.dataset.opt
      renderOption()
    })
  })

  /* ------------------------------------------------------------------ */
  /* Quiz                                                                */
  /* ------------------------------------------------------------------ */
  const QUIZ = [
    {
      correct: 1,
      right: '(1+r)<sup>n</sup> が大きくなるので、割る数が大きくなり、現在価値は小さくなる。',
      wrong: 'PV = FV ÷ (1+r)<sup>n</sup>。「割る数」がどう変わるか考えよう。',
    },
    {
      correct: 0,
      right: 'ρ が +1 に近いと2資産は同じ方向に動き、打ち消し合わない。ρ = 1 では加重平均よりリスクは下がらない。',
      wrong: '相関が高いほど、値動きがそろって打ち消し合わない。分散投資の効果は小さくなる。',
    },
    {
      correct: 0,
      right: 'β × 市場の変化 = 1.5 × (−2%) = −3%。下げるときも増幅される。',
      wrong: 'CAPM では、資産の変化 ≒ β × 市場の変化。1.5 × (−2%) を計算しよう。',
    },
  ]
  function quizScore() {
    return state.quiz.filter((a, i) => a !== null && a === QUIZ[i].correct).length
  }
  function updateQuizBar() {
    const answered = state.quiz.filter((a) => a !== null).length
    const score = quizScore()
    $('#quizScore').textContent = score + ' / 3 正解'
    let msg = 'まずは1問目から。迷ったら、前のスライドに戻ってOK。'
    if (answered === 3) {
      if (score === 3) msg = '全問正解！ 人に説明できるか、声に出して確かめよう。'
      else if (score === 2) msg = 'あと1問。間違えた問題のスライドに戻ってみよう。'
      else msg = 'もう一度スライドを見てから挑戦しよう。'
    } else if (answered > 0) {
      msg = '残り ' + (3 - answered) + ' 問。ゆっくりでOK。'
    }
    $('#quizMsg').textContent = msg
  }
  function answerQuiz(q, a) {
    if (state.quiz[q] !== null) return
    state.quiz[q] = a
    const correct = QUIZ[q].correct
    $$('.q-opt[data-q="' + q + '"]').forEach((btn) => {
      const choice = Number(btn.dataset.a)
      btn.disabled = true
      if (choice === correct) btn.classList.add('correct')
      if (choice === a && a !== correct) btn.classList.add('wrong')
    })
    const fb = document.getElementById('qf' + q)
    fb.innerHTML = (a === correct ? '<b>正解！</b> ' : '<b>おしい。</b> ') + (a === correct ? QUIZ[q].right : QUIZ[q].wrong)
    fb.classList.add('show')
    updateQuizBar()
  }
  function resetQuiz() {
    state.quiz = [null, null, null]
    $$('.q-opt').forEach((btn) => {
      btn.disabled = false
      btn.classList.remove('correct', 'wrong')
    })
    ;[0, 1, 2].forEach((i) => {
      const fb = document.getElementById('qf' + i)
      fb.innerHTML = ''
      fb.classList.remove('show')
    })
    updateQuizBar()
  }
  $$('.q-opt').forEach((btn) => {
    btn.addEventListener('click', () => answerQuiz(Number(btn.dataset.q), Number(btn.dataset.a)))
  })
  $('#quizReset').addEventListener('click', resetQuiz)

  /* ------------------------------------------------------------------ */
  /* Boot                                                                */
  /* ------------------------------------------------------------------ */
  function init() {
    loadDrawings()
    buildDots()
    renderPV()
    renderNPV()
    renderRisk()
    renderDiv()
    renderCapm()
    renderBond()
    renderDuration()
    renderOption()
    updateQuizBar()
    updateChrome()
  }

  function boot() {
    if (state.booted) return
    state.booted = true
    let params
    try {
      params = new URLSearchParams(window.location.search)
    } catch {
      params = new URLSearchParams('')
    }
    const startParam = Number(params.get('slide'))
    const start = Number.isFinite(startParam) && startParam >= 1 ? clamp(Math.round(startParam) - 1, 0, total - 1) : 0
    if (params.get('annos') === 'none') state.annosOn = false
    if (params.get('annos') === 'all') {
      for (let i = 0; i < total; i++) state.revealed[i] = (ANNOTATIONS[i] || []).length
    }
    fit()
    init()
    show(start, { keepPen: true })
    window.addEventListener('resize', fit)
    window.FE101 = { show, advance, retreat, state, ANNOTATIONS, rebuildAnnotations, ready: true }
    // System fonts can settle one or two frames after first paint. Re-measure
    // the annotation anchors once more so underlines sit on the final glyphs.
    ;[120, 450, 1000].forEach((delay) => {
      window.setTimeout(() => {
        if (state.booted) rebuildAnnotations()
      }, delay)
    })
  }

  init()
  if (document.fonts && document.fonts.ready && document.fonts.ready.then) {
    document.fonts.ready.then(() => {
      boot()
      rebuildAnnotations()
    })
    window.setTimeout(boot, 400)
  } else {
    boot()
  }
})()
