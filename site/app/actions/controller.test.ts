import * as assert from 'remix/assert'
import { describe, it } from 'remix/test'

import { router } from '../router.ts'
import { routes } from '../routes.ts'

function get(path: string) {
  return router.fetch(new URL(path, 'http://localhost'))
}

describe('site routes', () => {
  it('GET / renders the landing page', async () => {
    let response = await get(routes.home.href())

    assert.equal(response.status, 200)
    let html = await response.text()
    assert.match(html, /<h1 class="visually-hidden">Pilobolus<\/h1>/)
    assert.match(html, /class="landing-pattern"/)
    assert.match(html, /data-landing-pattern/)
    assert.match(html, /href="\/landing\.css"/)
    assert.match(html, /href="\/docs"/)
    assert.match(html, /href="\/extensions"/)
    assert.match(html, /class="copy-btn"/)
  })

  it('GET /docs lists every guide and embeds the architecture diagram', async () => {
    let response = await get(routes.docs.href())

    assert.equal(response.status, 200)
    let html = await response.text()
    for (const slug of ['cli', 'editing', 'themes', 'project-config', 'capture', 'pb-query', 'plugins', 'api-coverage']) {
      assert.match(html, new RegExp(`href="/docs/${slug}"`))
    }
    assert.match(html, /src="\/docs\/images\/architecture\.svg"/)
    assert.match(html, /curl -fsSL https:\/\/raw\.githubusercontent\.com\/frinfo702\/pilobolus\/main\/install\.sh \| sh/)
    assert.match(html, /class="copy-btn"/)
  })

  it('GET /docs?q= searches the reference pages', async () => {
    let response = await get('/docs?q=plugin')
    let html = await response.text()

    assert.equal(response.status, 200)
    assert.match(html, /Results for/)
    assert.match(html, /href="\/docs\/plugins"/)
  })

  it('GET /docs/editing renders the markdown guide with its screenshot', async () => {
    let response = await get(routes.doc.href({ slug: 'editing' }))

    assert.equal(response.status, 200)
    let html = await response.text()
    assert.match(html, /Search and replace/)
    assert.match(html, /<h2 id="files-and-buffers">/)
    assert.match(html, /href="\/docs\/themes"/)
    assert.match(html, /src="\/docs\/images\/hover\.png"/)
    assert.match(html, /class="table-wrap"/)
  })

  it('GET /docs/project-config and /docs/cli render as site pages', async () => {
    let projectConfig = await get(routes.doc.href({ slug: 'project-config' }))
    assert.equal(projectConfig.status, 200)
    assert.match(await projectConfig.text(), /trusted-configs\.json/)

    let cli = await get(routes.doc.href({ slug: 'cli' }))
    assert.equal(cli.status, 200)
    let cliHtml = await cli.text()
    assert.match(cliHtml, /pb update/)
    assert.match(cliHtml, /href="\/extensions\/devcontainer"/)
  })

  it('GET /docs/images/:file serves doc screenshots and diagrams', async () => {
    let png = await get('/docs/images/hover.png')
    assert.equal(png.status, 200)
    assert.equal(png.headers.get('content-type'), 'image/png')

    let svg = await get('/docs/images/architecture.svg')
    assert.equal(svg.status, 200)
    assert.match(svg.headers.get('content-type') ?? '', /^image\/svg\+xml/)

    assert.equal((await get('/docs/images/nope.png')).status, 404)
  })

  it('GET /docs/api-coverage renders the checklist marks', async () => {
    let response = await get(routes.doc.href({ slug: 'api-coverage' }))

    assert.equal(response.status, 200)
    let html = await response.text()
    assert.match(html, /<h2 id="neovim">/)
    assert.match(html, /<h3 id="buffers">/)
    assert.match(html, /<li class="task-item" data-status="supported">[^<]*<span class="task-mark"[^>]*><\/span><code>nvim_get_current_buf<\/code>/)
    assert.match(html, /data-status="partial"><span class="task-mark"[^>]*><\/span><code>nvim_set_current_buf<\/code>/)
    assert.match(html, /data-status="missing"><span class="task-mark"[^>]*><\/span><code>nvim_list_bufs<\/code>/)
    assert.doesNotMatch(html, /type="checkbox"|\[~\]/)
    assert.doesNotMatch(html, /<!--(?! rmx:)/)
    assert.match(html, /<footer[\s\S]*href="\/docs\/api-coverage">API coverage<\/a>/)
  })

  it('GET /docs/unknown returns a 404 page', async () => {
    let response = await get(routes.doc.href({ slug: 'nope' }))

    assert.equal(response.status, 404)
    assert.match(await response.text(), /Nothing lives/)
  })

  it('GET /extensions lists the official Zig extension', async () => {
    let response = await get(routes.marketplace.href())

    assert.equal(response.status, 200)
    let html = await response.text()
    assert.match(html, /Zig Language Support/)
    assert.match(html, /A reference Wasm plugin/)
    assert.match(html, /href="\/extensions\/zig"/)
    assert.match(html, /basedpyright Language Server/)
    assert.match(html, /href="\/extensions\/basedpyright"/)
    assert.match(html, /href="\/extensions\/rex"[^>]*><h3>Rex panes<\/h3><div class="plugin-summary">Opens the editor&#39;s windows as Rex panes:<\/div><\/a>/)
    assert.doesNotMatch(html, /plugin-kind/)
    assert.doesNotMatch(html, /Official ·/)
    assert.doesNotMatch(html, /pb plugin install/)
  })

  it('GET /extensions/:id renders accurate metadata without fake version', async () => {
    let response = await get(routes.extension.href({ id: 'zig' }))

    assert.equal(response.status, 200)
    let html = await response.text()
    assert.match(html, /← Extensions/)
    assert.match(html, /<h1>Zig Language Support<\/h1>/)
    assert.doesNotMatch(html, /Version: 0\.1\.0/)
    assert.match(html, /class="ext-tag">Language</)
    assert.match(html, /class="ext-tag">lsp</)
    assert.match(html, /class="ext-tag">exec: zig, zls</)
    assert.match(html, /ABI: v1/)
    assert.match(html, /pb plugin install http:\/\/localhost\/plugins\/zig\/plugin\.wasm/)
    assert.match(
      html,
      /href="https:\/\/github\.com\/frinfo702\/pilobolus\/tree\/main\/official-plugins\/zig"/,
    )
  })

  it('GET /extensions/:id renders full README content, screenshots and permissions', async () => {
    let rexHtml = await (await get(routes.extension.href({ id: 'rex' }))).text()
    assert.match(rexHtml, /class="ext-tag">exec: rex</)
    assert.match(rexHtml, /class="ext-tag">client_env: REX_BLOCK, REX_SERVER</)
    assert.match(rexHtml, /src="\/plugins\/rex\/images\/hover\.png"/)
    assert.match(rexHtml, /href="\/extensions\/typst-preview"/)

    let nbHtml = await (await get(routes.extension.href({ id: 'notebook' }))).text()
    assert.match(nbHtml, /src="\/plugins\/notebook\/images\/preview\.svg"/)
    assert.match(nbHtml, /Kernels/)
    assert.match(nbHtml, /class="table-wrap"/)

    let imgRes = await get('/plugins/rex/images/hover.png')
    assert.equal(imgRes.status, 200)
    assert.equal(imgRes.headers.get('content-type'), 'image/png')
  })

  it('GET /extensions/unknown returns a 404 page', async () => {
    let response = await get('/extensions/nope')

    assert.equal(response.status, 404)
    assert.match(await response.text(), /Nothing lives/)
  })

  it('GET /extensions groups the catalog into categories and searches it', async () => {
    let html = await (await get('/extensions')).text()
    assert.match(html, /<section id="programming-languages"[^>]*>[\s\S]*?basedpyright Language Server/)
    assert.match(html, /<section id="linters"[^>]*><h2[^>]*>Linters<\/h2><div class="plugin-grid"><a href="\/extensions\/ruff"/)
    assert.match(html, /<section id="themes"[^>]*>[\s\S]*?<a href="\/extensions\/icons"/)
    assert.match(html, /href="#programming-languages"/)

    // A search on the URL still renders every card, hiding the misses, so site.js can clear it.
    let found = await (await get('/extensions?q=zig')).text()
    assert.match(found, /<a href="\/extensions\/zig" data-search="[^"]*" class="plugin-card">/)
    assert.match(found, /<a href="\/extensions\/basedpyright" data-search="[^"]*" hidden class="plugin-card">/)
    assert.match(found, /<section id="linters" hidden/)
    assert.match(found, /<a href="#linters" data-section="linters" hidden/)
    assert.match(found, /<section id="programming-languages" class/)
    assert.match(found, /<p hidden class="market-empty">/)

    let empty = await (await get('/extensions?q=nothing-here')).text()
    assert.match(empty, /<p class="market-empty">No extensions match/)
  })

  it('GET /plugins/:id/plugin.toml serves the manifest', async () => {
    assert.match(await (await get('/plugins/ty/plugin.toml')).text(), /^id = "ty"$/m)
    assert.equal((await get('/plugins/nope/plugin.toml')).status, 404)
  })

  it('GET /plugins/:id/plugin.wasm rejects unknown or unsafe ids', async () => {
    let missing = await get('/plugins/nope/plugin.wasm')
    assert.equal(missing.status, 404)

    let unsafe = await get('/plugins/..%2Fzig/plugin.wasm')
    assert.equal(unsafe.status, 404)
  })
})
