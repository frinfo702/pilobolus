import { readdir, readFile } from 'node:fs/promises'
import { resolve } from 'node:path'
import { marked } from 'marked'

import { siteHref } from '../base.ts'
import { mapMarkdownLink, repoRoot } from './docs.ts'

export interface PluginManifest {
  id: string
  name: string
  version: string
  abiVersion: number
  entry: string
  permissions: {
    lsp: boolean
    exec: string[]
    fsRead: boolean
    clientEnv: string[]
  }
}

export interface PluginListing {
  manifest: PluginManifest
  summaryHtml: string
  bodyHtml: string
  images: string[]
  sourcePath: string
}

export function pluginKind(manifest: PluginManifest): string {
  if (manifest.permissions.lsp) return 'Language'
  if (manifest.permissions.exec.length > 0) return 'Command'
  return 'Extension'
}

const PLUGINS_DIR = 'official-plugins'
const IMAGE_FILE_RE = /\.(?:png|webp|svg|jpe?g)$/i

export async function listPlugins(): Promise<PluginListing[]> {
  const dir = resolve(repoRoot, PLUGINS_DIR)
  let entries: string[]
  try {
    entries = await readdir(dir)
  } catch {
    return []
  }

  const plugins: PluginListing[] = []
  for (const entry of entries.sort()) {
    const pluginPath = resolve(dir, entry)
    let toml: string
    let readme: string
    let files: string[]
    try {
      ;[toml, readme, files] = await Promise.all([
        readFile(resolve(pluginPath, 'plugin.toml'), 'utf8'),
        readFile(resolve(pluginPath, 'README.md'), 'utf8').catch(() => ''),
        readdir(pluginPath),
      ])
    } catch {
      continue
    }

    const manifest = parseManifest(toml)
    if (!manifest) continue

    const summary = firstParagraph(readme)
    // Plugin cards are themselves <a> elements; strip nested links so HTML parsing doesn't split the card.
    const summaryHtml = (await marked.parseInline(summary)).replace(/<\/?a\b[^>]*>/gi, '')
    const images = files.filter((file) => IMAGE_FILE_RE.test(file)).sort()
    const bodyHtml = await renderPluginReadme(readme, manifest.id)
    plugins.push({
      manifest,
      summaryHtml,
      bodyHtml,
      images,
      sourcePath: `${PLUGINS_DIR}/${entry}`,
    })
  }
  return plugins
}

export async function findPlugin(id: string): Promise<PluginListing | undefined> {
  if (!/^[a-z0-9_-]+$/.test(id)) return undefined
  const plugins = await listPlugins()
  return plugins.find((plugin) => plugin.manifest.id === id)
}

async function renderPluginReadme(readme: string, pluginId: string): Promise<string> {
  // Drop the top-level heading (rendered in the page header) and the Build & Install
  // section (the page already provides a one-line `pb plugin install` command).
  let body = readme
    .replace(/^# .*\n+/, '')
    .replace(/\n## Build & Install[\s\S]*$/i, '')
    .replace(/\n## Install\n+```sh\nzig build-exe[\s\S]*?```\n*/i, '\n')
    .trim()

  if (!body) return ''

  let html = await marked.parse(body)

  // Rewrite relative image paths (e.g. hover.png, screenshot.png) to served plugin image URLs.
  html = html.replace(/src="(?:\.\/)?([^":/]+\.(?:png|webp|svg|jpe?g))"/gi, (_match, file: string) => {
    return `src="${siteHref(`/plugins/${pluginId}/images/${file}`)}"`
  })

  // Wrap standalone images in figure blocks.
  html = html.replace(/<p>(<img [^>]+>)<\/p>/g, '<figure class="prose-figure">$1</figure>')

  // Rewrite relative links to sibling plugins (../rex/) and docs (../../docs/plugins.md).
  html = html.replace(/href="\.\.\/([a-z0-9_-]+)\/?"/g, (_match, id: string) => {
    return `href="${siteHref(`/extensions/${id}`)}"`
  })
  html = html.replace(/href="([^"]+\.md(?:#[^"]*)?)"/g, (_match, href: string) => {
    if (/^https?:\/\//.test(href)) return `href="${href}"`
    const [path, hash] = href.split('#')
    const mapped = mapMarkdownLink(path)
    return `href="${mapped}${hash ? `#${hash}` : ''}"`
  })

  // Wrap tables for horizontal scroll on narrow screens.
  html = html.replace(/<table>/g, '<div class="table-wrap"><table>')
  html = html.replace(/<\/table>/g, '</table></div>')

  return html
}

export function parseManifest(toml: string): PluginManifest | undefined {
  const values = new Map<string, string>()
  const exec: string[] = []
  const clientEnv: string[] = []
  let section = ''
  let lsp = false
  let fsRead = false

  for (const rawLine of toml.split('\n')) {
    const line = stripComment(rawLine).trim()
    if (!line) continue
    if (line.startsWith('[') && line.endsWith(']')) {
      section = line.slice(1, -1).trim()
      continue
    }
    const eq = line.indexOf('=')
    if (eq < 0) continue
    const key = line.slice(0, eq).trim()
    const value = line.slice(eq + 1).trim()

    if (section === 'permissions') {
      if (key === 'lsp') lsp = value === 'true'
      else if (key === 'fs_read') fsRead = value === 'true'
      else if (key === 'exec' || key === 'client_env') {
        const names = key === 'exec' ? exec : clientEnv
        for (const match of value.matchAll(/"((?:[^"\\]|\\.)*)"/g)) names.push(match[1])
      }
    } else if (!section) {
      values.set(key, unquote(value))
    }
  }

  const id = values.get('id')
  const entry = values.get('entry')
  if (!id || !entry) return undefined

  return {
    id,
    name: values.get('name') ?? id,
    version: values.get('version') ?? '0.0.0',
    abiVersion: Number(values.get('abi_version') ?? '1'),
    entry,
    permissions: { lsp, exec, fsRead, clientEnv },
  }
}

function stripComment(line: string): string {
  let inString = false
  for (let i = 0; i < line.length; i++) {
    const char = line[i]
    if (char === '"' && line[i - 1] !== '\\') inString = !inString
    if (char === '#' && !inString) return line.slice(0, i)
  }
  return line
}

function unquote(value: string): string {
  const match = value.match(/^"((?:[^"\\]|\\.)*)"$/)
  return match ? match[1].replace(/\\"/g, '"') : value
}

function firstParagraph(markdown: string): string {
  const lines = markdown.split('\n')
  let paragraph: string[] = []
  for (const line of lines) {
    const trimmed = line.trim()
    if (trimmed.startsWith('#') || trimmed.startsWith('![')) {
      if (paragraph.length > 0) break
      continue
    }
    if (!trimmed) {
      if (paragraph.length > 0) break
      continue
    }
    if (/^[-*+]\s/.test(trimmed)) {
      if (paragraph.length > 0) break
      continue
    }
    paragraph.push(trimmed)
  }
  return paragraph.join(' ')
}
