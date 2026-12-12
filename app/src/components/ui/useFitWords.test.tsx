/**
 * The fit loop against a stand-in layout: jsdom does no layout, so the heading's widest word is
 * modelled as a width proportional to its font size, and its column as a fixed clientWidth.
 */
import { cleanup, render, screen } from '@testing-library/react'
import { afterEach, describe, expect, it } from 'vitest'
import { FIT_FLOOR, useFitWords } from './useFitWords'

const BASE = 48

function Title({ text }: { text: string }) {
  const ref = useFitWords<HTMLHeadingElement>(text)
  return (
    <>
      {/* The size comes from a stylesheet, as in the app: the hook clears its own inline size. */}
      <style>{`.title { font-size: ${BASE}px; }`}</style>
      <h1 ref={ref} className="title">
        {text}
      </h1>
    </>
  )
}

/** Lay the heading out as a column `column` wide whose widest word is `emWidth` ems. */
function layout(column: number, emWidth: number) {
  Object.defineProperty(HTMLElement.prototype, 'clientWidth', {
    configurable: true,
    get: () => column,
  })
  Object.defineProperty(HTMLElement.prototype, 'scrollWidth', {
    configurable: true,
    get(this: HTMLElement) {
      const size = parseFloat(this.style.fontSize || getComputedStyle(this).fontSize)
      return Math.max(column, Math.ceil(size * emWidth))
    },
  })
}

afterEach(() => {
  cleanup()
  delete (HTMLElement.prototype as { clientWidth?: number }).clientWidth
  delete (HTMLElement.prototype as { scrollWidth?: number }).scrollWidth
})

describe('useFitWords', () => {
  it('leaves a title whose words fit at its stylesheet size', () => {
    layout(400, 6)
    render(<Title text="GODZAMN, I MISS THE RAGE" />)
    expect(screen.getByRole('heading').style.fontSize).toBe('')
  })

  it('shrinks until the widest word fits its column', () => {
    layout(384, 10) // 480px at 48px: the launch-day title in its desktop column
    render(<Title text="GODZAMN, I MISS THE RAGE" />)
    const size = parseFloat(screen.getByRole('heading').style.fontSize)
    expect(size * 10).toBeLessThanOrEqual(385)
    expect(size).toBeGreaterThan(36)
  })

  it('stops at the floor and leaves a word wider than that to the ellipsis', () => {
    layout(200, 30)
    render(<Title text="godzamnimisstherageeverysingleday" />)
    expect(parseFloat(screen.getByRole('heading').style.fontSize)).toBeCloseTo(BASE * FIT_FLOOR)
  })
})
