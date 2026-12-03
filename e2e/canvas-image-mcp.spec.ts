// e2e/canvas-image-mcp.spec.ts
// add_canvas_image over the real MCP wire, against the compose stack: MCP
// server -> app POST /api/canvas-assets (Bearer collab JWT, sharp re-encode) ->
// collab socket element:create -> an open browser board.
//
// Also the proof that `sharp` loads and works in the app PRODUCTION image under
// Bun: every upload here goes through it, and a broken install would answer 503.
//
// The url case fetches http://app:3000/logo192.png, a private address on the
// compose network. docker-compose.e2e.yml sets LIZ_IMAGE_FETCH_ALLOW_PRIVATE=1
// on the mcp service for exactly this.
import { deflateSync } from 'node:zlib'
import { expect, request, test } from '@playwright/test'
import type { Browser, Page } from '@playwright/test'
import { IDS, ORIGIN } from './fixtures'
import { EDITOR_STORAGE_STATE, VIEWER_STORAGE_STATE } from './global-setup'
import { McpClient } from './mcp-client'
import { mintAccessToken } from './oauth'
import { resetCanvasBoards } from './stack'

interface ImageElement {
  id: string
  kind: string
  width: number
  height: number
  props: { kind: string; assetId: string; naturalWidth: number; naturalHeight: number }
}

interface EngineScene {
  elements: Array<{ id: string; kind: string }>
}

const ZIP_SIGNATURE = Buffer.from([0x50, 0x4b, 0x03, 0x04])

let editor: McpClient
let viewer: McpClient

test.beforeAll(async () => {
  resetCanvasBoards()
  editor = new McpClient(await mintAccessToken(EDITOR_STORAGE_STATE))
  await editor.connect()
  viewer = new McpClient(await mintAccessToken(VIEWER_STORAGE_STATE))
  await viewer.connect()
})

// ── a tiny PNG, built here so no binary fixture sits in the repo ─────────────
const CRC_TABLE = Array.from({ length: 256 }, (_, n) => {
  let c = n
  for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1
  return c >>> 0
})
function crc32(buf: Buffer): number {
  let c = 0xffffffff
  for (const b of buf) c = CRC_TABLE[(c ^ b) & 0xff] ^ (c >>> 8)
  return (c ^ 0xffffffff) >>> 0
}
function chunk(type: string, data: Buffer): Buffer {
  const head = Buffer.alloc(4)
  head.writeUInt32BE(data.length)
  const body = Buffer.concat([Buffer.from(type, 'ascii'), data])
  const tail = Buffer.alloc(4)
  tail.writeUInt32BE(crc32(body))
  return Buffer.concat([head, body, tail])
}
/** A solid-colour RGB PNG of the given size. */
function makePng(width: number, height: number): Buffer {
  const ihdr = Buffer.alloc(13)
  ihdr.writeUInt32BE(width, 0)
  ihdr.writeUInt32BE(height, 4)
  ihdr[8] = 8 // bit depth
  ihdr[9] = 2 // RGB
  const row = Buffer.concat([Buffer.from([0]), Buffer.alloc(width * 3, 0xc8)])
  const raw = Buffer.concat(Array.from({ length: height }, () => row))
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk('IHDR', ihdr),
    chunk('IDAT', deflateSync(raw)),
    chunk('IEND', Buffer.alloc(0)),
  ])
}

async function openBoard(
  browser: Browser,
  boardId: string,
): Promise<{ page: Page; close: () => Promise<void> }> {
  const context = await browser.newContext({
    storageState: EDITOR_STORAGE_STATE,
    baseURL: ORIGIN,
    viewport: { width: 1600, height: 1000 },
  })
  const page = await context.newPage()
  await page.goto(`/canvas/${boardId}`)
  await page.waitForSelector('canvas')
  await page.waitForFunction(() => (window as any).__canvasEngine !== undefined, null, {
    timeout: 20_000,
  })
  return { page, close: () => context.close() }
}

/** The bytes the app serves for an asset, read with the editor's session. */
async function assetBytes(assetId: string): Promise<Buffer> {
  const api = await request.newContext({ storageState: EDITOR_STORAGE_STATE, baseURL: ORIGIN })
  try {
    const res = await api.get(`/api/canvas-assets/${assetId}`)
    expect(res.status()).toBe(200)
    return Buffer.from(await res.body())
  } finally {
    await api.dispose()
  }
}

async function elementCount(): Promise<number> {
  const board = await editor.expectOk<{ elements: Array<unknown> }>('get_canvas_board', {
    canvasBoardId: IDS.canvasBoard,
  })
  return board.elements.length
}

test.describe('add_canvas_image', () => {
  test('is advertised', async () => {
    expect(await editor.listToolNames()).toContain('add_canvas_image')
  })

  test('base64 adds an image element that an open browser shows live and the renderer draws', async ({
    browser,
  }) => {
    const { page, close } = await openBoard(browser, IDS.canvasBoard)
    try {
      const png = makePng(64, 32)
      const el = await editor.expectOk<ImageElement>('add_canvas_image', {
        canvasBoardId: IDS.canvasBoard,
        base64: png.toString('base64'),
        positionX: 40,
        positionY: 60,
        width: 200,
      })
      expect(el.kind).toBe('image')
      expect(el.width).toBe(200)
      expect(el.height).toBe(100) // 64x32 aspect
      expect(el.props.naturalWidth).toBe(64)
      expect(el.props.naturalHeight).toBe(32)

      await expect
        .poll(async () =>
          page.evaluate(
            (id) =>
              ((window as any).__canvasEngine as EngineScene).elements.some(
                (e) => e.id === id && e.kind === 'image',
              ),
            el.id,
          ),
        )
        .toBe(true)

      const stored = await assetBytes(el.props.assetId)
      expect(stored.subarray(0, 8).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]))).toBe(true)

      const shot = await editor.callToolRaw('get_canvas_board_image', {
        canvasBoardId: IDS.canvasBoard,
      })
      expect(shot.isError).toBe(false)
      expect(shot.content.some((c) => c.type === 'image')).toBe(true)

      const summary = await editor.expectOk<string>('get_canvas_summary', {
        canvasBoardId: IDS.canvasBoard,
      })
      expect(summary).toMatch(/image @\(40,60\) 200x100/)
    } finally {
      await close()
    }
  })

  test('a data: URL works too', async () => {
    const el = await editor.expectOk<ImageElement>('add_canvas_image', {
      canvasBoardId: IDS.canvasBoard,
      base64: `data:image/png;base64,${makePng(10, 10).toString('base64')}`,
    })
    expect(el.width).toBe(10)
    expect(el.height).toBe(10)
  })

  test('url fetches the image and adds an element', async () => {
    const el = await editor.expectOk<ImageElement>('add_canvas_image', {
      canvasBoardId: IDS.canvasBoard,
      url: 'http://app:3000/logo192.png',
    })
    expect(el.kind).toBe('image')
    expect(el.props.naturalWidth).toBe(192)
    expect(el.props.naturalHeight).toBe(192)
    const stored = await assetBytes(el.props.assetId)
    expect(stored.length).toBeGreaterThan(100)
  })

  test('a PNG with a ZIP appended is stored without the ZIP', async () => {
    const zip = Buffer.concat([ZIP_SIGNATURE, Buffer.from('payload that must not survive')])
    const polyglot = Buffer.concat([makePng(24, 24), zip])
    expect(polyglot.includes(ZIP_SIGNATURE)).toBe(true)

    const el = await editor.expectOk<ImageElement>('add_canvas_image', {
      canvasBoardId: IDS.canvasBoard,
      base64: polyglot.toString('base64'),
    })
    const stored = await assetBytes(el.props.assetId)
    expect(stored.includes(ZIP_SIGNATURE)).toBe(false)
    expect(stored.includes(Buffer.from('payload that must not survive'))).toBe(false)
  })

  test('a non-image is refused and no element is created', async () => {
    const before = await elementCount()
    const r = await editor.callTool('add_canvas_image', {
      canvasBoardId: IDS.canvasBoard,
      base64: Buffer.from('this is plain text, not a picture').toString('base64'),
    })
    expect(r.isError).toBe(true)
    expect(JSON.stringify(r.data)).toMatch(/PNG, JPEG, WebP and GIF|not a valid image/)
    expect(await elementCount()).toBe(before)
  })

  test('an SVG is refused', async () => {
    const before = await elementCount()
    const r = await editor.callTool('add_canvas_image', {
      canvasBoardId: IDS.canvasBoard,
      base64: Buffer.from('<svg xmlns="http://www.w3.org/2000/svg"><script>1</script></svg>').toString('base64'),
    })
    expect(r.isError).toBe(true)
    expect(await elementCount()).toBe(before)
  })

  test('both url and base64, or neither, is refused', async () => {
    const both = await editor.callTool('add_canvas_image', {
      canvasBoardId: IDS.canvasBoard,
      url: 'http://app:3000/logo192.png',
      base64: makePng(4, 4).toString('base64'),
    })
    expect(both.isError).toBe(true)
    const neither = await editor.callTool('add_canvas_image', { canvasBoardId: IDS.canvasBoard })
    expect(neither.isError).toBe(true)
  })

  test('a viewer cannot add an image', async () => {
    const before = await elementCount()
    const r = await viewer.callTool('add_canvas_image', {
      canvasBoardId: IDS.canvasBoard,
      base64: makePng(4, 4).toString('base64'),
    })
    expect(r.isError).toBe(true)
    expect(await elementCount()).toBe(before)
  })

  test('create_canvas_element still refuses kind image and names the new tool', async () => {
    const r = await editor.callTool('create_canvas_element', {
      canvasBoardId: IDS.canvasBoard,
      kind: 'image',
      positionX: 0,
      positionY: 0,
      width: 10,
      height: 10,
    })
    expect(r.isError).toBe(true)
    expect(JSON.stringify(r.data)).toContain('add_canvas_image')
  })
})
