import { useLayoutEffect, useRef } from 'react'

/** The smallest a fitted title may get, as a fraction of its stylesheet size. */
export const FIT_FLOOR = 0.6

/**
 * Shrinks a display title until its widest word fits its column. Pair it with the `displayTitle`
 * primitive (styles/layout.module.css), which wraps only at spaces: a line then overflows only when
 * one word is wider than the column, and the element's scrollWidth is that word's width. Text width
 * scales with font size, so one proportional step lands within a pixel; the loop corrects rounding.
 * Below {@link FIT_FLOOR} of the stylesheet size it stops and leaves the word to the ellipsis.
 *
 * Re-fits when the element's width changes and once web fonts settle, since a late font swap
 * changes every glyph's width without resizing the box. `text` is the dependency that re-runs it
 * when the title itself changes.
 */
export function useFitWords<T extends HTMLElement>(text: string) {
  const ref = useRef<T>(null)

  useLayoutEffect(() => {
    const el = ref.current
    if (!el) return
    let width = -1

    const fit = () => {
      el.style.fontSize = ''
      const base = parseFloat(getComputedStyle(el).fontSize)
      if (!(base > 0) || el.clientWidth === 0) return
      const floor = base * FIT_FLOOR
      let size = base
      for (let i = 0; i < 8 && el.scrollWidth > el.clientWidth + 1 && size > floor; i++) {
        size = Math.max(floor, Math.min(size - 0.5, (size * el.clientWidth) / el.scrollWidth))
        el.style.fontSize = `${size}px`
      }
    }

    fit()
    let live = true
    void document.fonts?.ready.then(() => live && fit())
    const observer =
      typeof ResizeObserver === 'undefined'
        ? undefined
        : new ResizeObserver(([entry]) => {
            // Shrinking the font changes only the height; refit on a width change alone, or the
            // observer would answer its own adjustment.
            const next = Math.round(entry?.contentRect.width ?? 0)
            if (next === width) return
            width = next
            fit()
          })
    observer?.observe(el)
    return () => {
      live = false
      observer?.disconnect()
      el.style.fontSize = ''
    }
  }, [text])

  return ref
}
