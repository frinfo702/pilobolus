import { unsafeHTML, type Handle } from 'remix/component'

import { Document } from '../actions/document.tsx'
import { CopyButton } from '../actions/public/copy-button.tsx'
import { siteHref } from '../base.ts'
import { DOCS, docNeighbours, type RenderedDoc } from '../data/docs.ts'
import { routes } from '../routes.ts'
import { INSTALL_COMMAND, REPO_URL, PageShell } from '../ui/chrome.tsx'
import { EditorWindow } from '../ui/editor-window.tsx'

export function DocsIndexPage(handle: Handle<{ query?: string }>) {
  return () => {
    let { query = '' } = handle.props
    let needle = query.trim().toLowerCase()
    let matches = needle
      ? DOCS.filter((doc) =>
          [doc.title, doc.blurb].some((value) => value.toLowerCase().includes(needle)),
        )
      : []

    return (
      <Document
        title="Documentation — Pilobolus"
        description="The Pilobolus manual: the editor, the workspace server and the Wasm extension API."
      >
        <PageShell active="docs">
          <div class="container docs-shell">
            <DocsSidebar active="start" query={query} />
            <article class="doc-article" data-docs-index="">
              {needle ? (
                <div class="search-results">
                  <h1>Results for “{query}”</h1>
                  {matches.length > 0 ? (
                    <ul class="search-result-list">
                      {matches.map((doc) => (
                        <li key={doc.slug}>
                          <a class="search-result" href={routes.doc.href({ slug: doc.slug })}>
                            <span class="search-result-title">{doc.title}</span>
                            <span class="search-result-blurb">{doc.blurb}</span>
                          </a>
                        </li>
                      ))}
                    </ul>
                  ) : (
                    <p class="search-empty">
                      No reference page matches. Try <a href={routes.docs.href()}>the manual</a>{' '}
                      or <a href={routes.marketplace.href()}>Extensions</a>.
                    </p>
                  )}
                </div>
              ) : (
                <>
                  <h1>What is Pilobolus</h1>
                  <figure class="doc-figure">
                    <img
                      src={siteHref('/what-is-pilobolus.webp')}
                      width="1600"
                      height="1067"
                      alt="Glowing glass-like Pilobolus characters wearing tiny hats, growing from a patch of moss and roots."
                    />
                  </figure>
                  <p>
                    Pilobolus is a terminal editor with a headless workspace server. One server
                    owns your buffers, index, language servers and captured commands, and any
                    client can attach over a Unix socket.
                  </p>
                  <p>
                    Open the editor in one terminal, query the workspace from another, or attach
                    a script to the same session. Close a client and the workspace keeps running.
                  </p>
                  <div class="command-field doc-install">
                    <span class="command-prompt">$</span>
                    <code class="command-text">{INSTALL_COMMAND}</code>
                    <CopyButton text={INSTALL_COMMAND} />
                  </div>

                  <h2>What it does</h2>
                  <p>
                    <strong>Nothing is lost when a client restarts.</strong> Buffers and unsaved
                    changes stay in the server. Reattach and pick up exactly where you left off.
                  </p>
                  <p>
                    <strong>Every client sees the same state.</strong> <code>pb</code> in a
                    terminal, <code>pb query</code> in a script and any framed-protocol client
                    share one workspace.
                  </p>
                  <p>
                    <strong>Everything can be scripted.</strong> Query symbols, definitions,
                    references and grep results as text or JSON Lines, without starting a second
                    server.
                  </p>
                  <p>
                    <strong>Extensions are sandboxed.</strong> Wasm plugins add languages, LSP
                    servers, diagnostics and commands with deny-by-default permissions.
                  </p>
                  <EditorWindow />

                  <h2>Architecture</h2>
                  <p>
                    One headless server per workspace owns buffers, the SQLite index, language
                    servers, command capture, and sandboxed Wasm plugins. Any number of clients
                    connect over a Unix socket.
                  </p>
                  <figure class="prose-figure">
                    <img
                      src={siteHref('/docs/images/architecture.svg')}
                      width="760"
                      height="320"
                      alt="Pilobolus architecture: multiple clients connect over a Unix socket to one headless workspace server"
                    />
                  </figure>
                  <ul>
                    <li>
                      <strong><code>pb</code></strong> — terminal editor client with Helix, Vim, Kakoune and Emacs
                      dialects, pickers, and splits.
                    </li>
                    <li>
                      <strong><code>pb query</code></strong> — reads symbols, definitions,
                      references, and grep results from the server or the last index.
                    </li>
                    <li>
                      <strong><code>pb shell</code> / <code>pb run</code></strong> — runs commands
                      under a pseudo-terminal and records output into <code>*capture*</code>.
                    </li>
                  </ul>
                  <p>
                    Continue with <a href={routes.doc.href({ slug: 'cli' })}>CLI &amp; server</a>,{' '}
                    <a href={routes.doc.href({ slug: 'editing' })}>Editing reference</a>, or the{' '}
                    <a href={routes.doc.href({ slug: 'plugins' })}>Plugin API</a>.
                  </p>
                </>
              )}
            </article>
          </div>
        </PageShell>
      </Document>
    )
  }
}

export function DocPage(handle: Handle<{ doc: RenderedDoc }>) {
  return () => {
    let { doc } = handle.props
    let { meta, html } = doc
    let { prev, next } = docNeighbours(meta.slug)

    return (
      <Document title={`${meta.title} — Pilobolus docs`} description={meta.blurb}>
        <PageShell active="docs">
          <div class="container docs-shell">
            <DocsSidebar active={meta.slug} />
            <article class="doc-article">
              <h1>{meta.title}</h1>
              <p class="doc-blurb">{meta.blurb}</p>
              <div class="prose" innerHTML={unsafeHTML(html)} />

              <nav class="doc-pager" aria-label="More documentation">
                {prev ? (
                  <a class="pager-link" href={routes.doc.href({ slug: prev.slug })}>
                    <span class="pager-label">← Previous</span>
                    <span class="pager-title">{prev.title}</span>
                  </a>
                ) : (
                  <span />
                )}
                {next ? (
                  <a class="pager-link pager-link--next" href={routes.doc.href({ slug: next.slug })}>
                    <span class="pager-label">Next →</span>
                    <span class="pager-title">{next.title}</span>
                  </a>
                ) : (
                  <span />
                )}
              </nav>
            </article>
          </div>
        </PageShell>
      </Document>
    )
  }
}

function DocsSidebar(handle: Handle<{ active?: string; query?: string }>) {
  return () => {
    let { active, query } = handle.props

    return (
      <aside class="docs-side">
        <form
          class="side-search"
          action={routes.docs.href()}
          method="get"
          role="search"
          data-docs={JSON.stringify(DOCS.map(({ slug, title, blurb }) => ({ slug, title, blurb })))}
        >
          <svg class="side-search-icon" viewBox="0 0 16 16" aria-hidden="true">
            <circle cx="7" cy="7" r="4.5" />
            <path d="m10.5 10.5 3 3" />
          </svg>
          <input
            class="side-search-input"
            type="search"
            name="q"
            placeholder="Search"
            aria-label="Search documentation"
            value={query ?? ''}
          />
        </form>
        <nav class="docs-nav" aria-label="Documentation">
          <p class="side-group">Start</p>
          <a
            class="doc-nav-item"
            href={routes.docs.href()}
            aria-current={active === 'start' ? 'page' : undefined}
          >
            What is Pilobolus
          </a>
          <p class="side-group">Reference</p>
          {DOCS.map((doc) => (
            <a
              class="doc-nav-item"
              href={routes.doc.href({ slug: doc.slug })}
              aria-current={active === doc.slug ? 'page' : undefined}
              key={doc.slug}
            >
              {doc.title}
            </a>
          ))}
          <p class="side-group">Project</p>
          <a class="doc-nav-item" href={routes.marketplace.href()}>
            Extensions
          </a>
          <a class="doc-nav-item" href={REPO_URL}>
            GitHub ↗
          </a>
          <a class="doc-nav-item" href={`${REPO_URL}/blob/main/LICENSE`}>
            License ↗
          </a>
        </nav>
      </aside>
    )
  }
}
