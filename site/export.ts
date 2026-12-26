import { cp, mkdir, readdir, rm, writeFile } from 'node:fs/promises'
import { dirname, join, resolve, sep } from 'node:path'

process.env.NODE_ENV = 'production'
process.env.STATIC_EXPORT = '1'
process.env.BASE_PATH ??= '/pilobolus'
process.env.SITE_ORIGIN ??= 'https://frinfo702.github.io'

const [{ router }, { DOCS, repoRoot }, { listPlugins }, { basePath, siteHref }, { assets, scriptEntry }] =
  await Promise.all([
    import('./app/router.ts'),
    import('./app/data/docs.ts'),
    import('./app/data/plugins.ts'),
    import('./app/base.ts'),
    import('./app/assets.ts'),
  ])

const origin = 'http://localhost'
const distDir = resolve('dist')
const publicDir = resolve('public')
const assetPrefix = `${basePath}/assets/`

await rm(distDir, { recursive: true, force: true })
await mkdir(distDir, { recursive: true })
for (const entry of await readdir(publicDir)) {
  await cp(join(publicDir, entry), join(distDir, entry), { recursive: true })
}

async function fetchPath(path: string): Promise<Response> {
  return router.fetch(new Request(new URL(path, origin)))
}

async function writeDist(filePath: string, data: string | Uint8Array): Promise<void> {
  const fullPath = resolve(distDir, filePath)
  if (!fullPath.startsWith(`${distDir}${sep}`)) {
    throw new Error(`Refusing to write outside dist: ${filePath}`)
  }
  await mkdir(dirname(fullPath), { recursive: true })
  await writeFile(fullPath, data)
}

const pages: Array<{ filePath: string; html: string }> = []

async function exportPage(path: string, filePath: string): Promise<string> {
  const response = await fetchPath(path)
  if (response.status !== 200) {
    throw new Error(`GET ${path} returned ${response.status}`)
  }
  const html = await response.text()
  pages.push({ filePath, html })
  return html
}

const htmlPages: string[] = []
htmlPages.push(await exportPage(siteHref('/'), 'index.html'))
htmlPages.push(await exportPage(siteHref('/docs'), 'docs/index.html'))
for (const doc of DOCS) {
  htmlPages.push(
    await exportPage(siteHref(`/docs/${doc.slug}`), `docs/${doc.slug}/index.html`),
  )
}
htmlPages.push(await exportPage(siteHref('/extensions'), 'extensions/index.html'))

const plugins = await listPlugins()
for (const plugin of plugins) {
  const id = plugin.manifest.id
  htmlPages.push(await exportPage(siteHref(`/extensions/${id}`), `extensions/${id}/index.html`))
}

const notFound = await fetchPath(siteHref('/docs/not-found'))
if (notFound.status !== 404) {
  throw new Error(`GET 404 page returned ${notFound.status}`)
}
const notFoundHtml = await notFound.text()
pages.push({ filePath: '404.html', html: notFoundHtml })
htmlPages.push(notFoundHtml)

for (const plugin of plugins) {
  const id = plugin.manifest.id
  const manifest = await fetchPath(siteHref(`/plugins/${id}/plugin.toml`))
  if (!manifest.ok) throw new Error(`GET plugin.toml for ${id} returned ${manifest.status}`)
  await writeDist(`plugins/${id}/plugin.toml`, await manifest.text())
  const path = siteHref(`/plugins/${id}/plugin.wasm`)
  const response = await fetchPath(path)
  if (response.ok) {
    await writeDist(`plugins/${id}/plugin.wasm`, new Uint8Array(await response.arrayBuffer()))
  } else {
    console.warn(`Skipping plugin binary: GET ${path} returned ${response.status}`)
  }
  for (const image of plugin.images) {
    const imgResponse = await fetchPath(siteHref(`/plugins/${id}/images/${image}`))
    if (!imgResponse.ok) {
      throw new Error(`GET plugin image ${id}/${image} returned ${imgResponse.status}`)
    }
    await writeDist(`plugins/${id}/images/${image}`, new Uint8Array(await imgResponse.arrayBuffer()))
  }
}

try {
  const docImagesDir = resolve(repoRoot, 'docs', 'images')
  for (const file of await readdir(docImagesDir)) {
    if (!/\.(?:png|webp|svg|jpe?g)$/i.test(file)) continue
    const imgResponse = await fetchPath(siteHref(`/docs/images/${file}`))
    if (!imgResponse.ok) {
      throw new Error(`GET doc image ${file} returned ${imgResponse.status}`)
    }
    await writeDist(`docs/images/${file}`, new Uint8Array(await imgResponse.arrayBuffer()))
  }
} catch {}

const pendingAssets = new Set<string>()
const assetUrlPattern = new RegExp(`${escapeRegExp(assetPrefix)}[^\\s"'<>\\\\]+`, 'g')
for (const html of htmlPages) {
  for (const match of html.matchAll(assetUrlPattern)) {
    pendingAssets.add(match[0].replace(/&amp;/g, '&'))
  }
}
pendingAssets.add(scriptEntry.href)
for (const href of scriptEntry.preloads) pendingAssets.add(href)
for (const href of Object.values(scriptEntry.importMap.imports)) pendingAssets.add(href)
for (const scope of Object.values(scriptEntry.importMap.scopes ?? {})) {
  for (const href of Object.values(scope)) pendingAssets.add(href)
}

interface ExportedAsset {
  pathname: string
  bytes: Uint8Array
  text?: string
  javascript: boolean
}

const exportedAssets = new Map<string, ExportedAsset>()
while (pendingAssets.size > 0) {
  const assetUrl = pendingAssets.values().next().value!
  pendingAssets.delete(assetUrl)
  if (assetUrl.endsWith('/') || exportedAssets.has(assetUrl)) continue

  const url = new URL(assetUrl, origin)
  if (url.origin !== origin || !url.pathname.startsWith(assetPrefix)) {
    throw new Error(`Unexpected asset URL: ${assetUrl}`)
  }

  const response = await router.fetch(new Request(url))
  if (!response.ok) {
    throw new Error(`GET ${url.pathname} returned ${response.status}`)
  }
  const bytes = new Uint8Array(await response.arrayBuffer())
  const javascript = (response.headers.get('content-type') ?? '').includes('javascript')
  const text = javascript ? new TextDecoder().decode(bytes) : undefined
  exportedAssets.set(assetUrl, { pathname: url.pathname, bytes, text, javascript })

  if (text !== undefined) {
    for (const specifier of findImports(text)) {
      if (!specifier.startsWith('.') && !specifier.startsWith('/')) continue
      const resolved = new URL(specifier, url)
      if (resolved.origin !== origin || !resolved.pathname.startsWith(assetPrefix)) continue
      pendingAssets.add(resolved.pathname)
    }
  }
}

if (exportedAssets.size === 0) {
  throw new Error('No assets were exported')
}

const pathMap = new Map<string, string>()
for (const asset of exportedAssets.values()) {
  // GitHub Pages serves .ts/.tsx as non-JavaScript MIME types, which breaks module scripts.
  const pathname =
    asset.javascript && /\.(?:tsx?|mts|cts)$/.test(asset.pathname)
      ? asset.pathname.replace(/\.(?:tsx?|mts|cts)$/, '.js')
      : asset.pathname
  pathMap.set(asset.pathname, pathname)
}
const rewrites = [...pathMap.entries()]
  .filter(([from, to]) => from !== to)
  .sort(([a], [b]) => b.length - a.length)

function rewriteAssetUrls(content: string): string {
  for (const [from, to] of rewrites) {
    content = content.replaceAll(from, to)
  }
  return content
}

for (const page of pages) {
  await writeDist(page.filePath, rewriteAssetUrls(page.html))
}
for (const asset of exportedAssets.values()) {
  const pathname = pathMap.get(asset.pathname)!
  const relativePath = decodeURIComponent(pathname.slice(basePath.length)).replace(/^\/+/, '')
  const content = asset.text !== undefined ? rewriteAssetUrls(asset.text) : asset.bytes
  await writeDist(relativePath, content)
}

await assets.close()
console.log(
  `Exported ${pages.length} pages and ${exportedAssets.size} assets to ${distDir}`,
)

function findImports(source: string): string[] {
  const specs: string[] = []
  const pattern = /(?:\bfrom\s*|\bimport\s*\(\s*|\bimport\s*)(["'])([^"']+)\1/g
  for (const match of source.matchAll(pattern)) {
    specs.push(match[2])
  }
  return specs
}

function escapeRegExp(value: string): string {
  return value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
}
