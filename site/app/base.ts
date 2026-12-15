const rawBasePath = process.env.BASE_PATH ?? ''

export const basePath =
  rawBasePath === '' || rawBasePath === '/' ? '' : `/${rawBasePath.replace(/^\/+|\/+$/g, '')}`

export function siteHref(path: string): string {
  return `${basePath}${path}`
}
