# 07 — Folder sync: Tailscale (own computer) and Google Drive

Date: 2026-12-10. Scope: Iconiq session folders (`session.json`, `transcript.jsonl`,
`notes.json`, `media/` with PNGs and an MP4, plus readable exports) synced **one-way,
phone → destination**, from a sideloaded iOS 17+ app on a free Apple ID. No third-party
Swift package other than FluidAudio. Items that could not be verified from a primary
source are marked **unverified**.

## Recommendation first

**A. Own computer over Tailscale — `tailscale serve` (HTTPS) in front of
`rclone serve webdav` on Windows, driven from the app over WebDAV.**
Rclone serves a folder on `127.0.0.1:8080` with a username/password; Tailscale Serve
terminates TLS with a real certificate for `https://<machine>.<tailnet>.ts.net` and
proxies to it. That removes the App Transport Security (ATS) gamble for plain HTTP to
Taildrive's `100.100.100.100:8080`, needs no policy-file surgery beyond enabling HTTPS,
and the app talks ordinary HTTPS/WebDAV through `URLSession` (including background
uploads). Taildrive is the quickest thing to *try by hand* in the Files app, but it is
still **alpha**, is plain HTTP, and gating it needs `drive:share`/`drive:access`
nodeAttrs plus `tailscale.com/cap/drive` grants — see comparison below. Treat
Taildrive as a manual fallback, not the v1 sync engine.

**B. Google Drive — hand-rolled OAuth 2.0 + PKCE in `ASWebAuthenticationSession`,
scope `https://www.googleapis.com/auth/drive.file` only, REST calls with
`Authorization: Bearer`, resumable uploads for large files.** No Google SDK. The
maintainer owns one published Google Cloud OAuth client (public client, no secret);
each user signs in with their own Google account. `drive.file` is non-sensitive, so it
avoids Google's restricted-scope verification and the annual security assessment that
the full `drive` scope would trigger. The Files-app folder picker is **not** a
substitute: third-party providers such as Google Drive reportedly grey out folder
selection or fail after picking — **unverified on a current device**, so v1 must not
depend on it.

Both routes implement one `SyncDestination` protocol (Part C). WebDAV covers A;
Google Drive covers B. The picker idea survives only as an optional manual-export
affordance.

---

## Part A — Tailscale options compared

### A1. Taildrive (built-in WebDAV at `100.100.100.100:8080`)

Verified from Tailscale's own docs (`/docs/features/taildrive`, last validated
2026-01-05):

- **Status: alpha.** "Taildrive is currently in alpha." Server component exists on
  **Linux, macOS and Windows** devices; share names are lowercase `a-z`, `_`, `()`,
  spaces only. Windows sharing is CLI-only: `tailscale drive share <name> <path>`
  (PowerShell). Since client 1.64.0 the server runs at `100.100.100.100:8080` while
  Tailscale is connected; a share's path is `/<tailnet>/<machine>/<share>`.
- **iOS can reach shares; iOS cannot host them.** Docs: "Taildrive is available as a
  location in the Files app… read and write to the shared folders from any app that
  integrates with the iOS Files app" (subject to grants). Sharing *from* iOS is not
  supported. So the iOS Tailscale app (its File Provider extension) does expose
  Windows-hosted shares to other apps through the Files UI — but an app cannot
  programmatically `PUT` to a File Provider location in the background; the app would
  have to speak WebDAV to `http://100.100.100.100:8080` itself (see ATS below).
- **ACL attributes required.** An Owner/Admin/Network-admin must edit the tailnet
  policy file: `nodeAttrs` with `drive:share` (device may share) and `drive:access`
  (device may access), plus a grant with app `tailscale.com/cap/drive` carrying
  `"shares": [...]` and `"access": "ro"|"rw"`. Example minimal rw grant for own
  devices: `src: ["autogroup:member"]`, `dst: ["autogroup:self"]`, shares as needed.
- **Limitations:** a device shared *into* the tailnet cannot access Taildrive; an
  rclone client ≤1.64.2 needs `--inplace` (fixed by 1.65.x); Windows' built-in WebDAV
  client caps files at 50 MB unless `FileSizeLimitInBytes` is raised to 4294967295 in
  the registry (relevant only if mapping it as a Windows drive, not for Iconiq).
- **Authentication:** none at the WebDAV layer — Taildrive ignores username/password
  and authorises by Tailscale identity and the grants above. Any device/process that
  can reach `100.100.100.100:8080` with a permitted identity gets exactly what the
  grant says.
- **Transport:** plain HTTP, but inside WireGuard, so encrypted on the wire. Apple
  doesn't care about WireGuard; ATS sees cleartext HTTP (below).
- **Setup effort for a non-expert:** low-medium — policy JSON editing is the hard
  part; the share command itself is one line. Risk: alpha feature may change its
  policy shape; a wrong grant silently hides shares.

### A2. Taildrop

- Docs (`/docs/features/taildrop`): on iOS you send by "the Share menu. Choose
  Tailscale and tap the device". Nothing in the docs describes a programmatic API for
  another app to send files automatically; the flow is the system share sheet, one
  user act at a time. **No documented API found — treated as share-sheet-only;
  "no API exists" is unverified in the strict sense, but no primary source offers
  one.** Unsuitable for automatic background sync of a whole session folder.
- Also limited to your own devices (not tagged/shared devices).

### A3. WebDAV / SFTP / SMB server on Windows over the tailnet

| Server | Windows setup | Reachable from iOS app code? |
|---|---|---|
| **WebDAV via rclone** (`rclone serve webdav`) | Download `rclone.exe`, one command (below). Default binds `127.0.0.1:8080`, serves with **no login unless `--user/--pass` or `--htpasswd` is set**. | **Yes** — plain HTTP verbs over `URLSession`. |
| **Windows built-in SMB share** | Share a folder in Explorer; reachable over tailnet by MagicDNS name or `100.x` IP. The Files app can connect to SMB servers manually. | **No** — iOS has no SMB client API usable from `URLSession`; writing an SMB client is out of scope and would need a third-party library (not allowed). Manual Files-app use only. |
| **SFTP via built-in OpenSSH Server** (Windows 10 1809+ optional feature) | Settings → Optional features → OpenSSH Server; start `sshd`. | **No** (same reason: no stdlib SFTP in `URLSession`/Network.framework; needs a third-party package). |

WebDAV is the only one of the three that fits "no third-party Swift packages" and
background `URLSession`.

### A4. `tailscale serve` HTTPS in front of rclone WebDAV  ← recommended

Verified from `/docs/features/tailscale-serve` (validated 2026-01-20):

- Serve routes tailnet traffic to a local service, e.g. `tailscale serve 3000` →
  `https://<device>.<tailnet>.ts.net` → `http://127.0.0.1:3000`. It **requires HTTPS
  certificates enabled in the tailnet**; the CLI prompts through a web consent page to
  enable them. Certificates are Let's Encrypt certificates for the `*.ts.net` MagicDNS
  name, provisioned/renewed by Tailscale — no cert files to manage on Windows.
- **Name/certificate constraint:** Serve DNS names are restricted to the tailnet's own
  domain (`device-name.tailnet-name.ts.net`). That is fine for Iconiq: the app is
  configured with that one HTTPS URL.
- **Authentication is not provided by Serve itself.** Serve adds identity headers
  (`Tailscale-User-Login` etc.) and strips spoofed ones, but rclone does not check
  them by default; Serve's docs warn the backend should listen on localhost only.
  So: keep rclone bound to `127.0.0.1` **and** set `--user`/`--pass` (Basic auth
  inside the TLS tunnel that Serve terminates). Anyone on the tailnet can *reach* the
  URL; only the password can write. Tailnet ACLs can additionally restrict who can
  reach the Serve port.
- Serving a *port* does not require root/admin (serving files/directories does);
  proxying to `127.0.0.1:8080` is a port proxy, so a normal user shell suffices —
  **unverified on Windows specifically**, listed as port-forwarding in the docs.
- rclone side (primary source, rclone.org `rclone serve webdav`): `--addr` default
  `127.0.0.1:8080`; `--user`/`--pass` for a single login or `--htpasswd` (bcrypt
  recommended); `--read-only` exists if ever wanted; warns that an unauthenticated
  server is reachable by any local process/DNS-rebinding, hence `--user/--pass`.
  Note rclone's page also notes Windows' *own* WebDAV client refuses Basic auth over
  plain HTTP unless a registry key is changed — irrelevant to Iconiq, relevant only
  if the user maps the share in Explorer.
- **Setup effort:** medium — install rclone, one serve command with a password,
  one `tailscale serve --bg …` command, make both survive reboot (A-setup below).
  More moving parts than Taildrive, but every part is stable/documented and the app
  side is boring HTTPS.

### A5. Embedding tsnet / libtailscale in the app

- `tailscale/libtailscale` (BSD-3-Clause) is a C library wrapping Go `tsnet`
  ("embed Tailscale into a process… entirely from userspace"); the Swift wrapper
  `TailscaleKit` lives in the same repo (`swift/`, built with `make ios` /
  `make ios-fat` into an xcframework). Go `tsnet` uses a userspace (gVisor) TCP/IP
  stack — see Tailscale's `/docs/features/tsnet`.
- **Network Extension:** a userspace tsnet node needs **no** `NEPacketTunnelProvider`
  and no NetworkExtension entitlement — that is the point of the library, and it is
  how third-party reference implementations describe it. This matters because a free
  Apple ID sideload cannot get the Network Extension entitlement (packet-tunnel
  apps need a paid account / special entitlement; sideloaders strip it), and Iconiq
  v1 has no extensions anyway (each extension costs a free-account App ID).
- **Size:** one independent write-up reports adding ~70 MB to an app repo
  (**unverified** — no official size figure found in the primary repo). Go runtime +
  netstack make "small" unlikely; Iconiq's goal 2 is "stay light".
- **Licence:** BSD-3-Clause — permissive, no problem legally.
- **Why still rejected for v1:** (1) it is a bundled binary framework, against the
  project's "no third-party Swift packages other than FluidAudio" rule in spirit;
  (2) released `TailscaleKit.xcframework` builds have reported App Store upload
  rejections (tailscale/tailscale#20992) — irrelevant for sideloading but a sign of
  immaturity; (3) the embedded node is a *new device* on the tailnet needing its own
  interactive auth/state, which must survive sideload re-signing (new bundle ID /
  data container) — **unverified** how state is stored across re-signs; (4) it would
  only replace the Tailscale *app's* VPN for this app's own sockets, while the user
  already runs the Tailscale app. Revisit only if "no Tailscale app installed" ever
  becomes a requirement.

### ATS rules (Apple primary documentation)

From Apple's `NSAllowsLocalNetworking` documentation:

> "The `NSAllowsLocalNetworking` key controls whether App Transport Security (ATS)
> allows your app to connect to unqualified domains, `.local` domains, and IP
> addresses… In iOS 17, iPadOS 17, and macOS 14, ATS no longer allows connections to
> IP addresses by default. **Add individual IP addresses and classless inter-domain
> routing (CIDR) ranges in the `NSExceptionDomains` dictionary.**"

Consequences for Iconiq (iOS 17 minimum):

- **`https://<machine>.<tailnet>.ts.net`** — valid public CA certificate (Serve) →
  ATS is satisfied with **no exceptions at all**. This is the clean path.
- **`http://100.100.100.100:8080` (Taildrive)** — a bare IP literal in the CGNAT
  range `100.64.0.0/10`. `NSAllowsLocalNetworking` covers RFC1918/`.local`/link-local
  notions of "local", **not** `100.64.0.0/10`, and a `ts.net` domain exception does
  not match a bare IP. The documented fix is an `NSExceptionDomains` entry for the
  individual IP (`100.100.100.100`) with `NSExceptionAllowsInsecureHTTPLoads`. Field
  reports conflict on whether a `100.64.0.0/10` CIDR entry actually matches on
  iOS 17+ (**unverified** — conflicting third-party reports; the fixed Taildrive IP
  `100.100.100.100` can be entered individually, which Apple explicitly lists as
  supported). Even then, every other cleartext destination stays blocked, which is
  desirable.
- Never ship `NSAllowsArbitraryLoads` for this.

### Background uploads while locked, through the Tailscale VPN

Apple's `URLSessionConfiguration.background(withIdentifier:)` documentation: the
configuration "causes the system to perform upload and download tasks in a separate
process"; tasks continue while the app is suspended/terminated, and the system
relaunches the app via `application(_:handleEventsForBackgroundURLSession:…)`. So a
background upload task is executed by the system daemon (`nsurlsessiond`) using the
system network stack — if the Tailscale app's packet tunnel is up (user turned it on,
or On Demand rules connect it), the daemon's traffic to `100.x`/`*.ts.net` routes
into the tunnel like any other system traffic. Caveats, all **unverified on a real
device** (no device testing was possible in this research): whether On Demand keeps
the tunnel up on the user's home Wi-Fi (Tailscale's On Demand policy can suspend the
VPN on trusted SSIDs), and whether a *sideloaded* app's background session behaves
identically. Design must therefore treat "tailnet unreachable" as a normal retryable
failure, never as data loss, and must re-create the background session with the same
fixed identifier (a literal string, *not* derived from the bundle ID, so re-signing
does not orphan tasks).

Session files use `completeUntilFirstUserAuthentication` protection (per
ARCHITECTURE.md), so after the phone's first unlock the system daemon can read them
for a background upload while the screen is locked.

### Comparison table — Part A

| Option | Auto (no share sheet)? | iOS app can use it? | Auth | HTTPS/cert | ATS exception needed? | Windows effort | Maturity |
|---|---|---|---|---|---|---|---|
| Taildrive WebDAV | Yes (app speaks WebDAV) | Yes, via `http://100.100.100.100:8080`; Files-app location also exists | Tailnet identity + grants; no password | HTTP only (inside WireGuard) | **Yes** — IP exception for `100.100.100.100` | Low–med (policy JSON + 1 CLI cmd) | **Alpha** |
| Taildrop | **No** — share sheet only | Manual share only | Tailnet identity | WireGuard | n/a | None | GA for manual sending |
| SMB on Windows | Would be, if an SMB client existed | No stdlib client | Windows account | SMB encryption optional | n/a | Low | GA, wrong tool |
| SFTP (OpenSSH Server) | Would be, if an SFTP client existed | No stdlib client | Windows account / key | SSH | n/a | Low–med | GA, wrong tool |
| **`tailscale serve` + rclone WebDAV** | **Yes** | **Yes — HTTPS WebDAV** | **rclone user/pass** (+ tailnet ACL) | **Real cert for `*.ts.net`** | **No** | Medium | Both GA |
| Embedded tsnet/libtailscale | Yes | Yes (own sockets only) | New tailnet device auth | n/a (own stack) | No (not URLSession to IP) | n/a (in-app) | Experimental; ~70 MB claim **unverified**; breaks no-third-party-package rule |

---

## Part B — Google Drive

### Minimum OAuth flow, no Google SDK

Google's native-app documentation ("OAuth 2.0 for Mobile & Desktop Apps" /
`identity/protocols/oauth2/native-app`) and "Access Google APIs in an iOS app"
define the shape; everything below is doable with `ASWebAuthenticationSession` +
`URLSession` + CryptoKit (SHA-256 for PKCE):

1. **Client type.** Google offers an **iOS** OAuth client (created with your bundle
   ID; docs: "Enter the bundle identifier for your app… Add the reversed client ID
   URL scheme … to your app's Info.plist") and a **Desktop app** client (a public
   client that cannot keep secrets; must use PKCE). For sideloading the distinction
   matters:
   - The redirect that returns the code to `ASWebAuthenticationSession` is the
     **reversed-client-ID scheme** `com.googleusercontent.apps.<client-id-digits>:…`
     (Google docs give exactly this form). That string is derived from the *client
     ID*, not the bundle ID, so a sideloader rewriting the bundle ID does not break
     the callback — provided the scheme is registered in the sideloaded app's
     Info.plist and `ASWebAuthenticationSession` is given that callback URL scheme.
   - Whether Google *validates bundle ID at token exchange* for an iOS client when
     the installed bundle ID differs from the registered one: **unverified** — no
     primary doc found states an enforcement check outside App Check (which the iOS
     client page ties to bundle-ID immutability). **Mitigation:** ship the client ID
     as a configurable string and default to a **Desktop-app client ID** (no bundle
     ID is registered for such clients at all), so there is nothing to mismatch.
     Whether a Desktop-type client is accepted by Google's iOS flow with
     `ASWebAuthenticationSession` is the common AppAuth pattern but is **unverified**
     against a primary Google page for iOS specifically — test once on device before
     committing (see Risks).
2. **PKCE (required in practice).** Generate a 43–128-char random `code_verifier`,
   `code_challenge = BASE64URL(SHA256(verifier))`, S256. Google: "Desktop apps are
   public clients and cannot keep secrets confidential. Always use PKCE."
3. **Authorize.** Open
   `https://accounts.google.com/o/oauth2/v2/auth?client_id=…&redirect_uri=com.googleusercontent.apps.<id>:/oauth2redirect&response_type=code&scope=https://www.googleapis.com/auth/drive.file&access_type=offline&prompt=consent&state=<random>&code_challenge=…&code_challenge_method=S256`
   in `ASWebAuthenticationSession`. `prompt=consent` guarantees a refresh token on
   (re-)consent. Never use `WKWebView` (Google returns `disallowed_useragent`).
4. **Exchange.** `POST https://oauth2.googleapis.com/token` (form-encoded):
   `grant_type=authorization_code`, `code`, `code_verifier`, `client_id`,
   `redirect_uri` (and `client_secret` only for confidential client types — iOS/
   Desktop public clients omit it). Response: `access_token` (short-lived, ~1 h),
   `refresh_token`, `expires_in`, granted `scope` — verify `drive.file` is in it.
5. **Refresh.** `POST /token` with `grant_type=refresh_token&refresh_token=…&
   client_id=…`. Store the refresh token in the Keychain
   (`…AfterFirstUnlockThisDeviceOnly`); access tokens can live in memory.
6. **Redirect mismatch error** is `redirect_uri_mismatch` — the value must exactly
   match a registered one for that client.

**Who owns the client ID for a public open-source app?** The publisher (project
maintainer/org) owns the Google Cloud project and publishes the consent screen; end
users just sign in — the client ID is not a secret for public clients (PKCE replaces
the secret). For sideloaded builds add a settings field "Use your own Google client
ID" so a user whose re-sign changed anything can paste their own — this also covers
the unverified bundle-ID question without code changes.

### Scope: `drive.file` and its verification rules

Google's "Choose Google Drive API scopes" page classifies:

- `https://www.googleapis.com/auth/drive.file` — **non-sensitive**: "Create new
  Drive files, or modify existing files, that you open with an app or that the user
  shares with an app…" Non-sensitive ⇒ only *basic* OAuth app verification.
- `drive`, `drive.readonly`, `drive.metadata.readonly`, … — **restricted**: wide
  access; requires restricted-scope verification **and a security assessment**
  (CASA) if data is stored/transmitted by servers, plus category qualification
  (backup/sync is a qualifying category, but it is the heavyweight path).

`drive.file` is sufficient for Iconiq because the app only ever touches files and
folders **it creates itself** (a single `Iconiq` folder, session subfolders, files
inside them). It works with all Drive REST resources; the limitation is corpus, not
capability: `files.list` only returns files the app created or the user opened with
it. That is exactly our case. Plan for one basic-verification submission (app name,
support email, scope justification, demo video) and an "unverified app" warning
until it clears; do **not** request any broader scope "just in case".

### Testing-mode 7-day refresh-token expiry

Primary statement (Google OAuth docs / consent-screen help): an External-type app
with publishing status **Testing** is issued refresh tokens expiring in **7 days**
(unless only `name`/`email`/`profile` scopes are requested). Test-user authorisations
also expire after 7 days and Testing caps test users (100 — **unverified** exact cap
from a primary page in this pass). **Fix:** set publishing status to **In production**
*before* users consent — publishing status is separate from verification: a published
but unverified `drive.file` app gets normal-lifetime refresh tokens plus a warning
screen. Tokens minted while Testing still die on schedule, so re-consent after
publishing. The app must still handle `invalid_grant` on refresh by sending the user
through consent again.

### Drive operations needed

- **Find-or-create one folder:** `GET /drive/v3/files?q=name='Iconiq' and
  mimeType='application/vnd.google-apps.folder' and trashed=false&spaces=drive&
  fields=files(id,name)`; create with `POST /drive/v3/files?fields=id` body
  `{"name":"Iconiq","mimeType":"application/vnd.google-apps.folder"}` if absent.
  Persist the folder ID locally; re-resolve if a call 404s. (With `drive.file` the
  app sees its own created files, so this works.)
- **Per-session folder:** same find-or-create with `parents=['<iconiqFolderId>']`
  and session UUID in the name (`<session-uuid>`), or put the UUID in
  `appProperties` and query `appProperties has key='iconiqSession'`. Name+parent is
  enough given one-way sync from one phone.
- **Update without duplicates:** never blind-create. Each sync first lists the
  session folder (`q="'<folderId>' in parents and trashed=false"`, paginate with
  `pageToken`, `pageSize` up to 1000) building name→fileId (and `md5Checksum`/
  `sha256Checksum` where present, else compare size + our manifest hash stored in
  `appProperties.iconiqSha256`). Existing name ⇒ `PATCH /upload/drive/v3/files/<id>?uploadType=resumable`
  (update in place, same file ID). New name ⇒ create. Deletions are never sent.
- **Resumable uploads (Google primary docs, "Upload file data"):** ≤5 MB simple or
  multipart; **>5 MB or interruption-prone ⇒ resumable**: `POST
  /upload/drive/v3/files?uploadType=resumable` with JSON metadata +
  `X-Upload-Content-Type`/`X-Upload-Content-Length` → `Location` session URI (save
  it; **expires after one week**) → `PUT` the file (or chunks in multiples of
  256 KB, `Content-Range: bytes a-b/total`; `308` = resume incomplete, read `Range`
  header; empty `PUT` with `Content-Range: bytes */total` queries status; `404` on
  status query = restart). Outer request to update uses `PATCH`, chunk requests use
  `PUT`. Session URIs can be pre-generated IDs (`files.generateIds`) so a retry after
  an indeterminate failure returns `409` instead of duplicating — supported for
  regular files/folders, which covers Iconiq.
- **Background `URLSession` fit:** initiate the resumable session with an ephemeral
  session (needs the `Location` header), then upload bytes with a **background**
  upload task. Caveat: the access token is baked into the request at creation; if
  the system defers the task beyond token expiry (~1 h), Google returns 401 and the
  app must restart that file's upload with a fresh token/session. Acceptable: sync
  starts uploads promptly; the 1-week session URI is a resume mechanism, not a
  scheduling one.
- **Quotas (Google "Drive API quotas", current page):** quota *units* per minute —
  1,000,000 per project, 325,000 per user-per-project; per-method: read 5, **list
  100**, edit (create/update) 50, download 200. One user syncing a handful of files
  is noise against this. Google is mid-transition (Standard/Scaled tiers, new
  counting from 2026–2027) — re-check before release; treat numbers as **unverified
  long-term**. Also: 750 GB/day upload per user, 5 TB max file — non-issues here.
  Honour `403 userRateLimitExceeded`/`429` with exponential backoff.

### The Files picker shortcut — checked, do not rely on it

Apple's "Providing access to directories" says: "In iOS 13, users can select a
directory from any of the available file providers using a
`UIDocumentPickerViewController`. The document picker returns a security-scoped URL…"
which can be bookmarked (`bookmarkData(options:includingResourceValuesForKeys:relativeTo:)`)
and re-opened later with `startAccessingSecurityScopedResource()`.

But availability ≠ usability:

- **Google Drive folder via picker:** a current (Oct 2026) app-developer issue
  reports third-party providers (Dropbox, OneDrive, **Google Drive**, Box) either
  grey out folder selection in the picker or fail with "Cannot access folder",
  because they don't materialise a bookmarkable folder URL (legacy
  `NSFileProviderExtension` file-by-file model). A Google support thread likewise
  instructs treating Drive via picker + `NSFileCoordinator` and reports update
  visibility quirks. **Verdict: folder-picking a Google Drive folder today is
  unverified-to-unlikely; picking individual files works. Do not build v1 sync on
  it.** Even if a folder URL is returned, the provider drives materialisation —
  background writes of many files, atomic renames, and "is my write durable?"
  behaviour are provider-defined and **unverified**; plus the user must be present
  for the pick.
- **SMB share via picker:** the Files app itself connects to SMB servers
  ("Connect to Server"), and SMB is a first-party provider, so a picked SMB folder
  is more plausible than a third-party cloud folder — but whether its security-scoped
  bookmark persists across re-signs/reboots and enumerates for unattended sync is
  **unverified**. It also still requires the user to have connected the server in
  Files first. Picker = optional manual export target, never the automatic engine.

---

## Part C — Swift design

One protocol in `IconiqCore` (per ARCHITECTURE.md module rules), two implementations
in a sync module depending only on Core + Foundation. No third-party packages.

```swift
// IconiqCore/Contracts — frozen surface (new types Sendable, Swift 5 mode)

public struct SyncFile: Sendable, Codable {
    public var relativePath: String      // e.g. "media/video.mp4", "notes.md"
    public var size: Int64
    public var sha256Hex: String         // content hash — the source of truth
    public var mimeType: String
}

public struct SyncManifestEntry: Sendable, Codable {
    public var path: String
    public var sha256Hex: String
    public var size: Int64
    public var remoteID: String?         // WebDAV: final URL; Drive: file ID
    public var syncedVersion: Int        // bumped when local content changes
}

public enum SyncError: Error, Sendable {
    case unreachable, unauthorized, rateLimited(retryAfter: TimeInterval?)
    case conflict(path: String), invalidResponse(Int)
}

public protocol SyncDestination: Sendable {
    var id: String { get }               // stable, NOT bundle-ID-derived
    /// Remote name -> hash map for one session folder. Empty if folder absent.
    func remoteHashes(sessionID: String) async throws -> [String: String]
    /// Upload one file atomically. `localURL` is read by us; implementations
    /// must not assume the file stays still after the call starts.
    func upload(sessionID: String, file: SyncFile, localURL: URL) async throws
    /// Read back remote state (idempotent; used for verification & resume).
    func probe() async throws -> Bool    // credentials + reachability OK?
}
```

Sync engine (foreground coordinator):

1. **Plan:** walk the session folder; compute SHA-256 per file (streaming, bounded
   memory); generate readable exports if stale — `notes.md` (Markdown from
   `notes.json`), `transcript.txt` (from `transcript.jsonl`, settled segments only).
   Exports are ordinary files in the manifest; raw JSON always included.
2. **Diff:** load local manifest (`<session>/.iconiq-sync.json`, also uploaded) +
   `remoteHashes`. Upload only files whose hash differs remotely. **Deletion rule:**
   a local path missing from disk is simply skipped — remote copies are never
   deleted by sync (tombstones recorded locally only).
3. **Upload order:** small text/JSON first, images, video last — a torn sync still
   leaves a readable session remotely. Per destination, one file at a time in v1
   (simpler resume bookkeeping; bandwidth is not the constraint).
4. **Retries:** transient errors (5xx, 403-rate-limit, 429, URLError network):
   exponential backoff 1 s → 2 s → 4 s … cap 60 s, honour `Retry-After`, jitter;
   give up after ~8 attempts and leave the file pending for the next sync trigger.
   401 on WebDAV ⇒ stop (bad password). 401 on Drive ⇒ one token refresh, then stop
   if still failing; `invalid_grant` ⇒ prompt re-consent.
5. **Wi-Fi-only option:** a `NWPathMonitor` gate checked before *starting* each file;
   plus `URLSessionConfiguration.allowsExpensiveNetworkConnection = false` where
   available. Background tasks started while on Wi-Fi may finish on cellular if the
   network changes mid-flight — acceptable, documented in UI copy.
6. **Background behaviour:** WebDAV `PUT`s and Drive byte-uploads run on a
   `URLSessionConfiguration.background(withIdentifier: "org.iconiq.sync")` session
   (fixed literal identifier). Drive session-initiation and all metadata calls run
   on an ephemeral session (need response headers/bodies and fresh tokens).
   `application(_:handleEventsForBackgroundURLSession:completionHandler:)` recreates
   the session and drains completion callbacks into the manifest. Foreground sync
   uses the same code path with the ephemeral session for immediacy.
7. **Conflict rule (v1, one-way):** phone is authoritative for content it uploads.
   If remote hash ≠ local hash for a path, overwrite remotely (WebDAV `MOVE` over;
   Drive `PATCH` update) — *unless* the remote file is newer than our last-uploaded
   version **and** its hash matches neither our previous nor current local hash
   (someone edited the remote copy): then upload under a suffixed name
   (`notes.json` → `notes (phone 2026-12-10 14-03).json`) and surface a conflict
   notice. Deletions never propagate in either direction.
8. **Atomic remote writes:** WebDAV — `PUT <path>.part-<uuid>` then `MOVE` (with
   `Overwrite: T`) to the final path; fall back to direct `PUT` if `MOVE` fails
   (**unverified** whether Taildrive/rclone-VFS honour `MOVE` with overwrite in all
   cases; rclone's VFS layer supports rename semantics, Taildrive docs don't say —
   the fallback keeps correctness at the cost of a visible torn window). Drive —
   resumable `PATCH` update replaces content server-side; new files appear only on
   completion. Manifest is written **last**, after all files verify.
9. **Verification:** after upload, re-fetch remote hashes (Drive: `files.get`
   `md5Checksum`/`sha256Checksum`/`size`; WebDAV: `HEAD`/`PROPFIND` `getcontentlength`
   + our stored hash in a sidecar manifest) and only then mark entries synced.
   WebDAV has no server-side content hash we can rely on (**unverified** for
   Taildrive; rclone can send `--etag-hash`), so verification there is
   size + manifest round-trip + optional `GET` byte-compare for small files.
10. **Secrets in Keychain:** generic-password items,
    `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`: WebDAV password, Google
    refresh token, (client ID is *not* secret but may be stored alongside).
    Never logged, never in files, never in the manifest. `AfterFirstUnlock` (not
    `WhenUnlocked`) so background uploads after first unlock can read them.

### Real request examples

WebDAV (via `tailscale serve`, Basic auth over TLS):

```http
MKCOL https://<machine>.<tailnet>.ts.net/<session-uuid>/media HTTP/1.1
Authorization: Basic <base64 user:password>

PUT https://<machine>.<tailnet>.ts.net/<session-uuid>/media/video.mp4.part-9F3A HTTP/1.1
Authorization: Basic <base64 user:password>
Content-Type: video/mp4
Content-Length: 184210233

MOVE https://<machine>.<tailnet>.ts.net/<session-uuid>/media/video.mp4.part-9F3A HTTP/1.1
Destination: https://<machine>.<tailnet>.ts.net/<session-uuid>/media/video.mp4
Overwrite: T
```

Google Drive (resumable update of an existing file):

```http
PATCH https://www.googleapis.com/upload/drive/v3/files/<fileId>?uploadType=resumable&fields=id,size,md5Checksum HTTP/1.1
Authorization: Bearer <access_token>
Content-Type: application/json; charset=UTF-8
X-Upload-Content-Type: video/mp4
X-Upload-Content-Length: 184210233

{"name":"video.mp4","parents":["<sessionFolderId>"],"appProperties":{"iconiqSha256":"<hex>"}}

HTTP/1.1 200 OK
Location: https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&upload_id=<session>

PUT <session-uri> HTTP/1.1
Content-Length: 184210233
Content-Type: video/mp4
<file bytes>
# interruption → PUT <session-uri> with "Content-Range: bytes */184210233", empty body:
# 308 + Range: bytes=0-4194303  ⇒  resume from byte 4194304
```

Find-or-create folder listing:

```http
GET https://www.googleapis.com/drive/v3/files?q=name%3D'Iconiq'%20and%20mimeType%3D'application%2Fvnd.google-apps.folder'%20and%20trashed%3Dfalse&spaces=drive&fields=files(id,name) HTTP/1.1
Authorization: Bearer <access_token>
```

### What two-way sync would add

Risk: a remote deletion/edit (or a buggy client) could destroy the only other copy —
the opposite of goal 1 ("never lose a recording"). Work: change tracking
(Drive `changes.list` tokens / WebDAV `sync-token` — support **unverified** on
Taildrive and rclone), three-way merge for `notes.json` and append-merge for
`transcript.jsonl` (event ids help, but notes patches can genuinely conflict),
lock/lease semantics so phone and computer don't overwrite each other, resurrection
rules for files deleted on one side, and a much larger test matrix. Defer until
one-way sync has proven itself; the manifest/hash design above is the prerequisite
either way.

---

## Exact setup steps (Windows 10 user)

### A. Computer sync (Serve + rclone) — recommended

1. In the Tailscale admin console → **DNS** page: enable **MagicDNS** and **HTTPS
   certificates** for the tailnet.
2. On the phone: install/open the Tailscale app, sign in to the same tailnet, turn
   the VPN switch **on**, and enable **On Demand** (Settings → VPN) so it reconnects
   automatically. Note: another VPN app being on will disconnect Tailscale (iOS runs
   one VPN at a time).
3. On Windows: create the sync folder, e.g. `IconiqSync` (any path; keep it short).
4. Download `rclone.exe` from rclone.org, put it in that folder's parent or on PATH.
   Create an obscured password: `rclone obscure <a-password-you-choose>` (prints a
   hash; the plain password goes only into Iconiq's settings/Keychain).
5. In PowerShell, start the WebDAV server bound to localhost only:

   ```powershell
   .\rclone.exe serve webdav .\IconiqSync --addr 127.0.0.1:8080 --user iconiq --pass <obscured> --etag-hash auto
   ```

   Leave this window open. (Optional hardening: `--htpasswd` file with bcrypt
   instead of `--user/--pass`.)
6. In a second PowerShell: `tailscale serve --bg 8080` — it prints
   `https://<this-pc>.<tailnet>.ts.net` proxying to `http://127.0.0.1:8080`.
   `--bg` keeps it after the shell closes (persistence across reboot:
   **unverified**, re-run if it vanishes).
7. Make rclone start at logon: Task Scheduler → Create Task → Trigger "At log on" →
   Action `powershell -WindowStyle Hidden -Command "& '<path>\rclone.exe' serve webdav '<path>\IconiqSync' --addr 127.0.0.1:8080 --user iconiq --pass <obscured> --etag-hash auto"`.
   (A shortcut to a `.bat` in `shell:startup` also works.)
8. In Iconiq → Settings → Sync → Computer: enter the `https://…ts.net` URL, username
   `iconiq`, the plain password. Keep the PC on and Tailscale running there; that is
   the whole server.

Taildrive trial alternative (manual browsing in Files, or WebDAV with an ATS IP
exception): admin console policy editor → add `nodeAttrs` `drive:share` +
`drive:access` for your devices and a `tailscale.com/cap/drive` grant with
`"access": "rw"` for the share; then in PowerShell
`tailscale drive share iconiq <path-to-IconiqSync>`; on the phone the shares appear
under Files → Tailscale. **Alpha — don't make it the only copy.**

### B. Google Drive — maintainer (once) and user (per phone)

Maintainer, once:

1. Google Cloud console → create/select project → **APIs & Services → Library →
   Google Drive API → Enable**.
2. **OAuth consent screen:** External user type; app name "Iconiq", support email;
   Scopes → add only `https://www.googleapis.com/auth/drive.file`.
3. **Publish app** ("In production") *before* anyone consents (avoids the 7-day
   Testing expiry), then submit basic verification for `drive.file` (non-sensitive
   path: branding + scope justification + demo video).
4. **Credentials → Create credentials → OAuth client ID:** create the client used by
   the app (Desktop type recommended for sideloads — see Part B caveat; iOS type if
   device testing shows Google enforcing bundle-ID match either way, create with
   the sideload bundle ID and document it). Put the client ID in the app's config;
   it is not secret. Also expose "use your own client ID" in settings as an escape
   hatch.

User, per phone:

1. Iconiq → Settings → Sync → Google Drive → **Connect Google**.
2. Complete consent in the system browser sheet (`ASWebAuthenticationSession`);
   approve the `drive.file` scope ("files created/opened by this app").
3. Iconiq creates/finds the `Iconiq` folder in Drive on first sync. Nothing else to
   install. If after ~7 days sync suddenly demands reconsent, the client is still in
   Testing publishing status — maintainer must publish and the user reconnects once.

---

## Risks

1. **ATS/CIDR uncertainty (Taildrive path only):** if the `100.100.100.100` exception
   misbehaves on some iOS build, Taildrive sync silently never connects. Mitigated by
   choosing Serve+HTTPS as primary. **Unverified on device.**
2. **Google client-type/bundle-ID enforcement unverified:** if Google rejects a
   Desktop-type client from `ASWebAuthenticationSession`, or an iOS-type client whose
   bundle ID was rewritten by the sideloader, first consent fails. Mitigation: one
   device spike before building Part B fully; BYO-client-ID setting as fallback.
3. **Picker unreliability:** building on `UIDocumentPickerViewController` folders from
   Google Drive (or SMB) bookmarks may simply not work for third-party providers.
   Mitigated: picker is optional manual export only.
4. **Background + VPN interaction unverified:** background `URLSession` through the
   Tailscale packet tunnel while locked, On Demand behaviour on home Wi-Fi, and
   sideloaded-app background sessions all need a real-device test. Engine treats
   unreachable tailnet as retryable.
5. **Access-token expiry vs deferred background tasks (Drive):** uploads the system
   defers past ~1 h fail 401 and restart; large-video-first ordering avoids wasting
   the attempt. Also resumable session URIs expire after 1 week.
6. **WebDAV `MOVE` overwrite support unverified** on Taildrive/rclone VFS combos;
   fallback direct `PUT` loses atomicity briefly. Drive updates are server-complete.
7. **Taildrive alpha:** policy shape/behaviour may change; never the sole copy.
8. **Google quota tiers in flux (2026–2027):** per-minute unit quotas are generous
   now; re-check before release (**unverified** long-term).
9. **Verification friction:** until basic verification clears, users see Google's
   "unverified app" warning. Acceptable for a sideloaded OSS app; do not dodge it by
   requesting broader scopes.
10. **tsnet embedding rejected** for v1 (size ~70 MB claim unverified, immaturity
    reports, violates the no-other-packages rule, state-across-resign unverified).

## Unverified checklist (needs a real iPhone / account test)

- ATS IP-exception behaviour for `100.100.100.100` on iOS 17+; CIDR entry effectiveness.
- Background URLSession uploads routed through Tailscale VPN while locked; On Demand
  on home Wi-Fi; sideloaded background-session parity.
- Google: Desktop-type vs iOS-type client acceptance from `ASWebAuthenticationSession`
  on a re-signed (bundle-ID-rewritten) build; bundle-ID match enforcement at exchange.
- `UIDocumentPickerViewController` folder selection + persistent bookmark for Google
  Drive and for SMB shares.
- rclone/Taildrive WebDAV `MOVE`+`Overwrite: T` atomicity; `tailscale serve --bg`
  persistence across Windows reboot; Serve port-proxy without admin on Windows.
- libtailscale/TailscaleKit size and state survival across sideload re-signs.
- Google Drive quota tiers/billing after the 2026–2027 transitions; Testing-mode
  test-user cap exact number.

## Sources

- Tailscale — Taildrive: https://tailscale.com/docs/features/taildrive
- Tailscale — Taildrop: https://tailscale.com/docs/features/taildrop
- Tailscale — Serve: https://tailscale.com/docs/features/tailscale-serve
- Tailscale — tsnet: https://tailscale.com/docs/features/tsnet
- Tailscale — libtailscale (BSD-3-Clause, Swift/TailscaleKit): https://github.com/tailscale/libtailscale
- rclone — `rclone serve webdav` (auth, `--addr` default, Windows Basic-auth note): https://rclone.org/commands/rclone_serve_webdav/
- Apple — `NSAllowsLocalNetworking` (iOS 17 IP/CIDR exception domains): https://developer.apple.com/documentation/bundleresources/information-property-list/nsapptransportsecurity/nsallowslocalnetworking
- Apple — Providing access to directories (picker + security-scoped bookmarks): https://developer.apple.com/documentation/uikit/providing-access-to-directories
- Apple — `URLSessionConfiguration.background(withIdentifier:)`: https://developer.apple.com/documentation/foundation/urlsessionconfiguration/background(withidentifier:)
- Apple — `application(_:handleEventsForBackgroundURLSession:completionHandler:)`: https://developer.apple.com/documentation/uikit/uiapplicationdelegate/1622941-application
- Google — OAuth 2.0 for Mobile & Desktop Apps (PKCE, redirect schemes, token exchange/refresh, Testing 7-day expiry statement): https://developers.google.com/identity/protocols/oauth2/native-app
- Google — Access Google APIs in an iOS app (iOS client type, bundle ID, reversed client-ID scheme): https://developers.google.com/identity/sign-in/ios/api-access
- Google — Choose Google Drive API scopes (`drive.file` non-sensitive vs restricted): https://developers.google.com/workspace/drive/api/guides/api-specific-auth
- Google — Upload file data (resumable uploads, 256 KB chunks, 308/Range resume, 1-week session URI): https://developers.google.com/workspace/drive/api/guides/manage-uploads
- Google — Drive API quotas (per-minute units, per-method costs): https://developers.google.com/workspace/drive/api/guides/quotas
- Google — Search for files and folders (`files.list` q syntax): https://developers.google.com/workspace/drive/api/guides/search-files
- Microsoft — OpenSSH Server on Windows 10 (SFTP option considered/rejected): https://learn.microsoft.com/en-us/windows-server/administration/openssh/openssh-server-configuration
- Apple Support — third-party cloud apps in Files (Google Drive etc.): https://support.apple.com/en-us/102238
- Developer report — third-party file-provider folder picking greyed out/failing (Google Drive named): https://github.com/cook-md/ios-app/issues/57
- Google support thread — Drive iOS provider via picker/`NSFileCoordinator` only: https://discuss.google.dev/t/ios-google-drive-provider-doesn-t-update-when-overwritten-later-but-works-after-opening-the-file/294202
- TailscaleKit xcframework App Store rejection report (immaturity signal): https://github.com/tailscale/tailscale/issues/20992
