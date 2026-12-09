/**
 * dsh-screen-control — let any DSH conversation see the screen and drive the
 * real mouse and keyboard on Windows.
 *
 * No native modules, no downloaded engines: every action is executed by
 * Windows itself (user32 / GDI) through a small PowerShell helper that is kept
 * alive between calls.
 */
import { spawn } from 'node:child_process'
import { mkdtemp, readFile, rm, stat, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

export const name = 'screen-control'
export const inject = ['tools', 'attachments']

/**
 * Local equivalent of `@deepseek-ai/dsh-tools`' `defineTool`: that package only
 * resolves for plugins installed inside the profile, so a linked checkout must
 * perform the same compaction itself.
 *
 * Authored form (same one the bundled plugins use):
 *   parameters: { x: { type: 'integer', required: true, description: '...' } }
 * Registered form:
 *   { type: 'object', properties: { x: { type: 'integer', ... } }, required: ['x'] }
 */
function compactSchema(spec) {
  if (!spec || typeof spec !== 'object' || Array.isArray(spec)) {
    return { type: 'object', properties: {}, additionalProperties: false }
  }
  if (spec.type === 'object' || Array.isArray(spec.oneOf)) return normalizeNode(spec)
  const properties = {}
  const required = []
  for (const [key, value] of Object.entries(spec)) {
    const node = normalizeNode(value)
    if (node.__required === true) {
      delete node.__required
      required.push(key)
    }
    properties[key] = node
  }
  return {
    type: 'object',
    properties,
    ...(required.length > 0 ? { required } : {}),
    additionalProperties: false,
  }
}

function normalizeNode(node) {
  if (!node || typeof node !== 'object' || Array.isArray(node)) return node
  const { required, properties, items, ...rest } = node
  const result = { ...rest }
  const requiredNames = []
  if (properties && typeof properties === 'object') {
    result.properties = {}
    for (const [key, child] of Object.entries(properties)) {
      const normalized = normalizeNode(child)
      if (normalized && normalized.__required === true) {
        delete normalized.__required
        requiredNames.push(key)
      }
      result.properties[key] = normalized
    }
  }
  if (items) result.items = normalizeNode(items)
  if (Array.isArray(required)) result.required = required
  else if (required === true) result.__required = true
  else if (requiredNames.length > 0) result.required = requiredNames
  return result
}

function defineTool(spec) {
  return {
    ...spec,
    parameters: compactSchema(spec.parameters),
    output: { ...spec.output, schema: compactSchema(spec.output.schema) },
  }
}

const HERE = path.dirname(fileURLToPath(import.meta.url))
const SCRIPT_PATH = path.join(HERE, 'scripts', 'desktop.ps1')
const BUILD_SCRIPT = path.join(HERE, 'scripts', 'build.ps1')
const HOST_SOURCE = path.join(HERE, 'scripts', 'desktop.cs')
const HOST_EXE = process.env.LOCALAPPDATA
  ? path.join(process.env.LOCALAPPDATA, 'dsh-screen-control', 'bin', 'dsh-screen-control.exe')
  : null
const POWERSHELL = process.env.SystemRoot
  ? path.join(process.env.SystemRoot, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe')
  : 'powershell.exe'
const PS_ARGS = ['-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', SCRIPT_PATH]
const CALL_TIMEOUT_MS = 90_000
const START_TIMEOUT_MS = 60_000

/**
 * Build the compiled host once per source revision, then reuse it. Returns the
 * executable path, or null when it cannot be built and the PowerShell helper
 * must be used instead.
 */
async function ensureHost(logger) {
  if (!HOST_EXE) return null
  try {
    const [exe, source] = await Promise.all([
      stat(HOST_EXE).catch(() => null),
      stat(HOST_SOURCE).catch(() => null),
    ])
    if (exe && source && exe.mtimeMs >= source.mtimeMs) return HOST_EXE
    if (!source) return null
    await new Promise((resolve, reject) => {
      const child = spawn(
        POWERSHELL,
        ['-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', BUILD_SCRIPT],
        { windowsHide: true, stdio: 'ignore' },
      )
      child.on('error', reject)
      child.on('close', (code) => (code === 0 ? resolve() : reject(new Error(`host build exited with code ${code}`))))
    })
    return HOST_EXE
  } catch (error) {
    logger?.warn?.(`screen-control: native host unavailable (${error?.message ?? error}); using the PowerShell helper`)
    return null
  }
}

const IS_WINDOWS = process.platform === 'win32'

function assertWindows() {
  if (!IS_WINDOWS) throw new Error('screen-control only supports Windows desktops')
}

/** One long-lived helper process; every call is a base64 JSON line round trip. */
class DesktopBridge {
  constructor(logger) {
    this.logger = logger
    this.child = null
    this.queue = Promise.resolve()
    this.pending = null
    this.buffer = ''
    this.ready = null
    this.stderrTail = ''
    this.disposed = false
    this.hostPath = null
    this.hostResolved = false
    this.hostProbe = null
  }

  run(action, args, signal) {
    const start = () => this.#dispatch(action, args, signal)
    const next = this.queue.then(start, start)
    this.queue = next.then(
      () => undefined,
      () => undefined,
    )
    return next
  }

  async #dispatch(action, args, signal) {
    if (this.disposed) throw new Error('screen-control bridge is disposed')
    let result
    try {
      result = await this.#callWorker(action, args, signal)
    } catch (error) {
      await this.#reset()
      this.logger?.warn?.(`screen-control: worker unavailable (${error?.message ?? error}); falling back to a one-shot call`)
      result = await this.#callOnce(action, args, signal)
    }
    if (result && result.ok === false) throw new Error(result.error ?? `${action} failed`)
    return result
  }

  #callWorker(action, args, signal) {
    return this.#resolveHost()
      .then(() => this.#ensureReady())
      .then(() => this.#request(action, args, signal))
  }

  /** Prefer the compiled host; fall back to the PowerShell helper once. */
  #resolveHost() {
    if (this.hostResolved) return Promise.resolve()
    if (!this.hostProbe) {
      this.hostProbe = ensureHost(this.logger).then((exe) => {
        this.hostPath = exe
        this.hostResolved = true
      })
    }
    return this.hostProbe
  }

  #ensureReady() {
    if (this.child) return this.ready
    const file = this.hostPath ?? POWERSHELL
    const launchArgs = this.hostPath ? [] : [...PS_ARGS, '-Action', 'serve']
    const child = spawn(file, launchArgs, {
      windowsHide: true,
      stdio: ['pipe', 'pipe', 'pipe'],
    })
    this.child = child
    this.buffer = ''
    this.stderrTail = ''
    child.stdout.setEncoding('utf8')
    child.stdout.on('data', (chunk) => this.#onData(chunk))
    child.stderr.setEncoding('utf8')
    child.stderr.on('data', (chunk) => {
      this.stderrTail = `${this.stderrTail}${chunk}`.slice(-1200)
    })
    child.on('error', (error) => {
      this.#failPending(new Error(`failed to start the screen helper: ${error.message}`))
      this.#forget()
    })
    child.on('exit', (code) => {
      this.#failPending(new Error(`screen helper exited with code ${code}${this.stderrTail ? `: ${this.stderrTail.slice(-400).trim()}` : ''}`))
      this.#forget()
    })
    this.ready = new Promise((resolve, reject) => {
      const entry = { resolve, reject }
      entry.timer = setTimeout(() => reject(new Error('screen helper did not become ready in time')), START_TIMEOUT_MS)
      entry.timer.unref?.()
      this.readyEntry = entry
    })
    return this.ready
  }

  #onData(chunk) {
    this.buffer += chunk
    let index = this.buffer.indexOf('\n')
    while (index >= 0) {
      const line = this.buffer.slice(0, index).trim()
      this.buffer = this.buffer.slice(index + 1)
      index = this.buffer.indexOf('\n')
      if (!line) continue
      if (line === 'READY') {
        const entry = this.readyEntry
        this.readyEntry = null
        if (entry) {
          clearTimeout(entry.timer)
          entry.resolve()
        }
        continue
      }
      let parsed
      try {
        parsed = JSON.parse(Buffer.from(line, 'base64').toString('utf8'))
      } catch {
        continue
      }
      const pending = this.pending
      this.pending = null
      pending?.settle(parsed)
    }
  }

  #request(action, args, signal) {
    if (!this.child) return Promise.reject(new Error('screen helper is not running'))
    if (this.pending) return Promise.reject(new Error('screen helper is busy'))
    return new Promise((resolve, reject) => {
      const finish = (value, error) => {
        clearTimeout(timer)
        signal?.removeEventListener?.('abort', onAbort)
        if (error) reject(error)
        else resolve(value)
      }
      const timer = setTimeout(() => {
        this.pending = null
        finish(undefined, new Error(`screen helper did not answer ${action} within ${CALL_TIMEOUT_MS}ms`))
        void this.#reset()
      }, CALL_TIMEOUT_MS)
      timer.unref?.()
      const onAbort = () => {
        this.pending = null
        finish(undefined, new Error('screen action aborted'))
      }
      if (signal) {
        if (signal.aborted) {
          this.pending = null
          finish(undefined, new Error('screen action aborted'))
          return
        }
        signal.addEventListener?.('abort', onAbort, { once: true })
      }
      this.pending = { settle: (value, error) => finish(value, error) }
      const payload = Buffer.from(JSON.stringify({ action, args: args ?? {} }), 'utf8').toString('base64')
      try {
        this.child.stdin.write(`${payload}\n`)
      } catch (error) {
        this.pending = null
        finish(undefined, new Error(`failed to send ${action} to the screen helper: ${error.message}`))
      }
    })
  }

  #failPending(error) {
    const pending = this.pending
    this.pending = null
    pending?.settle(undefined, error)
    const entry = this.readyEntry
    if (entry) {
      this.readyEntry = null
      clearTimeout(entry.timer)
      entry.reject(error)
    }
  }

  #forget() {
    this.child = null
    this.ready = null
    this.readyEntry = null
    this.buffer = ''
  }

  async #reset() {
    const child = this.child
    this.#forget()
    if (!child) return
    try {
      child.stdin.end()
      child.kill()
    } catch {
      /* the helper is already gone */
    }
  }

  /** One-shot fallback for machines where the persistent helper cannot start. */
  async #callOnce(action, args, signal) {
    const dir = await mkdtemp(path.join(tmpdir(), 'dsh-screen-'))
    const argsFile = path.join(dir, 'args.json')
    const outFile = path.join(dir, 'out.json')
    try {
      await writeFile(argsFile, JSON.stringify(args ?? {}), 'utf8')
      await new Promise((resolve, reject) => {
        const child = spawn(
          POWERSHELL,
          [...PS_ARGS, '-Action', action, '-ArgsFile', argsFile, '-OutFile', outFile],
          { windowsHide: true, signal },
        )
        let stderr = ''
        child.stderr?.setEncoding('utf8')
        child.stderr?.on('data', (chunk) => {
          stderr = `${stderr}${chunk}`.slice(-800)
        })
        child.on('error', reject)
        child.on('close', (code) => {
          if (code === 0) resolve()
          else reject(new Error(`screen helper exited with code ${code}${stderr ? `: ${stderr.trim()}` : ''}`))
        })
      })
      return JSON.parse(await readFile(outFile, 'utf8'))
    } finally {
      await rm(dir, { recursive: true, force: true }).catch(() => {})
    }
  }

  dispose() {
    this.disposed = true
    void this.#reset()
  }
}

function renderText(value) {
  const { summary, ...rest } = value ?? {}
  const details = Object.keys(rest).length > 0 ? JSON.stringify(rest, null, 2) : ''
  const text = [summary, details].filter(Boolean).join('\n\n')
  return [{ type: 'text', text: text || 'done' }]
}

function describeWindow(window) {
  if (!window) return 'unknown'
  const title = window.title ? `"${window.title}"` : '(untitled)'
  return `${title} [${window.process || '?'} pid=${window.pid} hwnd=${window.hwnd} at ${window.x},${window.y} ${window.width}x${window.height}${window.minimized ? ' minimized' : ''}]`
}

const LOOSE_OUTPUT = { type: 'object', additionalProperties: true }

export function apply(ctx, config = {}) {
  const logger = ctx.logger
  const bridge = new DesktopBridge(logger)
  ctx.effect(() => () => bridge.dispose())

  const defaultMaxWidth = Number.isInteger(config.maxWidth) && config.maxWidth > 0 ? config.maxWidth : 1600
  const limits = () => {
    const source = ctx.attachments?.imageLimits ?? {}
    return {
      maxWidth: Math.min(source.maxImageDimension ?? defaultMaxWidth, defaultMaxWidth),
      maxPixels: source.maxImagePixels ?? 20_000_000,
      maxBytes: Math.floor((source.maxImageBytes ?? 5_000_000) * 0.9),
    }
  }

  const tools = []

  tools.push(
    defineTool({
      name: 'screen_capture',
      description:
        'Look at the screen: capture the desktop (or a rectangular region) and return it as an image you can actually see. ' +
        'Call this before acting on anything visual, and again after every action to verify the result. ' +
        'The reply also carries the exact screen geometry and the image-to-screen coordinate mapping, plus the cursor position and the foreground window.',
      parameters: {
        x: { type: 'integer', description: 'Left edge of the region in screen pixels. Omit for the whole desktop.' },
        y: { type: 'integer', description: 'Top edge of the region in screen pixels. Omit for the whole desktop.' },
        width: { type: 'integer', description: 'Region width in screen pixels. Omit for the whole desktop.' },
        height: { type: 'integer', description: 'Region height in screen pixels. Omit for the whole desktop.' },
        grid: {
          type: 'boolean',
          description: 'Draw a labelled 200px coordinate grid over the image. Use it when you must hit exact coordinates or the image is scaled down.',
        },
        max_width: { type: 'integer', description: 'Longest width of the returned image; defaults to 1600.' },
      },
      output: { schema: LOOSE_OUTPUT, render: (_args, value) => [{ type: 'text', text: value.summary }, { type: 'image', attachment: value.attachment }] },
      isConcurrencySafe: () => false,
      async execute(args, exec) {
        assertWindows()
        const geometry = limits()
        const maxWidth = Number.isInteger(args.max_width) && args.max_width > 0 ? Math.min(args.max_width, geometry.maxWidth) : geometry.maxWidth
        const region = [args.x, args.y, args.width, args.height].some((value) => value !== undefined)
          ? {
              x: Number.isInteger(args.x) ? args.x : undefined,
              y: Number.isInteger(args.y) ? args.y : undefined,
              width: Number.isInteger(args.width) && args.width > 0 ? args.width : undefined,
              height: Number.isInteger(args.height) && args.height > 0 ? args.height : undefined,
            }
          : undefined
        const dir = await mkdtemp(path.join(tmpdir(), 'dsh-screen-capture-'))
        const target = path.join(dir, 'screen.png')
        try {
          const result = await bridge.run(
            'capture',
            {
              path: target,
              region,
              grid: args.grid === true ? 200 : 0,
              max_width: maxWidth,
              max_bytes: geometry.maxBytes,
              max_pixels: geometry.maxPixels,
            },
            exec.signal,
          )
          const bytes = await readFile(result.path)
          const attachment = await ctx.attachments.saveImage({ data: bytes, mediaType: result.mediaType, name: 'screen-capture' })
          const scale = result.scale > 0 ? result.scale : 1
          const lines = [
            `Captured screen region x=${result.region.x} y=${result.region.y} ${result.region.width}x${result.region.height} as a ${result.width}x${result.height} image (scale ${scale}).`,
          ]
          if (scale === 1) {
            lines.push(`Image pixel (u,v) equals screen point (${result.region.x} + u, ${result.region.y} + v).`)
          } else {
            lines.push(
              `The image is scaled by ${scale}: image pixel (u,v) maps to screen point (${result.region.x} + round(u/${scale}), ${result.region.y} + round(v/${scale})).`,
            )
          }
          if (result.grid > 0) {
            lines.push(`A ${result.grid}px grid is drawn with absolute screen coordinates as labels; read clicks straight off the labels.`)
          }
          lines.push(`Cursor is at (${result.cursor.x}, ${result.cursor.y}). Foreground window: ${describeWindow(result.foreground)}.`)
          return {
            summary: lines.join(' '),
            attachment,
            screen: result.region,
            image: { width: result.width, height: result.height },
            scale,
            cursor: result.cursor,
            foreground: result.foreground,
          }
        } finally {
          await rm(dir, { recursive: true, force: true }).catch(() => {})
        }
      },
    }),
  )

  tools.push(
    defineTool({
      name: 'screen_info',
      description:
        'Report the desktop layout without taking a picture: virtual screen bounds, every monitor, current cursor position, and the foreground window. Cheap first step when you only need coordinates or window titles.',
      parameters: {},
      output: { schema: LOOSE_OUTPUT, render: (_args, value) => renderText(value) },
      isConcurrencySafe: () => true,
      async execute(_args, exec) {
        assertWindows()
        const result = await bridge.run('probe', {}, exec.signal)
        const monitors = (result.monitors ?? [])
          .map((monitor) => `${monitor.width}x${monitor.height} at ${monitor.x},${monitor.y}${monitor.primary ? ' (primary)' : ''}`)
          .join('; ')
        return {
          summary:
            `Virtual screen ${result.virtualScreen.width}x${result.virtualScreen.height} at ${result.virtualScreen.x},${result.virtualScreen.y}. ` +
            `Monitors (DPI awareness ${result.dpi}): ${monitors || 'unknown'}. ` +
            `Cursor at (${result.cursor.x}, ${result.cursor.y}). Foreground: ${describeWindow(result.foreground)}. ` +
            `${result.windowCount} visible top-level windows.`,
          virtualScreen: result.virtualScreen,
          monitors: result.monitors,
          cursor: result.cursor,
          foreground: result.foreground,
          dpi: result.dpi,
          host: result.host ?? 'powershell',
        }
      },
    }),
  )

  tools.push(
    defineTool({
      name: 'mouse_move',
      description: 'Move the real mouse cursor to a screen coordinate. Pass duration_ms for a visible glide instead of a jump.',
      parameters: {
        x: { type: 'integer', required: true, description: 'Target screen x in pixels.' },
        y: { type: 'integer', required: true, description: 'Target screen y in pixels.' },
        duration_ms: { type: 'integer', description: 'Glide time in milliseconds; 0 jumps instantly.' },
      },
      output: { schema: LOOSE_OUTPUT, render: (_args, value) => renderText(value) },
      isConcurrencySafe: () => false,
      async execute(args, exec) {
        assertWindows()
        const result = await bridge.run('move', { x: args.x, y: args.y, duration_ms: args.duration_ms ?? 0 }, exec.signal)
        return { summary: `Moved the cursor to (${result.cursor.x}, ${result.cursor.y}).`, cursor: result.cursor }
      },
    }),
  )

  tools.push(
    defineTool({
      name: 'mouse_click',
      description:
        'Press a real mouse button at the current cursor position, or move to x/y first. Supports left, right and middle buttons and multi-click counts.',
      parameters: {
        x: { type: 'integer', description: 'Screen x to click; omit to click wherever the cursor is.' },
        y: { type: 'integer', description: 'Screen y to click; omit to click wherever the cursor is.' },
        button: { type: 'string', enum: ['left', 'right', 'middle'], description: 'Mouse button; defaults to left.' },
        clicks: { type: 'integer', description: 'Click count, e.g. 2 for a double click; defaults to 1.' },
        interval_ms: { type: 'integer', description: 'Gap between multiple clicks in milliseconds; defaults to 120.' },
        duration_ms: { type: 'integer', description: 'Glide time when moving to x/y before the click.' },
      },
      output: { schema: LOOSE_OUTPUT, render: (_args, value) => renderText(value) },
      isConcurrencySafe: () => false,
      async execute(args, exec) {
        assertWindows()
        const payload = {
          button: args.button ?? 'left',
          clicks: args.clicks ?? 1,
          interval_ms: args.interval_ms ?? 120,
          duration_ms: args.duration_ms ?? 0,
        }
        if (Number.isInteger(args.x) && Number.isInteger(args.y)) {
          payload.x = args.x
          payload.y = args.y
        }
        const result = await bridge.run('click', payload, exec.signal)
        return {
          summary: `${result.clicks}x ${result.button} click at (${result.cursor.x}, ${result.cursor.y}). Foreground: ${describeWindow(result.foreground)}.`,
          cursor: result.cursor,
          foreground: result.foreground,
        }
      },
    }),
  )

  tools.push(
    defineTool({
      name: 'mouse_drag',
      description: 'Drag with a real mouse button from one screen point to another. Use it for sliders, selections, drag-and-drop and window moving.',
      parameters: {
        from_x: { type: 'integer', required: true, description: 'Start screen x.' },
        from_y: { type: 'integer', required: true, description: 'Start screen y.' },
        to_x: { type: 'integer', required: true, description: 'End screen x.' },
        to_y: { type: 'integer', required: true, description: 'End screen y.' },
        button: { type: 'string', enum: ['left', 'right', 'middle'], description: 'Mouse button; defaults to left.' },
        duration_ms: { type: 'integer', description: 'Drag time in milliseconds; defaults to 400.' },
      },
      output: { schema: LOOSE_OUTPUT, render: (_args, value) => renderText(value) },
      isConcurrencySafe: () => false,
      async execute(args, exec) {
        assertWindows()
        const result = await bridge.run(
          'drag',
          {
            from: { x: args.from_x, y: args.from_y },
            to: { x: args.to_x, y: args.to_y },
            button: args.button ?? 'left',
            duration_ms: args.duration_ms ?? 400,
          },
          exec.signal,
        )
        return {
          summary: `Dragged from (${args.from_x}, ${args.from_y}) to (${args.to_x}, ${args.to_y}); cursor now at (${result.cursor.x}, ${result.cursor.y}).`,
          cursor: result.cursor,
        }
      },
    }),
  )

  tools.push(
    defineTool({
      name: 'mouse_scroll',
      description: 'Scroll the wheel over a screen point. Positive delta scrolls up/left, negative scrolls down/right; one notch is one delta step.',
      parameters: {
        delta: { type: 'integer', required: true, description: 'Number of wheel notches; negative scrolls down.' },
        horizontal: { type: 'boolean', description: 'Scroll horizontally instead of vertically.' },
        x: { type: 'integer', description: 'Screen x to place the cursor before scrolling.' },
        y: { type: 'integer', description: 'Screen y to place the cursor before scrolling.' },
      },
      output: { schema: LOOSE_OUTPUT, render: (_args, value) => renderText(value) },
      isConcurrencySafe: () => false,
      async execute(args, exec) {
        assertWindows()
        const payload = { delta: args.delta, horizontal: args.horizontal === true }
        if (Number.isInteger(args.x) && Number.isInteger(args.y)) {
          payload.x = args.x
          payload.y = args.y
        }
        const result = await bridge.run('scroll', payload, exec.signal)
        return { summary: `Scrolled ${result.delta} notches (${result.horizontal ? 'horizontal' : 'vertical'}).`, delta: result.delta }
      },
    }),
  )

  tools.push(
    defineTool({
      name: 'keyboard_type',
      description:
        'Type text into the focused control using real keystrokes. Handles any Unicode character, including Chinese. Use method "paste" for long text (it puts the text on the clipboard and sends Ctrl+V).',
      parameters: {
        text: { type: 'string', required: true, description: 'Exact text to type. Newlines become Enter presses.' },
        method: { type: 'string', enum: ['type', 'paste'], description: '"type" sends per-character key events (default); "paste" uses the clipboard and is faster for long text.' },
        interval_ms: { type: 'integer', description: 'Delay between characters in milliseconds; 0 is fastest.' },
      },
      output: { schema: LOOSE_OUTPUT, render: (_args, value) => renderText(value) },
      isConcurrencySafe: () => false,
      async execute(args, exec) {
        assertWindows()
        if (typeof args.text !== 'string' || args.text.length === 0) throw new Error('text must be a non-empty string')
        const result = await bridge.run(
          'type',
          { text: args.text, method: args.method === 'paste' ? 'paste' : 'type', interval_ms: args.interval_ms ?? 0 },
          exec.signal,
        )
        return { summary: `Typed ${result.length} characters with method "${result.method}".`, method: result.method, length: result.length }
      },
    }),
  )

  tools.push(
    defineTool({
      name: 'keyboard_keys',
      description:
        'Press one key or a chord such as "ctrl+c", "alt+tab", "win+r", "enter", "tab", "escape", "f5", "ctrl+shift+escape". Modifiers: ctrl, shift, alt, win.',
      parameters: {
        keys: { type: 'string', required: true, description: 'Chord in "+" notation, e.g. "ctrl+s" or a single key name like "enter".' },
        repeat: { type: 'integer', description: 'How many times to press the chord; defaults to 1.' },
      },
      output: { schema: LOOSE_OUTPUT, render: (_args, value) => renderText(value) },
      isConcurrencySafe: () => false,
      async execute(args, exec) {
        assertWindows()
        if (typeof args.keys !== 'string' || args.keys.trim() === '') throw new Error('keys must be a non-empty string')
        const result = await bridge.run('keys', { keys: args.keys, repeat: args.repeat ?? 1 }, exec.signal)
        return { summary: `Pressed "${result.keys}" ${result.repeat} time(s).`, keys: result.keys }
      },
    }),
  )

  tools.push(
    defineTool({
      name: 'window_list',
      description: 'List the visible top-level windows with their titles, processes, handles and screen rectangles, foreground window first. Use it to find a target before activating it.',
      parameters: {
        filter: { type: 'string', description: 'Only return windows whose title or process name contains this text (case-insensitive).' },
      },
      output: { schema: LOOSE_OUTPUT, render: (_args, value) => renderText(value) },
      isConcurrencySafe: () => true,
      async execute(args, exec) {
        assertWindows()
        const result = await bridge.run('windows', { filter: args.filter ?? '' }, exec.signal)
        const rows = (result.windows ?? []).map(
          (window) =>
            `- ${describeWindow(window)}${window.foreground ? ' [FOREGROUND]' : ''}`,
        )
        return {
          summary: rows.length > 0 ? `${rows.length} matching window(s):\n${rows.join('\n')}` : 'No matching windows.',
          windows: result.windows,
        }
      },
    }),
  )

  tools.push(
    defineTool({
      name: 'window_activate',
      description: 'Bring a window to the foreground so it receives clicks and keystrokes. Pass either hwnd (exact) or title (case-insensitive substring, first match wins).',
      parameters: {
        hwnd: { type: 'integer', description: 'Window handle from window_list.' },
        title: { type: 'string', description: 'Substring of the window title.' },
      },
      output: { schema: LOOSE_OUTPUT, render: (_args, value) => renderText(value) },
      isConcurrencySafe: () => false,
      async execute(args, exec) {
        assertWindows()
        const payload = {}
        if (Number.isInteger(args.hwnd)) payload.hwnd = args.hwnd
        else if (typeof args.title === 'string' && args.title.trim() !== '') payload.title = args.title
        else throw new Error('pass either hwnd or title')
        const result = await bridge.run('activate', payload, exec.signal)
        return {
          summary: `${result.ok ? 'Activated' : 'Could not activate'} window. Foreground is now ${describeWindow(result.foreground)}.`,
          foreground: result.foreground,
          ok: result.ok,
        }
      },
    }),
  )

  tools.push(
    defineTool({
      name: 'clipboard_read',
      description: 'Read the current clipboard text. Handy to verify what was copied, or to capture a value you can act on.',
      parameters: {},
      output: { schema: LOOSE_OUTPUT, render: (_args, value) => renderText(value) },
      isConcurrencySafe: () => true,
      async execute(_args, exec) {
        assertWindows()
        const result = await bridge.run('clipboard', { mode: 'read' }, exec.signal)
        const text = typeof result.text === 'string' ? result.text : ''
        return { summary: text ? `Clipboard (${text.length} chars):\n${text}` : 'Clipboard is empty or holds no text.', text }
      },
    }),
  )

  tools.push(
    defineTool({
      name: 'clipboard_write',
      description: 'Replace the clipboard text. Pair it with keyboard_keys "ctrl+v" to paste somewhere, or with keyboard_type method "paste".',
      parameters: {
        text: { type: 'string', required: true, description: 'Text to place on the clipboard.' },
      },
      output: { schema: LOOSE_OUTPUT, render: (_args, value) => renderText(value) },
      isConcurrencySafe: () => false,
      async execute(args, exec) {
        assertWindows()
        if (typeof args.text !== 'string') throw new Error('text must be a string')
        const result = await bridge.run('clipboard', { mode: 'write', text: args.text }, exec.signal)
        return { summary: `Put ${result.length} characters on the clipboard.`, length: result.length }
      },
    }),
  )

  for (const tool of tools) {
    ctx.effect(() => ctx.tools.register(tool))
  }
}
