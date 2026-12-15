import { Document } from '../actions/document.tsx'
import { routes } from '../routes.ts'
import { PageShell } from '../ui/chrome.tsx'

export function NotFoundPage() {
  return () => (
    <Document title="Not found — Pilobolus">
      <PageShell>
        <section class="not-found container">
          <p class="eyebrow">404</p>
          <h1>
            Nothing lives <em>here.</em>
          </h1>
          <p class="lede">That page is not in the docs, the extensions or the repository.</p>
          <div class="action-row">
            <a class="btn btn-primary" href={routes.docs.href()}>
              Read the docs
            </a>
            <a class="btn btn-quiet" href={routes.marketplace.href()}>
              Browse extensions
            </a>
          </div>
        </section>
      </PageShell>
    </Document>
  )
}
