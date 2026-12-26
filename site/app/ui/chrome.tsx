import type { Handle, RemixNode } from 'remix/component'

import { routes } from '../routes.ts'

export const REPO_URL = 'https://github.com/frinfo702/pilobolus'
export const RELEASES_URL = `${REPO_URL}/releases`
export const INSTALL_COMMAND =
  'curl -fsSL https://raw.githubusercontent.com/frinfo702/pilobolus/main/install.sh | sh'

export type ActiveNav = 'docs' | 'marketplace'

export function SiteHeader(handle: Handle<{ active?: ActiveNav }>) {
  return () => {
    let { active } = handle.props
    return (
      <header class="site-header">
        <div class="container header-inner">
          <a class="wordmark" href={routes.home.href()}>
            pilobolus
          </a>
          <nav class="site-nav" aria-label="Primary">
            <a href={routes.docs.href()} aria-current={active === 'docs' ? 'page' : undefined}>
              Docs
            </a>
            <a
              href={routes.marketplace.href()}
              aria-current={active === 'marketplace' ? 'page' : undefined}
            >
              Extensions
            </a>
          </nav>
          <div class="header-meta">
            <a class="header-github" href={REPO_URL} aria-label="GitHub" title="GitHub">
              <svg viewBox="0 0 16 16" aria-hidden="true">
                <path d="M8 0C3.58 0 0 3.58 0 8c0 3.54 2.29 6.53 5.47 7.59.4.07.55-.17.55-.38 0-.19-.01-.82-.01-1.49-2.01.37-2.53-.49-2.69-.94-.09-.23-.48-.94-.82-1.13-.28-.15-.68-.52-.01-.53.63-.01 1.08.58 1.23.82.72 1.21 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82.64-.18 1.32-.27 2-.27.68 0 1.36.09 2 .27 1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.27.82 2.15 0 3.07-1.87 3.75-3.65 3.95.28.24.53.71.53 1.44 0 1.04-.01 1.88-.01 2.14 0 .21.14.46.55.38A8.01 8.01 0 0 0 16 8c0-4.42-3.58-8-8-8Z" />
              </svg>
            </a>
          </div>
        </div>
      </header>
    )
  }
}

export function SiteFooter() {
  return () => (
    <footer class="site-footer">
      <div class="container footer-grid">
        <div class="footer-brand">
          <a class="wordmark" href={routes.home.href()}>
            pilobolus
          </a>
          <p>A terminal editor with a headless workspace server, written in Zig.</p>
        </div>
        <nav class="footer-col" aria-label="Documentation">
          <p class="footer-label">Docs</p>
          <a href={routes.doc.href({ slug: 'cli' })}>CLI &amp; server</a>
          <a href={routes.doc.href({ slug: 'editing' })}>Editing</a>
          <a href={routes.doc.href({ slug: 'themes' })}>Themes</a>
          <a href={routes.doc.href({ slug: 'project-config' })}>Project config</a>
          <a href={routes.doc.href({ slug: 'capture' })}>Command capture</a>
          <a href={routes.doc.href({ slug: 'pb-query' })}>pb query</a>
          <a href={routes.doc.href({ slug: 'plugins' })}>Plugin API</a>
          <a href={routes.doc.href({ slug: 'api-coverage' })}>API coverage</a>
        </nav>
        <nav class="footer-col" aria-label="Project">
          <p class="footer-label">Project</p>
          <a href={routes.marketplace.href()}>Extensions</a>
          <a href={RELEASES_URL}>Releases</a>
          <a href={REPO_URL}>GitHub</a>
        </nav>
      </div>
      <div class="container footer-base">
        <span>GPL-3.0-or-later</span>
      </div>
    </footer>
  )
}

export function PageShell(
  handle: Handle<{ active?: ActiveNav; title?: string; description?: string; children?: RemixNode }>,
) {
  return () => {
    let { active, title, description, children } = handle.props
    return (
      <>
        <SiteHeader active={active} />
        <main>{children}</main>
        <SiteFooter />
      </>
    )
  }
}
