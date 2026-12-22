# Pilobolus site

The official Pilobolus website, built with [Remix](https://remix.run) as an experiment. It has
two parts:

- **Landing** (`/`) — the marketing page: the install command, an overview of the workspace model,
  and links into the docs and extensions, with a faint textile pattern drawn behind the footer.

- **Docs** (`/docs`, `/docs/:slug`) — `/docs` is the manual introduction with the install command,
  a grouped sidebar and search; the reference pages are the markdown files in `../docs` rendered
  at request time, with previous/next links. Editing a doc in `../docs` updates the page without
  touching the site.

- **Extensions** (`/extensions`, `/extensions/:id`) — official plugins read from
  `../official-plugins/*/plugin.toml` and `README.md`, listed in sections by category (set in
  `app/data/categories.ts`) with a sidebar of the categories and search.
  Each plugin's binary is served at `/plugins/:id/plugin.wasm`, with its manifest beside it at
  `plugin.toml`. A card opens the extension detail page with its description, features, version,
  permissions, install command and repository link.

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

The extensions page serves `official-plugins/<id>/<entry>` from the repository. Build every
official plugin with:

```sh
for dir in official-plugins/*/; do
  dir=${dir%/}
  zig build-exe "$dir/plugin.zig" \
    -target wasm32-freestanding -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin="$dir/plugin.wasm"
done
```

Without the built `.wasm`, `/plugins/<id>/plugin.wasm` returns `404` with a note, and the page
still lists the plugin and its install command. The existing URL branch of `pb plugin install`
downloads only the `.wasm` and writes a default manifest (deny-all permissions); installing from
the directory (`pb plugin install official-plugins/zig`) keeps the `plugin.toml` permissions.

## Layout

- `app/routes.ts` — route contract (`/`, `/docs`, `/docs/:slug`, `/extensions`, `/extensions/:id`, `/plugins/:id/plugin.wasm`).
- `app/actions/controller.tsx` — route handlers; also owns the asset route.
- `app/actions/document.tsx` — HTML shell, fonts and stylesheet.
- `app/actions/public/copy-button.tsx`, `app/actions/public/landing-pattern.tsx` — client entries:
  the hydrated copy button for install commands and the faded pattern canvas on the home page.
- `app/data/docs.ts`, `app/data/plugins.ts` — read and render repository markdown and plugin metadata.
- `app/data/categories.ts` — the `/extensions` categories and the plugins filed outside the default.
- `app/pages/` — page components (home, docs, marketplace, extension detail, not found).
- `app/ui/chrome.tsx` — header and footer for the docs and extensions pages.
- `public/site.css`, `public/landing.css`, `public/favicon.svg` — static assets; `landing.css` holds
  the home page styles.
