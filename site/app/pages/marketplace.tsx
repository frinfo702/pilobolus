import { unsafeHTML, type Handle } from 'remix/component'

import { Document } from '../actions/document.tsx'
import { pluginKind, type PluginListing } from '../data/plugins.ts'
import { routes } from '../routes.ts'
import { PageShell } from '../ui/chrome.tsx'

const FILTERS = [
  { value: '', label: 'All' },
  { value: 'languages', label: 'Languages' },
  { value: 'lsp', label: 'LSP servers' },
  { value: 'commands', label: 'Commands' },
]

export function MarketplacePage(
  handle: Handle<{
    plugins: PluginListing[]
    query?: string
    filter?: string
    total?: number
  }>,
) {
  return () => {
    let { plugins, query = '', filter = '', total = plugins.length } = handle.props

    let filterHref = (value: string) => {
      let params = new URLSearchParams()
      if (query) params.set('q', query)
      if (value) params.set('filter', value)
      let search = params.toString()
      return search ? `${routes.marketplace.href()}?${search}` : routes.marketplace.href()
    }

    return (
      <Document
        title="Extensions — Pilobolus"
        description="Official Pilobolus extensions: language servers, diagnostics, commands and themes packaged as sandboxed WebAssembly."
      >
        <PageShell active="marketplace">
          <section class="page-head">
            <div class="container page-head-row">
              <div>
                <p class="eyebrow">Official catalog</p>
                <h1>Extensions</h1>
                <p class="lede">
                  Languages, themes and tools for Pilobolus, packaged as sandboxed WebAssembly.
                </p>
              </div>
              <a class="head-link" href={routes.doc.href({ slug: 'plugins' })}>
                Create extension →
              </a>
            </div>
          </section>

          <section class="container market-page">
            <form class="search-field" action={routes.marketplace.href()} method="get" role="search">
              <svg class="search-icon" viewBox="0 0 16 16" aria-hidden="true">
                <circle cx="7" cy="7" r="4.5" />
                <path d="m10.5 10.5 3 3" />
              </svg>
              <input
                class="search-input"
                type="search"
                name="q"
                value={query}
                placeholder="Search extensions…"
                aria-label="Search extensions"
              />
              {filter ? <input type="hidden" name="filter" value={filter} /> : null}
              <button class="search-submit" type="submit">
                Search
              </button>
            </form>

            <nav class="filter-tabs" aria-label="Filter extensions">
              {FILTERS.map((item) => (
                <a
                  class="filter-tab"
                  href={filterHref(item.value)}
                  data-active={filter === item.value ? '' : undefined}
                  aria-current={filter === item.value ? 'true' : undefined}
                  key={item.label}
                >
                  {item.label}
                </a>
              ))}
            </nav>

            <div class="plugin-grid">
              {plugins.map((plugin) => (
                <PluginCard key={plugin.manifest.id} plugin={plugin} />
              ))}
            </div>
            <p class="market-empty" hidden={plugins.length > 0}>
              No extensions match this search. <a href={routes.marketplace.href()}>Clear filters</a>
            </p>
          </section>
        </PageShell>
      </Document>
    )
  }
}

function PluginCard(handle: Handle<{ plugin: PluginListing }>) {
  return () => {
    let { plugin } = handle.props
    let { manifest, summaryHtml } = plugin
    let search = [
      manifest.name,
      manifest.id,
      pluginKind(manifest),
      summaryHtml.replace(/<[^>]+>/g, ' '),
    ]
      .join(' ')
      .toLowerCase()

    return (
      <a
        class="plugin-card"
        href={routes.extension.href({ id: manifest.id })}
        data-kind={pluginKind(manifest)}
        data-lsp={manifest.permissions.lsp ? 'true' : 'false'}
        data-commands={manifest.permissions.exec.length > 0 ? 'true' : 'false'}
        data-search={search}
      >
        <h3>{manifest.name}</h3>
        <div class="plugin-summary" innerHTML={unsafeHTML(summaryHtml)} />
      </a>
    )
  }
}
