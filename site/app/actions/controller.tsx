import { readFile } from 'node:fs/promises'
import { resolve } from 'node:path'
import { createController } from 'remix/router'

import { assets } from '../assets.ts'
import { repoRoot, renderDoc } from '../data/docs.ts'
import { findPlugin, listPlugins, pluginKind } from '../data/plugins.ts'
import { DocPage, DocsIndexPage } from '../pages/docs.tsx'
import { ExtensionPage } from '../pages/extension.tsx'
import { HomePage } from '../pages/home.tsx'
import { MarketplacePage } from '../pages/marketplace.tsx'
import { NotFoundPage } from '../pages/not-found.tsx'
import { routes } from '../routes.ts'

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
    async marketplace(context) {
      let url = new URL(context.request.url)
      let query = (url.searchParams.get('q') ?? '').trim()
      let filter = url.searchParams.get('filter') ?? ''
      let allPlugins = await listPlugins()
      let plugins = allPlugins

      if (query) {
        let needle = query.toLowerCase()
        plugins = plugins.filter((plugin) => {
          let summary = plugin.summaryHtml.replace(/<[^>]+>/g, ' ')
          return [
            plugin.manifest.name,
            plugin.manifest.id,
            pluginKind(plugin.manifest),
            summary,
          ].some((value) => value.toLowerCase().includes(needle))
        })
      }
      if (filter === 'languages') {
        plugins = plugins.filter((plugin) => pluginKind(plugin.manifest) === 'Language')
      }
      if (filter === 'lsp') plugins = plugins.filter((plugin) => plugin.manifest.permissions.lsp)
      if (filter === 'commands') {
        plugins = plugins.filter((plugin) => plugin.manifest.permissions.exec.length > 0)
      }

      return context.render(
        <MarketplacePage
          plugins={plugins}
          query={query}
          filter={filter}
          total={allPlugins.length}
        />,
      )
    },
    async extension(context) {
      let plugin = await findPlugin(context.params.id)
      if (!plugin) return context.render(<NotFoundPage />, { status: 404 })
      let origin = (process.env.SITE_ORIGIN ?? new URL(context.request.url).origin).replace(/\/+$/, '')
      return context.render(<ExtensionPage plugin={plugin} origin={origin} />)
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
  },
})
