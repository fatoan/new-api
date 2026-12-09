/*
Copyright (C) 2023-2026 QuantumNous

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as
published by the Free Software Foundation, either version 3 of the
License, or (at your option) any later version.

This program is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
GNU Affero General Public License for more details.

You should have received a copy of the GNU Affero General Public License
along with this program. If not, see <https://www.gnu.org/licenses/>.

For commercial licensing, please contact support@quantumnous.com
*/
import { readFileSync } from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

import { render } from '@testing-library/react'
import { describe, expect, test } from 'vitest'

import { IconBadge } from '@/components/ui/icon-badge'

const stylesDir = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  '..'
)

describe('chromium 99 compatibility stylesheet', () => {
  test('IconBadge exposes data-slot="icon-badge" for the color-mix fallback', () => {
    const { container } = render(
      <IconBadge tone='primary'>
        <svg aria-hidden='true' />
      </IconBadge>
    )

    const badge = container.querySelector('[data-slot="icon-badge"]')
    expect(badge).not.toBeNull()
    expect(badge?.tagName).toBe('SPAN')
    expect(badge).toHaveClass('bg-primary/10', 'text-primary')
    expect(badge?.querySelector('svg')).not.toBeNull()
  })

  test('index.css imports chromium99-compat.css after theme-presets.css', () => {
    const indexCss = readFileSync(path.join(stylesDir, 'index.css'), 'utf8')
    const themePresetsImport = indexCss.indexOf(
      "@import './theme-presets.css';"
    )
    const compatImport = indexCss.indexOf("@import './chromium99-compat.css';")

    expect(themePresetsImport).toBeGreaterThan(-1)
    expect(compatImport).toBeGreaterThan(themePresetsImport)
  })

  test('chromium99-compat.css defines all fallback blocks and deduplicates icon-badge', () => {
    const compatCss = readFileSync(
      path.join(stylesDir, 'chromium99-compat.css'),
      'utf8'
    )

    expect(compatCss).toContain('@supports not selector(:has(> textarea))')
    expect(compatCss).toContain('@supports not (translate: 0px 1px)')
    expect(compatCss).toContain('@supports not (height: 100dvh)')
    expect(compatCss).toContain(
      '@supports not (color: color-mix(in oklch, white, black))'
    )
    expect(compatCss).toContain(
      '@supports not (color: color-mix(in oklab, white, transparent))'
    )
    expect(compatCss).toContain(
      '@supports not (background-image: linear-gradient(in oklab, red, blue))'
    )

    const iconBadgeBeforeMatches = compatCss.match(
      /\[data-slot='icon-badge'\]::before/g
    )
    expect(iconBadgeBeforeMatches).toHaveLength(1)
    expect(compatCss).toContain('opacity: 0.1;')
    expect(compatCss).not.toContain('opacity: 0.14;')
  })
})
