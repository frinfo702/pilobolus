import type { Handle, RemixNode } from 'remix/component'
import { ImportMap } from 'remix/component/server'

import { scriptEntry } from '../assets.ts'
import { siteHref } from '../base.ts'

export interface DocumentProps {
  children?: RemixNode
  head?: RemixNode
  title?: string
  description?: string
}

const DEFAULT_TITLE = 'Pilobolus — a terminal editor with a headless workspace server'
const DEFAULT_DESCRIPTION =
  'Pilobolus pairs a terminal text editor with a headless workspace server. One server owns documents, index, language servers, captured commands and Wasm plugins; any number of clients attach over a Unix socket.'

export function Document(handle: Handle<DocumentProps>) {
  return () => {
    let {
      children,
      head,
      title = DEFAULT_TITLE,
      description = DEFAULT_DESCRIPTION,
    } = handle.props
    let { href, importMap, preloads } = scriptEntry

    return (
      <html lang="en">
        <head>
          <meta charSet="utf-8" />
          <meta name="viewport" content="width=device-width, initial-scale=1" />
          <meta name="description" content={description} />
          <link rel="icon" type="image/svg+xml" href={siteHref('/favicon.svg')} />
          <link rel="preconnect" href="https://fonts.googleapis.com" />
          <link rel="preconnect" href="https://fonts.gstatic.com" crossOrigin="anonymous" />
          <link
            rel="stylesheet"
            href="https://fonts.googleapis.com/css2?family=Geist:wght@400;500;600&family=JetBrains+Mono:wght@400;500;600&family=Newsreader:opsz,wght@6..72,400;6..72,500&display=swap"
          />
          <link rel="stylesheet" href={siteHref('/site.css')} />
          <title>{title}</title>
          {head}
          <ImportMap value={importMap} />
          {preloads.map((preloadHref) => (
            <link key={preloadHref} rel="modulepreload" href={preloadHref} />
          ))}
          <script type="module" src={href}></script>
          <script src={siteHref('/site.js')} defer></script>
        </head>
        <body>{children}</body>
      </html>
    )
  }
}
