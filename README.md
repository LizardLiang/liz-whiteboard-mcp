# liz-whiteboard-mcp — MCP Server for ER Diagrams & Database Schema Editing (Go, OAuth 2.1)

> **A Model Context Protocol (MCP) server that lets AI agents — Claude, Cursor, VS Code, Claude Code — read and edit entity-relationship (ER) diagrams and SQL database schemas** in [liz-whiteboard](https://github.com/LizardLiang/liz-whiteboard). Written in Go, it serves the **Streamable HTTP** transport and authenticates clients with **OAuth 2.1** (PKCE + JWKS).

![Go](https://img.shields.io/badge/Go-1.25-00ADD8?logo=go&logoColor=white)
![MCP](https://img.shields.io/badge/Model_Context_Protocol-server-6E56CF)
![OAuth 2.1](https://img.shields.io/badge/OAuth-2.1-EB5424)
![SQLite](https://img.shields.io/badge/SQLite-modernc%20(no%20cgo)-003B57?logo=sqlite&logoColor=white)
![Docker](https://img.shields.io/badge/Docker-distroless-2496ED?logo=docker&logoColor=white)
![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)

This is the **AI integration layer** for [liz-whiteboard](https://github.com/LizardLiang/liz-whiteboard), the open-source collaborative ER diagram and database schema designer. Connect any MCP-compatible AI client and design databases conversationally — "add a `users` table with a one-to-many relationship to `orders`" — and watch the changes appear live on the whiteboard. Compiles to a single self-contained binary (pure Go, no cgo, no Node/Bun runtime).

---

## Table of contents

- [What it does](#what-it-does)
- [The 65 MCP tools](#the-65-mcp-tools)
- [Toolsets and token cost](#toolsets-and-token-cost)
- [How it works](#how-it-works)
- [How to install & run](#how-to-install--run)
- [Quick start (local, dev token)](#quick-start-local-dev-token)
- [Deploy with Docker (single domain)](#deploy-with-docker-single-domain)
- [Connect an MCP client (OAuth)](#connect-an-mcp-client-oauth)
- [Configuration](#configuration)
- [Project layout](#project-layout)
- [Testing](#testing)
- [License](#license)

---

## What it does

Exposes the liz-whiteboard ER diagram as **MCP tools** so an LLM agent can:

- **Discover** — list the user's projects and whiteboards.
- **Read** — load a whiteboard's full diagram (tables, columns, relationships, positions, subject areas) or a compact text schema summary.
- **Write** — create / update / delete tables, columns, and relationships; reorder columns; bulk-move tables; create subject areas and manage their membership/position.
- **Draw on canvas boards** — create canvas boards, and read, create, update, and delete the shapes, text, and connectors on them (see [Canvas boards vs ER whiteboards](#canvas-boards-vs-er-whiteboards)).

Reads go straight to the app's SQLite database; writes are sent to the live collaboration server over Socket.IO and broadcast to every connected user in real time. Every request is scoped to the authenticated user (project-membership checks).

## The 65 MCP tools

| Group | Tools |
|---|---|
| Discovery | `list_projects`, `list_whiteboards`, `list_folders`, `get_project_tree` |
| Help | `get_tool_guide` |
| Read | `get_board`, `get_schema_summary`, `get_table_ddl` |
| Tables | `create_table`, `update_table`, `delete_table` |
| Columns | `create_column`, `update_column`, `delete_column`, `reorder_columns` |
| Relationships | `create_relationship`, `update_relationship`, `delete_relationship` |
| Positions | `bulk_update_positions` |
| Areas | `create_area`, `add_table_to_area`, `remove_table_from_area`, `move_area` |
| Batch | `batch_schema_update` |
| Static | `list_data_types` (25), `list_cardinalities` (17) |
| Canvas read | `list_canvas_boards`, `get_canvas_board`, `get_canvas_summary` |
| Canvas elements | `create_canvas_element`, `update_canvas_element`, `delete_canvas_element` |
| Canvas connectors | `create_canvas_connector`, `update_canvas_connector` |
| Canvas tables | `create_canvas_table`, `edit_canvas_table` |
| Canvas images | `create_canvas_image_upload`, `add_canvas_image` |
| Canvas boards | `create_canvas_board`, `update_canvas_board`, `delete_canvas_board` |
| Projects | `create_project`, `update_project`, `delete_project` |
| Folders | `create_folder`, `update_folder`, `delete_folder` |
| Whiteboards | `create_whiteboard`, `update_whiteboard`, `delete_whiteboard` |
| Table references | `create_table_reference`, `update_table_reference`, `delete_table_reference`, `list_table_references` |
| Board images | `get_board_image`, `get_canvas_board_image` |
| Issue boards | `list_issue_boards`, `create_issue_board`, `issue_add`, `issue_list`, `issue_update`, `issue_complete`, `issue_delete`, `issue_states`, `issue_labels` |

### Board images

`get_board_image` (ER whiteboards) and `get_canvas_board_image` (canvas boards) let an agent see a board. The server opens the app's own render page in a headless Chromium sidecar and returns PNG screenshots as MCP image content. Each image is followed by a text block with the board-coordinate rectangle it shows.

| Argument | Meaning |
|---|---|
| `mode` | `fit` (default) shows the whole board in one image. `tiles` returns one image per occupied tile at readable zoom. |
| `focusIds` | Up to 50 table, area, or shape ids (canvas: element ids). Frames only those items. Only with `mode: "fit"`. |
| `theme` | `light` (default) or `dark`. |

Image size is 1568 x 1568 CSS pixels at device pixel ratio 1, the longest edge Claude accepts without downscaling. Tiles are cut at zoom 1.0, empty tiles are skipped, and one call returns at most 12; a board that needs more fails with a validation error that suggests `focusIds`. An empty board returns the text `board is empty` and no image. An unknown id in `focusIds` fails with a validation error naming it. A board the caller cannot read returns the same not-found error as `get_board`.

Access needs the VIEWER role. The server asks the app for a render token (`POST /api/render-token`, authenticated with the collaboration JWT). The token lives 60 seconds and opens one board's render page. The server only ever navigates to `LIZ_RENDER_APP_URL`; a caller cannot choose the URL. The renderer is the `renderer` service in `docker-compose.yml` (`deploy/renderer/Dockerfile`, Chromium plus Noto CJK fonts). It exposes port 9222 to the compose network only. If the renderer is down or a page does not finish drawing in 15 seconds, the tool fails with an error that names the renderer.

| Variable | Meaning |
|---|---|
| `LIZ_RENDER_CDP_URL` | DevTools address of the renderer (default `http://localhost:9222`; compose: `http://renderer:9222`). The server resolves the host to an IP, because headless Chromium rejects non-IP, non-localhost `Host` headers. |
| `LIZ_RENDER_APP_URL` | Origin the **renderer** uses to reach the app (default `http://localhost:3000`; compose: `http://liz-app:3000`; avoid the bare name `app`, which Chromium upgrades to HTTPS because `.app` is an HSTS-preloaded TLD). |
| `LIZ_RENDER_TOKEN_URL` | App route that mints render tokens (default `http://localhost:3000/api/render-token`; compose: `http://app:3000/api/render-token`). |

### Toolsets and token cost

Every session receives the tool list before it does any work, so the list is the fixed cost of a connection. Two measures keep it small.

**Pick toolsets with a header.** Send `X-Liz-Toolsets` on the MCP requests. The value is a comma list of `er`, `canvas`, `manage`, `issues`, or `all`. No header, an empty value, or `all` gives every tool, so existing client configs keep working. The choice is fixed when the session starts. An unknown name returns HTTP 400 and lists the valid names. The URL does not change, so the OAuth audience is the same.

| Toolset | Tools |
|---|---|
| `core` (always on) | `list_projects`, `get_project_tree`, `list_folders`, `list_whiteboards`, `list_canvas_boards`, `get_tool_guide` |
| `er` | ER whiteboard reads and writes: tables, columns, relationships, positions, areas, references, DDL, `batch_schema_update`, `get_board_image` |
| `canvas` | `get_canvas_board`, `get_canvas_summary`, elements, connectors, canvas tables, `create_canvas_image_upload`, `add_canvas_image`, `get_canvas_board_image` |
| `manage` | create, update and delete for projects, folders, whiteboards and canvas boards |
| `issues` | issue boards, issues, states and labels (see [Issue boards](#issue-boards)) |

Claude Desktop custom connectors cannot send this header (custom header names need Anthropic approval), so Desktop always gets all tools. A proxy that strips the header also gives all tools.

**Short descriptions, long guides on demand.** Tool descriptions state what the tool does. The long rules live in `get_tool_guide {tool}`. The server `instructions` tell the agent to read `get_schema_summary` or `get_canvas_summary` before the full board reads.

Size of `tools/list` (JSON characters; `TestToolsListBudgets` pins the limits):

| Header | Tools | Before | After |
|---|---|---|---|
| none or `all` | 65 | 45,023 (56 tools) | 37,990 |
| `core` | 6 | 1,867 | 1,668 |
| `er` | 32 | 20,436 | 14,156 |
| `canvas` | 18 | 18,065 | 12,938 |
| `manage` | 18 | 10,256 | 6,614 |
| `issues` | 15 | n/a (new) | 9,286 |

"Before" is the same tools at commit `bcf4e70`, before slimming. Before the header existed, every client received 45,023 characters whatever it needed. A new tool must be tagged in `internal/tools/toolsets.go`; `TestEveryToolHasOneToolset` fails otherwise.

### Issue boards

The `issues` toolset manages issue boards (a third board kind beside ER whiteboards and canvas boards): `list_issue_boards`, `create_issue_board`, `issue_add`, `issue_list`, `issue_update`, `issue_complete`, `issue_delete`, `issue_states`, `issue_labels`. Every call goes to the app's `POST /api/issue-boards` route (set `LIZ_ISSUE_BOARD_API_URL`) with the collaboration JWT, and the route checks the caller's project role (VIEWER reads, EDITOR writes). The MCP side keeps no copy of the issue tables, so these tools need the app running.

A person says `SIP-01`; the app keys the issue by uuid. Every issue in a result has `ref` `"SIP-01 (uuid)"`. Tools that target one issue take `issueId` (the uuid) or `code`; a code also needs `boardId` or `projectId`. `create_issue_board` takes an optional `key` (2-5 letters or digits, unique in the project) and prefills it from the name when absent. Issues made through these tools are marked as AI. `get_tool_guide {tool: "issue_add"}` has the full rules.

### Cross-file table references

A reference node stands in for a table that lives on **another ER whiteboard of the same project**, so one board can show a relationship to a table it does not own. It is stored as a table row carrying the source ids plus stub columns for the columns you expose, which means an ordinary `create_relationship` connects a local table to it — the reference tools only manage the reference itself.

`list_table_references` resolves each one against its source and reports `missing: true` when that table or file has been deleted. A missing reference keeps its relationships rather than taking them down with it, so you can re-target it with `update_table_reference` or remove it deliberately.

### Canvas boards vs ER whiteboards

A project holds two independent board types, and the tools do not cross between them. An **ER whiteboard** holds tables, columns, and relationships; every tool above the Canvas rows works on it. A **canvas board** is a freeform FigJam-style surface of shapes, text, and connectors; only the Canvas tools work on it. `list_whiteboards` never returns canvas boards, and `list_canvas_boards` never returns ER whiteboards.

Canvas writes take the same path as ER writes: the tool emits over Socket.IO to the collaboration server, so every open browser client re-renders without a reload. Reads come straight from SQLite.

Six behaviours are non-obvious and an agent calling these tools must know them.

1. **`style` is written whole, not merged.** The app's style schema is a `z.strictObject` with a default for every key, so a `style` argument that names only `fill` resets `stroke`, `strokeWidth`, `fontSize`, `color`, `cornerRadius`, `textAlign`, and `verticalAlign` to the engine defaults. To change one key and keep the rest, read the element first with `get_canvas_board` and resend the full style.
2. **`maxElements` is rejected above 500, never clamped.** `get_canvas_board` and `get_canvas_summary` default to 500 elements; a value below 1 or above 500 fails with a validation error naming `maxElements`. A truncated read reports `truncated: true` and `totalElements`, and returns the first `maxElements` in paint order (`zIndex` ascending, then `createdAt`).
3. **`text` takes no null; an empty string clears the label.** Omit `text` to leave the current label untouched. Pass `""` to remove it. The maximum length is 10,000 characters.
4. **`update_canvas_connector` preserves the endpoint keys it does not manage.** It reads the stored element, merges your fields into a full replacement `props` object, and carries `sourceAttach`, `targetAttach`, the legacy `sourceAnchor` / `targetAnchor`, and `curvature` across unchanged. A connector the user attached to a specific side in the UI keeps that attachment after an MCP re-route.
5. **`delete_canvas_board` requires `confirmName`, and it must match exactly.** Pass the board's current name; read it first with `get_canvas_board`. A mismatch deletes nothing and returns a validation error naming `confirmName`, and the error does not disclose the stored name — the guard exists to catch a wrong `canvasBoardId`, so a blind retry must not be able to defeat it. The delete is permanent and cascades to every element and every share link on the board.
6. **`connector` and `group` are not valid kinds for `create_canvas_element`.** It accepts `rectangle`, `ellipse`, `diamond`, `triangle`, and `text` only. Connectors have their own pair of tools, because their `props` carry cross-field invariants a single generic union would make unreliable to fill. Groups are unsupported by design: their cascade and cycle integrity is a scene-level invariant the browser client repairs on load, and this server has no scene to check against.

Connectors carry two further rules, both checked before anything is written. Each end takes exactly one form: either an element id (`sourceElementId` / `targetElementId`) or a free point (`sourcePoint` / `targetPoint`). Giving both forms for one end, or neither, is a validation error. A connector also cannot join an element to itself, so `sourceElementId` and `targetElementId` must differ. `create_canvas_connector` takes no `style`; set a connector's colour or stroke afterwards with `update_canvas_element`.

Canvas tables have two tools. `create_canvas_table` takes `rows`, `columns` (at most 500 cells), and optional starting `cells` (row-major), `headerRow` (default true), and `columnWidths`. `edit_canvas_table` takes an ordered list of `changes` (1 to 200): `setText`, `insertRow`, `removeRow`, `insertColumn`, `removeColumn`, `resizeRow`, `resizeColumn`, `setHeaderRow`, `setFill`, and `setAlign`. Rows, columns, and cells are named by 0-based number, and the numbers are resolved against the stored table before each change. Only the browser can measure text, so the server estimates the row height a cell needs (CJK counted as wide), rounds up, and grows the row; it never shrinks one, and `resizeRow` fixes an estimate that is a line short. The list stops at the first refused change and returns `applied`, `failed`, and `skipped`; earlier changes stay applied. `get_canvas_summary` prints a table's header and the first 10 rows of cell text.

Board lifecycle takes a different transport from element writes. `create_canvas_board`, `update_canvas_board`, and `delete_canvas_board` call the app's `POST /api/canvas-boards` route over HTTP (set `LIZ_CANVAS_BOARD_API_URL`), authenticated with the same collaboration JWT the socket path uses. Element writes stay on Socket.IO because open clients must re-render live; board creation has no co-viewing client to broadcast to. One consequence: `update_canvas_board` can move a board into a folder but cannot move it back to the project root, because an omitted `folderId` means "leave it where it is".

`add_canvas_image` adds a PNG, JPEG, WebP or GIF from a `url`, from `base64` (raw, or a `data:image/...;base64,` URL), or from a local file through an `uploadId`, at most 10 MB. The `uploadId` path keeps the file bytes out of the model: (1) `create_canvas_image_upload {canvasBoardId}` checks the EDITOR role and returns `uploadId`, `uploadUrl` (`<scheme>://<host of MCP_RESOURCE_URI>/mcp/uploads/<token>`) and `expiresAt`; (2) the client runs `curl -T image.webp <uploadUrl>` (a `PUT`, no OAuth, the token in the URL is the credential); (3) `add_canvas_image` with the `uploadId` takes the file. A token is 32 random bytes, bound to the user and board, accepts one `PUT` and is used once. An upload with no file expires after 2 minutes; once the `PUT` starts, the file stays for 10 minutes from the start of that `PUT`. The server keeps files in memory under a 120 MiB byte budget: a `PUT` in progress counts 10 MiB and a stored file counts its size, and a `PUT` that would pass the budget gets `503`. One user's part of the budget is 40 MiB, counted the same way, so one or two users cannot take it all. Entries with no file hold no bytes, so they count only against 8 per user and 256 overall. Reading a body of unknown length can briefly use about twice its size, so peak memory is up to about 240 MiB. A restart drops pending uploads. Never log or share the `uploadUrl`. The server fetches a `url` itself, behind an SSRF guard: only `http` and `https`, at most 3 redirects, 20 seconds, and a refusal at dial time of loopback, private, link-local, CGNAT and other internal addresses (so DNS rebinding cannot get past it). The bytes then go to the app's `POST /api/canvas-assets` route with the collaboration JWT, and the app re-draws the image so only pixels are stored. `width` sets the element width and the height follows the image aspect; without it the element has the natural size, scaled down so the longest side is at most 800. `update_canvas_element` can move or resize an image but does not keep its aspect.

Server-owned fields are never accepted from a caller. The collaboration server assigns each element's `id`, computes `zIndex` as `MAX(zIndex) + 1` on create, and forces `rotation` to 0. Use `update_canvas_element`'s `zIndex` argument (range -1,000,000 to 1,000,000) to restack an element; there is no separate bring-to-front tool. Every canvas write requires the EDITOR role or higher, checked here and again by the collaboration server.

## How it works

```
AI client (Claude / Cursor)
   │  OAuth 2.1 (PKCE) → access token (RS256 JWT)
   ▼
liz-whiteboard-mcp  ── OAuth 2.0 Resource Server (RFC 9728 + RFC 8707) ──
   │  • validates the JWT via the AS's JWKS (iss / aud / exp / signature)
   │  • resolves identity per request (sub = User.id), checks project access
   ├── reads  → SQLite (data/app.db)
   └── writes → Socket.IO collaboration server
                (authenticated with a separate collab-audience JWT —
                 the client's token is never passed through)
```

- **Transport:** MCP Streamable HTTP (`POST /mcp`).
- **AuthN/Z:** OAuth 2.1 Resource Server. Serves Protected Resource Metadata at `/.well-known/oauth-protected-resource`, returns `401` + `WWW-Authenticate` for unauthenticated requests, and validates audience-bound RS256 tokens issued by the liz-whiteboard Authorization Server.
- **No token passthrough:** writes use a distinct collaboration token (avoids the OAuth "confused deputy" problem).

## How to install & run

Pick one of three ways to get the binary, then point an MCP client at it.

### 1. Install the binary

**Option A — `go install`** (needs Go `1.25+`; produces a binary named `mcp`):

```bash
go install github.com/LizardLiang/liz-whiteboard-mcp/cmd/mcp@latest
# → $(go env GOPATH)/bin/mcp   (add that dir to your PATH)
```

**Option B — build from source:**

```bash
git clone https://github.com/LizardLiang/liz-whiteboard-mcp
cd liz-whiteboard-mcp
make build        # → ./liz-whiteboard-mcp
```

**Option C — Docker** (runs the whole stack; skip to [Deploy with Docker](#deploy-with-docker-single-domain)).

### 2. Run it

Set the environment (see [Configuration](#configuration)) and start the server. It listens on `127.0.0.1:3011` by default and serves the MCP endpoint at `/mcp`:

`MCP_CLIENT_SECRET` must be at least 32 characters and the same on the app and here; make one with `openssl rand -hex 32`. A shorter one stops both servers at start.

```bash
DATABASE_URL="file:/absolute/path/to/liz-whiteboard/data/app.db" \
OAUTH_ISSUER="https://your-domain" \
MCP_RESOURCE_URI="https://your-domain/mcp" \
LIZ_SOCKET_URL="ws://localhost:3010" \
MCP_CLIENT_SECRET="<shared-with-the-app>" \
COLLAB_TOKEN_URL="https://your-domain/api/collab-token" \
LIZ_CANVAS_BOARD_API_URL="https://your-domain/api/canvas-boards" \
./liz-whiteboard-mcp
```

> For local testing without a full OAuth setup, use the dev-token path in [Quick start](#quick-start-local-dev-token) instead.

### 3. Connect your AI client

Register the running server with any MCP client. For Claude Code:

```bash
claude mcp add --transport http liz-whiteboard https://your-domain/mcp
```

On first use the client runs the browser OAuth flow automatically (see [Connect an MCP client](#connect-an-mcp-client-oauth)) — no API keys to copy. For Claude Desktop / Cursor / VS Code, add the same URL in the client's MCP server settings.

## Quick start (local, dev token)

Requirements: Go `1.25+`.

```bash
make build        # → ./liz-whiteboard-mcp   (or: go build ./cmd/mcp/)

# Run with the DEV-ONLY stub verifier (skips the full OAuth flow for local testing).
# NEVER set MCP_DEV_AUTH in production.
DATABASE_URL="file:/absolute/path/to/liz-whiteboard/data/app.db" \
MCP_DEV_AUTH=stub \
MCP_DEV_STUB_TOKEN="dev-token" \
MCP_DEV_USER_ID="<a-real-user-uuid>" \
LIZ_SOCKET_URL="ws://localhost:3010" \
./liz-whiteboard-mcp
# → serves http://127.0.0.1:3011/mcp
```

Then call it with `Authorization: Bearer dev-token`. Without `MCP_DEV_AUTH=stub`, the server runs in production mode and requires real OAuth (see below).

## Deploy with Docker (single domain)

The repo ships a Docker Compose stack that runs the **app + Authorization Server + this MCP server behind one reverse proxy (Caddy)** — so clients use a single origin, no separate ports:

```
http://localhost:8080/        → liz-whiteboard app + OAuth (/authorize, /token, JWKS)
http://localhost:8080/mcp     → this MCP server
```

```bash
bash deploy/run.sh            # provisions the keys + secret below, then docker compose up (log: deploy/.run/supervisor.log)
bash deploy/run.sh --stop     # stops the site, whatever started it (see The supervisor, below)
```

`deploy/run.sh` creates each of these once, when it is missing, and never changes one that exists:

| File or variable | What it is |
|---|---|
| `deploy/oauth-private.pem`, mounted as `OAUTH_SIGNING_KEY_FILE` | The RS256 key the app signs access tokens with (`OAUTH_SIGNING_KEY_KID` names it, default `as-key`). |
| `deploy/oauth-refresh.key`, mounted as `OAUTH_REFRESH_KEY_FILE` (the app also takes the key itself as `OAUTH_REFRESH_KEY`) | The key that signs refresh tokens: at least 32 characters (`run.sh` writes 32 random bytes as 64 hex digits, `openssl rand -hex 32`, mode `0600`). **Keep it apart from the database backup** (back it up with the signing key): with both, anyone can mint refresh tokens. Losing or rotating it signs every MCP client out; they authorize again. `run.sh` refuses to start when the path is a directory (Docker makes one when the stack is started without the file, for example by a plain `docker compose up`) or holds fewer than 32 characters. |
| `MCP_CLIENT_SECRET` in `.env` | The secret the MCP server and the app share for collaboration tokens. |

Both key files stay private (no group or other permission bit; `run.sh` makes a new one mode `0600`) and keep the owner they have on the host: `run.sh` changes no owner, except that a root run takes over a file owned by a user who is neither root nor the owner of the file's directory (it hands the file to root, never to a fixed uid). The app image starts as root, copies each key file (`OAUTH_SIGNING_KEY_FILE`, `OAUTH_REFRESH_KEY_FILE`) into a root-owned directory (`/run/liz-keys`, mode `0755`, a tmpfs in this compose file, so the copies never reach the container's disk or an image made from it) that holds `bun`-owned copies of mode `0400`, and drops to `bun` using the copies, so it works whoever owns the host files, with rootless Docker and Podman too, and no other host user can read a key. The app image must be rebuilt (`docker compose up --build`, which `run.sh` does) before this works: an older image reads the host file directly and needs it readable by uid 1000. A file that is not a regular file, or a key that is set but cannot be loaded (unreadable, shorter than 32 characters, not a PEM), stops the app at start with the reason. `run.sh` refuses a key file that is a directory (Docker makes one at the bind source when the stack is started without the file, for example by a plain `docker compose up`; `rmdir` it) and a key whose mode `chmod 600` cannot set, which is every file on a Windows drive mounted in WSL (drvfs): keep the repository on the Linux file system there. Every file that holds a secret (the two key files, `.env`, and the run's `config.yml`) goes through one helper in `deploy/run-state.sh`: before it generates anything it checks that the file system keeps both the mode (no group or other bit) and the owner (you) of a new file, and refuses, leaving no file behind, when it does not (on drvfs a new file shows mode 0777, or belongs to the mount's user, and a root run's `chown` changes nothing, unless the mount is made with `metadata`, or with a `uid=` that is yours and a `umask=` that hides group and other bits; an existing file there is judged by its owner and mode only, like anywhere else), it writes the secret whole to a private temporary file and puts that in place (a new file is linked in, or, on a file system with no hard links, renamed in with `mv -T -n` after the same look; neither goes through an existing entry such as a link, a FIFO or a directory; an `.env` that is added to is replaced by the complete new file, with its owner), so a full disk or a cut-short write leaves no partial file, and on every run it judges an existing file: owned by you, root or the owner of its directory, with no group or other permission bit, readable by you. A temporary file a killed run left behind (`.secret-new.<pid>.<start>.*`, which holds the whole secret, made under umask 077) is removed when the next run exits (never by `--stop`), in the repository root, `deploy/` and the state directory, and only when the run that made it (the pid and start time in its name) is gone: another run with another `RUN_STATE_DIR` may be writing one. After every `chown` or `chmod` it reads the owner and mode again and refuses a file that is still not private, so it never reports a repair that did not happen. A file owned by anyone else is handed to root when `run.sh` runs as root and refused otherwise, with the `chown` to run; a mode looser than 600 is set to 600 with a notice when you can (an old `.env` with mode 644 is tightened the first run). A link in place of one of these files, and an empty key file, are refused. `run.sh` also refuses to start when the sibling `liz-whiteboard` checkout it builds the app from is older than the key staging (update that checkout first).

**Who may write what a run reads.** `deploy/run.sh` runs as you or as root and acts on files that other users might be able to change: it sources the scripts in `deploy/`, reads the keys and `.env`, asks compose to resolve its input files, builds the images from their build folders and mounts files from the host. Another account that can write any of them (through the other-write bit, a shared group, an ACL, or because it owns the file) could plant a key, an `.env`, a `docker-compose.override.yml` or code that runs with your rights, and a privileged container is host root. So `run.sh` judges paths in two passes under the same ownership and write-permission rule, before sourcing scripts or making keys and `.env`, then before starting the stack. It also gates the resolved config before starting the stack. Both checks apply to `--stop` too. When a `--stop` cannot read the compose config, it judges only the checkout and the compose file names (and says so); that is the only case where the second pass is smaller:

1. **Before the first `source`**, inside `run.sh` itself: the repository root, `deploy/` (which must not be a link) and every script in it, `run.sh` too, `deploy/trust-config.py`, `.env`, the two key files and the eight compose file names (`compose` and `docker-compose` with `.yaml` or `.yml`, with and without `.override`), so no compose command runs, and no key or `.env` is taken over by a root run, before they are judged.
2. **Once the compose config is resolved and saved.** `run.sh` first makes the keys and the `.env` secret (into directories pass 1 judged), then judges and mounts the attachments directory before it resolves `docker compose --profile '*' config --no-env-resolution` once, with the real `MCP_CLIENT_SECRET`, and saves that text as `config.yml` in the state directory (mode 600, directory mode 700). That saved text is the one the port, network and key checks read, the one the gate and the walk judge, and the only compose input `up` reads: the supervisor runs `BUILDX_GIT_INFO=0 docker compose -f <state>/config.yml --project-directory <checkout> -p <project> up --build ...`, and the live exposure check's `stop` uses the same file. Recovery also uses it when trusted; if it is gone, recovery reads the checkout's compose files under the pinned project name (read and stop only), and if it exists but is untrusted, recovery ends the old `up` and exits without asking compose again (see the supervisor below). For `up`, no compose file, `include:`, `extends:`, `COMPOSE_FILE` entry or env default is read again after the check. `run.sh` has no parser of its own for those inputs; compose resolves them and what they produced is judged. The supervisor checks that the saved config is a regular file owned by you or root with mode exactly 600 when it reads it and again just before `up`. For `--stop` on a checkout whose `.env` has no `MCP_CLIENT_SECRET` yet (it makes nothing), both the config read and the shipped source probe get the same stand-in value.

   **The content gate (an allow-list).** `deploy/trust-config.py` reads the resolved config as JSON (`docker compose -f - --project-directory <checkout> --profile '*' config --format json --no-env-resolution`, with the saved `config.yml` on standard input). That config may hold text another account can write (an `include:`, `extends:` or `COMPOSE_FILE` target in a place it controls). A list of dangerous settings is never complete (seven review rounds each found one more), so the allow-list names what the shipped stack is and refuses everything else, including any non-null setting a future compose release adds. A compose file reached through `include:` can even sit inside this checkout in a folder that `.dockerignore` prunes from the walk. The allow-list bounds what that file can add. **python3 is required** (with its `json` and `ipaddress` modules); the gate reads the JSON of Docker Compose v2.35 or newer, and accepts numbers and durations as text or numbers.

   - **What is accepted.** Exactly the four shipped services (`app`, `mcp`, `renderer`, `proxy`), with the settings and values the shipped `docker-compose.yml` uses. The `proxy` image is `caddy:2`; the build contexts are the sibling `../liz-whiteboard` for `app`, this checkout for `mcp` and `deploy/renderer` for `renderer`, each with `Dockerfile`. Mounts are the named volumes `appdata` (`/app/data` in `app`, `/data` in `mcp`) and `appattachments` (`/app/attachments` in `app`), and three read-only binds with their shipped targets (`deploy/oauth-private.pem` and `deploy/oauth-refresh.key` into `app` at `/run/oauth-private.pem` and `/run/oauth-refresh.key`, and `deploy/Caddyfile` into `proxy` at `/etc/caddy/Caddyfile`). Both `bind: {}` and `bind: {create_host_path: true}` are accepted. The `expose`, `restart`, `healthcheck`, `tmpfs`, `depends_on`, `shm_size`, networks and aliases are as shipped. At the top level only `name`, `networks` (the one `default` network with its subnet and gateway), `services` and `volumes` are allowed.
   - **What can vary.** `ATTACHMENTS_HOST_DIR` (the `appattachments` volume's `driver_opts` must be exactly `type: none`, `o: bind`, and `device` set to that absolute directory), `CADDY_PORT` and `CADDY_HOST_IP`, which set the proxy's published port and host address (see [Published port](#published-port); loopback only, any address with `ALLOW_LAN_PROXY=1`; the whole `ports:` list must equal the checkout's `docker-compose.yml` resolved with the shell and `.env`, so a port that an override or `COMPOSE_FILE` file adds or changes is refused), `STACK_SUBNET`, `STACK_GATEWAY`, `STACK_PROXY_IP`, the project name (`COMPOSE_PROJECT_NAME` set in the shell, not in `.env`; default `liz-whiteboard-stack`), and the environment values from `.env` or the shell. Every environment value, subnet, gateway and proxy address must equal the checkout's `docker-compose.yml` resolved with the shell and `.env`. Values set in overrides or `COMPOSE_FILE` files that differ are refused; set them in `.env` or the shell. `OAUTH_SIGNING_KEY_KID` accepts up to 128 letters, digits, underscores, dots and hyphens. The variable names are listed per service, with fixed values or a shape for each variable that can vary (URL, token, number, address list or bounded text). Every setting and every variable the shipped file sets must be present: a variable left out would fall back to an application default, so a missing one refuses too. The resource origins must agree with `OAUTH_ISSUER` (`MCP_RESOURCE_URI` adds `/mcp`, `COLLAB_RESOURCE_URI` uses the issuer itself).
   - **Secrets.** `MCP_CLIENT_SECRET`, `RESEND_API_KEY` and `TURNSTILE_SECRET_KEY` are read from the shell and `.env` by a separate `docker compose config` run on the shipped file, so text in the config being judged cannot change what is read. They may appear only as the value of their own variable in the service that ships it (`MCP_CLIENT_SECRET` in `app` and `mcp`, the other two in `app`). Putting `${MCP_CLIENT_SECRET}` in any other setting, in another service's environment, or in an image or command is refused. The two key files may be bound only read-only into `app` at `/run/oauth-private.pem` and `/run/oauth-refresh.key`.
   - **Examples of refused settings** (confirmed on real Docker in review round 30) include `volumes_from`, `post_start`/`pre_stop` hooks, `privileged`, `cap_add`, `devices`, `security_opt`, `pid`/`ipc`/`uts`/`cgroup`, `network_mode` (only `host` is allowed, and only with `ALLOW_LAN_PROXY=1`; every `container:` or `service:` join is refused), extra services, `env_file`, `labels`, non-null `command`/`entrypoint`, any `driver_opts` other than the attachments bind, a relative volume `device`, a read-write bind of `deploy/` or this checkout, a bind of any other file, `external` networks or volumes, top-level `include`, `models`, `secrets`, `configs`, and any `x-` extension visible in the JSON. Nested `x-` keys are kept in `config.yml` but hidden from JSON, and compose does not act on them. Every setting or value outside the allow-list is refused.
   - **How to extend it.** If you customise compose, edit `deploy/trust-config.py` and add exactly the key and value you need to the table or function that governs it (`SERVICES` for a service's setting name, `ENV` for an environment variable and its value kind, `BUILDS`, `EXPOSE`, `NAMED`, `KEY_BINDS`, `DEPENDS` and the `service_*` functions for service and mount values, `top_volumes`/`top_networks` for named volumes and networks). A listed setting name also becomes mandatory unless explicitly optional. Keep the allowance as narrow as the setting needs. Pass 1 judges this file like the scripts (owned by you or root, and no other account can write it). When `docker-compose.yml` itself changes, update the allow-list to match; the check in `deploy/test-run-helpers.sh` resolves the shipped compose file and feeds it through the gate, using `deploy/test-fixtures/resolved-config.json` and `resolved-config-v2.json`. The drift check is skipped without Docker.
   - **A refusal** prints `the compose config holds settings the allow-list does not name, so it is not run:` with one line per refused setting and its path. A line that says `differs from the shipped source` is not allowed by adding it to `deploy/trust-config.py`: set the value in `.env` or the shell, or remove it from the file that changes it. A value the stack fixes changes only with both `docker-compose.yml` and `deploy/trust-config.py`. `run.sh --stop` applies the same gate, so if your customised compose has settings the allow-list does not name, stop it with `docker compose` directly.

   **The walk** then judges the paths the gate reports: every accepted build context with its Dockerfile and `.dockerignore` (the sibling `../liz-whiteboard` the app image is built from, this repository's own `Dockerfile`, `cmd/`, `internal/`, and `deploy/renderer`), the accepted bind-mount sources and attachments volume device, the compose file names and `.env`, and all of `deploy/` (`Caddyfile`, `renderer/`, the keys). A build context is judged as a whole tree, minus what its `.dockerignore` keeps out of the image when it says so plainly (no `!` line: the plain names; or an allow-list, `*` first and then `!name` lines: only the names) and nothing is skipped on a guess for any other shape, so `node_modules` of the sibling checkout is left out because its `.dockerignore` says so. `deploy/.run` (the state directory, judged on its own), `deploy/attachments` and the attachments volume `device` directory are left out of the tree walk (the data directory's owner changes when the app takes it over), and every directory above them is judged. A path that does not exist (a missing bind source, a missing Dockerfile or `.dockerignore`) is judged by the nearest existing directory above it, as a path of its own: it is refused when others can write that directory, even with a sticky bit, because anyone could create the file before `up`; a build context that does not exist is refused.

   **The attachments directory** (`ATTACHMENTS_HOST_DIR`, default `deploy/attachments`) must be an absolute path and must not be a symbolic link. `run.sh` resolves the directories above it once, exports that physical path before the config is resolved, and the `mkdir` and the noexec mount use it. Its ancestors are judged like those of any path, wherever it lives (for example `/srv/liz/attachments`); one that does not exist yet is judged by the nearest existing directory it will be made in.

   **What `docker compose config` does besides parsing.** The first read and the JSON read run no `git` for a local build context. Compose does run `git ls-remote` for a remote (git) `include:` and fetches an OCI `include:`, as the user who runs `run.sh`, while it resolves the config, before the walk; the files that can name such an include are the compose files pass 1 judged, or files they include. `up` never reads them again. **`up` runs buildx with `BUILDX_GIT_INFO=0` and `BUILDX_GIT_CHECK_DIRTY` unset**: otherwise buildx runs `git` inside every build context as the user who runs `up` (root under `sudo`), and a writable `.git/config` plus one ref can make it run a hook. The cost is that the built images carry no git provenance labels. `DOCKER_BUILDKIT=0`, `f` or `false` in any case (in the shell or `.env`, quoted or not) is refused, except for `--stop`, which builds nothing: the classic builder ignores `Dockerfile.dockerignore`, which the walk relies on.

   **Time limit.** `RUN_WALK_SECS` (default 120, from 1 up) bounds the walk of each pass (the finds and the ACL reader, including the checks made during the walk). The compose read, python gate and path resolution before the walk are outside that limit. The watchdog polls every second and ends when `run.sh` ends (a TERM or Ctrl-C). On a timeout it prints that the check did not finish within that time, freezes the descendants top-down, sends TERM to `run.sh`, and kills the frozen descendants parents first. A process `run.sh` already had when the check started (one a wrapper started before it `exec`ed `run.sh`) is left alone. A run that was started with TERM ignored refuses when its walk ends, because the watchdog removed the run's marker file. Nothing is started, `--stop` included.

Refused: a path (a link counts, and so does its target; a link that leads nowhere is judged by the directory its target would be made in) that has the other-write bit, whether sticky or not; the group-write bit, unless its group is its owner's private group (the owner's primary group, with no other member and no other account having it as primary group, asked of the name service directly with one `getent passwd <uid>` and one `getent group <gid>`; an account or group a direct lookup finds but the list of accounts lacks, as with sssd and `enumerate = false`, is refused, since the other accounts of that group cannot be seen); an owner other than you, root or the owner of the repository root; a POSIX ACL (the mode bits show an ACL's mask, not its entries, so an ACL is its own check); or a name with a line break. A directory above any of these is refused when others could swap it: writable by them (or by a shared group, or by an ACL that gives write) without the sticky bit (a sticky one like `/tmp` is accepted), or owned by anyone but you, root or the owner of the repository root. A clone made by one user with a private group under umask 002 (mode 775) keeps working, as root or as that user. A Windows drive mounted in WSL shows every file as writable by all and is refused.

What cannot be read, or does not finish, is refused rather than passed: an ACL reader is chosen in this order, python3 (Linux, reads the `system.posix_acl_access` attribute), `getfacl`, a GNU or BSD `ls`; a host with none of them (Alpine: `apk add acl` or python3) is refused, unless the file system has no POSIX ACLs at all (vfat, exFAT, NTFS, SMB, drvfs); the gate needs python3 in any case. A name service lookup that does not answer within 5 seconds (`RUN_LOOKUP_SECS`, from 1 up) is bounded: the first one that fails costs one wait, and every later group lookup then counts as "no" without asking again, so a checkout in which no path can be written by a group still passes and one that has such a path is refused with the reason; this reaches `--stop` too, which is why `chmod -R g-w` on the checkout helps: the name service is then asked only about directories above it that a group can write. A reader that does not finish (a file system or an ACL reader that hangs) is cut off by the time limit above, and the run is refused. The code is the `trust_*` functions at the top of `deploy/run.sh`. One residual: a remote account whose primary group is the owner's group, on a name service that lists nothing, is not visible to any check; the list-versus-direct-lookup comparison above refuses that setup.

The refusal names each path (the first eight, with the count of the rest) and why, then the fixes: `chmod -R go-w <path>` for mode bits, `setfacl -R -b <path>` for ACLs, `chown -R <you> <path>` for another owner (check with `find <path> -not -user $(id -u)` and `find <path> -perm /g+w,o+w`). A refused `--stop` leaves the supervisor running: stop the project by hand with `docker compose -p <project> stop` (the project name is `name:` in `docker-compose.yml`). Time, measured on this checkout with its sibling `liz-whiteboard` (925 MB with `node_modules`, a 775 clone): about 0.25 s for pass 1 and 0.3 s for pass 2 (the config read, which `run.sh` always made, is not counted); with the sibling's `.dockerignore` taken away, so that its 55,000 `node_modules` files are walked as well, pass 2 takes 1.7 s.

After pulling a change that pins the stack network (`STACK_SUBNET`), `deploy/run.sh` notices that the existing network differs and starts with `--force-recreate`. After you change where a service is published (for example from `0.0.0.0` to `127.0.0.1`), run `docker compose down` first: a plain `run.sh -d` sees the old container before compose recreates it and refuses once (it fails closed; the second run passes). Running `docker compose up` yourself on such a stack needs `docker compose down` once first (or `up -d --force-recreate`), or the proxy answers 502 `no such host`.

`run.sh` shows the log of a supervisor that runs the stack in a session of its own, so no signal at the terminal can reach the safety check; Ctrl-C still stops an attached run, and cancels a `run.sh -d` update (see **Stopping** and **Cancelling an update** there). Where the log is, how to stop it from elsewhere and what each exit status means: see [The supervisor](#the-supervisor).

See [`docker-compose.yml`](docker-compose.yml) and [`deploy/Caddyfile`](deploy/Caddyfile). The Go server itself builds to a tiny distroless image via the [`Dockerfile`](Dockerfile).

### Container user and attachment storage

- The `app` container runs as the unprivileged `bun` user. Its entrypoint starts as root only to hand `/app/data` and `/app/attachments` to `bun`, so volumes written by the older root-running image keep working.
- Uploaded attachments live on their own volume, `appattachments`, mounted at `/app/attachments` in the `app` service only. The `mcp` service mounts `appdata` (the SQLite file) and never sees an attachment blob.
- Three variables are set on `app` for the proxy and the addresses: `TRUSTED_PROXY_IPS`, `APP_BASE_URL` (default `$PUBLIC_ORIGIN`) and `CLIENT_URL` (default `$PUBLIC_ORIGIN`). See [Session cookie](#session-cookie) for what the last two decide.
  - **`TRUSTED_PROXY_IPS`** is the address of the one proxy that talks to the app: the `proxy` service (Caddy), which `docker-compose.yml` pins to `STACK_PROXY_IP` (default `10.89.0.254`, the last usable address of the default subnet, so no container Docker numbers from the bottom can take it first). Leave it unset: compose reads it from the shell before .env, so a stray value (one exported for another project) replaces Caddy's address, the app stops trusting Caddy, and every client shares one rate-limit key. **`deploy/run.sh` refuses to start unless the value is Caddy's pinned address or a range that holds it**: an IPv6 address, a name, another address of the stack network, a range that does not hold Caddy and a range that holds the gateway are each refused with the entry named. The app also refuses to start with a range here unless `TRUSTED_PROXY_ALLOW_RANGES=1` is set, because a range that contains the gateway would believe every client that reaches a published port (that traffic arrives from the gateway). To use a range, set `TRUSTED_PROXY_IPS` (the range) and `TRUSTED_PROXY_ALLOW_RANGES=1` in `.env`; the compose passes both to the app, and the app checks the range against `STACK_GATEWAY`, which the compose always sets. (`STACK_GATEWAY=none`, which the app accepts for a range with no gateway, is not usable here: the stack network is built from `STACK_GATEWAY`.)
  - **The trust rule:** the app believes `X-Forwarded-For` and `X-Forwarded-Proto` **only when the TCP peer that sent the request is that address**. A client that reaches the app directly (a published app port, a LAN address, a macvlan address, the host network) is the peer itself: whatever header it sends is ignored and it is keyed by its own address. An IPv6 client is keyed by its /64.
  - **Caddy** (`deploy/Caddyfile`) trusts exactly one address, the edge nginx (`EDGE_TRUSTED_PROXY`, see [Edge nginx](#edge-nginx)), takes the client address from the right-most entry that is not that proxy (`trusted_proxies_strict`) and overwrites the header with it, so the app sees one entry and every client, public, LAN or VPN, gets its own rate-limit bucket.
  - **`STACK_GATEWAY`** is also passed to `app`. In every environment the app refuses to start when a `TRUSTED_PROXY_IPS` entry is not an address or CIDR range or has a zone (`%eth0`), is a range wider than one address without `TRUSTED_PROXY_ALLOW_RANGES=1`, is a range shorter than /8 (IPv4) or /32 (IPv6), or contains `STACK_GATEWAY`. Only the `TRUST_PROXY` refusal is production-only: a hop count is retired (it believed the header from any peer), so remove `TRUST_PROXY` from `.env` and your own compose overrides.
  - **`deploy/run.sh`** checks that `STACK_PROXY_IP` is inside `STACK_SUBNET` and is not the gateway, and that `TRUSTED_PROXY_IPS` is that address (or a range that holds it and not the gateway); its start banner says which.
- As root the entrypoint hands to `bun` only a directory it has just created, a directory that is itself a mount point other than `/` (a volume), or the attachments directory directly inside the data volume. An existing directory that is none of these (`/opt`, `/srv`, `/mnt`, ...) is refused unless `bun` already owns it. It does all of this after the noexec check, so a refused start changes no owner.
- The app entrypoint refuses to start on a data or attachments directory that holds the application (`/`, `/app`, ...), or whose path goes through a symbolic link (`DATABASE_URL` and `ISSUE_ATTACHMENTS_DIR` must name real directories; `..` segments are refused too when the container starts as root), and never follows a symbolic link or hard link while it hands data to `bun`. It drops privileges with `no_new_privs`.

#### Published port

Caddy is published on `127.0.0.1:8080`, and with `deploy/run.sh` on `[::1]:8080` too where the host has IPv6. Three variables change that, read from `.env` or the shell:

| Variable | Default | What it sets |
|---|---|---|
| `CADDY_PORT` | `8080` | The host port. |
| `CADDY_HOST_IP` | `127.0.0.1` | The host address. Anything but loopback (`127.0.0.1`, `::1`) also needs `ALLOW_LAN_PROXY=1`, for a throwaway stack only. |
| `CADDY_HOST_IP2` | `::1` from `deploy/run.sh` when the host has it and neither variable is set | A second host address, under the same rule. |

`run.sh` refuses to start, before it changes anything, when another program already listens on that port at one of these loopback addresses.

`deploy/run.sh` refuses to run when an override or `COMPOSE_FILE` file adds or changes a `ports:` entry (one that resolves to exactly the shipped entry changes nothing): move the number to `.env`. Otherwise a file another account can write could move Caddy and leave the port your nginx sends requests to free for that account.

Change these with the port:

1. `PUBLIC_ORIGIN` in `.env`, when it names the port (the default is `http://localhost:8080`, so without an edge set `PUBLIC_ORIGIN=http://localhost:<port>`), and the same address wherever you list it in `APP_BASE_URL` or `CLIENT_URL`. MCP clients connect to `<PUBLIC_ORIGIN>/mcp`. Behind an edge nginx `PUBLIC_ORIGIN` is the edge's address and does not change.
2. The edge nginx `proxy_pass http://127.0.0.1:<port>;` (below).
3. Anything of yours that asks Caddy directly on the host: a health check, a monitor, or `curl http://127.0.0.1:<port>/__edge-probe`. The stack's own health check runs inside the `app` container on port 3000, and the start-up edge probe asks `PUBLIC_ORIGIN`, so neither needs a change of its own.

The ports inside the containers (Caddy's `8080`, the app's `3000`) do not change.

When `PUBLIC_ORIGIN` names this machine (`localhost`, a loopback address) where Caddy is not published (another port, or for an address such as `[::1]` another address), `run.sh` warns and goes on: an SSH tunnel or a proxy of yours may forward there. Without one, nothing of the stack listens there, another account on the host can, and it can receive a sign-in: set `PUBLIC_ORIGIN` to where Caddy is published. `localhost` needs Caddy on `127.0.0.1`. A client may try `::1` first, so with `CADDY_HOST_IP` set, or a stack started without `run.sh`, set `CADDY_HOST_IP2=::1` as well: otherwise another account can listen there.

#### Edge nginx

Caddy is published on `127.0.0.1:8080` (`CADDY_PORT`), so a reverse proxy on the host (nginx) is the public entry. **That nginx must overwrite `X-Forwarded-For`, not append to it**, so nothing the client wrote survives:

```nginx
location / {
    proxy_pass http://127.0.0.1:8080;
    proxy_set_header Host $http_host;
    proxy_set_header X-Forwarded-For $remote_addr;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-Proto $scheme;
}
```

Use $http_host, not $host: $host drops the port, so on an edge that listens on a port other than 443 or 80 the app would see a Host that differs from the browser's Origin and refuse the login with 403 (it logs one warning naming the Origin and Host). In production the app accepts a request's own Host as same-origin only when it is one of the hosts in `PUBLIC_ORIGIN` (or `APP_BASE_URL` / `CLIENT_URL`), so set that to the address users open.

Serve the app over https and send HSTS from the `server` block that terminates TLS (browsers ignore the header on plain http):

```nginx
add_header Strict-Transport-Security "max-age=31536000" always;
```

HSTS makes a browser that has seen the header use https for this host for a year, so a network attacker cannot downgrade it to http or plant a session cookie over http. It is `max-age` only on purpose. Add `; includeSubDomains` only when every subdomain of the host serves https too; add `; preload` only when you mean to submit the domain to the browser preload list (hstspreload.org), which is slow to undo. A plain-http LAN address (`http://192.168.1.20:8080`) is not affected: HSTS is per host name and is never sent over http.

<a id="session-cookie"></a>**Session cookie.** The deployment, not the request, says which addresses can sign anyone in, and over which scheme. The app runs as production and lists them from two variables: `APP_BASE_URL` (defaults to `PUBLIC_ORIGIN` in `docker-compose.yml`; if you set `APP_BASE_URL` yourself, list `PUBLIC_ORIGIN` in `CLIENT_URL` too) and `CLIENT_URL` (default `PUBLIC_ORIGIN`; a comma list that adds origins for sockets and for sign-in). It refuses to start when neither lists anything.

- A hostname listed with an `https://` origin only ever accepts the `__Host-session_token` cookie (Secure, `Path=/`, no `Domain`), on every request type (page loads, server functions, attachments, `/authorize`, the collab token, the socket handshake), whatever `Origin` or `X-Forwarded-Proto` the request carries. A plain `session_token` on it is never a login: it is cleared, and the session behind it is ended, because a cookie a network attacker or a sibling subdomain can write must never become a login.
- A hostname listed only with `http://` origins accepts one plain `session_token`, set without Secure because a browser drops a Secure cookie from a plain-http page. Two of them mean one was planted by a sibling subdomain, so the request is unauthenticated, ends no session and gets no Set-Cookie (a clear built from the request could delete the user's own cookie and leave the plant in charge), sign-in and register are refused without creating a session, and the sign-in page tells the user to clear the cookies for the site. Every Set-Cookie the app sends is built by one serializer that accepts only the two cookie names and `Path=/`, and throws on a value with `;`, `,`, whitespace, a control character or more than 1024 bytes.
- **A host that is not listed authenticates nothing.** A request for an alias name, or for a LAN IP you did not list, is anonymous everywhere (pages, server functions, attachments, `/authorize`, the sockets), no session cookie is set on it, and sign-in and register answer "`<host>` is not an address this server signs people in on. Ask the administrator to add it to `APP_BASE_URL` or `CLIENT_URL`". **List every address users open**, for example `CLIENT_URL=https://board.example.com,http://192.168.1.20:8080` in `.env` (keep `PUBLIC_ORIGIN` in it).
- A plain cookie is never promoted to the `__Host-` name. **One hostname cannot be served over both schemes**: the stack refuses to start when `CLIENT_URL` / `APP_BASE_URL` / `PUBLIC_ORIGIN` list one hostname as both http and https, because browsers share cookies between the ports of a hostname.
- The proxy must pass the browser's `Host` through (`proxy_set_header Host $http_host;` above): the app reads the Host to decide which cookie it accepts.
- **Plain http on a DNS name is refused at startup.** A page on any sibling subdomain of a plain-http hostname can write a `session_token` the app reads (a cookie with `Domain=` the parent), or flood the browser's cookie jar so it evicts the user's own cookie and keeps the plant. The app cannot tell a host-only cookie from one with a `Domain`, so this is not only a lockout: **the sibling can sign the user into the sibling's own account**, where the user's work lands and the sibling can read it. The app (it runs as production) therefore refuses to start when `PUBLIC_ORIGIN`, `APP_BASE_URL`, `CLIENT_URL` or `OAUTH_ISSUER` holds an `http://` address with a dotted DNS name (`http://board.example.com`, `http://board.local`). The error names each entry. Fix it by serving the stack over https (only `__Host-` counts there and a sibling cannot plant one), or set `ALLOW_INSECURE_HTTP_HOSTNAMES=1` in `.env` to accept the risk: the app then starts and logs one warning. Not affected: IP addresses (`http://192.168.1.20:8080`), `localhost`, and single-label names (`http://boardserver:8080`, whose parent is a public suffix a browser refuses as a cookie `Domain`). The default `http://localhost:8080` starts as before.
- **Accepted residual:** on a plain-http deployment that opted in, a sibling can also lock the user out until they clear their cookies, and can swap the user's session for its own (a sibling cookie bomb locks users out of an https host too, with a 431). Nothing is cleared for the user: they clear this site's cookies themselves.
- **After this upgrade, every user who signed in over https signs in once more** (their old cookie is the plain one). Rolling back to a version without this change makes the `__Host-` cookie unreadable: those users sign in again.

**Do not publish Caddy beyond loopback.** `deploy/Caddyfile` trusts the compose gateway as its proxy, and a LAN client that reaches a Caddy port published on a LAN address or on every interface arrives from that gateway too (Docker's NAT), so it can send any `X-Forwarded-For` and choose its own rate-limit key (login throttling included). The app believes the header only from Caddy's own address (see `TRUSTED_PROXY_IPS`), so a client that reaches it directly cannot choose its key; Caddy has no such rule, so `deploy/run.sh` refuses any service published beyond loopback. It checks this twice.

- **Before `up`**, it resolves `docker compose --profile '*' config --no-env-resolution` once, saves it as `config.yml`, reads that saved text as JSON for the content gate and runs `up` from that file. It refuses with compose's error when the config cannot be built. The separate shipped source probe supplies the values for the content gate as described above.
  - The flag needs **Docker Compose v2.35.0 or newer**; older versions print `unknown flag` and the script says so. The content gate refuses `env_file` entries whether the files exist or not.
  - It refuses when any service is published beyond `127.0.0.1` / `::1`, or when a `ports:` entry cannot be read.
  - The exposure check flags `network_mode: host` (it can listen on every host interface) and `network_mode: container:<name>` (it shares another container's network). The content gate permits only `network_mode: host` with `ALLOW_LAN_PROXY=1` and refuses every `container:` or `service:` join.
  - It refuses a network whose driver is `macvlan`, `ipvlan` or `host`, or a bridge whose `com.docker.network.bridge.gateway_mode_ipv4` or `gateway_mode_ipv6` is `routed` or `nat-unprotected`: a container on one has an address a LAN host can reach by routing, without any published port.
  - Every service and every `ports:` entry counts in the exposure check, including services under inactive profiles. The content gate also requires exactly the four shipped services and permits published ports only on `proxy`, with an explicit published port number and the shipped TCP target `8080`.
- **After `up`**, and while it runs, it judges every container labelled with the compose project, in any state, orphans included, because the config cannot describe a container an earlier run left behind (an orphan the compose no longer names, or a binding `--no-recreate` kept).
  - It reads `HostConfig.PortBindings` (what was configured, present in every state; an empty `HostIp` means every interface) together with `NetworkSettings.Ports` (what is bound now, empty while a container waits to restart or is paused), the `NetworkMode`, `PublishAllPorts`, and the driver and options of every network the container is attached to (external networks included).
  - A container counts when it runs, is restarting or is paused, and also when it is stopped but its restart policy (`always`, `unless-stopped`, `on-failure`) can start it again after a daemon restart or a reboot. A stopped container with restart policy `no` is not counted: that is what the check itself leaves behind, so a rerun is not blocked by it.
  - It counts a container that listens beyond loopback (`0.0.0.0`, `::`, a LAN address, an empty `HostIp`), uses the host network or a container outside the project, publishes every port (`-P`), or sits on a network that gives a LAN address (above). A container it cannot read counts too.
  - **On an offence** it ends `up`, then for each offending container sets restart policy `no` (so it cannot come back), unpauses it if paused, and stops it. It then looks again: a container that still listens, or that appeared after the first look, gets a second pass, and one still there after that is named in an `ERROR`, as is every command that failed (with Docker's own message). `up` gets `RUN_UP_STOP_WAIT` seconds (default 15) to end after SIGTERM, then SIGKILL. It stops the rest of the project with `docker compose [-p <project>] stop` (containers and volumes stay), exits 1 and names each container and binding.
  - `up` always gets `--remove-orphans`. An orphan that is about to be removed is not judged during the first `RUN_ORPHAN_GRACE` seconds (default 30) of the poll, and is judged in the final check (the grace and every deadline in `deploy/` are measured with the host's uptime, `/proc/uptime`, which no clock step moves, falling back to bash's `$SECONDS` where there is none; "no grace" is a state of its own, not the number 0, so a wall clock that steps back cannot reopen it); a one-off container (`docker compose run`) is never removed that way and is judged from the first poll; a container that vanishes between the list and the inspect, or a list or inspect that fails once, is read again (up to three times, a second apart), not treated as an offender. A container with a line break in a label cannot be read reliably: the check refuses, names the project's containers and stops them; remove or relabel that container before the next run.
  - <a id="the-supervisor"></a>**The supervisor.** This is the one description of it; `run.sh` and `run-supervisor.sh` point here. After the config checks, `run.sh` starts one supervisor (`deploy/run-supervisor.sh`) in a session of its own and only shows its log. The supervisor runs `docker compose -f <state>/config.yml up` in the background, with or without `-d`, polls while it runs (every `RUN_WATCH_INTERVAL` seconds, default 3; every 30 after ten minutes), then judges once more when `up` ends. So `up -d --wait` is checked during the healthcheck wait too. Its input is `/dev/null` and its output is a file, so a Ctrl-C held at the terminal, a closing terminal (HUP), a `run.sh | tee` or `run.sh 2>&1 | tee` whose reader ended, `stty tostop` and a flood of SIGTERM at `run.sh` cannot reach it, cut a docker call off, or make a Docker CLI write fail (the CLI exits on a write error and turns INT and TERM back on even when its parent ignores them). Its result is a status file, not the status of a `wait` that a signal can cut. It ignores HUP, INT, PIPE, TTOU and TTIN; its one signal is SIGTERM, the stop request. It has no errexit, so a signal landing inside a command substitution cannot end it. Each docker call is cut off after `DOCKER_CALL_TIMEOUT` seconds (default 60; a stop gets `DOCKER_STOP_TIMEOUT`, default 120), and a call a signal ended is made again. If a docker call fails, the message carries its exit status. The exposure lasts from a container starting until the next check (up to `RUN_WATCH_INTERVAL` seconds).
  - **Settings.** `RUN_WATCH_INTERVAL` (default 3, from 1 to 30), `RUN_ORPHAN_GRACE` (30, 0 to 120), `RUN_UP_STOP_WAIT` (15, 0 to 60), `RUN_PROBE_WAIT` (10, 0 to 60), `RUN_STOP_WAIT` (300, 1 to 3600), `DOCKER_CALL_TIMEOUT` (60, 1 to 600) and `DOCKER_STOP_TIMEOUT` (120, 1 to 600) are whole seconds. A number outside its range is clamped to it, and anything that is not digits only (`inf`, `nan`, a sign, a fraction, hex, empty) gives the default; the log says which value was used. No setting can switch the poll off.
  - **What you see and where it lives.** `run.sh` prints the supervisor's log as it grows (every message of the checks) and exits with the supervisor's status when it ends: `up`'s own status, `1` after the checks refused (the offenders are stopped and the project is stopped), `130` when you stopped a clean run or cancelled an update (the message says which, and whether the previous version still runs). The files are in `deploy/.run/` (`RUN_STATE_DIR` changes it; git ignores it):
    - `supervisor.log`: the supervisor's messages. Past 1 MiB it goes on in a new file and the earlier part is kept as `supervisor.log.1` (also where the log of a run that needed a recovery is kept).
    - `up.log`: what `docker compose up` prints: the build, and with an attached `up` every container's log. Container logs never reach the terminal or `supervisor.log`; read them with `docker compose logs`. It is written line by line and never grows past about 1 MiB: then it becomes `up.log.1` and a new `up.log` starts. When `up` fails, `supervisor.log` shows its last 20 lines (control characters replaced by `?`).
    - `status`: `running <run token>`, then `done <exit status> <run token>`.
    - `lock/`: the run lock (below). `config.yml` (the resolved config with the real `MCP_CLIENT_SECRET` and any secret from the shell; it is the file compose runs from, so it must stay a regular file owned by you or root with mode 600) and `up.pid` exist only while a run lasts: the supervisor removes them when it ends, and a `run.sh` that exits before it starts a supervisor removes `config.yml` itself. Every file here is created with mode 600.
  - **The state directory must be private**, because `run.sh` often runs as root and writes there. It refuses a `RUN_STATE_DIR` that is a symbolic link, is not a directory, is owned by anyone but you or root, or has any permission bit for its group or others (use mode 700: the log, status and config hold secrets), and one inside a directory another user could change (owned by someone else, or writable by group or others without the sticky bit `/tmp` has; the clone's own `deploy/` and the directories above the clone are not judged, since whoever can change them can change these scripts). The path is resolved once and that resolved path is judged and used everywhere. It never falls back to another directory, so `--stop` finds the same one. A missing directory is created with mode 700. On a Windows drive mounted in WSL every directory shows as writable by all: set `RUN_STATE_DIR` to a directory on the Linux file system there. Each file in it is created new (whatever is there, a planted link included, is removed first, never written through), and nothing in it is ever run: the supervisor gets its settings as arguments and reads `config.yml` as text. Compose uses that checked file as its input, with the missing-file recovery exception below.
  - **One run at a time.** `run.sh` takes the run lock (`lock/`, one atomic `mkdir`) before anything else. Its owner record holds a pid, that process's start time (`/proc/<pid>/stat`; `ps -o lstart` where there is no `/proc`, such as macOS) and a random run token, which the supervisor carries on its command line and in `status`. A second `run.sh` is refused while the holder is alive and is who the lock says it is, and it changes nothing in the directory. A lock whose holder is gone is cleared when the status says the run is done (under a mutex of its own, `lock.clear`, so a lock another run has just taken is never removed; one left by a killed `run.sh` is removed after a minute). `--stop` signals only a holder whose pid, start time and token all match: a pid that now belongs to another process (after a reboot, or with BusyBox or MSYS `ps`) is never signalled. On a host that can read no process start time, a live holder cannot be verified: `run.sh` and `--stop` refuse and print how to check by hand and clear the lock (`rm -rf "$RUN_STATE_DIR/lock"`).
  - **A killed supervisor.** When the supervisor dies mid-run (`kill -9`, the OOM killer, a power loss), its status stays `running`. Then `run.sh` (the one that was showing its log, and the next one started) and `--stop` start a recovery supervisor, detached the same way. It ends that run's `docker compose up`: the processes whose environment holds that run's `LIZ_RUN_TOKEN` (where `/proc` shows environments), else the one `up.pid` names when its start time still matches. With a trusted `config.yml` it uses that file for the final check and to stop the project (containers and volumes are kept). A recovery succeeds only when the project then has no running container: `docker compose stop` leaves a `docker compose run` container running, among others, so the recovery then exits 1, names the containers and the `docker stop` command for them, and the next `run.sh` or `--stop` refuses until none runs. If `config.yml` is gone, recovery reads the checkout's compose files under the pinned project name, for reading and stopping only. If `config.yml` exists but is untrusted (it must be a regular file owned by you or root with mode exactly 600), recovery still ends the last run's `docker compose up`, refuses to judge or stop the project through compose, prints the command to stop it by hand (`docker compose -p <project> stop`), and exits non-zero without asking compose again. A `run.sh` whose recovery refused something exits 1 without starting the stack; after a clean recovery it goes on and starts it. Recovery records the project in `stop-pending` until it stops successfully: the name in a trusted `config.yml`, else the recorded or shell name. With an untrusted or missing config, no record and no `COMPOSE_PROJECT_NAME` the marker names no project (and a recovery that stopped the guessed project still exits 1), and a later run or stop refuses until you check `docker compose ls`, stop the project and remove the file. A later run or stop refuses while running containers remain or Docker cannot answer. Once no containers are running, the marker is removed. The supervisor records the project in `project` for recovery.
  - **Stopping.** `bash deploy/run.sh --stop` (with the same `RUN_STATE_DIR`, if you set one) stops the site, whatever started it: an attached run, `-d`, an update you cancelled, a run that died, or `docker compose up` by hand in this directory. Containers and volumes are kept.
    - With a run under way it asks that supervisor to stop, and waits up to `RUN_STOP_WAIT` seconds. The supervisor ends `up`, runs the final check and stops the project. With no run, or when that left something running (`docker compose stop` leaves a `docker compose run` container), `--stop` stops the containers itself.
    - It finds them by Docker's labels: the project's name and this directory. A configuration that `run.sh` refuses therefore does not prevent a stop. Containers of the same project name started from another directory are left alone and named, and `--stop` exits 1.
    - It exits 0 only when no container of the project runs.
    - In an attached run (no `-d`), Ctrl-C, SIGTERM and SIGHUP (a closing terminal) at `run.sh` do the same, and so does SIGTERM at the supervisor. A closed output pipe (`run.sh | tee` whose `tee` ended) does not: `run.sh` stops printing and the stack goes on. `kill -9` of `run.sh` leaves the supervisor running: use `--stop`.
    - By hand, the supervisor's pid is the second field of `"${RUN_STATE_DIR:-deploy/.run}/lock/owner"`; check with `ps` that it is still `run-supervisor.sh` with the token in the third field before `kill -TERM`.
    - A stop request is a file in the state directory (`stop-request`, naming the run) that the supervisor looks for every second, plus SIGTERM to make it look sooner: a signal bash loses still arrives. A `run.sh` that was told to stop never exits 0.
  - **Cancelling an update.** Ctrl-C, SIGTERM or SIGHUP at `run.sh -d` (also `--detach` or `--wait`) cancels the update.
    - While no container has been changed yet (the build, for example), the version that was running stays up. `run.sh` says `THE PREVIOUS VERSION IS STILL RUNNING` with the command to stop it, and exits 130. That version must still pass the exposure check, or it is stopped and `run.sh` exits 1.
    - Once this run has created, recreated, started or stopped any container, a cancel stops the whole project, the previous version included, as `--stop` does. Run `deploy/run.sh -d` again to start it: containers that were made and never started are removed first.
    - Once the update has finished, there is nothing to cancel: the new version stays up and `run.sh` says so.
    - "Changed" is what Docker reports: the ids, states and start times of the project's containers before `up` and after it was ended, and Docker's events for them since. When Docker cannot say, the project is stopped and `run.sh` says so. A container that restarted by itself meanwhile (a crash loop) counts as changed, and so may a clock of the Docker host that was set back meanwhile.
    - Ctrl-C before the supervisor has started changes nothing; a SIGTERM during the config check ends `run.sh` without a message, and nothing was changed then either. When the supervisor is killed, that is not a cancel: the recovery stops the project.
    - After `git pull` and a cancelled update, the old containers run beside the new files (`deploy/Caddyfile` is mounted from here). Update again, or go back to the old commit, before anything restarts them.
  - **Where the supervisor is fully detached.** With `setsid` (every Linux; BusyBox has the applet) it leaves the terminal's session. Where `setsid` is missing but `perl` is there (macOS), perl's `POSIX::setsid` does the same. With neither, it gets a process group of its own (`set -m` and `nohup`) and ignores the terminal's signals itself: a held Ctrl-C, a hangup and a tty write still cannot reach it, but it stays in the terminal's session.
  - A container started by hand after `run.sh` has exited (`docker start`, `docker compose run --service-ports`) is not seen: nothing is watching then.
- `ALLOW_LAN_PROXY=1` is the only opt-out for the two exposure checks, for a throwaway stack. Both still print a warning that names what they found (the live check prints it again only when the findings change), and neither stops the stack for an exposure finding. The content gate still applies, with its allowances for host-wide ports and `network_mode: host`.

To serve a LAN address, put the edge nginx on that address and proxy to `127.0.0.1:8080` (your `CADDY_PORT`), then add the address to `CLIENT_URL`.

Do not use `proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;` here: it keeps the client's own entries to the left of the real address. Because Caddy trusts only the edge, `trusted_proxies_strict` still picks the right-most (real) entry, public or private, so a client cannot choose its bucket even then. Overwriting at the edge is still the documented setup.

**Which address Caddy trusts, and which address the app trusts.** `docker-compose.yml` pins the stack network to `10.89.0.0/24` with gateway `10.89.0.1` (`STACK_SUBNET`, `STACK_GATEWAY`), sets `EDGE_TRUSTED_PROXY` on the `proxy` service to `<gateway>/32`, and pins the `proxy` service itself to `STACK_PROXY_IP` (default `10.89.0.254`), the one address the app trusts (`TRUSTED_PROXY_IPS` on `app`). Caddy publishes `127.0.0.1:8080`, so a host nginx reaches it from that gateway (checked on Docker Desktop for Windows and with the documented topology). Change the values when:

- `10.89.0.0/24` clashes with a network you have: set `STACK_SUBNET`, `STACK_GATEWAY` and `STACK_PROXY_IP` (for example `10.90.0.0/24`, `10.90.0.1` and `10.90.0.254`); the trusted edge address follows the gateway, the app's trusted address follows `STACK_PROXY_IP`. `run.sh` refuses to start when `STACK_PROXY_IP` is outside `STACK_SUBNET` or is the gateway.
- The edge reaches Caddy from another address (rootless Docker, a different Docker Desktop VM, an nginx container on the same network): set `EDGE_TRUSTED_PROXY` (space-separated addresses or CIDRs). To read the address, start the stack with `CADDY_LOG_LEVEL=DEBUG` (`docker-compose.yml` passes it to the `proxy` service), send one request and run `docker compose logs proxy`: it is the `remote_ip` of the request. `deploy/run.sh` prints the trusted address at start.
- A second copy of the stack on the same host needs its own `STACK_SUBNET`, `STACK_GATEWAY` and `STACK_PROXY_IP`, and a different published port (`CADDY_PORT`). Docker checks the subnet against its own networks only, not against host routes or a VPN: a clash with one of those shows up as unreachable containers, not as an error at `up`.

If the trusted address is wrong, the stack still works but every client shares one rate-limit key: the address of the hop Caddy did not trust. Real clients never have an address inside the stack network, so both checks below judge by that. They see only a hop that connects from inside `STACK_SUBNET` (the compose gateway, an nginx container on the stack network, a rootless Docker address inside it); an edge that connects from an address outside the stack network is not detected, and its clients are keyed by that address.

- The app logs one warning (`[rate-limit] a client is keyed by <address>, an address inside the stack network <STACK_SUBNET>`) the first time it keys a client by such an address. A request you send from the host to the app yourself, without the edge, triggers it too. An unusable `STACK_SUBNET` (not an IPv4 subnet such as `10.89.0.0/24`) is logged once and turns this check off.
- `deploy/run.sh` asks Caddy once after start, through the public URL (`PUBLIC_ORIGIN`), so the edge is part of the test. Caddy answers at `/__edge-probe` with `ok` or `shared` (the request was keyed by an address inside the stack network) and nothing else: no address, and no request reaches the app. `run.sh` prints OK, a warning, or `UNKNOWN` when it cannot judge (another answer, or an unusable `STACK_SUBNET`). With `-d`, `run.sh` ends when `up` ends: it waits up to `RUN_PROBE_WAIT` seconds (default 10) for the probe, then prints `edge probe not finished` with the `curl` command that asks Caddy later. The probe path is public, answers `GET` and `HEAD` on exactly `/__edge-probe`, and reveals only whether the stack's trust is wrong.
  - `run.sh` skips the probe and says why when `PUBLIC_ORIGIN` is unset, is not a plain http(s) origin, or names this machine:
    - the host is loopback or unspecified in any spelling (`localhost`, 127.0.0.0/8, `0x7f000001`, `0177.0.0.1`, `127.1`, `0`, `::1` and its expanded or IPv4-mapped forms, `::`), or a name that resolves to one, because that request ends at this machine;
    - the host is one specific address (`host_ip`) that `docker compose config` shows the `proxy` service published on, and the port is its published port, because a request there reaches Caddy without the edge. A binding to every interface (`0.0.0.0`, `::`, no `host_ip`) skips no named host: the script cannot tell which hosts are this machine. The default `127.0.0.1:8080` binding skips nothing here: only loopback reaches Caddy, and loopback is skipped above;
    - the host is a number that is no valid address (`256.0.0.1`).
  - Every other host is probed, including this machine's own address on any other port, and any other host on the Caddy port: on the documented single-host setup the edge nginx listens on that address, so the request crosses it. A host that does not resolve is probed, and the probe reports no answer.
  - An edge that answers with a redirect (3xx) is reported as `trust not checked`: set `PUBLIC_ORIGIN` to the address the edge serves on, usually https.
  - When the probe fails in a way asking again cannot fix (for example curl exit 60, an edge certificate this host does not trust), `run.sh` prints `trust not checked` with the reason and stops instead of retrying for four minutes.

Trust a whole private range only if you accept that LAN and VPN clients then share one bucket.

`bash deploy/test-proxy-chain.sh` runs the real `caddy:2` image and `deploy/Caddyfile` behind an nginx that overwrites and one that appends, sends a spoofed `X-Forwarded-For: 6.6.6.6, 1.2.3.4` from a public, a `10.x`, a `192.168.x` and a `100.64.x` (VPN) client, and fails unless the app receives exactly each client's real address. It also sends a request straight to Caddy from a peer that is not the edge. It then repeats the probe that `run.sh` sends against a correct edge (no warning) and against an nginx container at another address that Caddy was not told to trust (warning, and a public and a LAN client in one bucket). Run it after any change to the Caddyfile, to `TRUSTED_PROXY_IPS` or to the nginx snippet above (needs Docker; images `caddy:2` and `nginx:alpine`). `bash deploy/test-run-helpers.sh` checks, without Docker, how `run.sh` reads the resolved compose file, gates it and walks what it names, and judges the probe (it needs python3, like `run.sh`).

#### Attachments volume (noexec, a host step)

Docker does **not** apply mount options to a bind volume: `o: bind,noexec,nosuid,nodev` leaves `/app/attachments` without `noexec` on an ext4 or xfs host. A bind mount only inherits the flags of the host mount it is made from, so the host directory must be a noexec mount before the container starts.

- `deploy/run.sh` does this on Linux (it needs root, or passwordless `sudo`): it bind-mounts `deploy/attachments/` onto itself and remounts it `noexec,nosuid,nodev`. It stops with the exact commands when it cannot. `ALLOW_EXEC_ATTACHMENTS=1` skips the requirement for a throwaway stack.
- The mount lasts until the host reboots. To keep it, add these lines to the host's `/etc/fstab` (use the absolute path of the directory):

  ```
  /srv/liz/attachments /srv/liz/attachments none bind 0 0
  /srv/liz/attachments /srv/liz/attachments none remount,bind,noexec,nosuid,nodev 0 0
  ```

  A directory on its own partition or loop device can instead be mounted with `noexec,nosuid,nodev` directly.
- The `app` entrypoint checks `/proc/mounts` inside the container and **refuses to start** unless `/app/attachments` is on a `noexec` mount (`REQUIRE_NOEXEC_ATTACHMENTS`, default `1` in `docker-compose.yml`). The check runs whichever user the container starts as (root, `--user 1000`, Kubernetes `runAsUser`). Set `REQUIRE_NOEXEC_ATTACHMENTS=0` only for development, and always on Docker Desktop (macOS, Windows, and Linux with Docker Desktop, whose VM bind mount may not carry the host's `noexec`), where the host step cannot be done: `run.sh` sets it itself on a non-Linux host and prints a warning; on Linux Docker Desktop export `REQUIRE_NOEXEC_ATTACHMENTS=0` yourself.
- Running `docker compose up` directly (not through `deploy/run.sh`) on an existing deployment now stops at boot with "is not on a noexec mount" until the host directory is a noexec mount (the steps above) or you set `REQUIRE_NOEXEC_ATTACHMENTS=0` for that run.
- Files are stored mode `0600` with no execute bit either way; `noexec` is a second layer.
**Upgrade step for an existing deployment** (data volume created by the root-running image). Run from this repository, with the new code checked out:

```bash
# 1. Build the new image and stop the stack (the data volumes stay).
docker compose build app
docker compose down

# 2. Create the attachments host directory (deploy/run.sh does this too, and
#    makes it a noexec mount; see "Attachments volume" above).
export ATTACHMENTS_HOST_DIR="$PWD/deploy/attachments"
mkdir -p "$ATTACHMENTS_HOST_DIR"

# 3. Copy attachments uploaded before the upgrade out of the SQLite volume.
#    Skip it if you never uploaded one. The copy runs as root; the app's
#    entrypoint hands the files to `bun` on the next start.
docker compose run --rm --no-deps -u root --entrypoint sh app \
  -c 'if [ -d /app/data/attachments ]; then cp -a /app/data/attachments/. /app/attachments/; fi'

# 4. Start the stack. No chown of the existing volumes is needed.
bash deploy/run.sh -d

# 5. After you have opened an old attachment in the UI, remove the old copy.
docker compose exec -u root app rm -rf /app/data/attachments
```

Verify: `docker compose exec app sh -c 'grep ^Uid /proc/1/status; grep " /app/attachments " /proc/mounts'` prints `Uid: 1000 ...` (the server, PID 1, is not root) and a mount line containing `noexec,nosuid,nodev` (if the mount is not noexec, the container does not start). A bare `docker run` of the app image needs no step: the entrypoint repairs ownership of an old volume itself.

## Connect an MCP client (OAuth)

Point an MCP client (Claude Desktop, Claude Code, Cursor, VS Code) at the server URL (e.g. `https://your-domain/mcp`). The client performs the standard MCP OAuth flow automatically:

1. Calls `/mcp`, gets `401` + the Protected Resource Metadata URL.
2. Discovers the Authorization Server, runs the browser **authorize → consent → token** flow (PKCE).
3. Retries `/mcp` with the bearer token.

No API keys or copied cookies required.

## Configuration

| Variable | Description |
|---|---|
| `DATABASE_URL` | SQLite file — the same `data/app.db` the app uses (e.g. `file:/abs/path/data/app.db`). |
| `MCP_LISTEN_ADDR` | Listen address (default `127.0.0.1:3011`). |
| `OAUTH_ISSUER` | Public issuer URL of the Authorization Server; validated in the token `iss` claim. |
| `MCP_RESOURCE_URI` | Canonical public URI of this server (e.g. `https://your-domain/mcp`); the expected token `aud`. |
| `OAUTH_JWKS_URL` | Optional — fetch JWKS from an internal address while `OAUTH_ISSUER` stays public (reverse-proxy / split-horizon). Defaults to `{issuer}/.well-known/jwks.json`. |
| `LIZ_SOCKET_URL` | Collaboration Socket.IO server URL (write path), e.g. `ws://localhost:3010`. |
| `MCP_CLIENT_ID` / `MCP_CLIENT_SECRET` | Confidential-client credentials used to mint collaboration tokens from the AS (`MCP_CLIENT_ID` defaults to `mcp-server`). The secret needs at least 32 characters (`openssl rand -hex 32`), the same value as on the app; the server does not start with a shorter one. |
| `COLLAB_TOKEN_URL` / `COLLAB_RESOURCE_URI` | AS collab-token endpoint and the collaboration token audience. |
| `LIZ_ISSUE_BOARD_API_URL` | App route for the issue board tools (default `http://localhost:3000/api/issue-boards`). |
| `LIZ_CANVAS_BOARD_API_URL` | App route for canvas board create / rename / delete (default `http://localhost:3000/api/canvas-boards`). Only the three `*_canvas_board` tools use it. |
| `LIZ_CANVAS_ASSET_API_URL` | App route for canvas image upload (default `http://localhost:3000/api/canvas-assets`). Only `add_canvas_image` uses it. The app must carry the Bearer upload; deploy the app before this server. |
| `LIZ_IMAGE_FETCH_ALLOW_PRIVATE` | Set to `1` to let `add_canvas_image` fetch a `url` from private, loopback or link-local addresses. Off by default; only the e2e compose override sets it. Never set it in production. |
| `LIZ_MCP_LIFECYCLE_API_URL` | App route for project, folder and ER whiteboard create / update / delete (default `http://localhost:3000/api/mcp-lifecycle`). The nine `*_project`, `*_folder` and `*_whiteboard` lifecycle tools use it. The app must carry this route; deploy the app before this server. |
| `LIZ_RENDER_CDP_URL`, `LIZ_RENDER_APP_URL`, `LIZ_RENDER_TOKEN_URL` | Board image tools; see [Board images](#board-images). |
| `LIZ_MCP_TABLE_REFERENCE_API_URL` | App route for cross-file table references (default `http://localhost:3000/api/table-references`). The four `*_table_reference` tools use it. The app must carry this route; deploy the app before this server. |
| `MCP_DEV_AUTH`, `MCP_DEV_STUB_TOKEN`, `MCP_DEV_USER_ID` | **Dev only** — enable the stub verifier. Never set in production. |

A password reset in the app ends every access token issued before it, and revoking one app in the app's Settings > Connections ends the access tokens that app holds for that account. The next request is answered 401 and the client signs in again; other apps and other accounts are not affected. The server reads `User.tokenVersion` and the `OauthAppVersion` table from `DATABASE_URL` on every request, and again right before a tool runs, and compares them with the token's `token_version`, `app_key` and `app_version` claims; a read that fails refuses the request as a server error, so the client keeps its login. Both sides need this version: against an app database without the column or the table nothing is compared for it, and an older MCP server does not check, so in either mix a token already issued works until it expires.

Roll back the app and this server together. An app from before token versions writes none into its tokens, while the column stays in the database, so this server would refuse every token of an account that has reset its password since the upgrade, and signing in again would not help.

## Project layout

```
cmd/mcp/main.go        # entrypoint: HTTP transport, OAuth wiring, tool registration
internal/auth          # OAuth Resource Server: JWKS verifier, per-request identity, project scoping
internal/db            # SQLite connection (database/sql + modernc.org/sqlite, no cgo)
internal/data          # raw-SQL read layer
internal/socket        # Socket.IO write path (canvas + ER element writes)
internal/collabtoken   # collab-audience JWT client, shared by the socket and HTTP paths
internal/appapi        # HTTP client for the app's canvas-board route (board lifecycle)
internal/tools         # MCP tool handlers (ER + canvas); tools.ToolCount is the tool-surface size
internal/errors        # error taxonomy + token redaction
internal/{positioning,schema,summary}  # helpers
```

## Testing

```bash
make test              # unit tests (no database required)

# Integration tests against a real SQLite database:
make test-integration DATABASE_URL=file:/abs/path/to/liz-whiteboard/data/app.db
```

## License

[MIT](LICENSE) © LizardLiang

---

**Keywords:** Model Context Protocol server, MCP server Go, MCP server example, OAuth 2.1 resource server, JWKS, PKCE, RFC 9728, RFC 8707, AI database design, ER diagram MCP, SQL schema MCP tools, Claude MCP server, Cursor MCP, Claude Code, Socket.IO, SQLite, modernc, self-hosted MCP, streamable HTTP MCP.
