import { readFile } from 'node:fs/promises'
import { resolve } from 'node:path'
import { marked } from 'marked'

import { siteHref } from '../base.ts'

export const repoRoot = resolve(process.env.PILOBOLUS_ROOT ?? resolve(process.cwd(), '..'))

export interface DocMeta {
  slug: string
  title: string
  blurb: string
  file: string
}

export interface TocItem {
  id: string
  text: string
  level: 2 | 3
}

export const DOCS: DocMeta[] = [
  {
    slug: 'themes',
    title: 'Configuration',
    blurb: 'Themes, palette and style keys in init.lua.',
    file: 'docs/themes/README.md',
  },
  {
    slug: 'pb-query',
    title: 'pb query API',
    blurb: 'Commands, JSON Lines output, exit status and stability.',
    file: 'docs/pb-query.md',
  },
  {
    slug: 'plugins',
    title: 'Plugin API',
    blurb: 'Manifest, Core Wasm ABI and host calls.',
    file: 'docs/plugins.md',
  },
  {
    slug: 'api-coverage',
    title: 'API coverage',
    blurb: 'Neovim and Helix (Steel) extension APIs against the Plugin API.',
    file: 'docs/coverage.md',
  },
  {
    slug: 'editing',
    title: 'Editing reference',
    blurb: 'Key bindings and editor options for both dialects.',
    file: 'docs/editing.md',
  },
  {
    slug: 'capture',
    title: 'Capture reference',
    blurb: 'Capture records, limits and producer format.',
    file: 'docs/capture.md',
  },
]

export function findDoc(slug: string): DocMeta | undefined {
  return DOCS.find((doc) => doc.slug === slug)
}

export function docNeighbours(slug: string): { prev?: DocMeta; next?: DocMeta } {
  const index = DOCS.findIndex((doc) => doc.slug === slug)
  return { prev: DOCS[index - 1], next: DOCS[index + 1] }
}

export interface RenderedDoc {
  meta: DocMeta
  html: string
  toc: TocItem[]
}

export async function renderDoc(slug: string): Promise<RenderedDoc | undefined> {
  const meta = findDoc(slug)
  if (!meta) return undefined

  const markdown = await readFile(resolve(repoRoot, meta.file), 'utf8')
  // The page renders its own h1 from the doc metadata.
  let rawHtml = await marked.parse(markdown.replace(/^# .*\n+/, ''))

  // Notes for doc authors stay in the source file. Comments inside code blocks
  // are already escaped (&lt;!--), so this only removes real HTML comments.
  rawHtml = rawHtml.replace(/<!--[\s\S]*?-->\n?/g, '')

  const toc: TocItem[] = []
  const usedIds = new Map<string, number>()
  let html = rawHtml.replace(/<h([23])>(.*?)<\/h\1>/g, (_match, rawLevel: string, inner: string) => {
    const level = Number(rawLevel) as 2 | 3
    const text = plainText(inner)
    const base = slugify(text)
    const seen = usedIds.get(base) ?? 0
    usedIds.set(base, seen + 1)
    const id = seen === 0 ? base : `${base}-${seen + 1}`
    toc.push({ id, text, level })
    return `<h${level} id="${id}">${inner}</h${level}>`
  })

  // Relative markdown links point at the repository files; keep readers on the site.
  html = html.replace(/href="([^"]+\.md(?:#[^"]*)?)"/g, (_match, href: string) => {
    const [path, hash] = href.split('#')
    const mapped = mapMarkdownLink(path)
    return `href="${mapped}${hash ? `#${hash}` : ''}"`
  })

  // Checklist items: [x] supported, [~] partial, [ ] missing.
  html = html.replace(
    /<li>(?:<input checked="" disabled="" type="checkbox">|<input disabled="" type="checkbox">|\[~\])\s*/g,
    (match) => {
      const status = match.includes('checked') ? 'supported' : match.includes('[~]') ? 'partial' : 'missing'
      const label = status[0].toUpperCase() + status.slice(1)
      return `<li class="task-item" data-status="${status}"><span class="task-mark" role="img" aria-label="${label}"></span>`
    },
  )

  // Wide tables scroll on narrow screens instead of pushing the page sideways.
  html = html.replace(/<table>/g, '<div class="table-wrap"><table>')
  html = html.replace(/<\/table>/g, '</table></div>')

  return { meta, html, toc }
}

function mapMarkdownLink(path: string): string {
  const file = path.replace(/^\.?\//, '')
  if (file === 'themes/README.md' || file === 'docs/themes/README.md') {
    return siteHref('/docs/themes')
  }
  const name = file.endsWith('README.md')
    ? file.split('/').slice(-2, -1)[0]
    : file.replace(/^docs\//, '').replace(/\.md$/, '')
  return siteHref(DOCS.some((doc) => doc.slug === name) ? `/docs/${name}` : '/docs')
}

function slugify(text: string): string {
  return (
    text
      .toLowerCase()
      .replace(/[^a-z0-9]+/g, '-')
      .replace(/^-+|-+$/g, '') || 'section'
  )
}

function plainText(html: string): string {
  return html
    .replace(/<[^>]+>/g, '')
    .replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'")
    .trim()
}
