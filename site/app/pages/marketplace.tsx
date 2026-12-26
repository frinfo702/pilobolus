import { unsafeHTML, type Handle } from 'remix/component'

import { Document } from '../actions/document.tsx'
import { CATEGORIES, categoryId, pluginCategories } from '../data/categories.ts'
import { pluginKind, type PluginListing } from '../data/plugins.ts'
import { routes } from '../routes.ts'
import { PageShell } from '../ui/chrome.tsx'

export function MarketplacePage(handle: Handle<{ plugins: PluginListing[]; query?: string }>) {
  return () => {
    let { plugins, query = '' } = handle.props
    // Every card is rendered and the ones that miss the query are hidden, so site.js can
    // widen or clear a search that came in on the URL.
    let needle = query.toLowerCase()
    let matches = (plugin: PluginListing) => searchText(plugin).includes(needle)
    let sections = CATEGORIES.map((category) => {
      let inCategory = plugins.filter((plugin) => pluginCategories(plugin.manifest).includes(category))
      return {
        category,
        id: categoryId(category),
        plugins: inCategory,
        hidden: query !== '' && !inCategory.some(matches),
      }
    }).filter((section) => section.plugins.length > 0)

    return (
      <Document
        title="Extensions — Pilobolus"
        description="Official Pilobolus extensions: language servers, diagnostics, commands and themes packaged as sandboxed WebAssembly."
      >
        <PageShell active="marketplace">
          <div class="container docs-shell market-page">
            <aside class="docs-side">
              <form class="side-search" action={routes.marketplace.href()} method="get" role="search">
                <svg class="side-search-icon" viewBox="0 0 16 16" aria-hidden="true">
                  <circle cx="7" cy="7" r="4.5" />
                  <path d="m10.5 10.5 3 3" />
                </svg>
                <input
                  class="side-search-input"
                  type="search"
                  name="q"
                  value={query}
                  placeholder="Search extensions"
                  aria-label="Search extensions"
                />
              </form>
              <nav class="docs-nav" aria-label="Extension categories">
                <p class="side-group">Categories</p>
                {sections.map((section) => (
                  <a
                    class="doc-nav-item"
                    href={`#${section.id}`}
                    data-section={section.id}
                    hidden={section.hidden}
                    key={section.id}
                  >
                    {section.category}
                  </a>
                ))}
                <p class="side-group">Build</p>
                <a class="doc-nav-item" href={routes.doc.href({ slug: 'plugins' })}>
                  Create extension
                </a>
              </nav>
            </aside>

            <div class="market-main">
              <h1>Extensions</h1>
              <p class="lede">
                Languages, themes and tools for Pilobolus, packaged as sandboxed WebAssembly.
              </p>

              {sections.map((section) => (
                <section
                  class="market-section"
                  id={section.id}
                  hidden={section.hidden}
                  key={section.id}
                >
                  <h2 class="market-heading">{section.category}</h2>
                  {section.plugins.length > 0 ? (
                    <div class="plugin-grid">
                      {section.plugins.map((plugin) => (
                        <PluginCard key={plugin.manifest.id} plugin={plugin} hidden={!matches(plugin)} />
                      ))}
                    </div>
                  ) : (
                    <p class="market-section-empty">No extensions yet.</p>
                  )}
                </section>
              ))}

              <p class="market-empty" hidden={plugins.some(matches)}>
                No extensions match this search. <a href={routes.marketplace.href()}>Clear search</a>
              </p>
            </div>
          </div>
        </PageShell>
      </Document>
    )
  }
}

// What a search matches against, here and in site.js (data-search).
function searchText({ manifest, summaryHtml }: PluginListing): string {
  return [manifest.name, manifest.id, pluginKind(manifest), summaryHtml.replace(/<[^>]+>/g, ' ')]
    .join(' ')
    .toLowerCase()
}

function PluginCard(handle: Handle<{ plugin: PluginListing; hidden: boolean }>) {
  return () => {
    let { plugin, hidden } = handle.props
    let { manifest, summaryHtml } = plugin

    return (
      <a
        class="plugin-card"
        href={routes.extension.href({ id: manifest.id })}
        data-search={searchText(plugin)}
        hidden={hidden}
      >
        <h3>{manifest.name}</h3>
        <div class="plugin-summary" innerHTML={unsafeHTML(summaryHtml)} />
      </a>
    )
  }
}
