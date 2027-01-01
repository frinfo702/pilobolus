#!/usr/bin/env node
/**
 * Build the self-contained lesson page.
 *
 * Reads template.html, deck.css, slides.html, and deck.js from this folder and
 * writes ../index.html with everything inlined. Run from any directory:
 *
 *   node fe-studio/lessons/fin-eng-101/src/build.mjs
 */
import { readFile, writeFile } from 'node:fs/promises'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

const here = path.dirname(fileURLToPath(import.meta.url))
const read = (name) => readFile(path.join(here, name), 'utf8')
const [template, css, slides, js] = await Promise.all([
  read('template.html'),
  read('deck.css'),
  read('slides.html'),
  read('deck.js'),
])
const html = template
  .replace('/*__CSS__*/', () => css)
  .replace('<!--__SLIDES__-->', () => slides)
  .replace('/*__JS__*/', () => js)
const target = path.join(here, '..', 'index.html')
await writeFile(target, html, 'utf8')
console.log(`Built ${path.relative(process.cwd(), target)} (${html.length.toLocaleString()} characters)`)
