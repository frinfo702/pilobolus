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

  it('GET /docs lists every guide', async () => {
    let response = await get(routes.docs.href())

    assert.equal(response.status, 200)
    let html = await response.text()
    for (const slug of ['editing', 'capture', 'pb-query', 'plugins', 'themes']) {
      assert.match(html, new RegExp(`href="/docs/${slug}"`))
    }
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

  it('GET /docs/editing renders the markdown guide', async () => {
    let response = await get(routes.doc.href({ slug: 'editing' }))

    assert.equal(response.status, 200)
    let html = await response.text()
    assert.match(html, /Search and replace/)
    assert.match(html, /<h2 id="files-and-buffers">/)
    assert.match(html, /href="\/docs\/themes"/)
    assert.match(html, /class="table-wrap"/)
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
    assert.doesNotMatch(html, /plugin-kind/)
    assert.doesNotMatch(html, /Official ·/)
    assert.doesNotMatch(html, /pb plugin install/)
  })

  it('GET /extensions/:id renders the extension detail page', async () => {
    let response = await get(routes.extension.href({ id: 'zig' }))

    assert.equal(response.status, 200)
    let html = await response.text()
    assert.match(html, /← Extensions/)
    assert.doesNotMatch(html, /ext-hero/)
    assert.match(html, /<h1>Zig Language Support<\/h1>/)
    assert.match(html, /Version: 0.1.0/)
    assert.match(html, /class="ext-tag">Language</)
    assert.match(html, /class="ext-tag">lsp</)
    assert.match(html, /class="ext-tag">exec</)
    assert.match(html, /ABI version: 1/)
    assert.match(html, /pb plugin install http:\/\/localhost\/plugins\/zig\/plugin\.wasm/)
    assert.match(
      html,
      /href="https:\/\/github\.com\/frinfo702\/pilobolus\/tree\/main\/official-plugins\/zig"/,
    )
  })

  it('GET /extensions/:id shows every permission the plugin asks for', async () => {
    let html = await (await get(routes.extension.href({ id: 'rex' }))).text()
    assert.match(html, /class="ext-tag">exec</)
    assert.match(html, /class="ext-tag">client_env</)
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
    assert.match(html, /<section id="themes"[^>]*><h2[^>]*>Themes<\/h2><p class="market-section-empty">/)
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
