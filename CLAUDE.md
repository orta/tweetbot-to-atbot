# CLAUDE.md

Working notes for Claude (and humans) hacking on **atbot** — modding Mac App Store
**Tweetbot 3.5.8** into a Bluesky/atproto client by code injection, not a rebuild.

## Goal

Make `/Applications/Tweetbot.app` (bundle id `com.tapbots.Tweetbot3Mac`, universal
ObjC/Cocoa, final MAS build — there will never be another) talk to Bluesky instead of the
dead Twitter API. Ship it as a transform of the user's own Tweetbot copy.

## Architecture: loopback bridge, not UI surgery

Tweetbot hardcodes `https://api.twitter.com/...` and routes OAuth + REST through
`push.tapbots.com/tweetbot/5/...`. We don't touch its UI/model. Instead:

1. **`inject/redirect.m`** — injected dylib. Swizzles `NSURLSession`
   `-dataTaskWithRequest:(completionHandler:)` / `-uploadTask...` (hooking the concrete
   class `__NSURLSessionLocal` too — it's a class cluster; guard against re-hooking an
   inherited IMP) and rewrites `*.twitter.com` + `push.tapbots.com` requests to
   `http://127.0.0.1:<port>`. Also hooks `NSWorkspace openURL:` (browser authorize step),
   `handleOAuthURL:` and the GetURL Apple-event handler. Owns `tblog()` (file logging,
   non-static so `bridge.m` shares it).
2. **`inject/bridge.m`** — the fake-Twitter bridge, **in-process**. An embedded loopback
   HTTP server (BSD sockets + GCD, ephemeral port) that emulates the ~Twitter-1.1 endpoints
   Tweetbot calls, backed by an ObjC atproto XRPC client + shape translators. `redirect.m`'s
   constructor calls `bridge_start()` and points `kBridgePort` at it. No Node, no external
   process — a built app is self-contained.
3. **`inject/notifications.m`** — the Notifications tab: hooks that hand the Mentions tab
   Tweetbot's own (unused) notifications cursor and draw its activity rows with Tweetbot's own
   (orphaned) activity cell. Its own constructor; the one place we do touch Tweetbot's UI.
4. **`bridge/*.mjs`** — the original dependency-free **Node prototype** of the same logic
   (`server.mjs` routes, `atproto.mjs` client, `shapes.mjs` translation). Kept as the
   reference / for iterating on translation without rebuilding the app. `bridge.m` is a
   faithful port of these — **keep them in sync** when changing behavior.

Interception is at the `NSURLSession` task level (PTHCommon builds `NSMutableURLRequest`s and
sends them via `NSURLSession`; `__NSURLSessionLocal` is the concrete class). Hooking
`NSURLRequest`/`setURL:` did NOT fire — session-level is the reliable choke point.

## Build & run

```sh
# in-process build (default SRC=inject/redirect.m, which pulls in bridge.m):
bash scripts/build-and-inject.sh            # -> build/atbot.app

# bake creds (shipping path; dylib reads Contents/Resources/atproto.json):
cat > build/atbot.app/Contents/Resources/atproto.json <<'JSON'
{ "handle": "orta.io", "appPassword": "xxxx-xxxx-xxxx-xxxx", "pds": "https://npmx.social" }
JSON
codesign --force -s - --entitlements scripts/modded.entitlements.plist build/atbot.app
open build/atbot.app
```

`build-and-inject.sh` does: `ditto` Tweetbot → rename to **atbot** (CFBundleName/executable
`atbot`, id `io.orta.atbot`, own `atbot://` URL scheme) → Bluesky-blue icon (the engine's
`--recolor-icon`, compiled once to `build/atbotify-engine`) → `patch-receipt.mjs` → compile the
universal dylib (`redirect.m` + `bridge.m` + `notifications.m`) → inject `LC_LOAD_DYLIB` **into
PTHCommon.framework in place** (`inject-framework.mjs`; no LIEF/Python — see the padding note
below) → if `./atproto.json` exists, copy it into `Resources/` → re-sign ad-hoc inside-out
with `scripts/modded.entitlements.plist`.

Creds also load from env (`BRIDGE_HANDLE` / `BRIDGE_APP_PASSWORD` / `BRIDGE_PDS`) for dev.
`TWEETBOT_BRIDGE_PORT` makes the dylib use an external Node bridge instead of the in-process
one (launch the binary directly so the env reaches it — `open` won't pass it). Credentials are
**session-only in chat and never committed** — keep them in a gitignored `./atproto.json`
(the build bakes it in; `.gitignore` already covers `**/atproto.json`).

### Dev loop

- **Dylib code (`redirect.m` / `bridge.m` / `notifications.m`)** — after one `build-and-inject.sh`, use
  **`bash scripts/dev.sh`** (`--log` to tail): recompiles just the dylib, swaps it into the
  existing `build/atbot.app`, re-signs, relaunches (~1.6s). It skips ditto/patch/inject (the
  load command is in PTHCommon and references the dylib by path) and leaves `Resources/` alone,
  so the account + creds survive every reload.
- **Full `build-and-inject.sh`** — only when you change the pipeline, entitlements, Info.plist,
  bundle identity, or `patch-receipt.mjs` / `inject-framework.mjs`.
- **Translation logic, fastest** — iterate in the `bridge/*.mjs` Node prototype (external
  server + `TWEETBOT_BRIDGE_PORT`), then port to `bridge.m`.
- **Builder** — `bash builder/package.sh` → `dist/Atbotify.app`.
- Debug output: `tblog(@"…")` (non-static, shared by all the dylib files) appends to
  `~/Library/Containers/io.orta.atbot/Data/Library/Application Support/tweetbot-atproto.log`
  (NSLog is swallowed for ad-hoc binaries).

### OAuth now completes in-app (no browser)

`my_openURL` in `redirect.m` intercepts the authorize-step `openURL:` and, instead of opening
Safari, re-opens the `atbot://` callback (from `bridge_oauth_callback_url()`) with
`openURLs:withApplicationAtURL:` naming this app's own bundle (`activates = NO`), which
LaunchServices routes straight back to the running app's GetURL handler. So **clicking the
welcome Authorize button adds the account in one shot** — no browser, no manual callback
delivery. (For a from-scratch manual drive you can still `open -b io.orta.atbot
"$(curl -s http://127.0.0.1:<port>/__callback)"`.) Testing taps via `System Events` need
`tell application "atbot" to activate` first; the macOS restore dialog's button is `"Don’t
Reopen"` (curly apostrophe) and is a self-inflicted artifact of force-killing — quit cleanly to
avoid it. Timeline window: File → New Window. A persisted account auto-reauthorizes on launch.

To test the UI without taking focus or moving the mouse: switch tabs with
`perform action "AXPress" of menu item "<Likes|My Account|…>" of menu 1 of menu item "Tabs" of
menu 1 of menu bar item "View"`, page a list by setting `value of scroll bar 1 of scroll area 1 of
splitter group 1 of window 1` to 1.0, and capture the window even when it's covered with
`screencapture -x -o -l <CGWindowID>` (find the id with JXA `CGWindowListCopyWindowInfo`). To
get a specific post on screen, run a search through the URL scheme:
`open -g -b io.orta.atbot "atbot:///search?q=from%3A<handle>%20<words>"`. The
compact sidebar icons and the profile's Followers/Following counts have no AX action and need a
real click.

## Reverse-engineering findings (the hard-won bits)

- **Injection**: arm64 slice has only 16 bytes of header padding, so a from-scratch Node
  patcher can't append a load command — use **LIEF** (`scripts/insert_dylib_lief.py`), which
  relocates. `scripts/insert-dylib.mjs` is a readable Node reference only.
  `DYLD_INSERT_LIBRARIES` does **not** work (the sandboxed/signed binary is "restricted", dyld
  strips it) — tested and rejected.
- **Launch**: must drop hardened runtime and strip team-scoped entitlements
  (`application-identifier`, `team-identifier`, `aps-environment`, `icloud-*`,
  `application-groups`, `keychain-access-groups`) or launch fails POSIX 153. Keep plain
  `app-sandbox` (+ `network.client/server`, `files.*`) so the container/data persists. See
  `scripts/modded.entitlements.plist`.
- **Anti-tamper** (`scripts/patch-receipt.mjs`, run on the pristine binary before injection):
  (1) MAS receipt gate in `main()` `cmp x23,#3; b.ne exit173` at vmaddr `0x100001ed4` → NOP;
  (2) FOUR dispatch-timer watchdog stubs (signature `stp x29,x30,[sp,#-0x10]!; mov x29,sp;
  mov w0,#0; bl _exit`) → RET. Without all 5 the app `exit()`s ~22–36s after launch. JS
  bitwise needs `>>>0` for `0x8xxxxxxx` compares. Offsets are permanent (no future Tweetbot).
- **Tapbots OAuth proxy protocol**: request_token/access_token are **multipart form-data**
  POSTs to `push.tapbots.com/tweetbot/5/oauth/*` (fields incl. the binary MAS receipt); the
  responses must be **JSON** (`{token,secret,oauth_token,screen_name,user_id,...}`) — form
  encoding gives "Invalid Data". The browser authorize page must redirect to
  `atbot:///request_token?...` — `PTHTweetbotURLController.handleURLEvent:` routes to OAuth
  **only when the first path component is `request_token`**.
- **The account-creation fix (uuid correlation)**: `PTHOAuthHandler` methods live at IMPs
  `init`/`authenticate:completion:`/`handleOAuthURL:`/`.cxx_destruct` =
  `0x10000fd54`/`fdc4`/`0x100010860`/`0x100010b94`. `handleOAuthURL:` does
  `[url queryDictionary]` → `+[PTHTweetbotAccount createAccessRequest:mode:completion:]`
  (Model+0x6990c); the access_token **response handler** (block invoke `0x1000109bc`, the one
  that was crashing at +0x10b58) looks up `self->_authDictionary[ queryDict[@"uuid"] ][@"block"]`
  — the completion stored at `authenticate:` time — and only creates the account if that block
  is found. `_authDictionary` (PTHOAuthHandler ivar @ offset 8) is keyed by a **client-side
  40-char hex id** (`+[NSString uuid]`), NOT the dashed UUID in the request_token multipart
  `uuid` field. **Fix lives in the dylib** (`my_handleOAuthURL`): it reads `_authDictionary`
  via `object_getIvar` and **rewrites the callback URL's `uuid` to the pending entry's real
  key**, matched by `oauth_token` (the entry carries the request_token response fields). The
  original crash was `-[__NSDictionaryM removeObjectForKey:] key cannot be nil` when that uuid
  was absent.
- **CloudKit crash**: because we strip iCloud entitlements, `+[PTHCloudController container]`
  → `CKContainer` **traps (EXC_BREAKPOINT)** when a timeline window opens (via
  `PTHTweetbotSyncPositionController`/`SyncCloudController init`) — this is the "unexpectedly
  quit while reopening windows" dialog. **Fix**: `neutralizeCloudKit()` stubs
  `+[PTHCloudController container]` → nil so position-sync no-ops.
- **atproto routing**: custom-domain handles are on non-bsky PDSes — resolve handle→DID
  (`resolveHandle` on public AppView) → DID doc (`plc.directory` for did:plc, `.well-known`
  for did:web) → `#atproto_pds` endpoint → `createSession` there. Personalized reads
  (`getTimeline`, `getAuthorFeed`, `getProfile`, `listNotifications`) go through the user's PDS
  with header `atproto-proxy: did:web:api.bsky.app#bsky_appview` (public AppView rejects them:
  AuthMissing). App-password sessions may lack a usable refresh token → on 400/401 re-login
  with stored creds.
- **Id consistency**: Tweetbot addresses the account by the numeric `user_id` returned at
  OAuth. Unify it on `stableId(did)` (same as `userFromProfile`), and keep a reverse registry
  (`registerActor` / `resolveActor`) so `users/show` & `user_timeline` map a numeric id /
  handle back to a DID (unknown all-numeric → the signed-in user).
- **Entity rendering**: give every facet real `indices` (convert atproto UTF-8 byteStart/End →
  Unicode **code points**, Twitter's unit — NOT UTF-16: one emoji before an entity shifts it
  past the end of the text and Tweetbot drops it, showing the raw t.co and no image), clean
  `display_url`, resolve `@handle` mentions, and put photos in `extended_entities.media` — or
  Tweetbot jams the link/`pic.bsky` text into the start of the post. The bridge also sends
  `display_text_range`, but 3.5.8 never reads it (no binary contains the string, nor
  `in_reply_to_screen_name`): the trailing media URL disappears through the media entity.
- **Reply context ("To @parent")**: a timeline row has no "replying to" line;
  `PTHTweetbotStatus` keeps only `replyStatusTID` / `replyUserTID`. Twitter put `@parent ` in
  `full_text`, so the bridge does too (`replyTarget` → `renderPost`'s `replyTo`, plus a
  `user_mentions` entity at 0 and every other index shifted). It skips self-replies (threads),
  texts that already start with that `@handle`, and parents it can't name. The handle comes
  from a DID→handle map filled by `registerActor`: feed items carry `reply.parent.author`,
  threads the parent node, and bare post views (search, `getPosts`, quotes) get a
  `getProfiles` lookup for unknown parent DIDs (`learnReplyParentHandles`). redirect.m
  (`installReplyPrefixHooks`) turns it into chrome: `-[PTHTweetbotStatus attributedText:]`
  (Model) tags a leading mention (`pth_entity` = `PTHTweetbotEntityAttributeName`, entity
  `type` 3) of `replyUserTID`, and after `-[PTHTweetbotEntityTextField newDisplayText]` (which
  paints body/link/mention colours over everything) the display copy becomes a grey `To
  @parent` line (the appearance's `hashtagColor` = `base.txt.tertiary`, the @handle/time grey),
  then U+2028, then the post. Row heights and click hit-testing both lay out
  `attributedStringValue` (the display copy), so the extra line is measured and the handle
  stays clickable. The status text, compose's "Replying to" list and Copy keep `@parent `.
- **Media URLs**: Tweetbot never loads `media_url_https` verbatim —
  `+[PTHTweetbotMedium twitterMediumURLFromString:sizeName:]` (called from
  `mediumWithEntity:dictionary:` for the main URL and every `sizes` key) turns `x.jpg` into
  `x?format=jpg&name=<size>` and an extension-less path into `x:<size>`. Bluesky CDN paths have no
  extension, so `<cid>:large` 400s → blank image cell. Emit `<fullsize>@jpeg.jpg`, which becomes
  `<cid>@jpeg?format=jpg&name=<size>` (the CDN ignores the query). Image fetches don't go through
  the hooked NSURLSession task methods, so they never show in the log. To test the rewriter
  directly, `dlopen` `/Applications/Tweetbot.app/.../Model` (rpath to its Frameworks) and call it.
  URLs that already have an extension (video `thumbnail.jpg`) get it doubled (`thumbnail.jpg.jpg`)
  so only the copy is stripped.
- **Video / GIF**: Bluesky GIFs are `app.bsky.embed.video` with `presentation: "gif"` (HLS only,
  no mp4). Map to Twitter media `type: "animated_gif"` / `"video"` with
  `video_info.variants: [{content_type: "application/x-mpegURL", url: playlist}]` and the
  thumbnail as `media_url_https`. `mediumWithEntity:` takes the first HLS variant (for `video`
  under 4s it hunts for a `video/mp4` by bitrate, falling back to HLS). Then
  `-[PTHTweetbotMediumMovie loadStreamData:]` fetches that master playlist **itself** and
  parses it with `RESOLUTION=(\d+)x(\d+),.*[\r\n]+(.*)` into best/fastest streams. A
  scheme-less variant URI gets the master URL with its *whole path* replaced. Bluesky puts
  `RESOLUTION` last (no comma after it) and uses relative URIs, so nothing parsed, best/fastest
  were nil and nothing played. `redirect.m` sends Tweetbot's fetch of a `*.bsky.app/…/playlist.m3u8`
  to the bridge's `/__hls/playlist.m3u8?url=`, which serves it with `RESOLUTION` first and
  absolute URIs (`hlsMasterForTweetbot`). The bridge's upstream fetch carries `X-Atbot-Upstream`
  so the hook doesn't loop it back. AVPlayer then pulls the variant playlists from Bluesky
  directly. To check a playlist outside the app, `dlopen` Tweetbot's Model and run
  `loadStreamData:` on a `PTHTweetbotMediumMovie`, then read `bestStream` / `fastestStream`.
- **Link cards (OpenGraph)**: Tweetbot has no link-preview view (`PTHTweetbotCard` only scrapes
  media), so an `app.bsky.embed.external` is served as a synthetic `quoted_status` (`cardStatus`):
  title = user `name` (the bold line), host = `screen_name`, description + link = text, thumb = a
  photo. A real quote wins the box (one per status); with a card the trailing link is no longer
  appended to the post text. Gotchas: Tweetbot **dedupes users by screen name**, so the host gets
  an invisible zero-width suffix unique per card (else cards from one site share a title and a
  host that is a real handle merges with that account); the quote box **prints a media entity's
  `display_url` even outside `display_text_range`** (real quotes with photos show `pic.bsky.app/…`
  too), so the card's link text is itself the media entity. Card ids live in a card registry
  (`statuses/show`, `users/show`, permalinks). `redirect.m` hooks `-_quoteClicked:` on
  `PTHTweetbotStatusView` / `PTHTweetbotStatusDetailStatusView` so clicking a card opens the link.
- **Label badges** (labelers' account labels, e.g. Puzzmo's `member` → "Puzzmonaut"): the
  AppView only returns labels from labelers named in `atproto-accept-labelers` (the PDS
  forwards it), so every AppView read sends the user's `labelersPref` dids (+ Bluesky's
  moderation service `;redact`, as the app does). A label is a badge when a subscribed labeler
  defines it (`getServices detailed=true` → `labelValueDefinitions`) with severity
  inform/alert and the setting (`contentLabelPref` by labeler+val, else the def's
  `defaultSetting`, else "warn") isn't "ignore". `bluesky-elder` defaults to ignore, which is
  why the Bluesky app hides it. `userFromProfile` records badges by numeric user id
  (`bridge_user_labels`). The name line of rows and quotes is `PTHTweetbotUserNameLabel` (main
  binary: an NSView with `_primaryNameLabel`/`_secondaryNameLabel` NSTextFields). Its `-layout`
  frames the name to the full bounds and puts the @handle at the name's measured width +
  `_spaceWidth`. redirect.m hooks `-_update` and `-layout` to add a badge view in the handle's
  spot and push the handle right. Follower lists use `PTHTweetbotStackedUserNameLabel` (an
  NSStackView) and get no badges yet. Only one debugger can attach to atbot at a time (a second
  `lldb -p` fails with "already being debugged"). A debugger that goes away without detaching
  leaves atbot stopped and traced (`ps -o stat` = `TX`), and only killing it recovers.
- **Author stats in the post detail header**: `PTHTweetbotStatusDetailStatusView` (main binary)
  is Auto Layout: stack views hold the avatar, `_usernameLabel` (stretches across the whole
  row) and `_screenNameLabel` (hugs), and `_followStatusLabel` (the "FOLLOWS YOU" pill, a
  direct subview) sits 5pt after the handle with trailing ≤ view − 10. It keeps its frame
  while hidden. A status' embedded user comes from a post author (`ProfileViewBasic`, so
  `followers_count` etc. are 0), so redirect.m (`installAuthorStatsHooks`) asks the bridge's
  own `users/show` for the counts (cached 5 min, in-flight requests merged; it only takes an
  answer whose `id_str` matches, since an unknown id falls back to the signed-in user). After
  `setStatus:` it adds two right-aligned labels on the name's and handle's baselines, and its
  `-layout` hook hides a line unless it fits whole (the name's text, the pill's frame). Its
  attributed string needs an explicit clipping paragraph style or it word-wraps inside the
  one-line label and loses its tail. `atbot:///status/<id>` opens a post's detail (handy for
  tests), and the id must be one the bridge has served this launch. Two detail views get
  built per open: an off-screen sizing one and the real one.
- **Detail view re-fetch**: opening a post calls `statuses/show/<id>.json` and Tweetbot
  **merges** the response into its cached status — an empty `{}` wipes media, quote and
  counts. Ids resolve through the post registry (repost wrapper ids too, carrying the reason).
  Quotes = `quoted_status` + `is_quote_status` + `quoted_status_permalink` (one level deep).
- **Replies under a post** (`PTHTweetbotStatus(ThreadCategory) loadReplyThreads:`, Model
  framework): Twitter had no replies endpoint, so Tweetbot fakes one with two requests, both
  with `since_id = <post id> - 1`: `search/tweets.json?q=to:<author> AND filter:replies`
  (`_PTHTweetbotStatusReplySearchCursor`, which keeps only results whose `in_reply_to_status_id`
  == the post) and `user_timeline.json?include_rts=0&user_id=<author>`
  (`_PTHTweetbotStatusPossibleReplyCursor`, which keeps any reply ≠ the post and chains them
  into threads). Both are answered from `getPostThread`, keyed by `since_id + 1` in the post
  registry. Tweetbot reads only the **numeric** `in_reply_to_status_id` / `in_reply_to_user_id`
  (never the `_str` forms), so every reply must carry them. Replies are sorted by numeric
  TID (`-[PTHTweetbotObject compare:]`). `to:(null)` in the query means the detail re-fetch
  wiped the author (an empty `statuses/show` answer makes `userWithDictionary:nil`).
- **Search** (`PTHTweetbotStatusSearchCursor`, TID pager): `search/tweets.json` with q = typed
  text + space + `-filter:retweets`, `result_type=recent&count=100`. Served by `searchPosts sort=latest`
  through `pagedFeed`. Bluesky's query has `from: to: mentions: since: until: lang: domain: #tag`
  but no `filter:`/`min_*` and **no OR** (`a OR b` returns 0 hits), so those Twitter operators
  become tests on the results (`blueskySearchQuery`). **Every result goes through
  `+[PTHTweetbotStatus lookup:result:]`**: a POST to `statuses/lookup.json` with `map=true` that
  only accepts `{id: {<id>: status|null}}`. An array answer makes it drop everything and page
  older forever ("No Results"). Mentions' `_loadQuotesSinceTID:` searches
  `<bsky.app post link> OR …` for quotes of your posts → `getQuotes` (wants the DID at-uri; a
  handle at-uri returns nothing). `users/search` (`PTHTweetbotUserSearchCursor`): only `q`, one
  page, no paging → `searchActors` hydrated with `getProfiles` for counts. Trends:
  `trends/place.json` → `[{trends: [{name, query (Tweetbot urlDecodes it), tweet_volume}]}]` from
  `getTrends`. Each trend is a feed generator (`link` `/profile/<did>/feed/<rkey>`), so a search
  for a trend's name is answered from that feed (rank ids). Bluesky has no server-side saved
  searches: they live in the app's defaults (`atbotSavedSearches`; prototype:
  `bridge/.saved-searches.json`).
- **People lists** (Followers / Following, Retweeted by, the account's background loaders): all
  go through `PTHTweetbotCursorCursorPager`. `followers/ids` / `friends/ids` /
  `statuses/retweeters/ids` answer `{ids, next_cursor}` (`cursor=-1` first, then the int64
  `next_cursor` until 0), then Tweetbot POSTs `users/lookup.json` (form `user_id=a,b,…`, ≤100 per
  call, run concurrently; a single id goes to `users/show` instead) and matches the array by `id`,
  marking the rest missing. atproto cursors are strings, so each one gets an integer stand-in
  (`stableId(cursor)`) in a cursor map. An unknown cursor restarts at the top:
  `PTHTweetbotAccountDataTIDLoader` keeps its `next_cursor` in SQLite (`tid_loader_states`) across
  launches. That loader also pulls `blocks/ids`, `mutes/users/ids` and
  `friendships/no_retweets/ids` for the account (not served yet: they fall through to `{}`). An
  unknown numeric user id stays unknown here (empty page), never the signed-in user's lists.
  "Liked by" (`PTHTweetbotStatusFavoritesCursor`) only reads the local `interactions` DB and
  sends no request; that DB now exists and is filled (see Notifications), but "Liked by" itself
  is untested since then.
- **Relationship**: `friendships/show.json` → `relationship.source.{following, followed_by,
  blocking, blocked_by, muting, can_dm, want_retweets}` (`-[PTHTweetbotOtherUser
  updateRelationship:]`), filled from `getProfile`'s `viewer`. `can_dm` stays false until DMs exist.
- **Likes tab**: `favorites/list.json` (`PTHTweetbotFavoritesCursor`, TID pager) → `getActorLikes`,
  which only answers for the signed-in user (anyone else's Likes tab gets `[]`). Each liked post is
  served under its **like record's** TID snowflake (`viewer.like`), so the list keeps like order
  and pages cleanly by `max_id`. With post ids it would re-sort by post date and drop items.
- **The App Group container (account directory)**: `+[PTHTweetbotAccount containerURL]` is
  Tapbots' App Group (`~/Library/Group Containers/9JTH7AWHE6.com.tapbots.Tweetbot3Mac`, which
  holds the original Tweetbot's data). It isn't nil, but with that entitlement stripped the
  sandbox can't write there, so nothing per-account under `<tid>.accountd/` persists by
  default. Two stores are redirected into our own container (`installMessagesStoreFallback` in
  redirect.m: a thread-local flag makes `-[PTHTweetbotAccount accountDirectory]` answer
  `~/Library/Application Support/<tid>.accountd` while their init runs): `messages.sql`
  (`-[PTHTweetbotAccountMessages initWithAccount:]`) and `data.sql` (`-[PTHTweetbotAccountData
  initWithAccount:]`: follower/friend/block/mute ids, autocomplete users, `interactions`). With
  `data.sql` open the `PTHTweetbotAccountData*Loader`s start syncing (light: a couple of
  `followers/ids` pages per launch). Drafts, filters, the account list and archived cursors
  still don't persist. Widening it to those would restore cached posts across launches, which
  needs the bridge's id registries to survive relaunches first.
- **Notifications tab (Tweetbot's old Activity view, revived)** — `inject/notifications.m`.
  Tapbots unplugged Activity when Twitter cut off the data (2018), but every piece is still in
  3.5.8. Model: `-[PTHTweetbotCurrentUser notificationsCursor]` →
  `PTHTweetbotCurrentUserNotificationsCursor` (TID pager) loads `mentions_timeline` like the
  Mentions cursor. `processItems:type:block:` then reads ≤1024 rows from the local `interactions`
  table for the loaded mentions' date window (`dispatchFindInteractionsSinceDate:untilDate:`),
  drops `m`/`R` (the timeline has them), hydrates the rest (`loadIfNeeded:` → `statuses/lookup`,
  `users/lookup`) and collates everything into `PTHTweetbotCurrentUserCollatedInteraction`s.
  Each wraps one `-status` or a run of `-interactions` on one target ("X and 61 others liked:").
  Every `dispatchFind…` first calls `-[PTHTweetbotAccountDataInteractionsLoader
  _updateFromServerIfNeeded:]` (≤ once per 150 s): `GET
  push.tapbots.com/tweetbot/3/interactions/<account tid>.json?since_tid=` (OAuth Echo header)
  → `{since_tid, interactions: [[created_at unix s, action, source_user_tid,
  source_status_tid, target_status_tid], …]}`, inserted as-is (`insert or replace`, PK =
  the last four). Tweetbot stores `since_tid` (`interactionsSinceTID`) and sends it back. Actions
  are ASCII: `f`=102 like, `r`=114 retweet, `F`=70 follow (no statuses), `q`=113 quote
  (source = quoting post), `m`=109 / `R`=82 mention / reply. The SQLite wrapper binds `NSDate` as
  `timeIntervalSince1970`. The bridge serves it from `listNotifications` (5 × 100) and
  registers every post / actor named. `data.sql` outlives a launch and the registries don't, so
  the first answer of a launch ignores `since_tid` and re-serves the window. Main binary:
  `PTHTweetbotCollatedActivityCell` (`PTHColorGroupTableViewCell`: `-initWithColorGroupName:`,
  `-setInteraction:`, `+cellHeightForInteraction:width:`, avatar clicks →
  `[viewController pushUserProfile:completion:]`) is never instantiated: the controller that used
  it is gone and the Mentions VC is `[super initWithTweetbotCursor:[user mentionsCursor]]`.
  The hooks: answer that one `mentionsCursor` call with `notificationsCursor` (badges keep the
  real Mentions cursor; the notifications cursor's `updateLastReadTID:` forwards to it), retitle
  the header "Notifications", let `-[PTHTweetbotCursorController createItemsFromCursor]` (=
  `[[cursor items] mutableCopy]` + a loading-older row) list status-wrapping items as their
  `PTHTweetbotStatus` (so cells, actions, detail and read markers work unchanged), and give
  interaction groups the activity cell in the base `tableView:heightOfRow:` /
  `viewForTableColumn:row:` (every override `isKindOfClass:`-checks for `PTHTweetbotStatusCell`
  first). Colour group **`standard_cell.notification`**: `-colorNamed:` looks up
  `<group>_cell.<name>` in `Colors.plist`. A group without a text colour makes `setInteraction:`
  throw (nil `NSForegroundColorAttributeName` from `textLabel.textColor`) inside AppKit layout,
  which kills the app, so the hook `@try`s it. Opening a row (`viewStatusDetails:`, a click, and
  `validateMenuItem:` for Tweet → View Details) pushes the target post, or the follower for a
  follow. `defaults write io.orta.atbot atbotMentionsOnly -bool yes` brings back plain Mentions.
  Tweetbot collates consecutive runs only, so likes on one post interleaved with others split
  into several rows. Mentions now page: `mentionsFetch` reads notification pages until it has
  `count` mentions/replies (≤5 pages, stopping at a refresh's `since_id` time), via `pagedFeed`.
  Before, it read only the newest 100 notifications, and a run of likes left Mentions with a
  handful of posts and no older page. **Refreshing**: nothing polls the notifications cursor.
  `-[PTHTweetbotAccountsController _refreshIfNeeded]` (main binary, ~every 60 s) runs
  `loadNewerIfNeeded:` on each account's home and *mentions* cursors and refreshes DMs, and a
  cursor controller loads its cursor once (`setTweetbotCursor:` → `loadNewerIfNeeded`). Columns
  the poller skips (lists, searches, user timelines, trends) get a `PTHTweetbotAutorefresher`
  (120 s timer → the controller's `loadNewer`). The unread dot counts the polled mentions cursor,
  so a new mention used to light the dot while the tab never loaded it, and the dot stuck.
  notifications.m now watches `PTHTweetbotCursorDidUpdateNotification` (object = the cursor).
  When the mentions cursor's newest post is newer than any post the tab holds, the
  notifications cursor runs `loadNewer:` (once per post). Showing the tab
  (`-[PTHTweetbotCursorController viewDidAppear]`, which fires on every tab switch) loads newer
  if the last load was more than 20 s ago. Under 20 s the controller's `loadNewer` only flashes
  the spinner. A newer load (type 1) reads interactions from `_interactionsSinceDate` to now even
  when no new mentions come back. The server fetch behind them is still capped at once per
  150 s, so a quote (which reaches the tab only through `interactions`) can lag behind the dot.
- **DMs** (`PTHTweetbotAccountMessages`, Model): Twitter's DM events API.
  `direct_messages/events/list.json?count=50[&cursor=]`, following `next_cursor` until it meets
  a message id it already holds, so a cold start pages through everything. Each
  `message_create` event (`id`, `created_timestamp`, `message_create.{sender_id,
  target.recipient_id, message_data.{text, entities, attachment}}`) is filed into a thread
  keyed by the other user's id, then `users/lookup` for the partners. Sending is a **JSON** POST
  to `events/new.json` (`{event: {type, message_create: …}}` → `{event}`), deleting `DELETE
  events/destroy.json?id=` (204), and reloading one message `events/show.json?id=`. Served from
  `chat.bsky.convo.*` through the PDS with `atproto-proxy: did:web:api.bsky.chat#bsky_chat`. The
  app password needs "Allow access to your direct messages" (otherwise "Bad token scope").
  Event ids are snowflakes from the message's TID. The list is a lazy newest-first merge over
  `listConvos` + per-conversation `getMessages` cached by `rev`, so a quiet poll is one
  `listConvos`; a cursor (cold start) fetches the rest concurrently. Only 1:1 conversations; a
  shared post is appended as a twitter.com permalink to its registered id (opens in-app). Ids
  from a previous launch (Tweetbot keeps `messages.sql`) re-index all conversations on a miss,
  and unknown `users/lookup` ids re-list conversations to re-register the partners.
- **The DM gates**: (1) `_PTHTweetbotAccountRequestOperation` only turns on an account's
  `hasDirectMessageAccess` when a response carries `X-Access-Level: read-write-directmessages`
  (Twitter's token permission), so every bridge response sends it. (2) `-[PTHTweetbotAccountMessages
  refresh:]` queues until the store's `_hasLoaded`, which needs `messages.sql` to open (see the
  App Group bullet). Either one alone leaves the Messages tab spinning with no request sent.
- **DM read state**: Tweetbot-local. Each thread has a `lastReadTID` in the account's defaults
  (`MessagesLastRead.<other id>`, thread key `"<account id>.<other id>"`), and received
  messages newer than it are unread. Bluesky → Tweetbot: after each list poll the bridge writes
  "read up to" (from each conversation's `unreadCount`) with
  `+[PTHTweetbotDirectMessageThread _updateLastReadTID:threadKey:]`, which only moves forward.
  Not the public `updateLastReadTID:threadKey:`: its `directMessageThreadForUserTID:` lookup
  **creates and stores** an empty thread for an unknown user. Threads it already holds get
  `_updateCounts`. Tweetbot → Bluesky: redirect.m hooks `-[PTHTweetbotDirectMessageThread
  setLastReadTID:]` (what `markRead` calls) → `bridge_dm_mark_read` →
  `chat.bsky.convo.updateRead`. The sync path never calls that setter, so there's no loop.
- **Feeds = Twitter lists**: Tweetbot's timeline-title dropdown is filled from `lists/list.json`.
  We answer it with the user's saved feeds (`getPreferences` → `savedFeedsPrefV2`, pinned first,
  skipping the `timeline`/following entry; hydrated via `getFeedGenerators` / `getList`), and
  `lists/statuses.json?list_id=` maps back through a list registry (`stableId(uri)`) to `getFeed` /
  `getListFeed`. `getPreferences` is served by the PDS itself (no AppView proxy). Tweetbot
  remembers the selected list across launches, so a registry miss reloads the saved feeds.
  **The title menu only shows OWNED lists**: `_loadTimelineMenu:account:` (atbot `0x100058074`)
  enumerates `[[account.currentUser listsCursor] ownedLists]`, and
  `-[PTHTweetbotList isFromCurrentUser]` is `list.userTID == account.currentUser.tid`. So each
  list's `user` must be the signed-in user under the id Tweetbot sends as `user_id` on the
  request (NOT the feed's creator, or the lists load as "subscribed" and the menu stays empty).
  Tweetbot sorts the menu alphabetically; same-named feeds get a `(creator.handle)` suffix.
- **Status ids must be time-ordered (snowflakes)**: every timeline is sorted by numeric tid
  (`-[PTHTweetbotObject compare:]`), and `PTHTweetbotTIDCursorPager` pages by id. Refresh sends
  `since_id=<newest>`, scroll-down sends `max_id=<oldest-1>`, and a refresh that returns ≥10
  statuses all newer than `newestLoadedTID` opens a **gap**, filled with
  `max_id=<gapNewest-1>&since_id=<gapOldest-1>`. It takes the response's first/last item as
  newest/oldest. So hash ids (`stableId`) shuffle timelines and loop the gap loader. Status ids
  are `((ms − 1288834974657) << 22) | hash22`, with `ms` from the post rkey **TID**. That makes
  them a pure function of the at-uri, so `in_reply_to_status_id` works from the parent uri alone.
  Repost wrappers use the repost record's TID. Users, lists and media stay on `stableId`. The
  ids exceed 2^53, so the Node prototype emits them as BigInts (`numId` + `toJSON` in
  `server.mjs`). `pagedFeed` maps since/max onto atproto cursors (`cursor after id X`), answers
  newest-first, and drops anything outside `(since_id, max_id]`.
- **Ranked feeds (Discover)**: time ids would re-sort Discover by date and lose the ranking.
  A feed generator whose first real page isn't chronological (and Bluesky's `whats-hot`
  always) gets **rank ids**: each refresh is numbered down from `snowflake(now)` in feed order,
  pages below continue downwards, and a post keeps its rank id for the session (dedupe, which
  resets when Tweetbot loads with no since/max). The registry maps rank ids too.
  `statuses/show` echoes the requested id (`_id`), and thread loaders force direct replies'
  `in_reply_to` to `since_id+1`. Discover also stops serving posts it has already served you, so
  heavy testing can drain it to 0 items for a while.
- **Query encoding**: build XRPC query strings with `&=+#?` percent-encoded.
  `URLQueryAllowedCharacterSet` leaves `+` alone, the server reads it as a space, and feed
  cursors containing `+` silently re-serve page 1.
- **Tab shortcuts (⌘1–⌘8)**: View → Tabs items send nil-targeted `changeTab:` (tag = tab), which
  only `PTHTweetbotMainViewController` (the main window's `contentViewController`) implements,
  so they die when another window is key or the main window is minimised/closed. `redirect.m`
  adds `-changeTab:` to `PTHTweetbotAppDelegate` (end of the responder chain): bring the
  front-most `mainWindowControllers` window forward (or `newMainWindow:` if none), then call
  the VC's `changeTab:` directly. lldb attaches fine to the running ad-hoc `atbot` for this kind of RE.
- **"Unable to Access Account" (sign in again)**: `-[PTHTweetbotAccount verifyAccess:]` (Model)
  GETs `account/verify_credentials.json` and treats **any** error, a 5xx included, as revoked
  tokens. It runs after 5 requests in a row came back 400/401/403 (`_unauthorizedCount`), after
  Twitter error 215, and from `PTHTweetbotAccountRequestQueue` before requests that go out
  without OAuth values. That last path makes it about every 20 s here, with those requests
  waiting on it. On error it calls the block the app delegate gave `+[PTHTweetbotAccount
  setAuthHandler:]`, which shows `+[PTHTweetbotError authenticationErrorForAccountName:]` through
  `+[PTHTweetbotErrorController showError:forViewController:completion:]`. That error's
  `okBlock` is `[mainWindowController authenticateAccount:completion:]`. A static flag lets only
  one run at a time, and a failed sign-in holds it for 30 s. The bridge's `access_token`
  validates nothing, so in atbot signing in again never fixes anything, and an AppView 502 on
  `getProfile` was enough to show the alert. Now `verify_credentials` never fails
  (`verifyCredentialsUser`: the last profile seen, refetched at most every 5 min; Tweetbot
  ignores the body). If the alert fires anyway, redirect.m (`installSilentReauth`) tags that
  error and runs its `okBlock` instead of showing it. The sign-in's completion block starts
  with `[NSApp activateIgnoringOtherApps:YES]` (to come back from the browser), so the hook
  swallows that one activation. To test, force a `verify_credentials` error, e.g. a temporary
  one-shot `NSUserDefaults` switch in the route.
- **Testing dialog gotcha**: the macOS "unexpectedly quit… Reopen?" loop during testing is a
  self-inflicted artifact of force-killing atbot. Quit cleanly
  (`osascript -e 'tell application "atbot" to quit'`), and/or
  `defaults write io.orta.atbot ApplePersistenceIgnoreState -bool yes` + delete
  `Containers/io.orta.atbot/Data/Library/Saved Application State/io.orta.atbot.savedState`.

## File map

- `inject/redirect.m` — injected dylib: NSURLSession/openURL/OAuth hooks, CloudKit stub,
  starts the in-process bridge. `inject/bridge.{m,h}` — in-process server + atproto client +
  shapes. `inject/notifications.m` — the Notifications tab (Tweetbot's Activity view revived).
  `inject/poc.m` — load-proof POC. `inject/test_hook.m` — deterministic unit test.
- `bridge/{server,atproto,shapes}.mjs` — Node prototype of the bridge (reference; keep in
  sync with `bridge.m`).
- `scripts/build-and-inject.sh` — the full pipeline. `scripts/dev.sh` — fast dylib reload
  loop. `patch-receipt.mjs` — anti-tamper. `inject-framework.mjs` — in-place `LC_LOAD_DYLIB`
  injection into PTHCommon (the live one; no LIEF/Python). `modded.entitlements.plist` —
  trimmed entitlements. Legacy/reference only: `insert_dylib_lief.py` (+ `.venv`),
  `insert-dylib.mjs`, `original.entitlements.plist`.
- `builder/atbotify.swift` — native Swift engine (ports receipt-patch + injection, recolours
  the icon, bundles the dylib; end users need only macOS). `builder/AtbotifyGUI.swift` —
  AppKit front-end (no PDS field: the bridge resolves it; "Create password", with the default
  browser's icon, opens bsky.app's App Passwords). To test the GUI and its log without the
  save panel, run its binary with `ATBOTIFY_TEST_OUT=<path>` (dummy credentials, nothing opened
  after). Launch the binary itself rather than `open`: `open` on a copy with the same bundle
  id activates an Atbotify that's already running instead. `builder/package.sh` — assembles `dist/Atbotify.app`. `builder/make-art.swift`
  draws `Atbotify.icns` and `dmg-background.tiff` (outputs committed; re-run with
  `swift builder/make-art.swift` after editing).
- `scripts/release.mjs` — Developer ID-sign + notarize + staple `Atbotify.app` →
  `dist/Atbotify-<version>.zip`, then wrap it in a signed + notarized + stapled
  `Atbotify-<version>.dmg` (`scripts/make-dmg.mjs`: drag-to-Applications window, laid out by
  Finder over AppleScript, best-effort). `.github/workflows/release.yml` runs it on a `v*` tag and
  publishes the GitHub Release; `ci.yml` compiles the builder on push/PR.
  `scripts/set-github-secrets.mjs` uploads the five `APPLE_*` repo secrets. Details:
  `docs/RELEASING.md`.
- `README.md` — human-facing overview. Memory: `tweetbot-atproto-project` in the auto-memory.

## Done

- **Reads** (home/mentions/user timelines, profiles, users/show), **feeds+lists** in the
  dropdown, **in-app OAuth** (one click, no browser), account **persistence**, and the
  **in-process bridge** (no Node in the shipping app). No "Unable to Access Account" alerts:
  an upstream blip no longer fails `verify_credentials`, and if the alert fires anyway the app
  signs in again by itself, in the background.
- **Write actions**: post (with link/mention/#tag facets: tags found as the Bluesky app does,
  a link inside `#todos.at` left to the tag)/like/repost/follow/delete via
  `com.atproto.repo.*` + `app.bsky.*` (shapes stash `_atproto_uri`/`_cid`/`_did`/`_handle`
  for write-backs; registries `resolvePostRef`/`resolveActor` map numeric ids back). Optimistic
  like/repost echoes; a just-posted skeet is synthesized locally (AppView indexing lags a
  re-fetch). **Web permalinks** (bsky.app) for Copy Link / Open in Browser.
- **Search**: posts (with Twitter operators), people, trends (served from their trending
  feeds), saved searches (local), and quote-posts of yours mixed into Mentions.
- **People**: the Likes tab, Followers / Following lists (+ `users/lookup`), profile relationship
  ("Follows you", blocking, muting) and Retweeted by.
- **DMs**: threads, send, delete-for-yourself, shared posts, read state synced both ways, and
  `can_dm` from the recipient's `allowIncoming` chat setting.
- **Label badges**: labelers' labels after the author's name in timeline rows and quotes, with
  the labeler's avatar, following the user's label settings.
- **Reply context**: replies to someone else show a grey "To @handle" line above the post,
  in timeline rows and the detail view.
- **Author stats**: the post detail header shows the author's followers · following and posts
  top right, and gives way to a long name or the "Follows you" pill.
- **Notifications tab**: the Mentions tab shows Tweetbot's own Activity view: likes, reposts,
  follows and quotes as collated rows ("X and 3 others followed you.") between mentions and
  replies; rows open the post or the follower. Mentions page through older notifications. The
  tab reloads when shown and follows the polled Mentions cursor, so the unread dot clears.
- **Dependency-free injection**: PTHCommon has ~5 KB header padding (the main binary has 16
  bytes), so `inject-framework.mjs` adds the `LC_LOAD_DYLIB` in place — no LIEF, no relocation.
  `DYLD_INSERT_LIBRARIES` is out (the sandboxed/signed binary is "restricted", dyld strips it).
- **Native builder**: `builder/` (Swift engine + AppKit GUI, bundles the precompiled dylib) —
  end users need only macOS (`ditto` + `codesign` ship with the OS). Locally-built apps carry
  no quarantine flag, so the ad-hoc `atbot.app` launches. `Atbotify.app` itself is Developer
  ID-signed + notarized by `scripts/release.mjs` (any new Mach-O in the bundle must be added to
  its signing step or notarization rejects the build). Releases ship a drag-to-Applications
  DMG next to the zip, and the converter has its own icon.
- **atbot's icon**: Tweetbot's own artwork with its background recoloured toward Bluesky's
  blue, done by the engine on the user's Mac from their copy (the repo never ships Tapbots'
  art). Tweetbot's full-size icon is in `Assets.car` (`CFBundleIconName`); `AppIcon.icns` has
  only 16 and 128 px. So `recolorAppIcon` renders every size from the asset, shifts pixels that
  are blue and saturated enough (hue toward 211°, saturation up; the eyes, beak and
  anti-aliasing keep their colours), writes a full `AppIcon.icns` and drops
  `CFBundleIconName`. Finder and the Dock cache icons: `lsregister -f` the app to refresh.

## Still TODO

- Media upload (posts and DMs). Search: `OR` queries (Bluesky can't), and the UI still says
  "Search Twitter".
- **Notifications**: mark them seen on Bluesky (`app.bsky.notification.updateSeen`) when the tab
  is read; `like-via-repost` / `repost-via-repost` are skipped; interactions only come from
  the newest 500 notifications (older mentions page in, older likes don't); serve `blocks/ids`,
  `mutes/users/ids`, `friendships/no_retweets/ids` now that `data.sql` asks for them.
- **Per-account persistence**: give the rest of `<tid>.accountd` (drafts, filters, cursors) a
  writable home (see the App Group bullet), after making the bridge's post/actor registries
  survive relaunches.
- **Sync the Node prototype**: lists + web-permalink helpers were added to `bridge.m` only; the
  `bridge/*.mjs` prototype lacks them. Mirror if you iterate there.

## Conventions

- Prefer Node for tooling/scripts where there's a choice.
- Never commit credentials. Keep them in a gitignored `./atproto.json` (session-only in chat).
- When you change bridge behavior, update **both** `bridge.m` and the `bridge/*.mjs` prototype
  (shipping app = `bridge.m`; the prototype is for fast iteration).
