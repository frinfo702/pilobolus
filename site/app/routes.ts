import { get, route } from 'remix/routes'

import { basePath } from './base.ts'

export const routes = route({
  assets: get(`${basePath}/assets/*path`),
  home: get(`${basePath}/`),
  docs: get(`${basePath}/docs`),
  docImage: get(`${basePath}/docs/images/*file`),
  doc: get(`${basePath}/docs/:slug`),
  marketplace: get(`${basePath}/extensions`),
  extension: get(`${basePath}/extensions/:id`),
  pluginBinary: get(`${basePath}/plugins/:id/plugin.wasm`),
  pluginManifest: get(`${basePath}/plugins/:id/plugin.toml`),
  pluginImage: get(`${basePath}/plugins/:id/images/*file`),
})
