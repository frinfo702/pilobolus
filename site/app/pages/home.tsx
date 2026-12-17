import type { Handle } from 'remix/component'

import { Document } from '../actions/document.tsx'
import { CopyButton } from '../actions/public/copy-button.tsx'
import { LandingPattern } from '../actions/public/landing-pattern.tsx'
import { siteHref } from '../base.ts'
import { routes } from '../routes.ts'
import { INSTALL_COMMAND, RELEASES_URL, REPO_URL, SiteFooter } from '../ui/chrome.tsx'

const FEATURES = [
  {
    title: 'Buffers survive the client',
    body: 'Buffers and unsaved changes live in the server. Reattach and pick up exactly where you left off.',
  },
  {
    title: 'Every client sees the same state',
    body: 'pb in a terminal, pb query in a script, and any framed-protocol client share one workspace.',
  },
  {
    title: 'Query anything, script anything',
    body: 'Symbols, definitions, references and grep as text or JSON Lines, without starting a second server.',
  },
  {
    title: 'Extensions run sandboxed',
    body: 'Wasm plugins add languages, LSP servers, diagnostics and commands with deny-by-default permissions.',
  },
]

export function HomePage() {
  return () => (
    <Document
      title="Pilobolus — a terminal editor with a headless workspace server"
      description="Pilobolus pairs a terminal text editor with a headless workspace server. One server owns documents, index, language servers, captured commands and Wasm plugins; any number of clients attach over a Unix socket."
      head={<link rel="stylesheet" href={siteHref('/landing.css')} />}
    >
      <div class="landing">
        <main class="landing-main">
          <section class="landing-hero">
            <header class="container landing-nav">
              <a class="landing-wordmark" href={routes.home.href()}>
                pilobolus
              </a>
              <nav class="landing-nav-links" aria-label="Primary">
                <a href={routes.docs.href()}>Docs</a>
                <a href={routes.marketplace.href()}>Extensions</a>
                <a href={REPO_URL}>GitHub ↗</a>
              </nav>
            </header>

            <div class="container landing-hero-copy">
              <h1 class="visually-hidden">Pilobolus</h1>
              <p class="landing-sub">
                A terminal editor with a headless workspace server — persistent buffers, scriptable
                queries, and sandboxed extensions.
              </p>
              <div class="landing-actions">
                <a class="btn btn-primary" href={routes.docs.href()}>
                  Read the docs
                </a>
                <a class="btn btn-quiet" href={routes.marketplace.href()}>
                  Extensions
                </a>
              </div>
            </div>
          </section>

          <section class="landing-section landing-install">
            <div class="container">
              <h2 class="eyebrow">Install</h2>
              <div class="command-field landing-command">
                <span class="command-prompt">$</span>
                <code class="command-text">{INSTALL_COMMAND}</code>
                <CopyButton text={INSTALL_COMMAND} />
              </div>
              <div class="install-links">
                <a href={routes.docs.href()}>Read the manual →</a>
                <a href={routes.marketplace.href()}>Extensions →</a>
                <a href={RELEASES_URL}>Releases ↗</a>
                <a href={REPO_URL}>GitHub ↗</a>
              </div>
            </div>
          </section>

          <section class="landing-section landing-features">
            <div class="container">
              <h2 class="eyebrow">What it does</h2>
              <ol class="feature-grid">
                {FEATURES.map((feature, index) => (
                  <li class="feature" key={feature.title}>
                    <span class="feature-index">{String(index + 1).padStart(2, '0')}</span>
                    <div>
                      <h3>{feature.title}</h3>
                      <p>{feature.body}</p>
                    </div>
                  </li>
                ))}
              </ol>
            </div>
          </section>
        </main>

        <SiteFooter />
        <LandingPattern />
      </div>
    </Document>
  )
}
