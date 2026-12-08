import type { EngineInterface, PromptOrigin, Register, Timer } from 'claude-code'

// The ScreenVibe app and this mod meet in ~/.screenvibe:
//   sessions/<sessionId>.json   this session, rewritten every few seconds (the app lists live ones)
//   inbox/<sessionId>/<markup>/ the app writes prompt.txt + pictures, then `ready` last
// A markup is submitted once: `taken` is written before the prompt goes out.
// A session that lost its connection keeps its id but its timer can die, so the app stops listing it.
// Each prompt restarts a timer that went quiet, and /screenvibe links the session again by hand.
//
// Once the person stops a turn (Esc), Claude Code refuses an add-on's prompt until the person sends something,
// and the Stop drops one still waiting for the turn to end. So a markup enters the running turn, as typed words
// do, and one the session refuses is marked `held` (the reason inside) and goes with the person's next message;
// `sent` marks it delivered.

const HEARTBEAT_MS = 3000
const POLL_MS = 1000
const QUIET_MS = 10000

let linked = false
let lastBeat = 0
let timer: Timer | undefined
let waiting: string[] = []   // folders of markups the session refused, oldest first

/** Prompts that come from elsewhere: anything else is the person's own message. */
const NOT_THE_PERSON = new Set<PromptOrigin['kind']>([
  'plugin', 'task-notification', 'scheduled-trigger', 'peer', 'peer-send-message', 'projects-relay', 'channel',
  'coordinator', 'observer', 'observer-activity', 'auto-continuation',
])

/** Hands one markup to the session; marks it held when the session refuses it.
 *  `asUser`: the model reads the markup as the person's own words, without Claude Code's
 *  "The screenvibe plugin sent a message:" line (the markup already opens with "ScreenVibe markup"). */
const submit = async ($: EngineInterface, dir: string, text: string) => {
  const intoTurn = { text, asUser: true as const, wait: false }   // Claude Code before 2.1.335 knows no `wait`: then plainer calls
  const result = await $.prompt.submit(intoTurn)
    .catch(() => $.prompt.submit({ text, asUser: true }))
    .catch(() => $.prompt.submit({ text }))
    .catch((err: unknown) => ({ drop: err instanceof Error ? err.message : String(err) }))
  if (result.drop === undefined) {
    await $.fs.write(`${dir}/sent`, '')
    $.ui.toast('ScreenVibe markup received')
    return
  }
  await $.fs.write(`${dir}/held`, result.drop || 'refused')
  waiting = [...waiting, dir]
  $.ui.toast('ScreenVibe markup received while this chat was stopped: it goes in with your next message')
}

/** Markups refused before this copy of the add-on started: read once, when the session links. */
const findWaiting = async ($: EngineInterface, box: string) => {
  const entries = await $.fs.list(box).catch(() => [])
  const found: string[] = []
  for (const entry of entries.filter(x => x.kind === 'dir').sort((a, b) => a.name.localeCompare(b.name))) {
    const dir = `${box}/${entry.name}`
    if ((await $.fs.exists(`${dir}/held`)) && !(await $.fs.exists(`${dir}/sent`))) found.push(dir)
  }
  return found
}

/** Starts (or restarts) the card and the inbox check. False when ~/.screenvibe can't be made. */
const link = async ($: EngineInterface): Promise<boolean> => {
  const home = await $.env.get('HOME')
  if (home === undefined) return false
  const sessionId = await $.session.id()
  const cwd = await $.session.cwd()
  const root = `${home}/.screenvibe`
  const box = `${root}/inbox/${sessionId}`
  const card = `${root}/sessions/${sessionId}.json`
  const made = await $.process.run(['mkdir', '-p', `${root}/sessions`, box]).then(() => true, () => false)
  if (!made) return false

  const repo = await $.session.repo().catch(() => null)
  const label = repo?.name ?? cwd.split('/').filter(Boolean).pop() ?? cwd

  const beat = async (force = false) => {
    const now = await $.clock.now()
    if (!force && now - lastBeat < HEARTBEAT_MS) return
    lastBeat = now
    await $.fs.write(card, JSON.stringify({ sessionId, label, cwd, updatedAt: now }))
  }

  const poll = async () => {
    await beat()
    const entries = await $.fs.list(box).catch(() => [])
    for (const entry of entries.filter(x => x.kind === 'dir').sort((a, b) => a.name.localeCompare(b.name))) {
      const dir = `${box}/${entry.name}`
      if (!(await $.fs.exists(`${dir}/ready`)) || (await $.fs.exists(`${dir}/taken`))) continue
      await $.fs.write(`${dir}/taken`, '')
      const text = await $.fs.read(`${dir}/prompt.txt`)
      if (typeof text === 'string') void submit($, dir, text)
    }
  }

  timer?.cancel()
  waiting = await findWaiting($, box)
  await beat(true)
  timer = $.clock.every(POLL_MS, () => void poll())
  linked = true
  return true
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    const result = await next(e)
    await $.command.register({ name: 'screenvibe', description: 'Link this session to the ScreenVibe app again' })
    // The terminal (JetBrains runs it there too), or the Claude desktop app and the VS Code extension, which run
    // Claude Code as an SDK host. Not one-off `-p` runs.
    const host = await $.env.get('CLAUDE_CODE_ENTRYPOINT')
    if (!e.isInteractive && host !== 'claude-desktop' && host !== 'claude-vscode') return result
    if (!(await link($))) $.ui.toast('ScreenVibe could not create its folder in ~/.screenvibe')
    return result
  })

  on('command.run', { command: 'screenvibe' }, async $ => {
    const ok = await link($)
    if (ok) $.ui.toast('Linked to ScreenVibe')
    return { text: ok
      ? 'Linked to ScreenVibe. This session is in its Send menu now.'
      : 'ScreenVibe could not create its folder in ~/.screenvibe.' }
  })

  on('prompt.submit', async ($, e, next) => {
    if (linked && (await $.clock.now()) - lastBeat > QUIET_MS) await link($)
    if (waiting.length === 0 || (e.origin !== undefined && NOT_THE_PERSON.has(e.origin.kind))) return next(e)
    const held: { dir: string; text: string }[] = []
    for (const dir of waiting) {
      const text = await $.fs.read(`${dir}/prompt.txt`).catch(() => undefined)
      if (typeof text === 'string') held.push({ dir, text })
    }
    if (held.length === 0) return next(e)
    const result = await next({ ...e, context: [...(e.context ?? []), ...held.map(m => m.text)] })
    if (result.drop !== undefined) return result
    waiting = waiting.filter(dir => !held.some(m => m.dir === dir))
    for (const m of held) await $.fs.write(`${m.dir}/sent`, '')
    $.ui.toast(held.length === 1 ? 'ScreenVibe markup went in with your message'
      : `${held.length} ScreenVibe markups went in with your message`)
    return result
  })

  on('session.end', async ($, e, next) => {
    timer?.cancel()
    linked = false
    const home = await $.env.get('HOME')
    const sessionId = await $.session.id()
    if (home !== undefined) await $.process.run(['rm', '-f', `${home}/.screenvibe/sessions/${sessionId}.json`])
    return next(e)
  })
}
