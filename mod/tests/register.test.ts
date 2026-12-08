import type { On } from 'claude-code'
import { expect, mock, test } from 'claude-code/testing'

// A session in memory: its files, the toasts it showed, and the prompts that reached the engine.
// `stopped` stands for a Stop the person made with Esc: the engine then refuses the add-on's prompts.
const HOME = '/home/t'
const INBOX = `${HOME}/.screenvibe/inbox/S1`

/** The world beneath the add-on, in memory. */
const world = (on: On) => {
  const files = new Map<string, string>()
  const toasts: string[] = []
  const reached: { text: string; kind?: string; asUser?: boolean; context?: readonly string[] }[] = []
  const state = { stopped: true }

  mock.env(on, { HOME, CLAUDE_CODE_ENTRYPOINT: 'claude-desktop' })
  const clock = mock.clock(on)
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('session.id', () => ({ value: 'S1' }))
  on('session.cwd', () => ({ value: '/w/Project' }))
  on('session.repo', () => ({ value: null }))
  on('command.register', (_, e) => ({ value: { command: e.name } }))
  on('process.run', () => ({ value: { exitCode: 0, stdout: '', stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }))
  on('ui.toast', (_, e) => { toasts.push(e.text); return { value: undefined } })
  on('fs.write', (_, e) => { files.set(e.path, e.text); return { value: undefined } })
  on('fs.read', (_, e) => {
    const text = files.get(e.path)
    if (text === undefined) throw new Error(`no file ${e.path}`)
    return { value: text }
  })
  on('fs.exists', (_, e) => ({ value: files.has(e.path) || [...files.keys()].some(p => p.startsWith(`${e.path}/`)) }))
  on('fs.list', (_, e) => {
    const names = new Map<string, 'file' | 'dir'>()
    for (const p of files.keys()) {
      if (!p.startsWith(`${e.path}/`)) continue
      const rest = p.slice(e.path.length + 1).split('/')
      names.set(rest[0] ?? '', rest.length > 1 ? 'dir' : 'file')
    }
    return { value: [...names].map(([name, kind]) => ({ name, kind, size: 0, mtimeMs: 0, isLink: false })) }
  })
  on('prompt.submit', (_, e) => {
    reached.push({ text: e.text, kind: e.origin?.kind, asUser: e.origin?.kind === 'plugin' ? e.origin.asUser === true : undefined, context: e.context })
    if (state.stopped && e.origin?.kind === 'plugin') return { drop: 'a Stop stands' }
    return { text: e.text, context: e.context, origin: e.origin }
  })

  return { files, toasts, reached, state, clock }
}

test('a markup refused after Esc goes in with the next message', async ($, on) => {
  const { files, toasts, reached, state, clock } = world(on)

  await $.session.start({ cwd: '/w/Project', surface: 'desktop', isInteractive: true })
  const markup = (name: string, text: string) => {
    files.set(`${INBOX}/${name}/prompt.txt`, text)
    files.set(`${INBOX}/${name}/ready`, '')
  }

  // Sent while the chat stands stopped: refused, so held.
  markup('A', 'ScreenVibe markup A')
  await clock.advance(1000)
  await clock.settle()
  expect(files.has(`${INBOX}/A/taken`)).toBe(true)
  expect(files.get(`${INBOX}/A/held`)).toBe('a Stop stands')
  expect(files.has(`${INBOX}/A/sent`)).toBe(false)
  expect(toasts.at(-1)).toContain('next message')

  // The person's next message clears the Stop and carries the held markup.
  state.stopped = false
  await $.prompt.submit({ text: 'Did you get it?', origin: { kind: 'composer' }, wait: true })
  const typed = reached.at(-1)
  expect(typed?.text).toBe('Did you get it?')
  expect(typed?.context).toEqual(['ScreenVibe markup A'])
  expect(files.has(`${INBOX}/A/sent`)).toBe(true)

  // A later markup goes straight in, and the message after it carries nothing more.
  markup('B', 'ScreenVibe markup B')
  await clock.advance(1000)
  await clock.settle()
  expect(reached.at(-1)).toEqual(expect.objectContaining({ text: 'ScreenVibe markup B', kind: 'plugin', asUser: true }))
  expect(files.has(`${INBOX}/B/sent`)).toBe(true)
  expect(files.has(`${INBOX}/B/held`)).toBe(false)
  await $.prompt.submit({ text: 'Thanks', origin: { kind: 'composer' }, wait: true })
  expect(reached.at(-1)?.context ?? []).toEqual([])

  // Each markup reached the engine once: A refused, then with the message; B once.
  expect(reached.filter(r => r.text === 'ScreenVibe markup A').length).toBe(1)
  expect(reached.filter(r => r.text === 'ScreenVibe markup B').length).toBe(1)
})

test('a markup refused before the add-on reloaded still goes in with the next message', async ($, on) => {
  const { files, reached, state } = world(on)
  files.set(`${INBOX}/A/prompt.txt`, 'ScreenVibe markup A')
  files.set(`${INBOX}/A/ready`, '')
  files.set(`${INBOX}/A/taken`, '')
  files.set(`${INBOX}/A/held`, 'a Stop stands')
  files.set(`${INBOX}/B/prompt.txt`, 'ScreenVibe markup B')
  for (const f of ['ready', 'taken', 'held', 'sent']) files.set(`${INBOX}/B/${f}`, '')
  state.stopped = false
  await $.session.start({ cwd: '/w/Project', surface: 'desktop', isInteractive: true })
  await $.prompt.submit({ text: 'Hello', origin: { kind: 'composer' }, wait: true })
  expect(reached.at(-1)?.context).toEqual(['ScreenVibe markup A'])
  expect(files.has(`${INBOX}/A/sent`)).toBe(true)
})
