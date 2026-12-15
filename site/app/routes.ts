import { get, route } from 'remix/routes'

export const routes = route({
  assets: get('/assets/*path'),
  home: get('/'),
  docs: get('/docs'),
  doc: get('/docs/:slug'),
  marketplace: get('/extensions'),
  extension: get('/extensions/:id'),
  pluginBinary: get('/plugins/:id/plugin.wasm'),
})
