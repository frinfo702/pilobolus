# Pilobolus site

The official Pilobolus website, built with [Remix](https://remix.run) as an experiment. It has
two parts:

- **Docs** (`/docs`, `/docs/:slug`) — `/docs` is the manual introduction with the install command,
  a grouped sidebar and search; the reference pages are the markdown files in `../docs` rendered
  at request time, with previous/next links. Editing a doc in `../docs` updates the page without
  touching the site. `/` redirects to `/docs`.

- **Extensions** (`/extensions`, `/extensions/:id`) — official plugins read from
  `../examples/plugins/*/plugin.toml` and `README.md`, with text search and LSP/command filters.
  Each plugin's binary is served at `/plugins/:id/plugin.wasm`. A card opens the extension detail
  page with its description, features, version, permissions, install command and repository link.

The server reads docs and plugins from the repository root (`..` from this folder). Set
`PILOBOLUS_ROOT` when the site is deployed separately from the repository.

## Commands

```sh
npm i
npm run dev        # serves on http://localhost:44100, watches for changes
npm run hmr        # development with browser hot reload
npm run start      # production mode, no build step
npm run export     # static site in dist/ for GitHub Pages
npm test
npm run typecheck
```

`npm run export` defaults to `BASE_PATH=/pilobolus` and
`SITE_ORIGIN=https://frinfo702.github.io`; override them for another Pages path or custom domain.
The docs and extension searches are handled in the browser in the static export.

## Serving a plugin binary

The extensions page serves `examples/plugins/<id>/<entry>` from the repository. The Zig example
is compiled with:

```sh
zig build-exe examples/plugins/zig/plugin.zig \
  -target wasm32-freestanding -fno-entry -rdynamic -O ReleaseSmall \
  -femit-bin=examples/plugins/zig/plugin.wasm
```

Without the built `.wasm`, `/plugins/zig/plugin.wasm` returns `404` with a note, and the page
still lists the plugin and its install command. The existing URL branch of `pb plugin install`
downloads only the `.wasm` and writes a default manifest (deny-all permissions); installing from
the directory (`pb plugin install examples/plugins/zig`) keeps the `plugin.toml` permissions.

## Layout

- `app/routes.ts` — route contract (`/`, `/docs`, `/docs/:slug`, `/extensions`, `/extensions/:id`, `/plugins/:id/plugin.wasm`).
- `app/actions/controller.tsx` — route handlers; also owns the asset route.
- `app/actions/document.tsx` — HTML shell, fonts and stylesheet.
- `app/actions/public/copy-button.tsx` — hydrated copy button for install commands.
- `app/data/docs.ts`, `app/data/plugins.ts` — read and render repository markdown and plugin metadata.
- `app/pages/` — page components (docs, marketplace, extension detail, not found).
- `app/ui/chrome.tsx` — header and footer.
- `public/site.css`, `public/favicon.svg` — static assets.
