import { unsafeHTML, type Handle } from 'remix/component'

import { Document } from '../actions/document.tsx'
import { CopyButton } from '../actions/public/copy-button.tsx'
import { siteHref } from '../base.ts'
import { pluginKind, type PluginListing } from '../data/plugins.ts'
import { routes } from '../routes.ts'
import { REPO_URL, PageShell } from '../ui/chrome.tsx'

export function ExtensionPage(handle: Handle<{ plugin: PluginListing; origin: string }>) {
  return () => {
    let { plugin, origin } = handle.props
    let { manifest, summaryHtml, bodyHtml, sourcePath } = plugin
    let { name, abiVersion, permissions } = manifest

    let kind = pluginKind(manifest)
    let permissionTags: string[] = []
    if (permissions.lsp) permissionTags.push('lsp')
    if (permissions.exec.length > 0) {
      permissionTags.push(`exec: ${permissions.exec.join(', ')}`)
    }
    if (permissions.fsRead) permissionTags.push('fs_read')
    if (permissions.clientEnv.length > 0) {
      permissionTags.push(`client_env: ${permissions.clientEnv.join(', ')}`)
    }

    let installCommand = `pb plugin install ${origin}${siteHref(`/plugins/${manifest.id}/plugin.wasm`)}`
    let description = summaryHtml.replace(/<[^>]+>/g, '')

    return (
      <Document title={`${name} — Pilobolus Extensions`} description={description}>
        <PageShell active="marketplace">
          <section class="page-head ext-head">
            <div class="container">
              <a class="ext-back" href={routes.marketplace.href()}>
                ← Extensions
              </a>
              <div class="page-head-row">
                <div>
                  <h1>{name}</h1>
                  {summaryHtml ? (
                    <p class="lede" innerHTML={unsafeHTML(summaryHtml)} />
                  ) : null}
                  <ul class="ext-meta">
                    <li class="ext-meta-row">
                      <svg class="ext-meta-icon" viewBox="0 0 16 16" aria-hidden="true">
                        <path d="M8 1.8 13.2 4.6v6.8L8 14.2 2.8 11.4V4.6L8 1.8Z" />
                        <path d="M2.8 4.6 8 7.4l5.2-2.8M8 7.4v6.8" />
                      </svg>
                      <span>Type:</span>
                      <span class="ext-tag">{kind}</span>
                    </li>
                    <li class="ext-meta-row">
                      <svg class="ext-meta-icon" viewBox="0 0 16 16" aria-hidden="true">
                        <path d="m5 5-3 3 3 3M11 5l3 3-3 3M9 3.5 7 12.5" />
                      </svg>
                      <span>ABI: v{abiVersion}</span>
                    </li>
                    <li class="ext-meta-row">
                      <svg class="ext-meta-icon" viewBox="0 0 16 16" aria-hidden="true">
                        <rect x="3" y="7" width="10" height="7" rx="1.5" />
                        <path d="M5.5 7V5a2.5 2.5 0 0 1 5 0v2" />
                      </svg>
                      <span>Permissions:</span>
                      <span class="ext-tags">
                        {permissionTags.length > 0 ? (
                          permissionTags.map((tag) => (
                            <span class="ext-tag" key={tag}>
                              {tag}
                            </span>
                          ))
                        ) : (
                          <span class="ext-tag">none</span>
                        )}
                      </span>
                    </li>
                  </ul>
                </div>
                <a class="btn btn-quiet ext-repo-btn" href={`${REPO_URL}/tree/main/${sourcePath}`}>
                  <svg viewBox="0 0 16 16" aria-hidden="true">
                    <path d="M8 0C3.58 0 0 3.58 0 8c0 3.54 2.29 6.53 5.47 7.59.4.07.55-.17.55-.38 0-.19-.01-.82-.01-1.49-2.01.37-2.53-.49-2.69-.94-.09-.23-.48-.94-.82-1.13-.28-.15-.68-.52-.01-.53.63-.01 1.08.58 1.23.82.72 1.21 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82.64-.18 1.32-.27 2-.27.68 0 1.36.09 2 .27 1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.27.82 2.15 0 3.07-1.87 3.75-3.65 3.95.28.24.53.71.53 1.44 0 1.04-.01 1.88-.01 2.14 0 .21.14.46.55.38A8.01 8.01 0 0 0 16 8c0-4.42-3.58-8-8-8Z" />
                  </svg>
                  Source
                </a>
              </div>
            </div>
          </section>

          <section class="container ext-body">
            <div class="ext-detail">
              <div class="ext-install-block">
                <h2 class="ext-heading">Install</h2>
                <div class="command-field ext-install">
                  <span class="command-prompt">$</span>
                  <code class="command-text">{installCommand}</code>
                  <CopyButton text={installCommand} />
                </div>
                <p class="ext-install-note">
                  Restart any running workspace server (<code>pb server stop</code>, then{' '}
                  <code>pb</code>) to load the plugin.
                </p>
              </div>

              {bodyHtml ? <div class="prose ext-prose" innerHTML={unsafeHTML(bodyHtml)} /> : null}
            </div>
          </section>
        </PageShell>
      </Document>
    )
  }
}
