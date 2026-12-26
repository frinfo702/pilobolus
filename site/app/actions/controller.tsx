import { readFile } from 'node:fs/promises'
import { resolve } from 'node:path'
import { createController } from 'remix/router'

import { assets } from '../assets.ts'
import { repoRoot, renderDoc } from '../data/docs.ts'
import { findPlugin, listPlugins } from '../data/plugins.ts'
import { DocPage, DocsIndexPage } from '../pages/docs.tsx'
import { ExtensionPage } from '../pages/extension.tsx'
import { HomePage } from '../pages/home.tsx'
import { MarketplacePage } from '../pages/marketplace.tsx'
import { NotFoundPage } from '../pages/not-found.tsx'
import { routes } from '../routes.ts'

const SAFE_IMAGE_RE = /^[a-zA-Z0-9._-]+\.(?:png|webp|svg|jpe?g)$/i

function imageContentType(file: string): string {
  const lower = file.toLowerCase()
  if (lower.endsWith('.png')) return 'image/png'
  if (lower.endsWith('.webp')) return 'image/webp'
  if (lower.endsWith('.svg')) return 'image/svg+xml; charset=utf-8'
  return 'image/jpeg'
}

export default createController(routes, {
  actions: {
    async assets(context) {
      return (await assets.fetch(context.request)) ?? new Response('Not Found', { status: 404 })
    },
    home(context) {
      return context.render(<HomePage />)
    },
    async docs(context) {
      let query = new URL(context.request.url).searchParams.get('q') ?? ''
      return context.render(<DocsIndexPage query={query} />)
    },
    async doc(context) {
      let doc = await renderDoc(context.params.slug)
      if (!doc) return context.render(<NotFoundPage />, { status: 404 })
      return context.render(<DocPage doc={doc} />)
    },
    async docImage(context) {
      let file = context.params.file
      if (!SAFE_IMAGE_RE.test(file)) return new Response('Not Found', { status: 404 })

      let path = resolve(repoRoot, 'docs', 'images', file)
      try {
        let bytes = await readFile(path)
        return new Response(new Uint8Array(bytes), {
          headers: {
            'Content-Type': imageContentType(file),
            'Cache-Control': 'public, max-age=300',
          },
        })
      } catch {
        return new Response('Not Found', { status: 404 })
      }
    },
    async marketplace(context) {
      let url = new URL(context.request.url)
      let query = (url.searchParams.get('q') ?? '').trim()
      let plugins = await listPlugins()

      return context.render(<MarketplacePage plugins={plugins} query={query} />)
    },
    async extension(context) {
      let plugin = await findPlugin(context.params.id)
      if (!plugin) return context.render(<NotFoundPage />, { status: 404 })
      let origin = (process.env.SITE_ORIGIN ?? new URL(context.request.url).origin).replace(/\/+$/, '')
      return context.render(<ExtensionPage plugin={plugin} origin={origin} />)
    },
    async pluginManifest(context) {
      let plugin = await findPlugin(context.params.id)
      if (!plugin) return new Response('Not Found', { status: 404 })

      let toml = await readFile(resolve(repoRoot, plugin.sourcePath, 'plugin.toml'), 'utf8')
      return new Response(toml, {
        headers: {
          'Content-Type': 'application/toml; charset=utf-8',
          'Cache-Control': 'public, max-age=300',
        },
      })
    },
    async pluginBinary(context) {
      let plugin = await findPlugin(context.params.id)
      if (!plugin) return new Response('Not Found', { status: 404 })

      let file = resolve(repoRoot, plugin.sourcePath, plugin.manifest.entry)
      if (!file.startsWith(resolve(repoRoot, plugin.sourcePath))) {
        return new Response('Not Found', { status: 404 })
      }

      try {
        let bytes = await readFile(file)
        return new Response(new Uint8Array(bytes), {
          headers: {
            'Content-Type': 'application/wasm',
            'Cache-Control': 'public, max-age=300',
          },
        })
      } catch {
        return new Response(
          `Plugin binary not built yet: ${plugin.sourcePath}/${plugin.manifest.entry}\n`,
          { status: 404, headers: { 'Content-Type': 'text/plain; charset=utf-8' } },
        )
      }
    },
    async pluginImage(context) {
      let plugin = await findPlugin(context.params.id)
      let file = context.params.file
      if (!plugin || !SAFE_IMAGE_RE.test(file)) {
        return new Response('Not Found', { status: 404 })
      }

      let path = resolve(repoRoot, plugin.sourcePath, file)
      try {
        let bytes = await readFile(path)
        return new Response(new Uint8Array(bytes), {
          headers: {
            'Content-Type': imageContentType(file),
            'Cache-Control': 'public, max-age=300',
          },
        })
      } catch {
        return new Response('Not Found', { status: 404 })
      }
    },
  },
})
