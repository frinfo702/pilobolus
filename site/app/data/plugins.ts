import { readdir, readFile } from 'node:fs/promises'
import { resolve } from 'node:path'
import { marked } from 'marked'

import { repoRoot } from './docs.ts'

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
  featuresHtml: string[]
  sourcePath: string
}

export function pluginKind(manifest: PluginManifest): string {
  if (manifest.permissions.lsp) return 'Language'
  if (manifest.permissions.exec.length > 0) return 'Command'
  return 'Extension'
}

const PLUGINS_DIR = 'official-plugins'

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
    try {
      ;[toml, readme] = await Promise.all([
        readFile(resolve(pluginPath, 'plugin.toml'), 'utf8'),
        readFile(resolve(pluginPath, 'README.md'), 'utf8').catch(() => ''),
      ])
    } catch {
      continue
    }

    const manifest = parseManifest(toml)
    if (!manifest) continue

    const summary = firstParagraph(readme)
    const features = bulletItems(readme)
    plugins.push({
      manifest,
      summaryHtml: await marked.parseInline(summary),
      featuresHtml: await Promise.all(features.map((item) => marked.parseInline(item))),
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
    if (trimmed.startsWith('#')) {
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

function bulletItems(markdown: string): string[] {
  const items: string[] = []
  let current: string[] | null = null
  for (const line of markdown.split('\n')) {
    const trimmed = line.trim()
    const bullet = trimmed.match(/^[-*+]\s+(.*)$/)
    if (bullet) {
      if (current) items.push(current.join(' '))
      current = [bullet[1]]
    } else if (current && line.startsWith('  ') && trimmed) {
      current.push(trimmed)
    } else if (current) {
      items.push(current.join(' '))
      current = null
    }
  }
  if (current) items.push(current.join(' '))
  return items
}
