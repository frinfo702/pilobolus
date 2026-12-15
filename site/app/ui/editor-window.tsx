import { unsafeHTML, type Handle } from 'remix/component'

const EDITOR_LINES = [
  { n: 1, code: 'const std = @import("std");' },
  { n: 2, code: '' },
  { n: 3, code: 'pub fn twoSum(nums: []const i32, target: i32) ?[2]usize {' },
  { n: 4, code: '    for (nums, 0..) |a, i| {' },
  { n: 5, code: '        for (nums[i + 1 ..], i + 1..) |b, j| {' },
  { n: 6, code: '            if (a + b == target) return .{ i, j };' },
  { n: 7, code: '        }' },
  { n: 8, code: '    }' },
  { n: 9, code: '    return null;' },
  { n: 10, code: '}' },
  { n: 11, code: '' },
  { n: 12, code: 'test "twoSum finds the pair" {' },
  { n: 13, code: '    const nums = [_]i32{ 2, 7, 11, 15 };' },
  { n: 14, code: '    const pair = twoSum(&nums, 9).?;' },
  { n: 15, code: '    try std.testing.expectEqual([2]usize{ 0, 1 }, pair);' },
  { n: 16, code: '}' },
]

const PICKER_ITEMS = [
  { dir: 'src/', name: 'two_sum.zig' },
  { dir: 'src/', name: 'three_sum.zig' },
  { dir: 'src/', name: 'valid_palindrome.zig' },
  { dir: 'src/', name: 'max_profit.zig' },
  { dir: 'src/', name: 'merge_intervals.zig' },
  { dir: 'src/', name: 'word_ladder.zig' },
]

const PICKER_QUERY = 'zig'

export function EditorWindow() {
  return () => (
    <figure
      class="editor-figure"
      role="img"
      aria-label="The Pilobolus terminal editor with its file picker open over two_sum.zig."
    >
      <div class="terminal-window" aria-hidden="true">
        <div class="terminal-bar">
          <span class="terminal-lights">
            <i />
            <i />
            <i />
          </span>
          <span class="terminal-title">pb — pilobolus</span>
        </div>
        <div class="terminal-body">
          <div class="editor-pane">
            {EDITOR_LINES.map((line) => (
              <div class="editor-line" key={line.n}>
                <span class="line-number">{line.n}</span>
                <span class="line-code" innerHTML={unsafeHTML(highlightZig(line.code))} />
              </div>
            ))}
          </div>
          <aside class="files-pane">
            <div class="files-header">
              <b>files</b>
              <span>
                {PICKER_ITEMS.length} / {PICKER_ITEMS.length}
              </span>
            </div>
            <div class="files-query">
              <span class="query-mark">›</span>
              <span class="query-text">{PICKER_QUERY}</span>
              <span class="files-caret" />
            </div>
            {PICKER_ITEMS.map((item, index) => (
              <div class="file-row" data-selected={index === 0 ? '' : undefined} key={item.name}>
                <span class="file-dir">
                  <PathWithMatch text={item.dir} />
                </span>
                <PathWithMatch text={item.name} strong />
              </div>
            ))}
          </aside>
        </div>
        <div class="terminal-status">
          <span class="status-mode">NOR</span>
          <span class="status-path">src/</span>
          <span class="status-file">two_sum.zig</span>
          <span class="status-pos">6:47</span>
        </div>
      </div>
    </figure>
  )
}

function PathWithMatch(handle: Handle<{ text: string; strong?: boolean }>) {
  return () => {
    let { text, strong } = handle.props
    let index = text.indexOf(PICKER_QUERY)
    if (index < 0) return <>{text}</>
    return (
      <>
        {text.slice(0, index)}
        <span class={strong ? 'file-match file-match--strong' : 'file-match'}>
          {text.slice(index, index + PICKER_QUERY.length)}
        </span>
        {text.slice(index + PICKER_QUERY.length)}
      </>
    )
  }
}

function escapeHtml(value: string): string {
  return value
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
}

function highlightZig(line: string): string {
  let pattern =
    /(\/\/.*$)|("(?:[^"\\]|\\.)*")|(@[A-Za-z_]\w*)|(\b(?:pub|fn|return|const|var|if|else|catch|switch|for|while|defer|try|test|extern|unreachable|null|true|false)\b)|(\b(?:u8|u16|u32|u64|u128|usize|i8|i16|i32|i64|i128|isize|f32|f64|void|undefined|bool)\b)|(\b\d+\b)|(\b[A-Za-z_]\w*(?=\())/g
  let html = ''
  let last = 0
  for (let match of line.matchAll(pattern)) {
    let index = match.index ?? 0
    html += escapeHtml(line.slice(last, index))
    let token = match[0]
    let cls = ''
    if (match[1]) cls = 'z-cmt'
    else if (match[2]) cls = 'z-str'
    else if (match[3]) cls = 'z-const'
    else if (match[4]) cls = 'z-kw'
    else if (match[5]) cls = 'z-type'
    else if (match[6]) cls = 'z-num'
    else if (match[7]) cls = 'z-fn'
    html += `<span class="${cls}">${escapeHtml(token)}</span>`
    last = index + token.length
  }
  html += escapeHtml(line.slice(last))
  return html || ' '
}
