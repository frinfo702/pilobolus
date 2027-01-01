import type { PluginManifest } from './plugins.ts'

// Sections of /extensions, in page order, after the VS Code Marketplace categories.
// A category with no extensions still gets its heading.
export const CATEGORIES = [
  'Programming Languages',
  'Snippets',
  'Linters',
  'Themes',
  'Debuggers',
  'Formatters',
  'Keymaps',
  'SCM Providers',
  'Testing',
  'AI',
  'Other',
] as const

export type Category = (typeof CATEGORIES)[number]

// Plugins filed differently from the default: Programming Languages for an LSP plugin,
// Other for anything else. plugin.toml can't carry this: the editor rejects unknown keys.
export const CATEGORY_OVERRIDES: Record<string, Category[]> = {
  ruff: ['Linters', 'Formatters'],
  icons: ['Themes'],
}

export function pluginCategories(manifest: PluginManifest): Category[] {
  return (
    CATEGORY_OVERRIDES[manifest.id] ?? [manifest.permissions.lsp ? 'Programming Languages' : 'Other']
  )
}

export function categoryId(category: Category): string {
  return category.toLowerCase().replace(/[^a-z0-9]+/g, '-')
}
