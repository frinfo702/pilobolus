import { clientEntry, on, type Handle } from 'remix/component'

const HOLD_MS = 1600

export const CopyButton = clientEntry(
  import.meta.url,
  function CopyButton(handle: Handle<{ text: string }>) {
    let state: 'idle' | 'copied' | 'failed' = 'idle'

    return () => {
      let label =
        state === 'copied' ? 'Copied' : state === 'failed' ? 'Copy failed' : 'Copy to clipboard'

      return (
        <button
          type="button"
          class="copy-btn"
          data-state={state}
          aria-label={label}
          title={label}
          aria-live="polite"
          mix={on('click', async (_event, signal) => {
            try {
              await navigator.clipboard.writeText(handle.props.text)
              if (signal.aborted) return
              state = 'copied'
            } catch {
              if (signal.aborted) return
              state = 'failed'
            }
            await handle.update()
            await wait(HOLD_MS)
            if (signal.aborted) return
            state = 'idle'
            await handle.update()
          })}
        >
          <svg class="copy-icon" viewBox="0 0 16 16" aria-hidden="true">
            <g class="copy-icon-idle">
              <rect x="5.5" y="5.5" width="7.5" height="7.5" rx="1.5" />
              <path d="M10.5 5.5V4A1.5 1.5 0 0 0 9 2.5H4A1.5 1.5 0 0 0 2.5 4v5A1.5 1.5 0 0 0 4 10.5h1.5" />
            </g>
            <g class="copy-icon-copied">
              <path d="m3.5 8.5 3 3 6-7" />
            </g>
            <g class="copy-icon-failed">
              <path d="m4.5 4.5 7 7m0-7-7 7" />
            </g>
          </svg>
        </button>
      )
    }
  },
)

function wait(ms: number) {
  return new Promise<void>((resolve) => setTimeout(resolve, ms))
}
