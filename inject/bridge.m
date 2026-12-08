// bridge.m — the fake-Twitter bridge, running IN-PROCESS inside atbot.
//
// This is an Objective-C port of the Node prototype (bridge/*.mjs). It stands up a
// tiny loopback HTTP server on 127.0.0.1:<ephemeral> that the injected redirector
// (redirect.m) points Tweetbot's *.twitter.com / push.tapbots.com traffic at, and
// answers those Twitter 1.1 requests with Twitter-shaped JSON backed by atproto.
//
// No external process, no Node — the whole thing lives in the dylib, so a built
// atbot.app is fully self-contained. Credentials are read from the app bundle
// (Resources/atproto.json, written at build time) or the environment (dev).
#import <Foundation/Foundation.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <objc/runtime.h>
#import <objc/message.h>

#import "bridge.h"

// ---- small logging shim (shared with redirect.m) ---------------------------
extern void tblog(NSString *fmt, ...);

// ---- forward declarations (definitions live in the shapes section below) ----
static NSString *stableId(NSString *key);
static NSString *resolveActor(NSString *param, NSString *fallbackDid);
static NSString *selfUserId(void);
static BOOL dmReloadPartners(void);
static void learnReplyParentHandles(NSArray *posts);
static NSMutableDictionary<NSString *, NSString *> *gActorRegistry;      // id/handle -> did
static NSMutableDictionary<NSString *, NSDictionary *> *gPostRegistry;   // id -> {uri,cid,...}

#pragma mark - Credentials

static NSString *gHandle = nil;       // login identifier (handle or DID)
static NSString *gAppPassword = nil;  // Bluesky app password
static NSString *gPDSHint = nil;      // optional PDS override

// Loaded/derived session state.
static NSString *gDID = nil;
static NSString *gSessionHandle = nil;
static NSString *gPDS = nil;          // resolved PDS base URL
static NSString *gAccessJwt = nil;
static NSString *gRefreshJwt = nil;

static void loadCredentials(void) {
    // 1) env (developer runs), 2) bundled Resources/atproto.json (shipped atbot).
    NSDictionary<NSString *, NSString *> *env = NSProcessInfo.processInfo.environment;
    gHandle = env[@"BRIDGE_HANDLE"];
    gAppPassword = env[@"BRIDGE_APP_PASSWORD"];
    gPDSHint = env[@"BRIDGE_PDS"];
    if (gHandle.length && gAppPassword.length) { tblog(@"[bridge] creds from env (%@)", gHandle); return; }

    NSString *path = [[NSBundle mainBundle] pathForResource:@"atproto" ofType:@"json"];
    if (path) {
        NSData *d = [NSData dataWithContentsOfFile:path];
        NSDictionary *j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL] : nil;
        if ([j isKindOfClass:NSDictionary.class]) {
            gHandle = j[@"handle"] ?: j[@"identifier"];
            gAppPassword = j[@"appPassword"] ?: j[@"password"];
            gPDSHint = j[@"pds"];
            tblog(@"[bridge] creds from bundle atproto.json (%@)", gHandle);
            return;
        }
    }
    tblog(@"[bridge] no credentials (env or Resources/atproto.json) — reads will fail");
}

#pragma mark - Synchronous XRPC helper

// Perform a synchronous HTTP request and return parsed JSON (or raw via out-params).
// Runs on the server's background queue, so blocking is fine. Our own networking is
// to atproto hosts (bsky.social / plc.directory / the PDS), which the redirector
// leaves untouched (only *.twitter.com / push.tapbots.com get rewritten).
static NSData *httpRequestData(NSString *method, NSString *urlStr,
                               NSDictionary<NSString *, NSString *> *headers,
                               NSData *body, NSInteger *statusOut, NSString **errOut) {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
    req.HTTPMethod = method;
    for (NSString *k in headers) [req setValue:headers[k] forHTTPHeaderField:k];
    if (body) req.HTTPBody = body;

    __block NSData *outData = nil; __block NSInteger code = 0; __block NSError *netErr = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *error) {
            outData = data; netErr = error;
            if ([resp isKindOfClass:NSHTTPURLResponse.class]) code = ((NSHTTPURLResponse *)resp).statusCode;
            dispatch_semaphore_signal(sem);
        }];
    [task resume];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);

    if (statusOut) *statusOut = code;
    if (netErr) { if (errOut) *errOut = netErr.localizedDescription; return nil; }
    return outData ?: [NSData data];
}

static id httpRequestJSON(NSString *method, NSString *urlStr,
                          NSDictionary<NSString *, NSString *> *headers,
                          NSData *body, NSInteger *statusOut, NSString **errOut) {
    NSData *outData = httpRequestData(method, urlStr, headers, body, statusOut, errOut);
    if (!outData) return nil;
    if (!outData.length) return @{};
    id json = [NSJSONSerialization JSONObjectWithData:outData options:0 error:NULL];
    if (!json) { // non-JSON body
        if (errOut) *errOut = [[NSString alloc] initWithData:outData encoding:NSUTF8StringEncoding] ?: @"non-json";
        return nil;
    }
    return json;
}

static NSString *qstr(NSDictionary *params) {
    if (!params.count) return @"";
    NSMutableArray *parts = [NSMutableArray array];
    // URLQueryAllowedCharacterSet keeps & = + # as-is, but they're delimiters inside a
    // value (servers decode '+' as a space): feed cursors like "M0Gv…+…" broke paging.
    static NSCharacterSet *allowed; static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *s = [NSCharacterSet.URLQueryAllowedCharacterSet mutableCopy];
        [s removeCharactersInString:@"&=+#?"];
        allowed = s;
    });
    for (NSString *k in params) {
        id v = params[k];
        if (v == nil || v == NSNull.null) continue;
        // arrays become repeated params (XRPC style: feeds=a&feeds=b)
        for (id item in ([v isKindOfClass:NSArray.class] ? v : @[v])) {
            NSString *vs = [[item description] stringByAddingPercentEncodingWithAllowedCharacters:allowed];
            [parts addObject:[NSString stringWithFormat:@"%@=%@", k, vs]];
        }
    }
    return parts.count ? [@"?" stringByAppendingString:[parts componentsJoinedByString:@"&"]] : @"";
}

#pragma mark - atproto client

static NSString *jsonString(id obj, NSString *key) {
    id v = [obj isKindOfClass:NSDictionary.class] ? obj[key] : nil;
    return [v isKindOfClass:NSString.class] ? v : nil;
}

// handle/DID -> hosting PDS (so any PDS works, not just bsky.social).
static BOOL atpResolvePds(NSString *identifier, NSString **errOut) {
    NSString *did = identifier;
    if (![identifier hasPrefix:@"did:"]) {
        NSString *appView = @"https://public.api.bsky.app";
        NSString *url = [NSString stringWithFormat:@"%@/xrpc/com.atproto.identity.resolveHandle%@",
                         appView, qstr(@{ @"handle": [identifier stringByReplacingOccurrencesOfString:@"@" withString:@""] })];
        NSInteger code = 0; id r = httpRequestJSON(@"GET", url, nil, nil, &code, errOut);
        did = jsonString(r, @"did");
        if (!did) { if (errOut && !*errOut) *errOut = @"resolveHandle failed"; return NO; }
    }
    NSDictionary *doc = nil;
    if ([did hasPrefix:@"did:plc:"]) {
        doc = httpRequestJSON(@"GET", [NSString stringWithFormat:@"https://plc.directory/%@", did], nil, nil, NULL, errOut);
    } else if ([did hasPrefix:@"did:web:"]) {
        NSString *host = [[did substringFromIndex:8] stringByReplacingOccurrencesOfString:@":" withString:@"/"];
        doc = httpRequestJSON(@"GET", [NSString stringWithFormat:@"https://%@/.well-known/did.json", host], nil, nil, NULL, errOut);
    } else { if (errOut) *errOut = @"unsupported DID method"; return NO; }

    NSString *endpoint = nil;
    for (NSDictionary *svc in ([doc isKindOfClass:NSDictionary.class] ? doc[@"service"] : nil)) {
        if ([svc[@"id"] isEqual:@"#atproto_pds"] || [svc[@"type"] isEqual:@"AtprotoPersonalDataServer"]) {
            endpoint = svc[@"serviceEndpoint"]; break;
        }
    }
    if (!endpoint.length) { if (errOut) *errOut = @"no PDS endpoint in DID doc"; return NO; }
    gPDS = [endpoint hasSuffix:@"/"] ? [endpoint substringToIndex:endpoint.length - 1] : endpoint;
    gDID = did;
    return YES;
}

static BOOL atpLogin(NSString **errOut) {
    if (!gHandle.length || !gAppPassword.length) { if (errOut) *errOut = @"no credentials"; return NO; }
    if (gPDSHint.length) gPDS = [gPDSHint hasSuffix:@"/"] ? [gPDSHint substringToIndex:gPDSHint.length - 1] : gPDSHint;
    // Always resolve the hosting PDS from the handle/DID (sets gPDS + gDID). Even with
    // a hint we need gDID; resolve is cheap and authoritative.
    if (!atpResolvePds(gHandle, errOut)) { if (gPDSHint.length == 0) return NO; }

    NSData *body = [NSJSONSerialization dataWithJSONObject:@{ @"identifier": gHandle, @"password": gAppPassword } options:0 error:NULL];
    NSInteger code = 0;
    id r = httpRequestJSON(@"POST", [NSString stringWithFormat:@"%@/xrpc/com.atproto.server.createSession", gPDS],
                           @{ @"content-type": @"application/json" }, body, &code, errOut);
    if (![r isKindOfClass:NSDictionary.class] || !jsonString(r, @"accessJwt")) {
        if (errOut && !*errOut) *errOut = @"createSession failed";
        return NO;
    }
    gAccessJwt = r[@"accessJwt"]; gRefreshJwt = r[@"refreshJwt"];
    gDID = r[@"did"] ?: gDID; gSessionHandle = r[@"handle"] ?: gHandle;
    tblog(@"[bridge] logged in as %@ (%@)", gSessionHandle, gDID);
    return YES;
}

// Re-login on token expiry (app-password sessions don't always keep a usable refresh).
static BOOL atpRefresh(NSString **errOut) {
    if (gRefreshJwt.length) {
        NSInteger code = 0;
        id r = httpRequestJSON(@"POST", [NSString stringWithFormat:@"%@/xrpc/com.atproto.server.refreshSession", gPDS],
                               @{ @"authorization": [@"Bearer " stringByAppendingString:gRefreshJwt] }, nil, &code, NULL);
        if ([r isKindOfClass:NSDictionary.class] && jsonString(r, @"accessJwt")) {
            gAccessJwt = r[@"accessJwt"]; gRefreshJwt = r[@"refreshJwt"] ?: gRefreshJwt; return YES;
        }
    }
    return atpLogin(errOut);
}

// Authenticated XRPC against the account's PDS. `proxy` routes personalized app.bsky.*
// reads through the PDS to the AppView (the public AppView rejects them: AuthMissing).
// Not logged in yet (e.g. a request arrived during the initial async login, or the
// session was never established)? Log in inline. Serialized so concurrent requests at
// boot don't all hammer createSession. Handlers that read gDID must call this first.
static BOOL atpEnsureSession(NSString **errOut) {
    static NSObject *loginLock; static dispatch_once_t once; dispatch_once(&once, ^{ loginLock = [NSObject new]; });
    @synchronized (loginLock) {
        if (gAccessJwt && gPDS && gDID) return YES;
        return atpLogin(errOut);
    }
}

static NSString *const kAppViewProxy = @"did:web:api.bsky.app#bsky_appview";
static void ensureLabelers(void);
static NSString *acceptLabelersHeader(void);

// `proxy`: the atproto-proxy service the PDS forwards to (nil = the PDS itself).
static id atpAuthed(NSString *method, NSString *nsid, NSDictionary *params, NSData *body, NSString *proxy, NSString **errOut) {
    if (!atpEnsureSession(errOut)) return nil;
    NSString *url = [NSString stringWithFormat:@"%@/xrpc/%@%@", gPDS, nsid, qstr(params)];
    NSMutableDictionary *h = [NSMutableDictionary dictionary];
    if (gAccessJwt) h[@"authorization"] = [@"Bearer " stringByAppendingString:gAccessJwt];
    if (proxy) h[@"atproto-proxy"] = proxy;
    // The AppView only returns labels from the labelers named here (see Labels below).
    NSString *accept = [proxy isEqualToString:kAppViewProxy] ? acceptLabelersHeader() : nil;
    if (accept) h[@"atproto-accept-labelers"] = accept;
    if (body) h[@"content-type"] = @"application/json";

    NSInteger code = 0; NSString *err = nil;
    id r = httpRequestJSON(method, url, h, body, &code, &err);
    if (code == 400 || code == 401) { // token likely expired -> refresh + retry once
        if (atpRefresh(NULL)) {
            h[@"authorization"] = [@"Bearer " stringByAppendingString:gAccessJwt];
            err = nil; r = httpRequestJSON(method, url, h, body, &code, &err);
        }
    }
    if (code >= 400 || (!r && err)) { if (errOut) *errOut = err ?: [NSString stringWithFormat:@"%@ %ld", nsid, (long)code]; return nil; }
    return r;
}
static id atpView(NSString *nsid, NSDictionary *params, NSString **errOut) {
    ensureLabelers();
    return atpAuthed(@"GET", nsid, params, nil, kAppViewProxy, errOut);
}
static id atpCall(NSString *method, NSString *nsid, NSDictionary *params, NSData *body, NSString **errOut) { return atpAuthed(method, nsid, params, body, nil, errOut); }
// Bluesky DMs (chat.bsky.*): the PDS forwards to the chat service. The app password must
// have been created with "Allow access to your direct messages".
static id atpChat(NSString *method, NSString *nsid, NSDictionary *params, NSDictionary *json, NSString **errOut) {
    NSData *body = json ? [NSJSONSerialization dataWithJSONObject:json options:0 error:NULL] : nil;
    NSString *err = nil;
    id r = atpAuthed(method, nsid, params, body, @"did:web:api.bsky.chat#bsky_chat", &err);
    if (!r && [err.lowercaseString containsString:@"scope"]) // "Bad token scope"
        err = @"Bluesky DMs need an app password created with \"Allow access to your direct messages\" ticked";
    if (errOut) *errOut = err;
    return r;
}

// ---- writes (com.atproto.repo.*) -------------------------------------------
static NSString *nowISO(void) {
    static NSDateFormatter *f; static dispatch_once_t once;
    dispatch_once(&once, ^{ f = [NSDateFormatter new]; f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        f.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"; f.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"]; });
    return [f stringFromDate:[NSDate date]];
}

// Create a record in the user's repo; returns { uri, cid } or nil.
static NSDictionary *atpCreateRecord(NSString *collection, NSDictionary *record, NSString **errOut) {
    NSData *body = [NSJSONSerialization dataWithJSONObject:@{ @"repo": gDID ?: @"", @"collection": collection, @"record": record } options:0 error:NULL];
    id r = atpCall(@"POST", @"com.atproto.repo.createRecord", nil, body, errOut);
    return [r isKindOfClass:NSDictionary.class] ? r : nil;
}
// Delete a record given its at:// URI (at://did/collection/rkey).
static BOOL atpDeleteAtUri(NSString *atUri, NSString **errOut) {
    if (![atUri hasPrefix:@"at://"]) return NO;
    NSArray *parts = [[atUri substringFromIndex:5] componentsSeparatedByString:@"/"];
    if (parts.count < 3) return NO;
    NSData *body = [NSJSONSerialization dataWithJSONObject:@{ @"repo": parts[0], @"collection": parts[1], @"rkey": parts[2] } options:0 error:NULL];
    id r = atpCall(@"POST", @"com.atproto.repo.deleteRecord", nil, body, errOut);
    return r != nil;
}
// Fetch a single hydrated post (for fresh state + viewer like/repost record uris).
static NSDictionary *atpGetPost(NSString *uri, NSString **errOut) {
    id r = atpView(@"app.bsky.feed.getPosts", @{ @"uris": uri }, errOut);
    NSArray *posts = [r isKindOfClass:NSDictionary.class] ? r[@"posts"] : nil;
    if (posts.count) learnReplyParentHandles(posts);
    return posts.count ? posts[0] : nil;
}

// Hydrate many post uris at once (getPosts caps at 25 per call). uri -> post view.
static NSDictionary<NSString *, NSDictionary *> *atpGetPostsMap(NSArray<NSString *> *uris) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < uris.count; i += 25) {
        NSArray *chunk = [uris subarrayWithRange:NSMakeRange(i, MIN(25, uris.count - i))];
        id r = atpView(@"app.bsky.feed.getPosts", @{ @"uris": chunk }, NULL);
        for (NSDictionary *p in ([r isKindOfClass:NSDictionary.class] ? r[@"posts"] : @[])) if (p[@"uri"]) out[p[@"uri"]] = p;
    }
    learnReplyParentHandles(out.allValues);
    return out;
}

// Handle (or DID) -> DID: the actor registry first, else the public resolver. nil if unknown.
static NSString *resolveHandleToDid(NSString *handle) {
    if (!handle.length) return nil;
    if ([handle hasPrefix:@"did:"]) return handle;
    NSString *did = resolveActor(handle, nil);
    if ([did hasPrefix:@"did:"]) return did;
    id r = httpRequestJSON(@"GET", [NSString stringWithFormat:@"https://public.api.bsky.app/xrpc/com.atproto.identity.resolveHandle%@", qstr(@{ @"handle": handle })], nil, nil, NULL, NULL);
    did = jsonString(r, @"did");
    return did.length ? did : nil;
}

// Build atproto richtext facets (#tags, links, @mentions) from plain compose text, with
// UTF-8 byte offsets, so posted tags/links/mentions are tappable on Bluesky (and come back
// to Tweetbot as hashtags / urls / user_mentions entities).
static NSArray *buildFacets(NSString *text) {
    NSMutableArray *facets = [NSMutableArray array];
    NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding];
    // helper: UTF-16 range -> UTF-8 byte range
    NSUInteger (^byteAt)(NSUInteger) = ^NSUInteger(NSUInteger charIdx) {
        return [[text substringToIndex:MIN(charIdx, text.length)] lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    };
    // #tags, as the Bluesky app finds them (@atproto/api RichText's TAG_REGEX): a # or ＃ at
    // the start or after whitespace, then non-space characters, at least one of them not a
    // digit or punctuation. Trailing punctuation isn't part of the tag ("#atproto," ->
    // "atproto"), and tags over 64 characters are dropped. Zero-width characters end a tag.
    // A # inside a word (a URL's #fragment) isn't one.
    NSMutableArray<NSValue *> *tagRanges = [NSMutableArray array];
    NSRegularExpression *tagRe = [NSRegularExpression regularExpressionWithPattern:
        @"(^|\\s)[#\\x{FF03}]((?!\\x{FE0F})[^\\s\\x{AD}\\x{2060}\\x{200A}-\\x{200D}\\x{20E2}]*"
        @"[^0-9\\s\\p{P}\\x{AD}\\x{2060}\\x{200A}-\\x{200D}\\x{20E2}]+[^\\s\\x{AD}\\x{2060}\\x{200A}-\\x{200D}\\x{20E2}]*)"
        options:0 error:NULL];
    for (NSTextCheckingResult *m in [tagRe matchesInString:text options:0 range:NSMakeRange(0, text.length)]) {
        NSRange r = [m rangeAtIndex:2];
        NSString *tag = [[text substringWithRange:r] stringByReplacingOccurrencesOfString:@"\\p{P}+$" withString:@""
                                                                                 options:NSRegularExpressionSearch range:NSMakeRange(0, r.length)];
        if (!tag.length || tag.length > 64) continue;
        NSRange tr = NSMakeRange(r.location - 1, 1 + tag.length); // from the # (one UTF-16 unit, ＃ too)
        [tagRanges addObject:[NSValue valueWithRange:tr]];
        [facets addObject:@{ @"index": @{ @"byteStart": @(byteAt(tr.location)), @"byteEnd": @(byteAt(NSMaxRange(tr))) },
                             @"features": @[@{ @"$type": @"app.bsky.richtext.facet#tag", @"tag": tag }] }];
    }
    // NSDataDetector finds "todos.at" inside "#todos.at", which the Bluesky app calls a tag:
    // a link or mention that overlaps a tag is skipped.
    BOOL (^inTag)(NSRange) = ^BOOL(NSRange range) {
        for (NSValue *v in tagRanges) if (NSIntersectionRange(v.rangeValue, range).length) return YES;
        return NO;
    };
    // links
    NSDataDetector *det = [NSDataDetector dataDetectorWithTypes:NSTextCheckingTypeLink error:NULL];
    for (NSTextCheckingResult *m in [det matchesInString:text options:0 range:NSMakeRange(0, text.length)]) {
        NSString *uri = m.URL.absoluteString;
        if (!uri || inTag(m.range)) continue;
        [facets addObject:@{ @"index": @{ @"byteStart": @(byteAt(m.range.location)), @"byteEnd": @(byteAt(NSMaxRange(m.range))) },
                             @"features": @[@{ @"$type": @"app.bsky.richtext.facet#link", @"uri": uri }] }];
    }
    // @mentions -> resolve handle to DID
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"@([a-zA-Z0-9][a-zA-Z0-9.\\-]+\\.[a-zA-Z]{2,})" options:0 error:NULL];
    for (NSTextCheckingResult *m in [re matchesInString:text options:0 range:NSMakeRange(0, text.length)]) {
        if (inTag(m.range)) continue;
        NSString *did = resolveHandleToDid([text substringWithRange:[m rangeAtIndex:1]]);
        if (!did.length) continue;
        [facets addObject:@{ @"index": @{ @"byteStart": @(byteAt(m.range.location)), @"byteEnd": @(byteAt(NSMaxRange(m.range))) },
                             @"features": @[@{ @"$type": @"app.bsky.richtext.facet#mention", @"did": did }] }];
    }
    (void)utf8;
    return facets;
}

// Resolve a Tweetbot numeric status id -> atproto strong ref { uri, cid, rootUri, rootCid }.
static NSDictionary *resolvePostRef(NSString *statusId) {
    if (!statusId) return nil;
    @synchronized ([NSMutableDictionary class]) { return gPostRegistry[statusId]; }
}

#pragma mark - Labels (labeler badges after the author's name)

// Labelers (moderation services the user subscribes to) put labels on accounts, e.g.
// Puzzmo's "member" = "Puzzmonaut". The AppView only returns labels from the labelers named
// in the request's atproto-accept-labelers header, so every AppView read names the user's
// subscriptions (labelersPref). A label is shown as a badge, as in the Bluesky app, when a
// subscribed labeler defines it with severity inform/alert and the user's setting for it
// (contentLabelPref, else the definition's defaultSetting, else "warn") isn't "ignore".
// userFromProfile records each user's badges under the numeric id Tweetbot knows them by;
// redirect.m draws them after the name (bridge_user_labels).
static NSString *const kBskyModeration = @"did:plc:ar7c4by46qjdydhdevvrndac";
static NSDictionary *gLabelers;        // labeler did -> { icon, defs: { val -> labelValueDefinition } }
static NSDictionary *gLabelSettings;   // "<labeler did>|<val>" (or "|<val>": any labeler) -> visibility
static BOOL gAdultContent;
static NSString *gAcceptLabelers;      // the atproto-accept-labelers header value
static NSDate *gLabelersNextLoad;
static BOOL gLabelersLoading;
static NSMutableDictionary<NSString *, NSArray *> *gUserBadges; // user id -> [{ name, icon, alert }]
static NSObject *labelLock(void) {
    static NSObject *lock; static dispatch_once_t once; dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}
static NSString *acceptLabelersHeader(void) { @synchronized (labelLock()) { return gAcceptLabelers; } }

static NSArray *jsonArray(id obj, NSString *key) {
    id v = [obj isKindOfClass:NSDictionary.class] ? obj[key] : nil;
    return [v isKindOfClass:NSArray.class] ? v : @[];
}

// A labelValueDefinition's name in the user's language (else English, else the first).
static NSString *labelName(NSDictionary *def) {
    NSArray *locales = jsonArray(def, @"locales");
    NSString *lang = [NSLocale.preferredLanguages.firstObject componentsSeparatedByString:@"-"].firstObject ?: @"en";
    NSDictionary *pick = nil;
    for (NSString *want in @[lang, @"en"]) {
        for (NSDictionary *l in locales) if ([[jsonString(l, @"lang") componentsSeparatedByString:@"-"].firstObject isEqual:want]) { pick = l; break; }
        if (pick) break;
    }
    NSString *name = jsonString(pick ?: locales.firstObject, @"name");
    return name.length ? name : jsonString(def, @"identifier");
}

static void loadLabelers(void) {
    NSString *err = nil;
    id prefs = atpCall(@"GET", @"app.bsky.actor.getPreferences", nil, nil, &err); // served by the PDS itself
    if (![prefs isKindOfClass:NSDictionary.class]) {
        tblog(@"[labels] getPreferences failed: %@", err);
        @synchronized (labelLock()) { gLabelersNextLoad = [NSDate dateWithTimeIntervalSinceNow:60]; }
        return;
    }
    NSMutableArray<NSString *> *dids = [NSMutableArray array];
    NSMutableDictionary *settings = [NSMutableDictionary dictionary];
    BOOL adult = NO;
    for (NSDictionary *p in jsonArray(prefs, @"preferences")) {
        NSString *t = jsonString(p, @"$type");
        if ([t isEqual:@"app.bsky.actor.defs#labelersPref"]) {
            for (NSDictionary *l in jsonArray(p, @"labelers")) if (jsonString(l, @"did")) [dids addObject:l[@"did"]];
        } else if ([t isEqual:@"app.bsky.actor.defs#contentLabelPref"]) {
            NSString *label = jsonString(p, @"label"), *vis = jsonString(p, @"visibility");
            if (label && vis) settings[[NSString stringWithFormat:@"%@|%@", jsonString(p, @"labelerDid") ?: @"", label]] = vis;
        } else if ([t isEqual:@"app.bsky.actor.defs#adultContentPref"]) adult = [p[@"enabled"] boolValue];
    }
    NSMutableDictionary *labelers = [NSMutableDictionary dictionary];
    if (dids.count) {
        id r = atpAuthed(@"GET", @"app.bsky.labeler.getServices", @{ @"dids": dids, @"detailed": @"true" }, nil, kAppViewProxy, &err);
        if (!r) tblog(@"[labels] getServices failed: %@", err);
        for (NSDictionary *v in jsonArray(r, @"views")) {
            NSString *did = jsonString(v[@"creator"], @"did");
            if (!did) continue;
            NSMutableDictionary *defs = [NSMutableDictionary dictionary];
            for (NSDictionary *d in jsonArray(v[@"policies"], @"labelValueDefinitions"))
                if (jsonString(d, @"identifier")) defs[d[@"identifier"]] = d;
            // the labeler's avatar is the badge icon; the thumbnail size is plenty
            NSString *avatar = [jsonString(v[@"creator"], @"avatar") ?: @"" stringByReplacingOccurrencesOfString:@"/img/avatar/" withString:@"/img/avatar_thumbnail/"];
            labelers[did] = @{ @"icon": avatar, @"defs": defs };
        }
    }
    // The Bluesky app always includes Bluesky's own moderation service.
    NSMutableArray *accept = [dids mutableCopy];
    if (![dids containsObject:kBskyModeration]) [accept insertObject:[kBskyModeration stringByAppendingString:@";redact"] atIndex:0];
    @synchronized (labelLock()) {
        gLabelers = labelers; gLabelSettings = settings; gAdultContent = adult;
        gAcceptLabelers = [accept componentsJoinedByString:@", "];
        gLabelersNextLoad = [NSDate dateWithTimeIntervalSinceNow:600]; // settings change in the Bluesky app
    }
    tblog(@"[labels] %lu labeler subscriptions, %lu label settings", (unsigned long)dids.count, (unsigned long)settings.count);
}

// Before an AppView read: the first one waits for the labelers (so the first timeline
// already has its labels); later ones refresh them in the background when due.
static void ensureLabelers(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ loadLabelers(); });
    BOOL due;
    @synchronized (labelLock()) {
        due = !gLabelersLoading && gLabelersNextLoad && gLabelersNextLoad.timeIntervalSinceNow < 0;
        if (due) gLabelersLoading = YES;
    }
    if (due) dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        loadLabelers();
        @synchronized (labelLock()) { gLabelersLoading = NO; }
    });
}

// A profile view's labels -> the badges to show. *relevant: whether any label came from a
// subscribed labeler, i.e. the response was labelled for this user (chat views aren't).
static NSArray *badgesForLabels(NSArray *labels, BOOL *relevant) {
    NSDictionary *labelers, *settings; BOOL adult;
    @synchronized (labelLock()) { labelers = gLabelers; settings = gLabelSettings; adult = gAdultContent; }
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (NSDictionary *l in labels) {
        NSString *src = jsonString(l, @"src"), *val = jsonString(l, @"val");
        NSDictionary *labeler = src ? labelers[src] : nil;
        if (!labeler || !val.length || [val hasPrefix:@"!"] || [l[@"neg"] boolValue]) continue;
        *relevant = YES;
        NSDictionary *def = labeler[@"defs"][val];
        NSString *severity = jsonString(def, @"severity");
        BOOL alert = [severity isEqual:@"alert"];
        if (!alert && ![severity isEqual:@"inform"]) continue; // severity "none": no badge
        NSString *vis = settings[[NSString stringWithFormat:@"%@|%@", src, val]]
                     ?: settings[[@"|" stringByAppendingString:val]]
                     ?: jsonString(def, @"defaultSetting") ?: @"warn";
        if ([def[@"adultOnly"] boolValue] && !adult) vis = @"hide";
        if ([vis isEqual:@"ignore"]) continue;
        NSString *name = labelName(def);
        if (!name.length || [seen containsObject:name]) continue;
        [seen addObject:name];
        [out addObject:@{ @"name": name, @"icon": labeler[@"icon"] ?: @"", @"alert": @(alert) }];
    }
    return out;
}

static void recordUserBadges(NSString *userId, id labels) {
    if (![labels isKindOfClass:NSArray.class] || ![labels count]) return;
    BOOL relevant = NO;
    NSArray *badges = badgesForLabels(labels, &relevant);
    if (!relevant) return;
    @synchronized (labelLock()) {
        if (!gUserBadges) gUserBadges = [NSMutableDictionary dictionary];
        if (badges.count) gUserBadges[userId] = badges; else [gUserBadges removeObjectForKey:userId];
    }
}

NSArray<NSDictionary *> *bridge_user_labels(NSString *userId) {
    if (!userId.length) return nil;
    @synchronized (labelLock()) { return gUserBadges[userId]; }
}

#pragma mark - Shapes (atproto -> Twitter JSON)

// Stable 53-bit id derived from a DID/URI (Tweetbot wants numeric-ish ids).
static NSString *stableId(NSString *key) {
    unsigned long long h = 0;
    const unsigned long long M = 9007199254740881ULL;
    for (NSUInteger i = 0; i < key.length; ) {
        UTF32Char cp = [key characterAtIndex:i];
        if (CFStringIsSurrogateHighCharacter(cp) && i + 1 < key.length) {
            cp = CFStringGetLongCharacterForSurrogatePair(cp, [key characterAtIndex:i + 1]); i += 2;
        } else i += 1;
        h = (h * 131 + (unsigned long long)cp) % M;
    }
    return [NSString stringWithFormat:@"%llu", h];
}

#pragma mark - Status ids (time-ordered, like Twitter snowflakes)

// Tweetbot orders EVERY timeline by numeric id (-[PTHTweetbotObject compare:] compares
// tids) and pages with since_id/max_id taken from the first/last item, so a status id
// must grow with time exactly like a Twitter snowflake: ((ms - Twitter epoch) << 22) |
// 22 low bits. A hash id (stableId) shuffles the timeline. The time comes from the
// post's rkey — a TID, so the id is a pure function of the at:// uri: a reply's
// in_reply_to_status_id is computable from its parent's uri alone. User, list and media
// ids stay on stableId (nothing orders them).
static const long long kTwitterEpochMs = 1288834974657LL;

static long long nowMs(void) { return (long long)(NSDate.date.timeIntervalSince1970 * 1000.0); }
static BOOL plausibleMs(long long ms) { return ms > kTwitterEpochMs && ms < nowMs() + 86400000LL; }
static unsigned long long keyHash(NSString *key) { return strtoull(stableId(key ?: @"").UTF8String, NULL, 10); }
static long long snowflakeId(long long ms, unsigned long long low) {
    return ((ms - kTwitterEpochMs) << 22) | (long long)(low & 0x3FFFFF);
}

// ms since 1970 encoded in a TID record key (base32-sortable: 53 bits of µs + 10-bit
// clock id); 0 if `rkey` isn't a plausible TID.
static long long tidMs(NSString *rkey) {
    static const char *alphabet = "234567abcdefghijklmnopqrstuvwxyz";
    if (![rkey isKindOfClass:NSString.class] || rkey.length != 13) return 0;
    unsigned long long v = 0;
    for (NSUInteger i = 0; i < 13; i++) {
        unichar c = [rkey characterAtIndex:i];
        const char *p = (c > 0 && c < 128) ? strchr(alphabet, (char)c) : NULL;
        if (!p) return 0;
        v = (v << 5) | (unsigned long long)(p - alphabet);
    }
    long long ms = (long long)((v >> 10) / 1000);
    return plausibleMs(ms) ? ms : 0;
}

// ms since 1970 for an atproto datetime (any fractional precision); 0 if unparseable.
static long long isoMs(NSString *iso) {
    if (![iso isKindOfClass:NSString.class] || !iso.length) return 0;
    static NSISO8601DateFormatter *frac, *plain; static dispatch_once_t once;
    dispatch_once(&once, ^{
        frac = [NSISO8601DateFormatter new];
        frac.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
        plain = [NSISO8601DateFormatter new];
    });
    NSDate *d = [frac dateFromString:iso] ?: [plain dateFromString:iso];
    if (!d) { // e.g. microsecond precision: drop the fraction
        NSString *s = [iso stringByReplacingOccurrencesOfString:@"\\.[0-9]+" withString:@"" options:NSRegularExpressionSearch range:NSMakeRange(0, iso.length)];
        d = [plain dateFromString:s];
    }
    long long ms = d ? (long long)(d.timeIntervalSince1970 * 1000.0) : 0;
    return plausibleMs(ms) ? ms : 0;
}

// Status id for a post uri: its rkey TID time, else `iso` (createdAt/indexedAt), else a
// hash (sorts as ancient — only for non-TID rkeys with no date).
static NSString *postIdWithDate(NSString *uri, NSString *iso) {
    uri = [uri isKindOfClass:NSString.class] ? uri : @"";
    long long ms = tidMs(uri.lastPathComponent) ?: isoMs(iso);
    if (!ms) return stableId(uri);
    return [NSString stringWithFormat:@"%lld", snowflakeId(ms, keyHash(uri))];
}
static NSString *postId(NSString *uri) { return postIdWithDate(uri, nil); }
static NSString *postIdForPost(NSDictionary *post) {
    NSDictionary *rec = [post[@"record"] isKindOfClass:NSDictionary.class] ? post[@"record"] : nil;
    return postIdWithDate(post[@"uri"], rec[@"createdAt"] ?: post[@"indexedAt"]);
}
// A repost wrapper sorts by when it was reposted: the repost record's own TID, else
// the reason's indexedAt.
static NSString *repostId(NSDictionary *post, NSDictionary *reason) {
    NSString *rtUri = [reason[@"uri"] isKindOfClass:NSString.class] ? reason[@"uri"] : nil;
    if (tidMs(rtUri.lastPathComponent)) return postId(rtUri);
    NSString *key = [NSString stringWithFormat:@"%@#rt:%@", post[@"uri"], reason[@"by"][@"did"] ?: @""];
    long long ms = isoMs(reason[@"indexedAt"]);
    return ms ? [NSString stringWithFormat:@"%lld", snowflakeId(ms, keyHash(key))] : stableId(key);
}

// Reverse registry: Tweetbot addresses users by the numeric id / handle we hand out;
// atproto needs a DID or handle. Record both so users/show & user_timeline map back.
static NSMutableDictionary<NSString *, NSString *> *gActorRegistry = nil;
// Requests are served concurrently (opening a post fires the reply search and the
// reply-thread timeline at once), so the actor registry needs a lock.
static NSObject *actorLock(void) {
    static NSObject *lock; static dispatch_once_t once; dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}
// did -> handle, for naming who a reply answers (replyTarget). Same lock.
static NSMutableDictionary<NSString *, NSString *> *gHandleByDid = nil;
static void registerActor(NSString *did, NSString *handle) {
    @synchronized (actorLock()) {
        if (!gActorRegistry) gActorRegistry = [NSMutableDictionary dictionary];
        if (did.length) { gActorRegistry[stableId(did)] = did; gActorRegistry[did] = did; }
        if (handle.length) gActorRegistry[handle.lowercaseString] = did ?: handle;
        if ([did hasPrefix:@"did:"] && handle.length && ![handle hasPrefix:@"did:"]) {
            if (!gHandleByDid) gHandleByDid = [NSMutableDictionary dictionary];
            gHandleByDid[did] = handle;
        }
    }
}
static NSString *handleForDid(NSString *did) {
    if (!did.length) return nil;
    @synchronized (actorLock()) { return gHandleByDid[did]; }
}
static NSString *didOfAtUri(id uri) {
    if (![uri isKindOfClass:NSString.class] || ![uri hasPrefix:@"at://"]) return nil;
    NSString *did = [[uri substringFromIndex:5] componentsSeparatedByString:@"/"].firstObject;
    return did.length ? did : nil;
}
// The DID a reply answers: the author of its parent (from the parent's at:// uri).
static NSString *replyParentDid(NSDictionary *post) {
    NSDictionary *rec = [post[@"record"] isKindOfClass:NSDictionary.class] ? post[@"record"] : nil;
    NSDictionary *reply = [rec[@"reply"] isKindOfClass:NSDictionary.class] ? rec[@"reply"] : nil;
    return [reply[@"parent"] isKindOfClass:NSDictionary.class] ? didOfAtUri(reply[@"parent"][@"uri"]) : nil;
}
// A post view only names its parent by uri, so a reply whose parent author we haven't
// seen yet can't say who it answers. Look those authors up (getProfiles, 25 a call)
// before shaping the posts. Feed items and threads carry the parent itself instead.
static void learnReplyParentHandles(NSArray *posts) {
    NSMutableOrderedSet<NSString *> *missing = [NSMutableOrderedSet orderedSet];
    for (NSDictionary *p in posts) {
        if (![p isKindOfClass:NSDictionary.class]) continue;
        NSString *pdid = replyParentDid(p);
        NSString *author = [p[@"author"] isKindOfClass:NSDictionary.class] ? jsonString(p[@"author"], @"did") : nil;
        if (pdid && ![pdid isEqual:author] && !handleForDid(pdid)) [missing addObject:pdid];
    }
    NSArray *dids = missing.array;
    for (NSUInteger i = 0; i < dids.count; i += 25) {
        id pr = atpView(@"app.bsky.actor.getProfiles", @{ @"actors": [dids subarrayWithRange:NSMakeRange(i, MIN(25, dids.count - i))] }, NULL);
        for (NSDictionary *prof in ([pr isKindOfClass:NSDictionary.class] && [pr[@"profiles"] isKindOfClass:NSArray.class] ? pr[@"profiles"] : @[]))
            if ([prof isKindOfClass:NSDictionary.class]) registerActor(jsonString(prof, @"did"), jsonString(prof, @"handle"));
    }
}
static NSString *resolveActor(NSString *param, NSString *fallbackDid) {
    if (!param.length) return fallbackDid;
    NSString *hit;
    @synchronized (actorLock()) { hit = gActorRegistry[param] ?: gActorRegistry[param.lowercaseString]; }
    if (hit) return hit;
    BOOL allDigits = [param rangeOfCharacterFromSet:[NSCharacterSet.decimalDigitCharacterSet invertedSet]].location == NSNotFound;
    if (!allDigits && [param containsString:@"."]) return param; // already a handle
    if (allDigits) return fallbackDid;                            // unknown numeric -> self
    return param;
}

// Post registry: Tweetbot acts on a post by the numeric id we handed out, so record
// id -> { uri, cid, rootUri, rootCid[, reason] } whenever we serialize a post, so
// like/repost/reply/delete/statuses/show can recover the atproto strong-ref. A post can
// be known under several ids (its postId, a repost wrapper id, a ranked-feed id).
static NSMutableDictionary<NSString *, NSDictionary *> *gPostRegistry = nil;
static void registerPostId(NSString *sid, NSDictionary *post, NSDictionary *reason) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gPostRegistry = [NSMutableDictionary dictionary]; });
    NSString *uri = post[@"uri"]; if (![uri isKindOfClass:NSString.class] || !uri.length || !sid.length) return;
    NSDictionary *replyRoot = post[@"record"][@"reply"][@"root"];
    NSMutableDictionary *ref = [@{
        @"uri": uri, @"cid": post[@"cid"] ?: @"",
        @"rootUri": replyRoot[@"uri"] ?: uri, @"rootCid": replyRoot[@"cid"] ?: (post[@"cid"] ?: @""),
    } mutableCopy];
    if (reason) ref[@"reason"] = reason;
    // locked: redirect.m reads this from the main thread (bridge_post_web_url)
    @synchronized ([NSMutableDictionary class]) { gPostRegistry[sid] = ref; }
}
static void registerPost(NSDictionary *post) { registerPostId(postIdForPost(post), post, nil); }

// A repost wrapper's id (repostId) maps to the original post plus the repost reason,
// so statuses/show on a retweet id re-emits the same wrapper.
static void registerRepost(NSString *rtId, NSDictionary *post, NSDictionary *reason) {
    registerPostId(rtId, post, reason);
}

// A reply's parent may never have been serialized itself, but Tweetbot will
// statuses/show it by the in_reply_to_status_id we hand out (the conversation above
// a reply). Record its strong-ref so that id resolves; a full registerPost wins.
static void registerReplyParent(NSDictionary *reply) {
    NSDictionary *parent = reply[@"parent"], *root = reply[@"root"];
    NSString *uri = [parent isKindOfClass:NSDictionary.class] ? parent[@"uri"] : nil;
    if (![uri isKindOfClass:NSString.class] || !uri.length) return;
    if (![root isKindOfClass:NSDictionary.class]) root = parent;
    NSString *pid = postId(uri);
    @synchronized ([NSMutableDictionary class]) {
        if (!gPostRegistry || gPostRegistry[pid]) return;
        gPostRegistry[pid] = @{
            @"uri": uri, @"cid": parent[@"cid"] ?: @"",
            @"rootUri": root[@"uri"] ?: uri, @"rootCid": root[@"cid"] ?: (parent[@"cid"] ?: @""),
        };
    }
}

static NSString *twitterDate(NSString *iso) {
    static NSDateFormatter *in; static NSDateFormatter *out; static dispatch_once_t once;
    dispatch_once(&once, ^{
        in = [NSDateFormatter new]; in.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        in.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSSZZZZZ"; in.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
        out = [NSDateFormatter new]; out.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        out.dateFormat = @"EEE MMM dd HH:mm:ss '+0000' yyyy"; out.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
    });
    NSDate *d = iso ? [in dateFromString:iso] : nil;
    if (!d && iso) { in.dateFormat = @"yyyy-MM-dd'T'HH:mm:ssZZZZZ"; d = [in dateFromString:iso]; in.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSSZZZZZ"; }
    return [out stringFromDate:d ?: [NSDate date]];
}

static NSNumber *numId(NSString *s) { return @(strtoull(s.UTF8String, NULL, 10)); }

static NSDictionary *userFromProfile(NSDictionary *p) {
    if (![p isKindOfClass:NSDictionary.class]) return (id)NSNull.null;
    NSString *did = p[@"did"] ?: @"";
    NSString *handle = p[@"handle"] ?: @"";
    registerActor(did, handle);
    NSString *id_ = stableId(did);
    recordUserBadges(id_, p[@"labels"]);
    NSString *avatar = p[@"avatar"] ?: @"";
    return @{
        @"id_str": id_, @"id": numId(id_),
        @"screen_name": handle,
        // many profiles have displayName "" — Tweetbot would show a blank name
        @"name": [jsonString(p, @"displayName") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length ? p[@"displayName"] : handle,
        @"description": p[@"description"] ?: @"",
        @"location": @"", @"url": NSNull.null, @"protected": @NO, @"verified": @NO,
        @"followers_count": p[@"followersCount"] ?: @0,
        @"friends_count": p[@"followsCount"] ?: @0,
        @"statuses_count": p[@"postsCount"] ?: @0,
        @"favourites_count": @0, @"listed_count": @0,
        @"created_at": twitterDate(p[@"createdAt"]),
        @"profile_image_url_https": avatar, @"profile_image_url": avatar,
        @"profile_banner_url": p[@"banner"] ?: @"",
        @"following": @([p[@"viewer"][@"following"] isKindOfClass:NSString.class]),
        @"follow_request_sent": @NO,
    };
}

// UTF-8 byte offset (atproto facet index) -> UTF-16 index (NSString/Tweetbot).
static NSUInteger byteToChar(NSString *text, NSUInteger byteOffset) {
    if (byteOffset == 0) return 0;
    NSUInteger bytes = 0; __block NSUInteger result = text.length;
    __block NSUInteger acc = 0;
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length)
                             options:NSStringEnumerationByComposedCharacterSequences
                          usingBlock:^(NSString *sub, NSRange r, NSRange e, BOOL *stop) {
        if (acc >= byteOffset) { result = r.location; *stop = YES; return; }
        acc += [sub lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        if (acc >= byteOffset) { result = NSMaxRange(r); *stop = YES; }
    }];
    (void)bytes;
    return result;
}

// Twitter entity `indices` / display_text_range count Unicode CODE POINTS (not UTF-16
// units): Tweetbot converts them itself, so an emoji before an entity shifts it by one
// and can push it past the end of the text (entity dropped -> raw t.co shown, no media).
static NSUInteger cpCount(NSString *s) {
    NSUInteger n = 0, len = s.length;
    for (NSUInteger i = 0; i < len; i++) if (!CFStringIsSurrogateLowCharacter([s characterAtIndex:i])) n++;
    return n;
}
static NSUInteger cpAt(NSString *s, NSUInteger utf16Index) {
    return cpCount([s substringToIndex:MIN(utf16Index, s.length)]);
}

static NSString *prettyUrl(NSString *uri) {
    NSString *s = uri ?: @"";
    for (NSString *pre in @[@"https://", @"http://"]) if ([s.lowercaseString hasPrefix:pre]) { s = [s substringFromIndex:pre.length]; break; }
    if ([s.lowercaseString hasPrefix:@"www."]) s = [s substringFromIndex:4];
    if ([s hasSuffix:@"/"]) s = [s substringToIndex:s.length - 1];
    if (s.length > 30) s = [[s substringToIndex:27] stringByAppendingString:@"…"];
    return s;
}

// Tweetbot never loads media_url_https as-is: +[PTHTweetbotMedium
// twitterMediumURLFromString:sizeName:] rewrites it per size — "x.jpg" -> "x?format=jpg&name=large",
// and an extension-less path -> "x:large". Bluesky CDN paths have no extension, so
// "<cid>:large" 400s and the image cell stays blank. "<cid>@jpeg.jpg" becomes
// "<cid>@jpeg?format=jpg&name=large", which the CDN serves as JPEG (it ignores the query).
// A URL that already has an extension (video thumbnail.jpg) gets it doubled, so the
// rewriter strips only the copy: "thumbnail.jpg.jpg" -> "thumbnail.jpg?format=jpg&...".
static NSString *tweetbotMediaURL(NSString *src) {
    if (!src.length) return @"";
    NSString *ext = src.lastPathComponent.pathExtension;
    if (ext.length) return [src stringByAppendingFormat:@".%@", ext];
    return [src stringByAppendingString:[src hasSuffix:@"@jpeg"] ? @".jpg" : @"@jpeg.jpg"];
}
// Tweetbot parses an HLS master playlist itself (-[PTHTweetbotMediumMovie loadStreamData:],
// Model) with /RESOLUTION=(\d+)x(\d+),.*[\r\n]+(.*)/i into best/fastest streams, and gives a
// scheme-less variant URI the master URL with its WHOLE path replaced. Bluesky lists
// RESOLUTION last on each #EXT-X-STREAM-INF line (no comma after it) and uses relative URIs
// ("360p/video.m3u8?session_id=…"), so nothing parses, best/fastest stay nil and the player
// never starts. Fix: RESOLUTION goes first in the attribute list and every URI is made
// absolute against the master URL. redirect.m sends Tweetbot's fetch of a Bluesky
// playlist.m3u8 to /__hls; AVPlayer then fetches the variant playlists from Bluesky itself.
static NSString *absoluteURI(NSString *uri, NSURL *base) {
    return [NSURL URLWithString:uri relativeToURL:base].absoluteString ?: uri;
}
static NSString *hlsMasterForTweetbot(NSString *body, NSURL *base) {
    static NSRegularExpression *resRe, *uriRe; static dispatch_once_t once;
    dispatch_once(&once, ^{
        resRe = [NSRegularExpression regularExpressionWithPattern:@"(^|,)RESOLUTION=(\\d+x\\d+)(?=,|$)" options:NSRegularExpressionCaseInsensitive error:NULL];
        uriRe = [NSRegularExpression regularExpressionWithPattern:@"URI=\"([^\"]*)\"" options:0 error:NULL];
    });
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *raw in [body componentsSeparatedByString:@"\n"]) {
        NSString *line = [raw hasSuffix:@"\r"] ? [raw substringToIndex:raw.length - 1] : raw;
        if (![line hasPrefix:@"#"]) {
            [out addObject:[line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].length ? absoluteURI(line, base) : line];
            continue;
        }
        if ([line.uppercaseString hasPrefix:@"#EXT-X-STREAM-INF:"]) {
            NSUInteger colon = [line rangeOfString:@":"].location + 1;
            NSString *attrs = [line substringFromIndex:colon];
            NSTextCheckingResult *m = [resRe firstMatchInString:attrs options:0 range:NSMakeRange(0, attrs.length)];
            if (m) {
                NSString *rest = [attrs stringByReplacingCharactersInRange:m.range withString:@""];
                rest = [rest stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@","]];
                NSString *res = [attrs substringWithRange:[m rangeAtIndex:2]];
                line = [NSString stringWithFormat:@"%@RESOLUTION=%@%@", [line substringToIndex:colon], res, rest.length ? [@"," stringByAppendingString:rest] : @""];
            }
        }
        // Tag attributes can carry URIs too (#EXT-X-MEDIA / #EXT-X-I-FRAME-STREAM-INF).
        NSMutableString *tag = [line mutableCopy];
        for (NSTextCheckingResult *u in [[uriRe matchesInString:line options:0 range:NSMakeRange(0, line.length)] reverseObjectEnumerator]) {
            NSString *abs = absoluteURI([line substringWithRange:[u rangeAtIndex:1]], base);
            [tag replaceCharactersInRange:[u rangeAtIndex:1] withString:abs];
        }
        [out addObject:tag];
    }
    return [out componentsJoinedByString:@"\n"];
}

// Twitter "sizes" entry scaled to fit `box` (keeps the real aspect ratio).
static NSDictionary *fitSize(double w, double h, double box, NSString *resize) {
    double k = MIN(1.0, box / MAX(w, h));
    return @{ @"w": @(lround(w * k)), @"h": @(lround(h * k)), @"resize": resize };
}

// Render an atproto post record into Twitter text + entities with real `indices`,
// a `display_text_range` that hides the synthetic trailing media URL, and media.
// `linkCard`: the post's external embed is shown as a card (see cardStatus), so the
// trailing link isn't appended to the text. `replyTo` ({did, handle}, see replyTarget):
// start the text with "@handle ", as Twitter's replies did.
static NSDictionary *renderPost(NSDictionary *rec, NSDictionary *post, BOOL linkCard, NSDictionary *replyTo) {
    NSString *text = rec[@"text"] ?: @"";
    NSMutableArray *urls = [NSMutableArray array], *hashtags = [NSMutableArray array],
                   *mentions = [NSMutableArray array], *media = [NSMutableArray array];
    NSString *prefix = replyTo ? [NSString stringWithFormat:@"@%@ ", replyTo[@"handle"]] : @"";
    NSUInteger shift = cpCount(prefix); // facet indices are into `text`, after the prefix
    if (replyTo) {
        NSString *mid = stableId(replyTo[@"did"]);
        [mentions addObject:@{ @"screen_name": replyTo[@"handle"], @"name": replyTo[@"handle"], @"id_str": mid, @"id": numId(mid), @"indices": @[@0, @(shift - 1)] }];
    }

    for (NSDictionary *f in (rec[@"facets"] ?: @[])) {
        NSDictionary *index = f[@"index"];
        NSUInteger cs = byteToChar(text, [index[@"byteStart"] unsignedIntegerValue]);
        NSUInteger ce = byteToChar(text, [index[@"byteEnd"] unsignedIntegerValue]);
        if (ce > text.length) ce = text.length; if (cs > ce) cs = ce;
        NSString *slice = [text substringWithRange:NSMakeRange(cs, ce - cs)];
        NSArray *idx = @[@(shift + cpAt(text, cs)), @(shift + cpAt(text, ce))];
        for (NSDictionary *feat in (f[@"features"] ?: @[])) {
            NSString *t = feat[@"$type"];
            if ([t isEqual:@"app.bsky.richtext.facet#link"]) {
                NSString *uri = feat[@"uri"] ?: @"";
                [urls addObject:[@{ @"url": uri, @"expanded_url": uri, @"display_url": prettyUrl(uri), @"indices": idx } mutableCopy]];
            } else if ([t isEqual:@"app.bsky.richtext.facet#tag"]) {
                [hashtags addObject:@{ @"text": feat[@"tag"] ?: @"", @"indices": idx }];
            } else if ([t isEqual:@"app.bsky.richtext.facet#mention"]) {
                NSString *handle = [slice hasPrefix:@"@"] ? [slice substringFromIndex:1] : slice;
                NSString *mid = stableId(feat[@"did"] ?: @"");
                registerActor(feat[@"did"], handle);
                [mentions addObject:@{ @"screen_name": handle, @"name": handle, @"id_str": mid, @"id": numId(mid), @"indices": idx }];
            }
        }
    }

    NSMutableString *full = [[prefix stringByAppendingString:text] mutableCopy];
    NSUInteger displayEnd = cpCount(full);

    NSDictionary *embed = post[@"embed"];
    NSArray *imgs = embed[@"images"] ?: embed[@"media"][@"images"];
    if ([imgs isKindOfClass:NSArray.class] && imgs.count) {
        NSString *tco = [@"https://t.co/" stringByAppendingString:[stableId(post[@"uri"]) substringToIndex:MIN(10, stableId(post[@"uri"]).length)]];
        NSUInteger start = cpCount(full) + 1;
        [full appendFormat:@" %@", tco];
        NSUInteger end = cpCount(full);
        [imgs enumerateObjectsUsingBlock:^(NSDictionary *im, NSUInteger i, BOOL *stop) {
            NSString *src = im[@"fullsize"] ?: im[@"thumb"] ?: @"";
            NSString *mediaUrl = tweetbotMediaURL(src);
            NSDictionary *ar = im[@"aspectRatio"] ?: @{};
            double w = [ar[@"width"] doubleValue] ?: 1200, h = [ar[@"height"] doubleValue] ?: 900;
            NSString *mid = stableId([NSString stringWithFormat:@"%@#img%lu", post[@"uri"], (unsigned long)i]);
            [media addObject:@{
                @"id_str": mid, @"id": numId(mid), @"type": @"photo",
                @"media_url": mediaUrl, @"media_url_https": mediaUrl, @"url": tco,
                @"display_url": [@"pic.bsky.app/" stringByAppendingString:[stableId(post[@"uri"]) substringToIndex:MIN(6, stableId(post[@"uri"]).length)]],
                @"expanded_url": src, @"indices": @[@(start), @(end)],
                @"sizes": @{ @"large": fitSize(w, h, 2048, @"fit"),
                             @"medium": fitSize(w, h, 1200, @"fit"),
                             @"small": fitSize(w, h, 680, @"fit"),
                             @"thumb": @{@"w": @150, @"h": @150, @"resize": @"crop"} },
                @"ext_alt_text": im[@"alt"] ?: NSNull.null,
            }];
        }];
    }

    // Video (app.bsky.embed.video, also as recordWithMedia's media). Bluesky GIFs are
    // short videos with presentation "gif". Tweetbot's mediumWithEntity: takes the first
    // `application/x-mpegURL` variant for video/animated_gif (falling back to it when no
    // mp4 exists), so the HLS playlist alone is enough. Tweetbot then parses that master
    // playlist itself, which Bluesky's needs rewriting for (hlsMasterForTweetbot, /__hls).
    // media_url_https is the poster frame and goes through the same URL rewriter as photos.
    NSDictionary *vid = [embed[@"$type"] isEqual:@"app.bsky.embed.video#view"] ? embed
                      : [embed[@"media"][@"$type"] isEqual:@"app.bsky.embed.video#view"] ? embed[@"media"] : nil;
    if ([vid[@"playlist"] isKindOfClass:NSString.class]) {
        NSString *sid = stableId(post[@"uri"] ?: @"");
        NSString *tco = [@"https://t.co/" stringByAppendingString:[sid substringToIndex:MIN(10, sid.length)]];
        NSUInteger start = cpCount(full) + 1;
        [full appendFormat:@" %@", tco];
        NSUInteger end = cpCount(full);
        NSDictionary *ar = vid[@"aspectRatio"] ?: @{};
        double w = [ar[@"width"] doubleValue] ?: 1280, h = [ar[@"height"] doubleValue] ?: 720;
        BOOL gif = [vid[@"presentation"] isEqual:@"gif"];
        NSString *poster = tweetbotMediaURL(vid[@"thumbnail"]);
        NSArray *atParts = [post[@"uri"] hasPrefix:@"at://"] ? [[post[@"uri"] substringFromIndex:5] componentsSeparatedByString:@"/"] : nil;
        NSString *web = atParts.count >= 3 ? [NSString stringWithFormat:@"https://bsky.app/profile/%@/post/%@", atParts[0], atParts[2]] : vid[@"playlist"];
        NSString *mid = stableId([post[@"uri"] ?: @"" stringByAppendingString:@"#video"]);
        [media addObject:@{
            @"id_str": mid, @"id": numId(mid), @"type": gif ? @"animated_gif" : @"video",
            @"media_url": poster, @"media_url_https": poster, @"url": tco,
            @"display_url": [@"pic.bsky.app/" stringByAppendingString:[sid substringToIndex:MIN(6, sid.length)]],
            @"expanded_url": web, @"indices": @[@(start), @(end)],
            @"sizes": @{ @"large": fitSize(w, h, 2048, @"fit"),
                         @"medium": fitSize(w, h, 1200, @"fit"),
                         @"small": fitSize(w, h, 680, @"fit"),
                         @"thumb": @{@"w": @150, @"h": @150, @"resize": @"crop"} },
            @"video_info": @{
                @"aspect_ratio": @[@(lround(w)), @(lround(h))],
                @"variants": @[ @{ @"content_type": @"application/x-mpegURL", @"url": vid[@"playlist"] } ],
            },
            @"ext_alt_text": vid[@"alt"] ?: NSNull.null,
        }];
    }

    NSDictionary *ext = embed[@"external"] ?: embed[@"media"][@"external"];
    if (!linkCard && [ext[@"uri"] isKindOfClass:NSString.class]) {
        BOOL already = NO; for (NSDictionary *u in urls) if ([u[@"expanded_url"] isEqual:ext[@"uri"]]) { already = YES; break; }
        if (!already) {
            NSUInteger start = cpCount(full) + 1;
            [full appendFormat:@" %@", prettyUrl(ext[@"uri"])];
            [urls addObject:@{ @"url": ext[@"uri"], @"expanded_url": ext[@"uri"], @"display_url": prettyUrl(ext[@"uri"]), @"indices": @[@(start), @(cpCount(full))] }];
        }
    }

    NSMutableDictionary *entities = [@{ @"hashtags": hashtags, @"urls": urls, @"user_mentions": mentions, @"symbols": @[] } mutableCopy];
    if (media.count) entities[@"media"] = media;
    NSMutableDictionary *out = [@{ @"full_text": full, @"display_text_range": @[@0, @(displayEnd)], @"entities": entities } mutableCopy];
    if (media.count) out[@"extended_entities"] = @{ @"media": media };
    return out;
}

#pragma mark - Link cards (app.bsky.embed.external)

// Tweetbot has no link-preview view; the only boxed sub-view a status has is the quoted
// tweet. So an external embed is served as a synthetic `quoted_status`: the page title
// is the "user" name (the bold line), the site host the screen name, the description
// plus the link the text, and the thumbnail a photo. Card ids aren't posts, so they
// live in their own registry (status id and user id -> the JSON we handed out).
static NSMutableDictionary<NSString *, NSDictionary *> *gCardRegistry = nil;
static NSObject *cardLock(void) {
    static NSObject *lock; static dispatch_once_t once; dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}
static NSDictionary *cardForId(NSString *sid) {
    if (![sid isKindOfClass:NSString.class] || !sid.length) return nil;
    @synchronized (cardLock()) { return gCardRegistry[sid]; }
}
static NSString *trimmed(id v) {
    return [v isKindOfClass:NSString.class] ? [v stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : @"";
}
// The post's external embed, if it has anything worth a card (else the bare link stays
// in the text).
static NSDictionary *cardEmbed(NSDictionary *post) {
    NSDictionary *embed = post[@"embed"];
    if (![embed isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *ext = embed[@"external"];
    if (![ext isKindOfClass:NSDictionary.class] || ![ext[@"uri"] isKindOfClass:NSString.class] || ![ext[@"uri"] length]) return nil;
    if (!trimmed(ext[@"title"]).length && !trimmed(ext[@"description"]).length && !trimmed(ext[@"thumb"]).length) return nil;
    return ext;
}
static NSDictionary *cardStatus(NSDictionary *post, NSDictionary *ext) {
    NSString *uri = ext[@"uri"];
    NSString *host = [NSURL URLWithString:uri].host ?: prettyUrl(uri);
    if ([host.lowercaseString hasPrefix:@"www."]) host = [host substringFromIndex:4];
    NSString *title = trimmed(ext[@"title"]), *desc = trimmed(ext[@"description"]), *thumb = trimmed(ext[@"thumb"]);
    // GIF picker embeds (Tenor / Klipy) carry a stock title and "ALT: ..." as the description
    if ([host isEqual:@"media.tenor.com"] || [host isEqual:@"static.klipy.com"]) {
        title = @"GIF";
        if ([desc.lowercaseString hasPrefix:@"alt:"]) desc = trimmed([desc substringFromIndex:4]);
    }
    if (desc.length > 200) desc = [[desc substringToIndex:[desc rangeOfComposedCharacterSequenceAtIndex:199].location] stringByAppendingString:@"…"];

    NSString *key = [post[@"uri"] ?: @"" stringByAppendingString:@"#card"];
    NSString *sid = stableId(key), *uid = stableId([key stringByAppendingString:@"-site"]);

    // The text is the description plus the link. With a thumbnail the link IS the media
    // entity: the quote box prints a media entity's display_url even when it lies outside
    // display_text_range, so a separate hidden t.co would show up as a second URL.
    // Tweetbot dedupes users by screen name, so cards sharing a host would share one
    // "user" (and so one title), and a host that is also a real handle (theguardian.com)
    // would merge with that account. Make the screen name unique per card with an
    // invisible suffix: 20 bits of the card id as zero-width space / non-joiner.
    NSMutableString *screenName = [host mutableCopy];
    unsigned long long bits = strtoull(uid.UTF8String, NULL, 10);
    for (int i = 0; i < 20; i++) [screenName appendString:((bits >> i) & 1) ? @"\u200c" : @"\u200b"];

    NSMutableString *full = [desc mutableCopy];
    if (full.length) [full appendString:@"\n"];
    NSArray *linkIdx = @[@(cpCount(full)), @(cpCount(full) + cpCount(prettyUrl(uri)))];
    [full appendString:prettyUrl(uri)];
    NSUInteger displayEnd = cpCount(full);

    NSMutableDictionary *entities = [@{ @"hashtags": @[], @"urls": @[], @"user_mentions": @[], @"symbols": @[] } mutableCopy];
    NSArray *media = nil;
    if (thumb.length) {
        NSString *mediaUrl = tweetbotMediaURL(thumb);
        NSString *mid = stableId([key stringByAppendingString:@"-thumb"]);
        // og:image has no recorded size; 1.91:1 is the usual card shape
        media = @[@{
            @"id_str": mid, @"id": numId(mid), @"type": @"photo",
            @"media_url": mediaUrl, @"media_url_https": mediaUrl, @"url": uri,
            @"display_url": prettyUrl(uri), @"expanded_url": uri, @"indices": linkIdx,
            @"sizes": @{ @"large": fitSize(1200, 630, 2048, @"fit"), @"medium": fitSize(1200, 630, 1200, @"fit"),
                         @"small": fitSize(1200, 630, 680, @"fit"), @"thumb": @{@"w": @150, @"h": @150, @"resize": @"crop"} },
            @"ext_alt_text": NSNull.null,
        }];
        entities[@"media"] = media;
    } else {
        entities[@"urls"] = @[@{ @"url": uri, @"expanded_url": uri, @"display_url": prettyUrl(uri), @"indices": linkIdx }];
    }

    NSString *created = twitterDate(post[@"record"][@"createdAt"] ?: post[@"indexedAt"]);
    NSDictionary *user = @{
        @"id_str": uid, @"id": numId(uid),
        @"screen_name": screenName, @"name": title.length ? title : host,
        @"description": desc, @"location": @"", @"url": uri, @"protected": @NO, @"verified": @NO,
        @"followers_count": @0, @"friends_count": @0, @"statuses_count": @0,
        @"favourites_count": @0, @"listed_count": @0, @"created_at": created,
        @"profile_image_url_https": @"", @"profile_image_url": @"", @"profile_banner_url": @"",
        @"following": @NO, @"follow_request_sent": @NO,
    };
    NSMutableDictionary *status = [@{
        @"id_str": sid, @"id": numId(sid),
        @"full_text": full, @"text": full, @"display_text_range": @[@0, @(displayEnd)],
        @"truncated": @NO, @"created_at": created, @"user": user,
        @"retweet_count": @0, @"favorite_count": @0, @"reply_count": @0, @"quote_count": @0,
        @"is_quote_status": @NO, @"favorited": @NO, @"retweeted": @NO, @"lang": @"en",
        @"source": @"<a href=\"https://bsky.app\" rel=\"nofollow\">Bluesky</a>",
        @"in_reply_to_status_id_str": NSNull.null, @"in_reply_to_screen_name": NSNull.null,
        @"entities": entities, @"_card_url": uri,
    } mutableCopy];
    if (media) status[@"extended_entities"] = @{ @"media": media };
    @synchronized (cardLock()) {
        if (!gCardRegistry) gCardRegistry = [NSMutableDictionary dictionary];
        gCardRegistry[sid] = status; gCardRegistry[uid] = status;
    }
    return status;
}

// The quoted post inside an embed (app.bsky.embed.record / recordWithMedia), as a
// post-shaped dict (viewRecord carries the record under `value` and media under
// `embeds`). nil for blocked / deleted / non-post (feed, list, starter pack) embeds.
static NSDictionary *quotedPost(NSDictionary *embed) {
    if (![embed isKindOfClass:NSDictionary.class]) return nil;
    NSString *t = embed[@"$type"];
    NSDictionary *r = [t isEqual:@"app.bsky.embed.record#view"] ? embed[@"record"]
                    : [t isEqual:@"app.bsky.embed.recordWithMedia#view"] ? embed[@"record"][@"record"] : nil;
    if (![r isKindOfClass:NSDictionary.class] || ![r[@"$type"] isEqual:@"app.bsky.embed.record#viewRecord"]) return nil;
    NSMutableDictionary *p = [NSMutableDictionary dictionary];
    for (NSString *k in @[@"uri", @"cid", @"author", @"indexedAt", @"likeCount", @"repostCount", @"replyCount", @"quoteCount"]) if (r[k]) p[k] = r[k];
    p[@"record"] = r[@"value"] ?: @{};
    NSArray *embeds = r[@"embeds"];
    if ([embeds isKindOfClass:NSArray.class] && embeds.count) p[@"embed"] = embeds[0];
    return p;
}

static NSDictionary *statusFromPost(NSDictionary *post, BOOL allowQuote);
static NSDictionary *retweetWrapper(NSDictionary *status, NSDictionary *rendered, NSDictionary *post, NSDictionary *reason);

// `item[@"_id"]` (optional) forces the top-level status id: a ranked feed's position id,
// or the id statuses/show was asked for (Tweetbot merges the reply into the status it
// holds under that id, so it must come back under the same one).
// Who a reply answers, as { did, handle }: nil for a top-level post, a reply to the
// author's own post (a thread), a parent whose author we can't name, or a text that
// already starts with that @handle. Tweetbot 3.5.8 has no "replying to" line in a
// timeline row (it stores only the reply's status and user ids, and never reads
// in_reply_to_screen_name or display_text_range); Twitter put the "@parent " in
// full_text itself, which Tweetbot draws as is. So we do the same.
static NSDictionary *replyTarget(NSDictionary *post) {
    NSString *pdid = replyParentDid(post);
    if (!pdid) return nil;
    NSString *author = [post[@"author"] isKindOfClass:NSDictionary.class] ? jsonString(post[@"author"], @"did") : nil;
    if ([pdid isEqual:author]) return nil;
    NSString *handle = handleForDid(pdid);
    if (!handle.length || [handle isEqual:@"handle.invalid"]) return nil;
    NSString *text = jsonString(post[@"record"], @"text") ?: @"";
    NSString *at = [@"@" stringByAppendingString:handle];
    if ([text rangeOfString:at options:NSAnchoredSearch | NSCaseInsensitiveSearch].location != NSNotFound) return nil;
    return @{ @"did": pdid, @"handle": handle };
}

static NSDictionary *statusFromFeedItem(NSDictionary *item) {
    NSDictionary *post = item[@"post"] ?: item;
    // A feed item names the post's parent in full (reply.parent is a post view).
    NSDictionary *parentAuthor = [item[@"reply"] isKindOfClass:NSDictionary.class] && [item[@"reply"][@"parent"] isKindOfClass:NSDictionary.class]
        ? item[@"reply"][@"parent"][@"author"] : nil;
    if ([parentAuthor isKindOfClass:NSDictionary.class]) registerActor(jsonString(parentAuthor, @"did"), jsonString(parentAuthor, @"handle"));
    NSString *forcedId = [item[@"_id"] isKindOfClass:NSString.class] && [item[@"_id"] length] ? item[@"_id"] : nil;
    NSDictionary *status = statusFromPost(post, YES);
    NSDictionary *reason = item[@"reason"];
    // status carries full_text, so it doubles as the rendered text for the RT wrapper
    if ([reason[@"$type"] isEqual:@"app.bsky.feed.defs#reasonRepost"]) {
        NSDictionary *rt = retweetWrapper(status, status, post, reason);
        if (!forcedId || [rt[@"id_str"] isEqual:forcedId]) return rt;
        NSMutableDictionary *m = [rt mutableCopy];
        m[@"id_str"] = forcedId; m[@"id"] = numId(forcedId);
        registerPostId(forcedId, post, reason);
        return m;
    }
    if (!forcedId || [status[@"id_str"] isEqual:forcedId]) return status;
    NSMutableDictionary *m = [status mutableCopy];
    m[@"id_str"] = forcedId; m[@"id"] = numId(forcedId);
    registerPostId(forcedId, post, nil);
    return m;
}

// Twitter status for one hydrated post view. `allowQuote`: attach the embedded quoted
// post as `quoted_status` (one level only, like Twitter).
static NSDictionary *statusFromPost(NSDictionary *post, BOOL allowQuote) {
    NSDictionary *rec = post[@"record"] ?: @{};
    registerPost(post);
    NSString *id_ = postIdForPost(post);
    NSDictionary *q = allowQuote ? quotedPost(post[@"embed"]) : nil;
    // A link card takes the quote box when there is no real quote (one box per status).
    NSDictionary *card = allowQuote && !q[@"uri"] ? cardEmbed(post) : nil;
    NSDictionary *rendered = renderPost(rec, post, card != nil, replyTarget(post));
    NSMutableDictionary *status = [@{
        @"id_str": id_, @"id": numId(id_),
        @"full_text": rendered[@"full_text"], @"text": rendered[@"full_text"],
        @"display_text_range": rendered[@"display_text_range"],
        @"truncated": @NO,
        @"created_at": twitterDate(rec[@"createdAt"] ?: post[@"indexedAt"]),
        @"user": userFromProfile(post[@"author"]),
        @"retweet_count": post[@"repostCount"] ?: @0,
        @"favorite_count": post[@"likeCount"] ?: @0,
        @"reply_count": post[@"replyCount"] ?: @0,
        @"quote_count": post[@"quoteCount"] ?: @0,
        @"is_quote_status": @NO,
        @"favorited": @([post[@"viewer"][@"like"] isKindOfClass:NSString.class]),
        @"retweeted": @([post[@"viewer"][@"repost"] isKindOfClass:NSString.class]),
        @"lang": [rec[@"langs"] isKindOfClass:NSArray.class] && [rec[@"langs"] count] ? rec[@"langs"][0] : @"en",
        @"source": @"<a href=\"https://bsky.app\" rel=\"nofollow\">Bluesky</a>",
        @"in_reply_to_status_id_str": NSNull.null, @"in_reply_to_screen_name": NSNull.null,
        @"entities": rendered[@"entities"],
        @"_atproto_uri": post[@"uri"] ?: @"", @"_atproto_cid": post[@"cid"] ?: @"",
    } mutableCopy];
    if (rendered[@"extended_entities"]) status[@"extended_entities"] = rendered[@"extended_entities"];

    // Replies. Tweetbot threads purely on the NUMERIC in_reply_to_status_id /
    // in_reply_to_user_id (-[PTHTweetbotStatus _updateFromDictionary:] ignores the _str
    // forms), and its reply loaders keep only results whose in_reply_to_status_id is
    // the opened post — without these no post ever has replies.
    NSDictionary *reply = [rec[@"reply"] isKindOfClass:NSDictionary.class] ? rec[@"reply"] : nil;
    NSString *parentUri = [reply[@"parent"] isKindOfClass:NSDictionary.class] ? reply[@"parent"][@"uri"] : nil;
    if ([parentUri isKindOfClass:NSString.class] && [parentUri hasPrefix:@"at://"]) {
        registerReplyParent(reply);
        NSString *pid = postId(parentUri);
        NSString *puid = stableId([[parentUri substringFromIndex:5] componentsSeparatedByString:@"/"].firstObject ?: @"");
        status[@"in_reply_to_status_id"] = numId(pid); status[@"in_reply_to_status_id_str"] = pid;
        status[@"in_reply_to_user_id"] = numId(puid); status[@"in_reply_to_user_id_str"] = puid;
    }

    if (q[@"uri"] || card) {
        NSDictionary *qs = card ? cardStatus(post, card) : statusFromPost(q, NO);
        NSString *qsn = [qs[@"user"] isKindOfClass:NSDictionary.class] ? qs[@"user"][@"screen_name"] : @"";
        NSString *permalink = [NSString stringWithFormat:@"https://twitter.com/%@/status/%@", qsn, qs[@"id_str"]];
        status[@"is_quote_status"] = @YES;
        status[@"quoted_status_id_str"] = qs[@"id_str"];
        status[@"quoted_status_id"] = qs[@"id"];
        status[@"quoted_status"] = qs;
        status[@"quoted_status_permalink"] = @{ @"url": permalink, @"expanded": permalink, @"display": prettyUrl(permalink) };
    }
    return status;
}

static NSDictionary *retweetWrapper(NSDictionary *status, NSDictionary *rendered, NSDictionary *post, NSDictionary *reason) {
    {
        NSDictionary *by = userFromProfile(reason[@"by"]);
        NSString *sn = [status[@"user"] isKindOfClass:NSDictionary.class] ? status[@"user"][@"screen_name"] : @"";
        NSString *rtText = [NSString stringWithFormat:@"RT @%@: %@", sn, rendered[@"full_text"]];
        NSString *rtId = repostId(post, reason);
        registerRepost(rtId, post, reason);
        return @{
            @"id_str": rtId, @"id": numId(rtId),
            @"created_at": twitterDate(reason[@"indexedAt"]),
            @"user": by, @"text": rtText, @"full_text": rtText,
            @"display_text_range": @[@0, @(cpCount(rtText))],
            @"retweeted_status": status,
            @"retweet_count": status[@"retweet_count"], @"favorite_count": status[@"favorite_count"],
            @"entities": @{ @"hashtags": @[], @"urls": @[], @"user_mentions": @[], @"symbols": @[] },
        };
    }
}

static NSInteger clampCount(NSString *c) {
    NSInteger n = c ? c.integerValue : 40; if (n <= 0) n = 40;
    return MAX(1, MIN(100, n));
}

#pragma mark - Paging (since_id / max_id over atproto cursors)

// Tweetbot pages every timeline by id (-[PTHTweetbotTIDCursorPager ...QueryDictionary]):
// refresh = since_id <newest id>, scroll down = max_id <oldest id - 1>, and when a
// refresh returns >= 10 statuses that are all newer than what it had it opens a "gap"
// row, filled with max_id <gap's newest - 1> + since_id <gap's oldest - 1>. It reads
// the response's first/last status as its newest/oldest, so answers must be newest
// first, and anything outside (since_id, max_id] must be left out or it re-asks forever.
// atproto pages with opaque cursors instead, so per timeline we remember the cursor that
// continues after the oldest status of each page we hand out: a max_id request is
// "the page after id max_id + 1".
//
// Ranked feeds (Discover) aren't in time order, and Tweetbot always re-sorts by id, so
// time ids would scramble the ranking. A feed whose first page isn't chronological gets
// RANK ids instead: a refresh is numbered down from "now" in feed order (so each new
// batch sits on top, in the feed's own order), pages below it continue downwards, and a
// post keeps its rank id for the session so a refresh never shows it twice.

typedef NSDictionary *(^FeedFetch)(NSString *cursor, NSString **errOut); // -> { feed, cursor }

static const long long kRankStep = 4096; // 12 low bits of hash per rank; 1024 ranks per ms

static NSObject *feedLock(void) {
    static NSObject *lock; static dispatch_once_t once; dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}
// key -> { mode: "time"|"rank", cursors: { id -> cursor }, ids: { item key -> rank id } }
static NSMutableDictionary<NSString *, NSMutableDictionary *> *gFeedStates = nil;

static long long queryId(NSString *s) { return [s isKindOfClass:NSString.class] && s.length ? strtoll(s.UTF8String, NULL, 10) : 0; }
static long long statusIdOf(NSDictionary *status) { return queryId(status[@"id_str"]); }

// When an item entered the timeline: repost time for reposts, else the post's TID time.
static long long feedItemMs(NSDictionary *it) {
    NSDictionary *reason = it[@"reason"], *post = it[@"post"];
    if ([reason[@"$type"] isEqual:@"app.bsky.feed.defs#reasonRepost"])
        return tidMs([reason[@"uri"] isKindOfClass:NSString.class] ? [reason[@"uri"] lastPathComponent] : nil) ?: isoMs(reason[@"indexedAt"]);
    return tidMs([post[@"uri"] isKindOfClass:NSString.class] ? [post[@"uri"] lastPathComponent] : nil)
        ?: isoMs(post[@"record"][@"createdAt"] ?: post[@"indexedAt"]);
}
// Chronological feeds (Following, Mutuals, lists) come back newest-first, give or take
// a client clock; Discover is ~50% out of order.
static BOOL looksChronological(NSArray *items) {
    NSUInteger bad = 0; long long prev = LLONG_MAX;
    for (NSDictionary *it in items) { long long t = feedItemMs(it); if (t > prev) bad++; prev = t; }
    return bad <= MAX((NSUInteger)1, items.count / 10);
}
// Identity of a feed item for rank-id dedupe (a repost is its own item).
static NSString *feedItemKey(NSDictionary *it) {
    NSDictionary *reason = it[@"reason"];
    NSString *uri = [it[@"post"][@"uri"] isKindOfClass:NSString.class] ? it[@"post"][@"uri"] : @"";
    if (![reason[@"$type"] isEqual:@"app.bsky.feed.defs#reasonRepost"]) return uri;
    return [reason[@"uri"] isKindOfClass:NSString.class] ? reason[@"uri"] : [NSString stringWithFormat:@"%@#rt:%@", uri, reason[@"by"][@"did"] ?: @""];
}

// One Tweetbot page of the timeline `key` (since_id / max_id / count in `query`).
// `rankable`: a feed generator, which may be ranked rather than chronological.
static NSArray *pagedFeed(NSString *key, NSDictionary *query, BOOL rankable, FeedFetch fetch, NSString **errOut) {
    long long since = queryId(query[@"since_id"]), max = queryId(query[@"max_id"]);
    NSMutableDictionary *st; NSString *mode, *cursor = nil;
    @synchronized (feedLock()) {
        if (!gFeedStates) gFeedStates = [NSMutableDictionary dictionary];
        st = gFeedStates[key];
        if (!st) gFeedStates[key] = st = [@{ @"cursors": [NSMutableDictionary dictionary], @"ids": [NSMutableDictionary dictionary] } mutableCopy];
        // No since_id/max_id = Tweetbot holds nothing for this timeline (first load, or
        // it dropped it): forget which posts it was shown, or a ranked feed comes back empty.
        if (!since && !max) [st[@"ids"] removeAllObjects];
        mode = st[@"mode"];
        if (max) cursor = st[@"cursors"][[NSString stringWithFormat:@"%lld", max + 1]];
    }
    // A max_id we hold no cursor for (shouldn't happen in-process) falls back to walking
    // down from the top until the pages reach it.
    NSMutableArray *out = [NSMutableArray array];
    NSString *next = nil;
    long long top = max ? max + 1 : snowflakeId(nowMs(), 0); // rank ids are allocated below this
    NSUInteger rank = 0;
    for (int page = 0; page < 5; page++) {
        NSString *pageErr = nil;
        NSDictionary *r = fetch(cursor, &pageErr);
        if (![r isKindOfClass:NSDictionary.class]) {
            if (page == 0) { if (errOut) *errOut = pageErr ?: @"feed request failed"; return nil; }
            break;
        }
        NSArray *items = [r[@"feed"] isKindOfClass:NSArray.class] ? r[@"feed"] : @[];
        next = [r[@"cursor"] isKindOfClass:NSString.class] && [r[@"cursor"] length] ? r[@"cursor"] : nil;
        if (!mode) {
            // Judge from a real page only: Discover hands back a near-empty page once it
            // has served you most of what it has, which would read as "chronological".
            // Bluesky's own Discover is ranked whatever this page looks like.
            BOOL discover = [key hasSuffix:@"/app.bsky.feed.generator/whats-hot"];
            BOOL settled = discover || !rankable || items.count >= 10;
            mode = !rankable ? @"time"
                 : (discover || (items.count >= 3 && !looksChronological(items))) ? @"rank" : @"time";
            if (settled) {
                @synchronized (feedLock()) { st[@"mode"] = mode; }
                tblog(@"[bridge] feed %@ -> %@ ids", key, mode);
            }
        }
        // Items without their parent (search results are bare posts) name it via a lookup.
        NSMutableArray *bare = [NSMutableArray array];
        for (NSDictionary *it in items) {
            if (![it isKindOfClass:NSDictionary.class] || ![it[@"post"] isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *parent = [it[@"reply"] isKindOfClass:NSDictionary.class] ? it[@"reply"][@"parent"] : nil;
            if (![parent isKindOfClass:NSDictionary.class] || !jsonString(parent[@"author"], @"handle")) [bare addObject:it[@"post"]];
        }
        learnReplyParentHandles(bare);
        BOOL reachedSince = NO;
        for (NSDictionary *it in items) {
            if (![it isKindOfClass:NSDictionary.class] || ![it[@"post"] isKindOfClass:NSDictionary.class]) continue;
            if ([mode isEqual:@"rank"]) {
                NSString *k = feedItemKey(it); NSString *known;
                @synchronized (feedLock()) { known = st[@"ids"][k]; }
                if (known) continue; // already in this timeline under its rank id
                long long rid = top - (long long)(rank + 1) * kRankStep + (long long)(keyHash(k) & (kRankStep - 1));
                if (since && rid <= since) { reachedSince = YES; break; }
                rank++;
                NSString *ridStr = [NSString stringWithFormat:@"%lld", rid];
                @synchronized (feedLock()) {
                    if ([st[@"ids"] count] > 5000) [st[@"ids"] removeAllObjects];
                    st[@"ids"][k] = ridStr;
                }
                NSMutableDictionary *m = [it mutableCopy]; m[@"_id"] = ridStr;
                [out addObject:statusFromFeedItem(m)];
            } else {
                NSDictionary *s = statusFromFeedItem(it);
                long long sid = statusIdOf(s);
                if (max && sid > max) continue;
                if (since && sid <= since) { reachedSince = YES; continue; }
                [out addObject:s];
            }
        }
        if (out.count || reachedSince || !next || !items.count) break;
        cursor = next; // nothing new on this page (all seen / above max_id): keep going
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        long long x = statusIdOf(a), y = statusIdOf(b);
        return x > y ? NSOrderedAscending : x < y ? NSOrderedDescending : NSOrderedSame;
    }];
    if (out.count && next) @synchronized (feedLock()) {
        if ([st[@"cursors"] count] > 500) [st[@"cursors"] removeAllObjects];
        st[@"cursors"][[out.lastObject[@"id_str"] description]] = next;
    }
    return out;
}

// Keep statuses inside Tweetbot's (since_id, max_id] window, newest first — for
// sources we don't page (notifications).
static NSArray *statusesInRange(NSArray *statuses, NSDictionary *query) {
    long long since = queryId(query[@"since_id"]), max = queryId(query[@"max_id"]);
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *s in statuses) {
        long long sid = statusIdOf(s);
        if ((max && sid > max) || (since && sid <= since)) continue;
        [out addObject:s];
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        long long x = statusIdOf(a), y = statusIdOf(b);
        return x > y ? NSOrderedAscending : x < y ? NSOrderedDescending : NSOrderedSame;
    }];
    return out;
}

// A FeedFetch for an app.bsky.* view returning { feed, cursor }.
static FeedFetch viewFetch(NSString *nsid, NSDictionary *params) {
    return ^NSDictionary *(NSString *cursor, NSString **errOut) {
        NSMutableDictionary *p = [params mutableCopy];
        if (cursor) p[@"cursor"] = cursor;
        id r = atpView(nsid, p, errOut);
        return [r isKindOfClass:NSDictionary.class] ? r : nil;
    };
}

#pragma mark - Threads (replies under a post)

// Twitter had no "replies to X" endpoint, so when a post's detail view opens Tweetbot
// (PTHTweetbotStatus(ThreadCategory) loadReplyThreads:) fakes one with two requests,
// both carrying since_id = <post id> - 1:
//   search/tweets.json   q="to:<author> AND filter:replies"  -> first-level replies
//   user_timeline.json   include_rts=0 (per author)          -> deeper replies, which
//                        it chains into threads by in_reply_to_status_id
// We answer both from app.bsky.feed.getPostThread.

static void collectReplies(id node, NSUInteger depth, NSMutableArray *out) {
    if (![node isKindOfClass:NSDictionary.class]) return;
    // the parent of every reply below (replyTarget names it)
    NSDictionary *author = [node[@"post"] isKindOfClass:NSDictionary.class] ? node[@"post"][@"author"] : nil;
    if ([author isKindOfClass:NSDictionary.class]) registerActor(jsonString(author, @"did"), jsonString(author, @"handle"));
    for (NSDictionary *child in ([node[@"replies"] isKindOfClass:NSArray.class] ? node[@"replies"] : @[])) {
        // notFoundPost / blockedPost carry no `post`
        if (![child isKindOfClass:NSDictionary.class] || ![child[@"post"] isKindOfClass:NSDictionary.class]) continue;
        [out addObject:@{ @"post": child[@"post"], @"depth": @(depth) }];
        collectReplies(child, depth + 1, out);
    }
}

// Every reply under `uri` as { post, depth } (1 = direct reply). Cached briefly: one
// detail view asks for the same thread several times (search + a timeline per author).
static NSArray<NSDictionary *> *atpThreadReplies(NSString *uri, NSString **errOut) {
    static NSMutableDictionary<NSString *, NSArray *> *cache; // uri -> @[date, replies]
    @synchronized ([NSDate class]) {
        if (!cache) cache = [NSMutableDictionary dictionary];
        NSArray *hit = cache[uri];
        if (hit && -[hit[0] timeIntervalSinceNow] < 30) return hit[1];
    }
    id r = atpView(@"app.bsky.feed.getPostThread", @{ @"uri": uri, @"depth": @10, @"parentHeight": @0 }, errOut);
    if (![r isKindOfClass:NSDictionary.class]) return nil;
    NSMutableArray *out = [NSMutableArray array];
    collectReplies(r[@"thread"], 1, out);
    @synchronized ([NSDate class]) { cache[uri] = @[[NSDate date], out]; }
    return out;
}

// The id of the post the reply loaders are asking about: since_id is it minus one.
// Only meaningful if it's in the post registry (a real refresh's since_id + 1 isn't).
static NSString *openedIdForSinceId(NSString *sinceId) {
    unsigned long long v = sinceId.length ? strtoull(sinceId.UTF8String, NULL, 10) : 0;
    return v && resolvePostRef([NSString stringWithFormat:@"%llu", v + 1]) ? [NSString stringWithFormat:@"%llu", v + 1] : nil;
}

// Replies under the opened post as Twitter statuses; `directOnly` keeps first-level
// ones. Direct replies point in_reply_to_status_id at `openedId` — the id Tweetbot
// holds for the post — so linkage survives however that id was minted.
static NSArray *threadReplyStatuses(NSString *openedId, BOOL directOnly, NSString **errOut) {
    NSArray *replies = atpThreadReplies(resolvePostRef(openedId)[@"uri"], errOut);
    if (!replies) return nil;
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *r in replies) {
        BOOL direct = [r[@"depth"] integerValue] == 1;
        if (directOnly && !direct) continue;
        NSDictionary *s = statusFromFeedItem(@{ @"post": r[@"post"] });
        if (direct) {
            NSMutableDictionary *m = [s mutableCopy];
            m[@"in_reply_to_status_id"] = numId(openedId); m[@"in_reply_to_status_id_str"] = openedId;
            s = m;
        }
        [out addObject:s];
    }
    return out;
}

#pragma mark - Lists (Bluesky saved feeds + lists -> Twitter lists)

// Tweetbot's timeline title is a dropdown of the account's Twitter lists. We fill it
// with the user's saved Bluesky feeds (feed generators: Discover, Mutuals, ...) and
// saved lists, in the same order as the tabs in the Bluesky app (pinned first).
// Registry: Twitter list id -> { uri, kind: "feed"|"list", json: <twitter list> }.
static NSMutableDictionary<NSString *, NSDictionary *> *gListRegistry = nil;

static NSString *atUriRkey(NSString *uri) { return uri.lastPathComponent ?: @""; }

// Shape a feed generator view / graph list view as a Twitter list object.
// `owner` is the Twitter user the list is attributed to: Tweetbot's title-menu only
// shows lists the account OWNS (-[PTHTweetbotList isFromCurrentUser]: list.user.id ==
// account tid), so the caller passes the signed-in user, not the feed's creator.
static NSDictionary *twitterList(NSDictionary *view, NSString *kind, NSString *name, NSDictionary *ownerUser) {
    NSString *uri = view[@"uri"] ?: @"";
    NSString *id_ = stableId(uri);
    NSDictionary *creator = view[@"creator"];
    NSString *owner = [creator isKindOfClass:NSDictionary.class] ? (creator[@"handle"] ?: @"") : @"";
    NSString *slug = atUriRkey(uri);
    NSDictionary *json = @{
        @"id_str": id_, @"id": numId(id_),
        @"name": name, @"slug": slug,
        @"full_name": [NSString stringWithFormat:@"@%@/%@", owner, slug],
        @"uri": [NSString stringWithFormat:@"/%@/lists/%@", owner, slug],
        @"description": view[@"description"] ?: @"",
        @"mode": @"public", @"following": @YES,
        @"member_count": view[@"listItemCount"] ?: @0,
        @"subscriber_count": view[@"likeCount"] ?: @0,
        @"created_at": twitterDate(view[@"indexedAt"]),
        @"user": ownerUser ?: userFromProfile(creator),
        @"_atproto_uri": uri, @"_atproto_kind": kind,
    };
    @synchronized ([NSJSONSerialization class]) {
        if (!gListRegistry) gListRegistry = [NSMutableDictionary dictionary];
        gListRegistry[id_] = @{ @"uri": uri, @"kind": kind, @"json": json };
    }
    return json;
}

// The user's saved feeds + lists as Twitter lists (pinned first, app order).
static NSString *listViewName(NSDictionary *view) {
    return [(view[@"displayName"] ?: view[@"name"] ?: atUriRkey(view[@"uri"]))
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

// `accountId` is the numeric id Tweetbot knows the account by (it sends it as
// user_id); the lists are attributed to that user so they count as owned.
static NSArray *loadLists(NSString *accountId, NSString **errOut) {
    // Preferences live on the PDS itself (no AppView proxy).
    id prefs = atpCall(@"GET", @"app.bsky.actor.getPreferences", nil, nil, errOut);
    if (![prefs isKindOfClass:NSDictionary.class]) return nil;
    NSMutableArray<NSDictionary *> *saved = [NSMutableArray array]; // { type, value, pinned }
    NSDictionary *v1 = nil;
    for (NSDictionary *p in (prefs[@"preferences"] ?: @[])) {
        NSString *t = jsonString(p, @"$type");
        if ([t isEqual:@"app.bsky.actor.defs#savedFeedsPrefV2"]) {
            for (NSDictionary *it in (p[@"items"] ?: @[])) if ([it isKindOfClass:NSDictionary.class]) [saved addObject:it];
        } else if ([t isEqual:@"app.bsky.actor.defs#savedFeedsPref"]) v1 = p;
    }
    if (!saved.count && v1) { // legacy pref: plain uri arrays
        NSArray *pinned = v1[@"pinned"] ?: @[];
        for (NSString *u in pinned) [saved addObject:@{ @"value": u, @"pinned": @YES }];
        for (NSString *u in (v1[@"saved"] ?: @[])) if (![pinned containsObject:u]) [saved addObject:@{ @"value": u, @"pinned": @NO }];
    }

    // Order: pinned (tab order) then the rest. "timeline"/following is the home timeline — skip.
    NSMutableArray<NSDictionary *> *ordered = [NSMutableArray array];
    for (int pass = 0; pass < 2; pass++) for (NSDictionary *it in saved) {
        if ([it[@"pinned"] boolValue] != (pass == 0)) continue;
        NSString *value = jsonString(it, @"value");
        if (![value hasPrefix:@"at://"]) continue;
        NSString *kind = [value containsString:@"/app.bsky.graph.list/"] ? @"list" : @"feed";
        [ordered addObject:@{ @"uri": value, @"kind": kind }];
    }

    // Hydrate feed generators in one call; lists one by one (there are rarely many).
    NSMutableArray *feedUris = [NSMutableArray array];
    for (NSDictionary *o in ordered) if ([o[@"kind"] isEqual:@"feed"]) [feedUris addObject:o[@"uri"]];
    NSMutableDictionary *views = [NSMutableDictionary dictionary];
    if (feedUris.count) {
        id r = atpView(@"app.bsky.feed.getFeedGenerators", @{ @"feeds": feedUris }, errOut);
        for (NSDictionary *f in ([r isKindOfClass:NSDictionary.class] ? r[@"feeds"] : @[])) if (jsonString(f, @"uri")) views[f[@"uri"]] = f;
    }
    NSMutableArray<NSArray *> *found = [NSMutableArray array]; // [view, kind]
    NSCountedSet *names = [NSCountedSet set];
    for (NSDictionary *o in ordered) {
        NSDictionary *view = views[o[@"uri"]];
        if (!view && [o[@"kind"] isEqual:@"list"]) {
            id r = atpView(@"app.bsky.graph.getList", @{ @"list": o[@"uri"], @"limit": @1 }, NULL);
            view = [r isKindOfClass:NSDictionary.class] ? r[@"list"] : nil;
        }
        if (![view isKindOfClass:NSDictionary.class]) continue; // deleted feeds drop out
        [found addObject:@[view, o[@"kind"]]]; [names addObject:listViewName(view)];
    }

    // Owner = the signed-in user, under the id Tweetbot uses for the account.
    NSMutableDictionary *owner = nil;
    id me = atpView(@"app.bsky.actor.getProfile", @{ @"actor": gDID ?: @"" }, NULL);
    if ([me isKindOfClass:NSDictionary.class]) {
        owner = [userFromProfile(me) mutableCopy];
        if (accountId.length) { owner[@"id_str"] = accountId; owner[@"id"] = numId(accountId); }
    }

    NSMutableArray *out = [NSMutableArray array];
    for (NSArray *f in found) {
        NSDictionary *view = f[0];
        NSString *name = listViewName(view);
        // Two saved feeds can share a name (e.g. two "Mutuals") — tell them apart by creator.
        if ([names countForObject:name] > 1 && jsonString(view[@"creator"], @"handle"))
            name = [NSString stringWithFormat:@"%@ (%@)", name, view[@"creator"][@"handle"]];
        [out addObject:twitterList(view, f[1], name, owner)];
    }
    return out;
}

// Twitter list id (or slug) -> registry entry. Tweetbot remembers the selected list
// across launches, so a miss reloads the saved feeds before giving up.
static NSDictionary *resolveList(NSDictionary *query) {
    NSString *lid = query[@"list_id"] ?: query[@"id"];
    NSString *slug = query[@"slug"];
    for (int attempt = 0; attempt < 2; attempt++) {
        @synchronized ([NSJSONSerialization class]) {
            NSDictionary *hit = lid.length ? gListRegistry[lid] : nil;
            if (hit) return hit;
            if (slug.length) for (NSDictionary *e in gListRegistry.allValues) if ([e[@"json"][@"slug"] isEqual:slug]) return e;
        }
        if (attempt == 0) loadLists(query[@"user_id"], NULL);
    }
    return nil;
}

#pragma mark - Search (search/tweets, users/search, trends, saved searches)

// Tweetbot's search (PTHTweetbotStatusSearchCursor) sends q = "<what you typed>
// -filter:retweets" with result_type=recent&count=100 and pages it by id like any
// timeline (PTHTweetbotTIDCursorPager). app.bsky.feed.searchPosts speaks most of the same
// operators (from: to: mentions: since: until: lang: domain: #tag "phrase") but none of
// Twitter's filter:/min_* ones and no OR, so those come out of the query and run as tests
// on the results instead.

typedef BOOL (^PostTest)(NSDictionary *post);

// The post's embed (or, for a quote with media, its media part) has view type `type`.
static BOOL postHasEmbed(NSDictionary *post, NSString *type) {
    NSDictionary *e = post[@"embed"];
    if (![e isKindOfClass:NSDictionary.class]) return NO;
    if ([e[@"$type"] isEqual:type]) return YES;
    NSDictionary *m = e[@"media"];
    return [m isKindOfClass:NSDictionary.class] && [m[@"$type"] isEqual:type];
}
static BOOL postHasLink(NSDictionary *post) {
    if (postHasEmbed(post, @"app.bsky.embed.external#view")) return YES;
    NSArray *facets = [post[@"record"] isKindOfClass:NSDictionary.class] ? post[@"record"][@"facets"] : nil;
    for (NSDictionary *f in ([facets isKindOfClass:NSArray.class] ? facets : @[])) {
        NSArray *features = [f isKindOfClass:NSDictionary.class] ? f[@"features"] : nil;
        for (NSDictionary *feat in ([features isKindOfClass:NSArray.class] ? features : @[]))
            if ([feat isKindOfClass:NSDictionary.class] && [feat[@"$type"] isEqual:@"app.bsky.richtext.facet#link"]) return YES;
    }
    return NO;
}
// Twitter `filter:<name>` -> a test on a post view (nil = unsupported).
static PostTest searchFilter(NSString *name) {
    static NSDictionary<NSString *, PostTest> *tests; static dispatch_once_t once;
    dispatch_once(&once, ^{
        PostTest images = ^BOOL(NSDictionary *p) { return postHasEmbed(p, @"app.bsky.embed.images#view"); };
        PostTest videos = ^BOOL(NSDictionary *p) { return postHasEmbed(p, @"app.bsky.embed.video#view"); };
        tests = @{
            @"replies": ^BOOL(NSDictionary *p) { return [p[@"record"] isKindOfClass:NSDictionary.class] && [p[@"record"][@"reply"] isKindOfClass:NSDictionary.class]; },
            @"images": images, @"twimg": images,
            @"videos": videos, @"native_video": videos,
            @"media": [^BOOL(NSDictionary *p) { return images(p) || videos(p); } copy],
            @"links": ^BOOL(NSDictionary *p) { return postHasLink(p); },
            @"quote": ^BOOL(NSDictionary *p) { return quotedPost(p[@"embed"]) != nil; },
        };
    });
    return name ? tests[name.lowercaseString] : nil;
}

// Twitter search query -> searchPosts `q`, adding the operators Bluesky lacks to `tests`.
static NSString *blueskySearchQuery(NSString *q, NSMutableArray<PostTest> *tests) {
    static NSRegularExpression *tokenRe; static dispatch_once_t once;
    dispatch_once(&once, ^{ tokenRe = [NSRegularExpression regularExpressionWithPattern:@"-?\"[^\"]*\"|\\S+" options:0 error:NULL]; });
    NSMutableArray *terms = [NSMutableArray array];
    for (NSTextCheckingResult *m in [tokenRe matchesInString:q options:0 range:NSMakeRange(0, q.length)]) {
        NSString *tok = [q substringWithRange:m.range];
        if ([tok isEqual:@"AND"]) continue; // implicit in both
        BOOL neg = tok.length > 1 && [tok hasPrefix:@"-"];
        NSString *body = neg ? [tok substringFromIndex:1] : tok;
        NSRange colon = [body rangeOfString:@":"];
        NSString *op = colon.location != NSNotFound ? [body substringToIndex:colon.location].lowercaseString : nil;
        NSString *arg = colon.location != NSNotFound ? [body substringFromIndex:colon.location + 1] : @"";
        if ([op isEqual:@"filter"] || [op isEqual:@"exclude"] || [op isEqual:@"include"]) {
            // Search never returns reposts (so -filter:retweets, which Tweetbot always
            // appends, holds anyway); unsupported filters are dropped, not searched for.
            PostTest t = [arg.lowercaseString hasSuffix:@"retweets"] || [op isEqual:@"include"] ? nil : searchFilter(arg);
            if (!t) continue;
            PostTest test = (neg || [op isEqual:@"exclude"]) ? ^BOOL(NSDictionary *p) { return !t(p); } : t;
            [tests addObject:[test copy]];
            continue;
        }
        NSString *countKey = op ? @{ @"min_faves": @"likeCount", @"min_retweets": @"repostCount", @"min_replies": @"replyCount" }[op] : nil;
        if (countKey) {
            NSInteger n = arg.integerValue;
            PostTest test = ^BOOL(NSDictionary *p) { BOOL ok = [p[countKey] integerValue] >= n; return neg ? !ok : ok; };
            [tests addObject:[test copy]];
            continue;
        }
        if ([op isEqual:@"url"] && arg.length) { // Twitter matches URL text; Bluesky has domain:
            NSString *host = [arg componentsSeparatedByString:@"/"].firstObject;
            [terms addObject:[(neg ? @"-domain:" : @"domain:") stringByAppendingString:host]];
            continue;
        }
        [terms addObject:tok];
    }
    return [terms componentsJoinedByString:@" "];
}

// A FeedFetch over searchPosts (posts -> feed items) keeping only posts that pass
// `tests`. pagedFeed stops at an empty page, so a page the tests empty out moves on.
static FeedFetch searchFetch(NSString *bq, NSString *sort, NSInteger limit, NSArray<PostTest> *tests) {
    return ^NSDictionary *(NSString *cursor, NSString **errOut) {
        for (int page = 0; page < 3; page++) {
            NSMutableDictionary *p = [@{ @"q": bq, @"sort": sort, @"limit": @(limit) } mutableCopy];
            if (cursor) p[@"cursor"] = cursor;
            id r = atpView(@"app.bsky.feed.searchPosts", p, errOut);
            if (![r isKindOfClass:NSDictionary.class]) return nil;
            NSArray *posts = [r[@"posts"] isKindOfClass:NSArray.class] ? r[@"posts"] : @[];
            NSMutableArray *feed = [NSMutableArray array];
            for (NSDictionary *post in posts) {
                if (![post isKindOfClass:NSDictionary.class]) continue;
                BOOL ok = YES; for (PostTest t in tests) if (!t(post)) { ok = NO; break; }
                if (ok) [feed addObject:@{ @"post": post }];
            }
            NSString *next = [r[@"cursor"] isKindOfClass:NSString.class] && [r[@"cursor"] length] ? r[@"cursor"] : nil;
            if (feed.count || !next || !posts.count || page == 2) return next ? @{ @"feed": feed, @"cursor": next } : @{ @"feed": feed };
            cursor = next;
        }
        return @{ @"feed": @[] };
    };
}

// Mentions mixes in quotes of your posts (-[PTHTweetbotCurrentUserMentionsCursor
// _loadQuotesSinceTID:maxTID:block:]): it ORs the links of your recent posts (their
// twitterURL, which redirect.m points at bsky.app) into one search and keeps results that
// quote you. Bluesky answers that directly: app.bsky.feed.getQuotes. A query that is
// nothing but bsky.app post links -> their at:// uris (getQuotes wants the DID form);
// nil for any other query.
static NSArray<NSString *> *quotedPostUris(NSString *bq) {
    static NSRegularExpression *re; static dispatch_once_t once;
    dispatch_once(&once, ^{ re = [NSRegularExpression regularExpressionWithPattern:@"^https?://(?:www\\.)?bsky\\.app/profile/([^/\\s]+)/post/([^/\\s?#]+)/?$" options:NSRegularExpressionCaseInsensitive error:NULL]; });
    NSMutableArray<NSArray *> *links = [NSMutableArray array]; // [actor, rkey]
    for (NSString *tok in [bq componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet]) {
        if (!tok.length || [tok isEqual:@"OR"]) continue;
        NSTextCheckingResult *m = [re firstMatchInString:tok options:0 range:NSMakeRange(0, tok.length)];
        if (!m) return nil;
        [links addObject:@[[tok substringWithRange:[m rangeAtIndex:1]], [tok substringWithRange:[m rangeAtIndex:2]]]];
    }
    NSMutableArray *uris = [NSMutableArray array];
    for (NSArray *l in links) {
        NSString *did = resolveHandleToDid(l[0]);
        if (did) [uris addObject:[NSString stringWithFormat:@"at://%@/app.bsky.feed.post/%@", did, l[1]]];
    }
    return links.count ? uris : nil;
}
static NSArray *quoteStatuses(NSArray<NSString *> *uris, NSDictionary *query) {
    NSMutableArray *out = [NSMutableArray array]; NSMutableSet *seen = [NSMutableSet set];
    for (NSString *uri in uris) {
        id r = atpView(@"app.bsky.feed.getQuotes", @{ @"uri": uri, @"limit": @50 }, NULL);
        NSArray *posts = [r isKindOfClass:NSDictionary.class] && [r[@"posts"] isKindOfClass:NSArray.class] ? r[@"posts"] : @[];
        learnReplyParentHandles(posts);
        for (NSDictionary *post in posts) {
            if (![post isKindOfClass:NSDictionary.class] || ![post[@"uri"] isKindOfClass:NSString.class] || [seen containsObject:post[@"uri"]]) continue;
            [seen addObject:post[@"uri"]];
            [out addObject:statusFromFeedItem(@{ @"post": post })];
        }
    }
    return statusesInRange(out, query);
}

// Trends (the search view's trend list) = Bluesky's trending topics. Each is backed by a
// feed (link "/profile/<did>/feed/<rkey>"), and opening a trend searches its `query`
// (Tweetbot urlDecodes it), so the trend's name maps back to that feed here and the
// search is answered from the feed instead of a text search for the headline.
static NSMutableDictionary<NSString *, NSString *> *gTrendFeeds = nil; // normalized name -> feed uri
static NSObject *trendLock(void) {
    static NSObject *lock; static dispatch_once_t once; dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}
static NSString *trendKey(NSString *s) {
    NSArray *words = [s.lowercaseString componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return [[words filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]] componentsJoinedByString:@" "];
}
static NSString *trendFeedForQuery(NSString *bq) {
    @synchronized (trendLock()) { return gTrendFeeds[trendKey(bq)]; }
}
// "/profile/<actor>/feed/<rkey>" -> at://<did>/app.bsky.feed.generator/<rkey>
static NSString *feedUriFromLink(NSString *link) {
    NSArray<NSString *> *parts = [link componentsSeparatedByString:@"/"];
    if (parts.count != 5 || ![parts[1] isEqual:@"profile"] || ![parts[3] isEqual:@"feed"] || !parts[4].length) return nil;
    NSString *did = resolveHandleToDid(parts[2]);
    return did ? [NSString stringWithFormat:@"at://%@/app.bsky.feed.generator/%@", did, parts[4]] : nil;
}
static NSArray *loadTrends(NSString **errOut) {
    id r = atpView(@"app.bsky.unspecced.getTrends", @{ @"limit": @25 }, NULL);
    NSArray *items = [r isKindOfClass:NSDictionary.class] && [r[@"trends"] isKindOfClass:NSArray.class] ? r[@"trends"] : nil;
    if (!items) { // AppViews without getTrends: topics only (no post counts)
        r = atpView(@"app.bsky.unspecced.getTrendingTopics", @{ @"limit": @25 }, errOut);
        items = [r isKindOfClass:NSDictionary.class] && [r[@"topics"] isKindOfClass:NSArray.class] ? r[@"topics"] : nil;
    }
    if (!items) return nil;
    NSCharacterSet *ws = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSMutableArray *trends = [NSMutableArray array];
    for (NSDictionary *t in items) {
        if (![t isKindOfClass:NSDictionary.class]) continue;
        NSString *name = [jsonString(t, @"displayName") stringByTrimmingCharactersInSet:ws];
        if (!name.length) name = [jsonString(t, @"topic") stringByTrimmingCharactersInSet:ws];
        if (!name.length) continue;
        NSString *link = jsonString(t, @"link") ?: @"", *searchQ = name;
        NSString *feed = feedUriFromLink(link);
        if (feed) @synchronized (trendLock()) {
            if (!gTrendFeeds) gTrendFeeds = [NSMutableDictionary dictionary];
            gTrendFeeds[trendKey(name)] = feed;
        } else if ([link hasPrefix:@"/search?q="]) {
            searchQ = [[link substringFromIndex:10] stringByRemovingPercentEncoding] ?: name;
        }
        [trends addObject:@{
            @"name": name,
            @"query": [searchQ stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.alphanumericCharacterSet] ?: name,
            @"url": [@"https://bsky.app" stringByAppendingString:link],
            @"tweet_volume": [t[@"postCount"] isKindOfClass:NSNumber.class] ? t[@"postCount"] : NSNull.null,
            @"promoted_content": NSNull.null,
        }];
    }
    return trends;
}

// search/tweets for anything but the reply lookup.
static NSArray *searchStatuses(NSString *q, NSDictionary *query, NSString **errOut) {
    NSMutableArray<PostTest> *tests = [NSMutableArray array];
    NSString *bq = blueskySearchQuery(q, tests);
    if (!bq.length) return @[]; // nothing left to search for (searchPosts needs a q)
    NSArray *quoted = quotedPostUris(bq);
    if (quoted) return quoteStatuses(quoted, query);
    NSInteger limit = clampCount(query[@"count"]);
    NSString *trendFeed = trendFeedForQuery(bq);
    if (trendFeed) return pagedFeed(trendFeed, query, YES, viewFetch(@"app.bsky.feed.getFeed", @{ @"feed": trendFeed, @"limit": @(limit) }), errOut);
    // "popular" is ranked: rank ids keep searchPosts' order through Tweetbot's id sort.
    NSString *sort = [query[@"result_type"] isEqual:@"popular"] ? @"top" : @"latest";
    return pagedFeed([NSString stringWithFormat:@"search:%@:%@", sort, q], query, [sort isEqual:@"top"],
                     searchFetch(bq, sort, limit, tests), errOut);
}

// users/search (PTHTweetbotUserSearchCursor): only `q`, one page, no paging.
// searchActors returns basic profiles without counts, so hydrate via getProfiles.
static NSArray *searchUsers(NSString *q, NSString **errOut) {
    q = [q stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([q hasPrefix:@"@"]) q = [q substringFromIndex:1];
    if (!q.length) return @[];
    id r = atpView(@"app.bsky.actor.searchActors", @{ @"q": q, @"limit": @50 }, errOut);
    if (![r isKindOfClass:NSDictionary.class]) return nil;
    NSMutableArray *actors = [NSMutableArray array], *dids = [NSMutableArray array];
    for (NSDictionary *a in ([r[@"actors"] isKindOfClass:NSArray.class] ? r[@"actors"] : @[]))
        if (jsonString(a, @"did")) { [actors addObject:a]; [dids addObject:a[@"did"]]; }
    NSMutableDictionary *full = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < dids.count; i += 25) {
        id pr = atpView(@"app.bsky.actor.getProfiles", @{ @"actors": [dids subarrayWithRange:NSMakeRange(i, MIN(25, dids.count - i))] }, NULL);
        for (NSDictionary *p in ([pr isKindOfClass:NSDictionary.class] && [pr[@"profiles"] isKindOfClass:NSArray.class] ? pr[@"profiles"] : @[]))
            if (jsonString(p, @"did")) full[p[@"did"]] = p;
    }
    NSMutableArray *users = [NSMutableArray array];
    for (NSDictionary *a in actors) [users addObject:userFromProfile(full[a[@"did"]] ?: a)];
    return users;
}

#pragma mark - People (followers / following / reposted by, users/lookup)

// Tweetbot loads every list of people the same way (PTHTweetbotFollowersCursor,
// PTHTweetbotFollowingCursor, PTHTweetbotStatusRetweetsCursor, and the account's background
// follower/friend loaders): an `ids` endpoint answering { ids, next_cursor }
// (PTHTweetbotCursorCursorPager: cursor=-1 first, then next_cursor until it is 0), then a
// users/lookup for the ids it hasn't loaded. atproto pages people with opaque string
// cursors, so each one gets an integer stand-in.
static NSMutableDictionary<NSString *, NSString *> *gPeopleCursors = nil; // integer -> atproto cursor
static NSObject *peopleLock(void) {
    static NSObject *lock; static dispatch_once_t once; dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

// The DID a people request is about. An unknown numeric id stays unknown (never the
// signed-in user's lists in someone else's profile); the account's own id always resolves.
static NSString *peopleActor(NSString *param) {
    if (!param.length || [param isEqual:selfUserId()]) return gDID;
    return resolveActor(param, nil);
}

static NSDictionary *emptyIdsPage(void) {
    return @{ @"ids": @[], @"next_cursor": @0, @"next_cursor_str": @"0", @"previous_cursor": @0, @"previous_cursor_str": @"0" };
}

// One page of the profiles in r[listKey] from `nsid`, as Twitter's ids page. Every actor is
// registered so the users/lookup that follows can map its numeric id back to a DID.
static NSDictionary *peopleIdsPage(NSString *nsid, NSDictionary *params, NSString *listKey, NSString *cursorParam, NSString **errOut) {
    NSString *atCursor = nil;
    if (cursorParam.length && ![cursorParam isEqual:@"-1"] && ![cursorParam isEqual:@"0"]) {
        // unknown (a cursor saved by a previous launch): start over from the top
        @synchronized (peopleLock()) { atCursor = gPeopleCursors[cursorParam]; }
    }
    NSMutableDictionary *p = [params mutableCopy];
    p[@"limit"] = @100;
    if (atCursor) p[@"cursor"] = atCursor;
    id r = atpView(nsid, p, errOut);
    if (![r isKindOfClass:NSDictionary.class]) return nil;
    NSMutableArray *ids = [NSMutableArray array];
    for (NSDictionary *a in ([r[listKey] isKindOfClass:NSArray.class] ? r[listKey] : @[])) {
        NSString *did = jsonString(a, @"did");
        if (!did) continue;
        registerActor(did, jsonString(a, @"handle"));
        [ids addObject:numId(stableId(did))];
    }
    NSString *next = ids.count ? jsonString(r, @"cursor") : nil, *nextId = @"0";
    if (next.length) {
        nextId = stableId(next);
        if ([nextId isEqual:@"0"]) nextId = @"1";
        @synchronized (peopleLock()) {
            if (!gPeopleCursors || gPeopleCursors.count > 2000) gPeopleCursors = [NSMutableDictionary dictionary];
            gPeopleCursors[nextId] = next;
        }
    }
    return @{ @"ids": ids, @"next_cursor": numId(nextId), @"next_cursor_str": nextId,
              @"previous_cursor": @0, @"previous_cursor_str": @"0" };
}

// users/lookup (+[PTHTweetbotUser lookup:result:]): a POST of user_id=<id,…> (up to 100)
// for the users an ids page named that it hasn't loaded. It matches the answer array by
// `id` and marks the rest missing, so ids we can't map to a DID are simply left out.
// getProfiles takes 25 actors per call; the chunks run concurrently.
static NSArray *lookupUsers(NSString *userIds, NSString *screenNames) {
    NSMutableArray *actors = [NSMutableArray array], *users = [NSMutableArray array], *unknown = [NSMutableArray array];
    NSCharacterSet *ws = NSCharacterSet.whitespaceCharacterSet;
    for (NSString *raw in [userIds ?: @"" componentsSeparatedByString:@","]) {
        NSString *s = [raw stringByTrimmingCharactersInSet:ws];
        if (!s.length) continue;
        NSDictionary *card = cardForId(s); // a link card's synthetic "author"
        if (card) { [users addObject:card[@"user"]]; continue; }
        NSString *a = peopleActor(s);
        if (!a.length) [unknown addObject:s];
        else if (![actors containsObject:a]) [actors addObject:a];
    }
    // Ids Tweetbot remembers from a previous launch (its stored DM threads) aren't in the
    // in-memory registry yet; listing the DM conversations registers everyone in them.
    if (unknown.count && dmReloadPartners())
        for (NSString *s in unknown) {
            NSString *a = peopleActor(s);
            if (a.length && ![actors containsObject:a]) [actors addObject:a];
        }
    for (NSString *raw in [screenNames ?: @"" componentsSeparatedByString:@","]) {
        NSString *s = [raw stringByTrimmingCharactersInSet:ws];
        NSString *a = s.length ? resolveActor(s, nil) : nil;
        if (a.length && ![actors containsObject:a]) [actors addObject:a];
    }
    size_t chunks = (actors.count + 24) / 25;
    NSMutableArray *pages = [NSMutableArray array];
    for (size_t i = 0; i < chunks; i++) [pages addObject:NSNull.null];
    dispatch_apply(chunks, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^(size_t i) {
        NSArray *chunk = [actors subarrayWithRange:NSMakeRange(i * 25, MIN(25, actors.count - i * 25))];
        id pr = atpView(@"app.bsky.actor.getProfiles", @{ @"actors": chunk }, NULL);
        @synchronized (pages) { pages[i] = pr ?: NSNull.null; }
    });
    for (id pr in pages)
        for (NSDictionary *p in ([pr isKindOfClass:NSDictionary.class] && [pr[@"profiles"] isKindOfClass:NSArray.class] ? pr[@"profiles"] : @[]))
            if (jsonString(p, @"did")) [users addObject:userFromProfile(p)];
    return users;
}

// friendships/show (-[PTHTweetbotOtherUser updateRelationship:] reads relationship.source):
// the signed-in user's side of the relationship with the profile `prof`, from its viewer state.
static NSDictionary *relationshipJSON(NSDictionary *prof) {
    NSDictionary *v = [prof[@"viewer"] isKindOfClass:NSDictionary.class] ? prof[@"viewer"] : @{};
    BOOL following = [v[@"following"] isKindOfClass:NSString.class];
    BOOL followedBy = [v[@"followedBy"] isKindOfClass:NSString.class];
    BOOL blocked = [v[@"blocking"] isKindOfClass:NSString.class] || [v[@"blockedBy"] isEqual:@YES];
    // Who may start a Bluesky chat with them: "all", "following" (people they follow, the
    // default) or "none".
    NSDictionary *assoc = [prof[@"associated"] isKindOfClass:NSDictionary.class] ? prof[@"associated"] : nil;
    NSString *allow = jsonString([assoc[@"chat"] isKindOfClass:NSDictionary.class] ? assoc[@"chat"] : nil, @"allowIncoming") ?: @"following";
    BOOL canDM = !blocked && ([allow isEqual:@"all"] || ([allow isEqual:@"following"] && followedBy));
    NSString *sid = selfUserId(), *tid = stableId(jsonString(prof, @"did") ?: @"");
    return @{ @"relationship": @{
        @"source": @{
            @"id": numId(sid), @"id_str": sid, @"screen_name": gSessionHandle ?: gHandle ?: @"",
            @"following": @(following), @"followed_by": @(followedBy),
            @"blocking": @([v[@"blocking"] isKindOfClass:NSString.class]),
            @"blocked_by": @([v[@"blockedBy"] isEqual:@YES]),
            @"muting": @([v[@"muted"] isEqual:@YES]),
            @"can_dm": @(canDM),
            @"want_retweets": @YES, @"notifications_enabled": @NO, @"all_replies": @NO, @"marked_spam": @NO,
            @"following_received": @NO, @"following_requested": @NO, @"live_following": @NO,
        },
        @"target": @{
            @"id": numId(tid), @"id_str": tid, @"screen_name": jsonString(prof, @"handle") ?: @"",
            @"following": @(followedBy), @"followed_by": @(following),
            @"following_received": @NO, @"following_requested": @NO,
        },
    } };
}

// The Likes tab (PTHTweetbotFavoritesCursor) pages favorites/list by id like any timeline,
// but likes run in the order they were LIKED. Post ids would re-sort them by post date and
// break paging, so each liked post is served under its like record's TID id (viewer.like
// is our own like record when the viewer is the liker).
static FeedFetch likesFetch(NSInteger limit) {
    FeedFetch inner = viewFetch(@"app.bsky.feed.getActorLikes", @{ @"actor": gDID ?: @"", @"limit": @(limit) });
    return ^NSDictionary *(NSString *cursor, NSString **errOut) {
        NSDictionary *r = inner(cursor, errOut);
        if (![r[@"feed"] isKindOfClass:NSArray.class]) return r;
        NSMutableArray *feed = [NSMutableArray array];
        for (NSDictionary *it in r[@"feed"]) {
            NSDictionary *post = [it isKindOfClass:NSDictionary.class] && [it[@"post"] isKindOfClass:NSDictionary.class] ? it[@"post"] : nil;
            NSString *like = jsonString(post[@"viewer"], @"like");
            if (!tidMs(like.lastPathComponent)) { [feed addObject:it]; continue; }
            NSMutableDictionary *m = [it mutableCopy]; m[@"_id"] = postId(like);
            [feed addObject:m];
        }
        NSMutableDictionary *out = [r mutableCopy]; out[@"feed"] = feed;
        return out;
    };
}

// Mentions (mentions_timeline, also the base of the Notifications tab) are the mention and
// reply notifications. Likes and follows can fill whole pages of listNotifications, so one
// pagedFeed page reads notification pages until it holds `want` posts, up to 5 pages, or
// until it passes `sinceId`'s time (a refresh polls often: stop at what Tweetbot holds).
// Notifications carry only the raw record (no embed views / counts): hydrate via getPosts.
static FeedFetch mentionsFetch(NSInteger want, long long sinceId) {
    long long sinceMs = sinceId > 0 ? (sinceId >> 22) + kTwitterEpochMs : 0;
    return ^NSDictionary *(NSString *cursor, NSString **errOut) {
        NSMutableArray *notes = [NSMutableArray array], *uris = [NSMutableArray array];
        NSString *next = cursor;
        for (int page = 0; page < 5; page++) {
            NSMutableDictionary *params = [@{ @"limit": @100 } mutableCopy];
            if (next) params[@"cursor"] = next;
            NSString *err = nil; id r = atpView(@"app.bsky.notification.listNotifications", params, &err);
            if (![r isKindOfClass:NSDictionary.class]) {
                if (!page) { if (errOut) *errOut = err; return nil; }
                break;
            }
            BOOL passedSince = NO;
            for (NSDictionary *n in jsonArray(r, @"notifications")) {
                long long ms = isoMs(n[@"indexedAt"]);
                if (sinceMs && ms && ms < sinceMs) passedSince = YES;
                NSString *reason = jsonString(n, @"reason");
                if (!([reason isEqual:@"mention"] || [reason isEqual:@"reply"]) || !jsonString(n, @"uri")) continue;
                [notes addObject:n]; [uris addObject:n[@"uri"]];
            }
            next = jsonString(r, @"cursor");
            if (passedSince || !next.length || (NSInteger)notes.count >= want) break;
        }
        NSDictionary *hydrated = atpGetPostsMap(uris);
        NSMutableArray *feed = [NSMutableArray array];
        for (NSDictionary *n in notes) {
            NSDictionary *post = hydrated[n[@"uri"]] ?: @{ @"record": n[@"record"] ?: @{}, @"author": n[@"author"] ?: @{}, @"uri": n[@"uri"],
                                                         @"cid": n[@"cid"] ?: @"", @"indexedAt": n[@"indexedAt"] ?: @"" };
            [feed addObject:@{ @"post": post }];
        }
        return next.length ? @{ @"feed": feed, @"cursor": next } : @{ @"feed": feed };
    };
}

#pragma mark - Direct messages (chat.bsky.convo.*)

// Tweetbot speaks Twitter's DM events API (PTHTweetbotAccountMessages). It polls
// direct_messages/events/list.json?count=50[&cursor=] and keeps following next_cursor until
// it meets a message id it already holds (so a cold start pages through everything), files
// each message_create event into a thread keyed by the other user's id, sends with a JSON
// POST to events/new.json, deletes with DELETE events/destroy.json?id= and reloads one
// message with events/show.json?id=.
//
// Event ids are snowflakes from the message's TID, like post ids, so threads sort and
// "already have it" works. The list is a newest-first merge across the 1:1 conversations:
// listConvos (newest activity first) plus getMessages per conversation, cached by the
// conversation's rev. Page one is built lazily (a conversation whose last message is older
// than the page's last event can't contribute, so a quiet poll costs one listConvos); a
// cursor means a cold start that wants everything, so the rest is fetched concurrently.
static NSObject *dmLock(void) {
    static NSObject *lock; static dispatch_once_t once; dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}
static NSArray<NSDictionary *> *gDMConvos = nil;                           // 1:1 conversations, newest activity first
static NSMutableDictionary<NSString *, NSDictionary *> *gDMMessages = nil;  // convo id -> { rev, messages }
static NSMutableDictionary<NSString *, NSDictionary *> *gDMEvents = nil;    // event id -> { convoId, messageId }
static NSMutableDictionary<NSString *, NSString *> *gDMMarkedRead = nil;    // convo id -> message id Bluesky has as read

static NSString *dmOtherDid(NSDictionary *convo) {
    for (NSDictionary *m in ([convo[@"members"] isKindOfClass:NSArray.class] ? convo[@"members"] : @[])) {
        NSString *did = jsonString(m, @"did");
        if (did && ![did isEqual:gDID]) return did;
    }
    return nil;
}
static long long dmMessageMs(NSDictionary *msg) {
    return tidMs(jsonString(msg, @"id")) ?: isoMs(jsonString(msg, @"sentAt"));
}
static NSString *dmEventId(NSString *convoId, NSDictionary *msg) {
    NSString *key = [NSString stringWithFormat:@"%@/%@", convoId ?: @"", jsonString(msg, @"id") ?: @""];
    long long ms = dmMessageMs(msg);
    return ms ? [NSString stringWithFormat:@"%lld", snowflakeId(ms, keyHash(key))] : stableId(key);
}
// The event id of a conversation's newest message (0 when it has none).
static long long dmLastId(NSDictionary *convo) {
    NSDictionary *last = [convo[@"lastMessage"] isKindOfClass:NSDictionary.class] ? convo[@"lastMessage"] : nil;
    return last ? queryId(dmEventId(convo[@"id"], last)) : 0;
}
static NSComparisonResult (^const dmNewestFirst)(NSDictionary *, NSDictionary *) = ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
    long long x = [a[@"id"] longLongValue], y = [b[@"id"] longLongValue];
    return x > y ? NSOrderedAscending : x < y ? NSOrderedDescending : NSOrderedSame;
};

// One chat message as a Twitter message_create event.
static NSDictionary *dmEvent(NSDictionary *convo, NSDictionary *msg) {
    NSString *convoId = jsonString(convo, @"id") ?: @"", *eid = dmEventId(convoId, msg);
    NSString *sender = jsonString(msg[@"sender"], @"did") ?: @"";
    NSDictionary *r = renderPost(msg, @{}, NO, nil); // text + facets -> entities, code-point indices
    NSMutableString *text = [r[@"full_text"] mutableCopy];
    NSMutableDictionary *entities = [r[@"entities"] mutableCopy];
    // A shared post (app.bsky.embed.record) is linked like a shared tweet. The twitter.com
    // permalink opens it inside Tweetbot (statuses/show resolves the registered id).
    NSDictionary *q = quotedPost(msg[@"embed"]);
    if ([q[@"uri"] hasPrefix:@"at://"]) {
        NSDictionary *qs = statusFromPost(q, NO);
        NSString *handle = [qs[@"user"] isKindOfClass:NSDictionary.class] ? qs[@"user"][@"screen_name"] : nil;
        NSArray *at = [[q[@"uri"] substringFromIndex:5] componentsSeparatedByString:@"/"];
        NSString *permalink = [NSString stringWithFormat:@"https://twitter.com/%@/status/%@", handle ?: @"i", qs[@"id_str"]];
        NSString *web = [NSString stringWithFormat:@"https://bsky.app/profile/%@/post/%@", handle.length ? handle : at.firstObject, at.lastObject];
        if (text.length) [text appendString:@" "];
        NSUInteger start = cpCount(text);
        [text appendString:permalink];
        NSMutableArray *urls = [entities[@"urls"] mutableCopy] ?: [NSMutableArray array];
        [urls addObject:@{ @"url": permalink, @"expanded_url": permalink, @"display_url": prettyUrl(web), @"indices": @[@(start), @(cpCount(text))] }];
        entities[@"urls"] = urls;
    }
    @synchronized (dmLock()) {
        if (!gDMEvents || gDMEvents.count > 20000) gDMEvents = [NSMutableDictionary dictionary];
        gDMEvents[eid] = @{ @"convoId": convoId, @"messageId": jsonString(msg, @"id") ?: @"" };
    }
    NSString *recipient = [sender isEqual:gDID] ? stableId(dmOtherDid(convo) ?: @"") : selfUserId();
    return @{
        @"type": @"message_create", @"id": eid,
        @"created_timestamp": [NSString stringWithFormat:@"%lld", dmMessageMs(msg) ?: nowMs()],
        @"message_create": @{
            @"target": @{ @"recipient_id": recipient },
            @"sender_id": stableId(sender),
            @"message_data": @{ @"text": text, @"entities": entities },
        },
    };
}

// The 1:1 conversations (Twitter DMs have no groups), newest activity first. Members are
// registered so users/lookup (thread names and avatars) and sending can map ids to DIDs.
static NSArray *dmLoadConvos(NSString **errOut) {
    NSMutableArray *out = [NSMutableArray array];
    NSString *cursor = nil;
    for (int page = 0; page < 5; page++) {
        NSMutableDictionary *p = [@{ @"limit": @100 } mutableCopy];
        if (cursor) p[@"cursor"] = cursor;
        id r = atpChat(@"GET", @"chat.bsky.convo.listConvos", p, nil, errOut);
        if (![r isKindOfClass:NSDictionary.class]) { if (page == 0) return nil; break; }
        for (NSDictionary *c in ([r[@"convos"] isKindOfClass:NSArray.class] ? r[@"convos"] : @[])) {
            NSArray *members = [c[@"members"] isKindOfClass:NSArray.class] ? c[@"members"] : @[];
            if (members.count != 2 || !dmOtherDid(c) || !jsonString(c, @"id")) continue;
            for (NSDictionary *m in members) registerActor(jsonString(m, @"did"), jsonString(m, @"handle"));
            [out addObject:c];
        }
        cursor = jsonString(r, @"cursor");
        if (!cursor.length) break;
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        long long x = dmLastId(a), y = dmLastId(b);
        return x > y ? NSOrderedAscending : x < y ? NSOrderedDescending : NSOrderedSame;
    }];
    @synchronized (dmLock()) { gDMConvos = out; }
    return out;
}

// A conversation's messages (newest first, deleted ones dropped), cached by its rev.
// `cachedOnly`: whatever is cached, even for an older rev; nil when nothing is.
static NSArray *dmMessages(NSDictionary *convo, BOOL cachedOnly) {
    NSString *convoId = jsonString(convo, @"id"), *rev = jsonString(convo, @"rev") ?: @"";
    if (!convoId) return nil;
    @synchronized (dmLock()) {
        NSDictionary *hit = gDMMessages[convoId];
        if (hit && (cachedOnly || [hit[@"rev"] isEqual:rev])) return hit[@"messages"];
    }
    if (cachedOnly) return nil;
    NSMutableArray *msgs = [NSMutableArray array];
    NSString *cursor = nil;
    for (int page = 0; page < 10; page++) {
        NSMutableDictionary *p = [@{ @"convoId": convoId, @"limit": @100 } mutableCopy];
        if (cursor) p[@"cursor"] = cursor;
        id r = atpChat(@"GET", @"chat.bsky.convo.getMessages", p, nil, NULL);
        NSArray *batch = [r isKindOfClass:NSDictionary.class] && [r[@"messages"] isKindOfClass:NSArray.class] ? r[@"messages"] : nil;
        if (!batch) { if (page == 0) return nil; break; } // don't cache a failed fetch
        for (NSDictionary *m in batch)
            if ([m isKindOfClass:NSDictionary.class] && [m[@"$type"] isEqual:@"chat.bsky.convo.defs#messageView"]) [msgs addObject:m];
        cursor = jsonString(r, @"cursor");
        if (batch.count < 100 || !cursor.length) break; // a short page is the rest of the history
    }
    @synchronized (dmLock()) {
        if (!gDMMessages) gDMMessages = [NSMutableDictionary dictionary];
        gDMMessages[convoId] = @{ @"rev": rev, @"messages": msgs };
    }
    return msgs;
}

// Bluesky's read state -> Tweetbot's: a per-thread lastReadTID in the account's defaults
// ("MessagesLastRead.<other id>"), a received message being unread when it's newer.
// Written with +[PTHTweetbotDirectMessageThread _updateLastReadTID:threadKey:] (the thread
// key is "<account id>.<other id>"), which only moves forward, so this can mark threads read
// but never unread. Not the public updateLastReadTID:threadKey:, whose thread lookup creates
// (and stores) an empty thread for anyone Tweetbot hasn't loaded yet; a thread it already
// holds gets _updateCounts so its badge refreshes.
static void dmSyncReadState(NSArray *convos) {
    NSMutableArray *marks = [NSMutableArray array]; // @[ other user id, read-up-to event id ]
    for (NSDictionary *c in convos) {
        NSString *other = dmOtherDid(c);
        if (!other) continue;
        NSInteger unread = [c[@"unreadCount"] isKindOfClass:NSNumber.class] ? [c[@"unreadCount"] integerValue] : 0;
        long long upTo = 0;
        if (unread <= 0) {
            upTo = dmLastId(c);
            NSString *lastId = jsonString(c[@"lastMessage"], @"id");
            if (lastId) @synchronized (dmLock()) {
                if (!gDMMarkedRead) gDMMarkedRead = [NSMutableDictionary dictionary];
                gDMMarkedRead[c[@"id"]] = lastId; // nothing to tell Bluesky about this one
            }
        } else {
            // Read up to the newest received message before the `unread` newest. A stale
            // cache only lacks the newest messages, so it errs towards older (still unread).
            NSMutableArray *received = [NSMutableArray array];
            for (NSDictionary *m in (dmMessages(c, YES) ?: @[]))
                if (![jsonString(m[@"sender"], @"did") isEqual:gDID]) [received addObject:@{ @"id": @(queryId(dmEventId(c[@"id"], m))) }];
            [received sortUsingComparator:dmNewestFirst];
            if (received.count > (NSUInteger)unread) upTo = [received[unread][@"id"] longLongValue];
        }
        if (upTo > 0) [marks addObject:@[@(queryId(stableId(other))), @(upTo)]];
    }
    if (!marks.count) return;
    long long account = queryId(selfUserId());
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            Class T = objc_getClass("PTHTweetbotDirectMessageThread"), A = objc_getClass("PTHTweetbotAccount");
            SEL upd = sel_registerName("_updateLastReadTID:threadKey:");
            if (!T || ![T respondsToSelector:upd]) return;
            NSMutableSet *changed = [NSMutableSet set];
            for (NSArray *mk in marks) {
                NSString *key = [NSString stringWithFormat:@"%lld.%lld", account, [mk[0] longLongValue]];
                if (((BOOL (*)(id, SEL, long long, id))objc_msgSend)(T, upd, [mk[1] longLongValue], key)) [changed addObject:mk[0]];
            }
            if (!changed.count) return;
            id acct = A ? ((id (*)(id, SEL, long long))objc_msgSend)(A, sel_registerName("accountWithTID:"), account) : nil;
            id am = [acct respondsToSelector:sel_registerName("accountMessages")] ? ((id (*)(id, SEL))objc_msgSend)(acct, sel_registerName("accountMessages")) : nil;
            id threads = [am respondsToSelector:sel_registerName("threads")] ? ((id (*)(id, SEL))objc_msgSend)(am, sel_registerName("threads")) : nil;
            for (id th in ([threads isKindOfClass:NSArray.class] ? threads : @[])) {
                long long o = ((long long (*)(id, SEL))objc_msgSend)(th, sel_registerName("otherUserTID"));
                if ([changed containsObject:@(o)]) ((void (*)(id, SEL))objc_msgSend)(th, sel_registerName("_updateCounts"));
            }
            tblog(@"[bridge] dm: %lu thread(s) marked read from Bluesky", (unsigned long)changed.count);
        } @catch (id e) { tblog(@"[bridge] dm read sync failed: %@", e); }
    });
}

// One page of events/list: newest first, older than `cursor` (the last event id of the
// previous page) when given.
static NSDictionary *dmEventsPage(NSString *cursor, NSInteger count, NSString **errOut) {
    long long before = queryId(cursor);
    NSArray *convos = nil;
    @synchronized (dmLock()) { convos = gDMConvos; }
    if (!before || !convos) { convos = dmLoadConvos(errOut); if (!convos) return nil; }
    // Tweetbot only pages past the first page when it holds nothing newer (a cold start),
    // so it is about to want everything: fetch the stale conversations all at once.
    if (before) dispatch_apply(convos.count, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^(size_t i) { dmMessages(convos[i], NO); });
    NSMutableArray<NSDictionary *> *cands = [NSMutableArray array]; // { id, convo, msg }
    BOOL more = NO;
    for (NSDictionary *convo in convos) {
        if (cands.count >= (NSUInteger)count) {
            [cands sortUsingComparator:dmNewestFirst];
            // conversations come newest activity first: this one and all after it are older
            if (dmLastId(convo) <= [cands[count - 1][@"id"] longLongValue]) { more = YES; break; }
        }
        for (NSDictionary *m in (dmMessages(convo, NO) ?: @[])) {
            long long eid = queryId(dmEventId(convo[@"id"], m));
            if (!before || eid < before) [cands addObject:@{ @"id": @(eid), @"convo": convo, @"msg": m }];
        }
    }
    [cands sortUsingComparator:dmNewestFirst];
    if (cands.count > (NSUInteger)count) more = YES;
    NSMutableArray *events = [NSMutableArray array];
    for (NSUInteger i = 0; i < MIN(cands.count, (NSUInteger)count); i++) [events addObject:dmEvent(cands[i][@"convo"], cands[i][@"msg"])];
    if (!before) dmSyncReadState(convos);
    NSMutableDictionary *out = [@{ @"events": events, @"apps": @{} } mutableCopy];
    if (more && events.count) out[@"next_cursor"] = [events.lastObject[@"id"] description];
    return out;
}

// At most once per `seconds` (per *last), for the re-listing fallbacks below.
static BOOL dmThrottle(double *last, double seconds) {
    @synchronized (dmLock()) {
        double now = NSDate.timeIntervalSinceReferenceDate;
        if (now - *last < seconds) return NO;
        *last = now;
        return YES;
    }
}
static double gDMPartnersAt = 0, gDMIndexedAt = 0;

// Re-list the conversations so every DM partner is registered (users/lookup of ids that
// Tweetbot's stored threads carry over from a previous launch). Throttled.
static BOOL dmReloadPartners(void) {
    return dmThrottle(&gDMPartnersAt, 60) && dmLoadConvos(NULL) != nil;
}

// The { convoId, messageId } behind an event id. Ids from a previous launch (Tweetbot keeps
// its messages.sql) aren't registered until they're served again, so a miss re-indexes every
// conversation (at most once a minute).
static NSDictionary *dmLookupEvent(NSString *eid) {
    NSDictionary *ev;
    @synchronized (dmLock()) { ev = gDMEvents[eid ?: @""]; }
    if (ev || !eid.length || !dmThrottle(&gDMIndexedAt, 60)) return ev;
    NSArray *convos = dmLoadConvos(NULL);
    dispatch_apply(convos.count, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^(size_t i) { dmMessages(convos[i], NO); });
    @synchronized (dmLock()) {
        if (!gDMEvents) gDMEvents = [NSMutableDictionary dictionary];
        for (NSDictionary *c in convos)
            for (NSDictionary *m in (gDMMessages[c[@"id"]][@"messages"] ?: @[]))
                gDMEvents[dmEventId(c[@"id"], m)] = @{ @"convoId": c[@"id"], @"messageId": jsonString(m, @"id") ?: @"" };
        ev = gDMEvents[eid];
    }
    return ev;
}

// The cached message behind an event id we handed out, as { convo, msg } (nil if unknown).
static NSDictionary *dmFindEvent(NSString *eid) {
    NSDictionary *ev = dmLookupEvent(eid);
    if (!ev) return nil;
    NSArray *convos;
    @synchronized (dmLock()) { convos = gDMConvos; }
    for (NSDictionary *c in convos) {
        if (![c[@"id"] isEqual:ev[@"convoId"]]) continue;
        for (NSDictionary *m in (dmMessages(c, NO) ?: @[]))
            if ([jsonString(m, @"id") isEqual:ev[@"messageId"]]) return @{ @"convo": c, @"msg": m };
    }
    return nil;
}

void bridge_dm_mark_read(long long otherUserTID, long long lastReadTID) {
    (void)otherUserTID;
    NSString *eid = [NSString stringWithFormat:@"%lld", lastReadTID];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary *ev = dmLookupEvent(eid);
        @synchronized (dmLock()) {
            if (!ev || [gDMMarkedRead[ev[@"convoId"]] isEqual:ev[@"messageId"]]) return; // unknown, or already read
            if (!gDMMarkedRead) gDMMarkedRead = [NSMutableDictionary dictionary];
            gDMMarkedRead[ev[@"convoId"]] = ev[@"messageId"];
        }
        NSString *err = nil;
        id r = atpChat(@"POST", @"chat.bsky.convo.updateRead", nil, @{ @"convoId": ev[@"convoId"], @"messageId": ev[@"messageId"] }, &err);
        tblog(@"[bridge] dm read -> Bluesky (%@): %@", ev[@"convoId"], r ? @"ok" : err);
    });
}

// Saved searches: Bluesky keeps none server-side, so they live in the app's own
// defaults (the sandbox container, so they survive relaunches and dylib reloads).
// Stored as { id, query, createdAt }; id = stableId(query), so saving twice is a no-op.
static NSString *const kSavedSearchesKey = @"atbotSavedSearches";
static NSObject *savedSearchLock(void) {
    static NSObject *lock; static dispatch_once_t once; dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}
static NSArray<NSDictionary *> *savedSearches(void) {
    NSArray *a = [NSUserDefaults.standardUserDefaults arrayForKey:kSavedSearchesKey];
    return [a isKindOfClass:NSArray.class] ? a : @[];
}
static NSDictionary *savedSearchJSON(NSDictionary *s) {
    NSString *sid = [s[@"id"] description] ?: @"0";
    return @{ @"id": numId(sid), @"id_str": sid, @"name": s[@"query"] ?: @"", @"query": s[@"query"] ?: @"",
              @"created_at": twitterDate(s[@"createdAt"]), @"position": NSNull.null };
}
static NSDictionary *savedSearchCreate(NSString *q) {
    @synchronized (savedSearchLock()) {
        NSString *sid = stableId(q);
        NSMutableArray *all = [savedSearches() mutableCopy];
        for (NSDictionary *s in all) if ([[s[@"id"] description] isEqual:sid]) return savedSearchJSON(s);
        NSDictionary *s = @{ @"id": sid, @"query": q, @"createdAt": nowISO() };
        [all addObject:s];
        [NSUserDefaults.standardUserDefaults setObject:all forKey:kSavedSearchesKey];
        return savedSearchJSON(s);
    }
}
// Removes the saved search when `destroy`; returns it (nil if unknown).
static NSDictionary *savedSearchFind(NSString *sid, BOOL destroy) {
    @synchronized (savedSearchLock()) {
        NSMutableArray *all = [savedSearches() mutableCopy];
        for (NSUInteger i = 0; i < all.count; i++) {
            if (![[all[i][@"id"] description] isEqual:sid]) continue;
            NSDictionary *s = all[i];
            if (destroy) { [all removeObjectAtIndex:i]; [NSUserDefaults.standardUserDefaults setObject:all forKey:kSavedSearchesKey]; }
            return savedSearchJSON(s);
        }
        return nil;
    }
}

#pragma mark - OAuth state

static NSString *gLastOAuthUuid = nil; // echoed into the callback URL (see redirect.m)

static NSString *selfUserId(void) { return stableId(gDID ?: @"did:bridge"); }

// Exposed for redirect.m: the atbot:// callback for the current in-flight auth, so the
// authorize step can be completed in-app instead of via the external browser.
NSString *bridge_oauth_callback_url(void) {
    if (!gLastOAuthUuid.length) return nil;
    return [NSString stringWithFormat:@"atbot:///request_token?oauth_token=bridge-req-token&oauth_verifier=bridgeverifier&uuid=%@", gLastOAuthUuid];
}

// Exposed for redirect.m: the bsky.app permalink for a status id we handed out
// (postId(at-uri), or a repost/ranked-feed id), replacing Tweetbot's https://twitter.com/<name>/status/<id>.
// at://<did>/app.bsky.feed.post/<rkey> -> https://bsky.app/profile/<actor>/post/<rkey>.
// Prefers the readable handle; falls back to the DID (always valid) when no handle
// is known, and to the profile page when the post isn't in the registry.
NSString *bridge_post_web_url(NSString *statusId, NSString *handle) {
    NSString *cardUrl = bridge_card_url(statusId);
    if (cardUrl) return cardUrl;
    NSDictionary *ref = resolvePostRef(statusId);
    NSArray<NSString *> *parts = [ref[@"uri"] hasPrefix:@"at://"] ? [[ref[@"uri"] substringFromIndex:5] componentsSeparatedByString:@"/"] : nil;
    if (parts.count < 3) return handle.length ? bridge_profile_web_url(handle) : nil;
    NSString *actor = handle.length ? handle : parts[0];
    return [NSString stringWithFormat:@"https://bsky.app/profile/%@/post/%@", actor, parts[2]];
}

// The link behind a link card's synthetic status id (nil for anything else).
NSString *bridge_card_url(NSString *statusId) {
    return cardForId(statusId)[@"_card_url"];
}

NSString *bridge_profile_web_url(NSString *handle) {
    return [@"https://bsky.app/profile/" stringByAppendingString:handle ?: @""];
}

// Build the JSON an OAuth proxy call expects.
static NSData *oauthTokenJSON(BOOL access) {
    NSString *uid = selfUserId();
    NSString *tok = access ? @"bridge-access-token" : @"bridge-req-token";
    NSString *sec = access ? @"bridge-access-secret" : @"bridge-req-secret";
    NSDictionary *j = @{
        @"token": tok, @"secret": sec, @"oauth_token": tok, @"oauth_token_secret": sec,
        @"screen_name": gSessionHandle ?: gHandle ?: @"bridge.local",
        @"username": gSessionHandle ?: gHandle ?: @"bridge.local",
        @"user_id": uid, @"id": uid, @"id_str": uid,
        @"name": @"",
    };
    return [NSJSONSerialization dataWithJSONObject:j options:0 error:NULL];
}

// verify_credentials. -[PTHTweetbotAccount verifyAccess:] asks it whether the account's tokens
// still work (every ~20 s here: requests that go out without OAuth values wait on it), and any
// failure, a 5xx included, runs the "Unable to Access Account … sign in again" alert. The tokens
// are the bridge's own and signing in again can't fix anything upstream (the bridge re-logs in to
// atproto by itself), so this never fails: an AppView 502 or being offline answers with the last
// profile seen. Tweetbot only checks for an error, so the profile is fetched at most every 5 min.
static NSDictionary *verifyCredentialsUser(void) {
    static NSObject *lock; static NSDictionary *last; static NSDate *tried;
    static dispatch_once_t once; dispatch_once(&once, ^{ lock = [NSObject new]; });
    @synchronized (lock) {
        if (!last || -tried.timeIntervalSinceNow > 300) {
            tried = [NSDate date];
            NSString *err = nil;
            id me = gDID ? atpView(@"app.bsky.actor.getProfile", @{ @"actor": gDID }, &err) : nil;
            if ([me isKindOfClass:NSDictionary.class] && me[@"did"]) last = me;
            else tblog(@"[bridge] verify_credentials: %@, answering from %@", err ?: @"no session",
                       last ? @"the last profile" : @"the session");
        }
        if (last) return userFromProfile(last);
        NSString *handle = gSessionHandle ?: gHandle ?: @"";
        return @{ @"id_str": selfUserId(), @"id": numId(selfUserId()), @"screen_name": handle, @"name": handle };
    }
}

#pragma mark - Router

typedef struct { int status; NSString *contentType; NSData *body; } BridgeResp;

static BridgeResp jsonResp(id obj) {
    NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:0 error:NULL] ?: [NSData data];
    return (BridgeResp){ 200, @"application/json", d };
}
static BridgeResp rawResp(NSString *body, NSString *ct) { return (BridgeResp){ 200, ct, [body dataUsingEncoding:NSUTF8StringEncoding] }; }
static BridgeResp errResp(NSString *msg) {
    tblog(@"[bridge] error: %@", msg ?: @"error");
    NSData *d = [NSJSONSerialization dataWithJSONObject:@{ @"errors": @[@{ @"code": @131, @"message": msg ?: @"error" }] } options:0 error:NULL];
    return (BridgeResp){ 500, @"application/json", d };
}

static BridgeResp notFoundResp(void) {
    NSData *d = [NSJSONSerialization dataWithJSONObject:@{ @"errors": @[@{ @"code": @144, @"message": @"No status found with that ID." }] } options:0 error:NULL];
    return (BridgeResp){ 404, @"application/json", d };
}

// Parse multipart form-data field values we care about (uuid) without the receipt blob.
static NSString *multipartField(NSData *body, NSString *name) {
    if (!body.length) return nil;
    NSString *s = [[NSString alloc] initWithData:body encoding:NSISOLatin1StringEncoding];
    NSString *needle = [NSString stringWithFormat:@"name=\"%@\"", name];
    NSRange n = [s rangeOfString:needle];
    if (n.location == NSNotFound) return nil;
    NSRange sep = [s rangeOfString:@"\r\n\r\n" options:0 range:NSMakeRange(NSMaxRange(n), s.length - NSMaxRange(n))];
    if (sep.location == NSNotFound) return nil;
    NSUInteger vstart = NSMaxRange(sep);
    NSRange end = [s rangeOfString:@"\r\n--" options:0 range:NSMakeRange(vstart, s.length - vstart)];
    NSUInteger vend = end.location == NSNotFound ? s.length : end.location;
    return [s substringWithRange:NSMakeRange(vstart, vend - vstart)];
}

// Parse application/x-www-form-urlencoded (Twitter POST params often live in the body).
static NSDictionary *parseForm(NSData *body) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    if (!body.length) return out;
    NSString *s = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding];
    if ([s containsString:@"Content-Disposition"]) return out; // multipart, not form
    for (NSString *pair in [s componentsSeparatedByString:@"&"]) {
        NSArray *kv = [pair componentsSeparatedByString:@"="];
        if (!kv.count || ![kv[0] length]) continue;
        NSString *v = kv.count > 1 ? [[kv subarrayWithRange:NSMakeRange(1, kv.count - 1)] componentsJoinedByString:@"="] : @"";
        v = [v stringByReplacingOccurrencesOfString:@"+" withString:@" "];
        out[kv[0]] = [v stringByRemovingPercentEncoding] ?: v;
    }
    return out;
}

// Build a fresh Twitter status for an atproto uri (echoed back after writes).
static id statusForUri(NSString *uri) {
    NSString *err = nil; NSDictionary *post = atpGetPost(uri, &err);
    return post ? statusFromFeedItem(@{ @"post": post }) : @{};
}
// Optimistically overlay a flag + bump a count on an echoed status (the AppView lags
// a re-fetch, so a freshly liked/reposted post would otherwise echo back un-flagged).
static id statusWithFlag(id status, NSString *flag, BOOL on, NSString *countKey) {
    if (![status isKindOfClass:NSDictionary.class]) return status;
    NSMutableDictionary *m = [status mutableCopy];
    m[flag] = @(on);
    NSInteger c = [m[countKey] integerValue] + (on ? 1 : -1);
    m[countKey] = @(MAX(0, c));
    return m;
}

// Synthesize a Twitter status for a just-created post without waiting for the AppView
// to index it (so a composed skeet shows in Tweetbot immediately). Fills our own author
// profile from getProfile (self).
static id synthStatus(NSString *uri, NSString *cid, NSDictionary *record) {
    NSDictionary *me = atpView(@"app.bsky.actor.getProfile", @{ @"actor": gDID ?: @"" }, NULL);
    NSDictionary *post = @{
        @"uri": uri ?: @"", @"cid": cid ?: @"", @"record": record ?: @{},
        @"author": [me isKindOfClass:NSDictionary.class] ? me : @{ @"did": gDID ?: @"", @"handle": gSessionHandle ?: @"" },
        @"replyCount": @0, @"repostCount": @0, @"likeCount": @0, @"indexedAt": record[@"createdAt"] ?: nowISO(),
    };
    return statusFromFeedItem(@{ @"post": post });
}

// events/new.json (PTHTweetbotDirectMessageDraft post:completion:) POSTs JSON
// { event: { type, message_create: { target: { recipient_id }, message_data: { text[,
// attachment] } } } } and reads back { event }: getConvoForMembers + sendMessage.
static BridgeResp dmSend(NSData *body) {
    id j = body.length ? [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL] : nil;
    NSDictionary *event = [j isKindOfClass:NSDictionary.class] && [j[@"event"] isKindOfClass:NSDictionary.class] ? j[@"event"] : nil;
    NSDictionary *mc = [event[@"message_create"] isKindOfClass:NSDictionary.class] ? event[@"message_create"] : nil;
    NSDictionary *data = [mc[@"message_data"] isKindOfClass:NSDictionary.class] ? mc[@"message_data"] : nil;
    NSDictionary *target = [mc[@"target"] isKindOfClass:NSDictionary.class] ? mc[@"target"] : nil;
    if (!data) return errResp(@"malformed direct message");
    if (data[@"attachment"]) return errResp(@"Sending media in DMs isn't supported yet");
    NSString *rid = [target[@"recipient_id"] description];
    NSString *(^recipient)(void) = ^NSString *{
        NSString *a = rid.length && ![rid isEqual:selfUserId()] ? resolveActor(rid, nil) : nil;
        return a.length ? resolveHandleToDid(a) : nil;
    };
    NSString *other = recipient();
    if (!other) { dmLoadConvos(NULL); other = recipient(); } // e.g. a thread restored from a previous launch
    if (!other) return errResp(@"unknown recipient");
    NSString *err = nil;
    id cr = atpChat(@"GET", @"chat.bsky.convo.getConvoForMembers", @{ @"members": @[other] }, nil, &err);
    NSDictionary *convo = [cr isKindOfClass:NSDictionary.class] && [cr[@"convo"] isKindOfClass:NSDictionary.class] ? cr[@"convo"] : nil;
    if (!jsonString(convo, @"id")) return errResp(err ?: @"no conversation");
    NSString *text = [data[@"text"] isKindOfClass:NSString.class] ? data[@"text"] : @"";
    NSMutableDictionary *message = [@{ @"text": text } mutableCopy];
    NSArray *facets = buildFacets(text);
    if (facets.count) message[@"facets"] = facets;
    id sent = atpChat(@"POST", @"chat.bsky.convo.sendMessage", nil, @{ @"convoId": convo[@"id"], @"message": message }, &err);
    if (![sent isKindOfClass:NSDictionary.class]) return errResp(err);
    return jsonResp(@{ @"event": dmEvent(convo, sent) });
}

#pragma mark - Notifications (Tweetbot's old Activity data)

// The Notifications tab (notifications.m) is Tweetbot's own PTHTweetbotCurrentUserNotificationsCursor:
// the mentions timeline merged with rows from the account's `interactions` table (data.sql).
// -[PTHTweetbotAccountDataInteractionsLoader _updateFromServerIfNeeded:] fills that table, at
// most every 150 s, from GET push.tapbots.com/tweetbot/3/interactions/<account id>.json
// ?since_tid=<our last since_tid> and inserts the answer as-is ("insert or replace"):
//   { since_tid, interactions: [[created_at (unix s), action, source_user_tid,
//                                source_status_tid, target_status_tid], …] }
// Actions are ASCII: 'f' like, 'r' retweet, 'F' follow, 'q' quote ('m' / 'R' too, but the
// list takes mentions and replies from the timeline). A like or retweet has no source
// status, and a follow has no statuses at all. Tweetbot then hydrates every row through
// users/lookup and statuses/lookup, so each user and post named here is registered.
// data.sql outlives a launch and our registries don't: the first answer of a launch
// ignores since_tid and re-serves the recent window (insert-or-replace makes that harmless).
static BOOL gInteractionsServed;   // answered once this launch
static NSObject *interactionsLock(void) {
    static NSObject *lock; static dispatch_once_t once; dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}
static const NSUInteger kInteractionPages = 5; // × 100 notifications

// A post's strong-ref, unless the registry already has it (a full registerPost wins).
static void registerPostRefIfAbsent(NSDictionary *ref) {
    NSString *uri = jsonString(ref, @"uri");
    if (![uri containsString:@"/app.bsky.feed.post/"] || resolvePostRef(postId(uri))) return;
    registerPostId(postId(uri), @{ @"uri": uri, @"cid": jsonString(ref, @"cid") ?: @"" }, nil);
}

// One notification -> an interactions row, or nil for reasons Tweetbot has no action for.
static NSArray *interactionRow(NSDictionary *n, long long ms) {
    NSString *reason = jsonString(n, @"reason");
    NSDictionary *author = [n[@"author"] isKindOfClass:NSDictionary.class] ? n[@"author"] : nil;
    NSDictionary *rec = [n[@"record"] isKindOfClass:NSDictionary.class] ? n[@"record"] : @{};
    NSString *did = jsonString(author, @"did");
    if (!did.length) return nil;
    unichar action; NSString *source = nil, *target = nil;
    if ([reason isEqual:@"like"] || [reason isEqual:@"repost"]) {
        NSDictionary *subject = [rec[@"subject"] isKindOfClass:NSDictionary.class] ? rec[@"subject"] : nil;
        if (![jsonString(subject, @"uri") containsString:@"/app.bsky.feed.post/"]) return nil; // e.g. a liked feed
        registerPostRefIfAbsent(subject);
        action = [reason isEqual:@"like"] ? 'f' : 'r';
        target = postId(subject[@"uri"]);
    } else if ([reason isEqual:@"follow"]) {
        action = 'F';
    } else if ([reason isEqual:@"quote"]) {
        NSDictionary *embed = [rec[@"embed"] isKindOfClass:NSDictionary.class] ? rec[@"embed"] : nil;
        NSDictionary *quoted = [embed[@"record"] isKindOfClass:NSDictionary.class] ? embed[@"record"] : nil;
        if ([quoted[@"record"] isKindOfClass:NSDictionary.class]) quoted = quoted[@"record"]; // recordWithMedia
        if (!jsonString(quoted, @"uri") || !jsonString(n, @"uri")) return nil;
        registerPostRefIfAbsent(quoted);
        NSDictionary *quote = @{ @"uri": n[@"uri"], @"cid": jsonString(n, @"cid") ?: @"", @"record": rec, @"indexedAt": jsonString(n, @"indexedAt") ?: @"" };
        registerPost(quote);
        action = 'q';
        source = postIdForPost(quote);
        target = postId(quoted[@"uri"]);
    } else return nil;
    registerActor(did, jsonString(author, @"handle"));
    return @[ @(ms / 1000), @(action), numId(stableId(did)), source ? numId(source) : @0, target ? numId(target) : @0 ];
}

static BridgeResp interactionsResp(NSDictionary *query) {
    long long since = 0;
    @synchronized (interactionsLock()) { if (gInteractionsServed) since = [query[@"since_tid"] longLongValue]; }
    NSMutableArray *rows = [NSMutableArray array];
    long long newest = since;
    NSString *cursor = nil;
    for (NSUInteger page = 0; page < kInteractionPages; page++) {
        NSMutableDictionary *params = [@{ @"limit": @100 } mutableCopy];
        if (cursor) params[@"cursor"] = cursor;
        NSString *err = nil; id r = atpView(@"app.bsky.notification.listNotifications", params, &err);
        if (![r isKindOfClass:NSDictionary.class]) {
            if (!page) return errResp(err);
            break;
        }
        BOOL reachedSince = NO;
        for (NSDictionary *n in jsonArray(r, @"notifications")) {
            long long ms = isoMs(n[@"indexedAt"]);
            if (!ms) continue;
            if (since && ms <= since) { reachedSince = YES; break; }
            newest = MAX(newest, ms);
            NSArray *row = interactionRow(n, ms);
            if (row) [rows addObject:row];
        }
        cursor = jsonString(r, @"cursor");
        if (reachedSince || !cursor.length) break;
    }
    @synchronized (interactionsLock()) { gInteractionsServed = YES; }
    tblog(@"[bridge] interactions since %lld: %lu rows", since, (unsigned long)rows.count);
    return jsonResp(@{ @"since_tid": @(newest), @"interactions": rows });
}

static BridgeResp routeRequest(NSString *method, NSString *path, NSDictionary *query, NSData *body) {
    BOOL proxy = [path containsString:@"/tweetbot/"];
    // Merge form-encoded POST params into the query dict so handlers see them uniformly.
    if ([method isEqual:@"POST"] && body.length) {
        NSDictionary *form = parseForm(body);
        if (form.count) { NSMutableDictionary *m = [query mutableCopy]; [m addEntriesFromDictionary:form]; query = m; }
    }

    // ---- writes (post / like / repost / follow / delete) ----
    if ([method isEqual:@"POST"] && [path containsString:@"/statuses/update"]) {
        NSString *text = query[@"status"] ?: @"";
        NSMutableDictionary *rec = [@{ @"$type": @"app.bsky.feed.post", @"text": text, @"createdAt": nowISO() } mutableCopy];
        NSArray *facets = buildFacets(text); if (facets.count) rec[@"facets"] = facets;
        NSDictionary *parent = resolvePostRef(query[@"in_reply_to_status_id"] ?: query[@"in_reply_to_status_id_str"]);
        if (parent) rec[@"reply"] = @{ @"parent": @{ @"uri": parent[@"uri"], @"cid": parent[@"cid"] },
                                       @"root": @{ @"uri": parent[@"rootUri"], @"cid": parent[@"rootCid"] } };
        NSString *err = nil; NSDictionary *created = atpCreateRecord(@"app.bsky.feed.post", rec, &err);
        if (!created) return errResp(err);
        return jsonResp(synthStatus(created[@"uri"], created[@"cid"], rec));
    }
    if ([method isEqual:@"POST"] && [path containsString:@"/favorites/create"]) {
        NSDictionary *ref = resolvePostRef(query[@"id"] ?: query[@"id_str"]);
        if (!ref) return errResp(@"unknown status");
        NSString *err = nil;
        atpCreateRecord(@"app.bsky.feed.like", @{ @"$type": @"app.bsky.feed.like", @"subject": @{ @"uri": ref[@"uri"], @"cid": ref[@"cid"] }, @"createdAt": nowISO() }, &err);
        if (err) return errResp(err);
        return jsonResp(statusWithFlag(statusForUri(ref[@"uri"]), @"favorited", YES, @"favorite_count"));
    }
    if ([method isEqual:@"POST"] && [path containsString:@"/favorites/destroy"]) {
        NSDictionary *ref = resolvePostRef(query[@"id"] ?: query[@"id_str"]);
        NSString *err = nil; NSDictionary *post = ref ? atpGetPost(ref[@"uri"], &err) : nil;
        NSString *likeUri = post[@"viewer"][@"like"];
        if (likeUri) atpDeleteAtUri(likeUri, &err);
        return jsonResp(ref ? statusForUri(ref[@"uri"]) : @{});
    }
    if ([method isEqual:@"POST"] && [path containsString:@"/statuses/retweet/"]) {
        NSString *sid = [[path.lastPathComponent stringByDeletingPathExtension] copy];
        NSDictionary *ref = resolvePostRef(sid);
        if (!ref) return errResp(@"unknown status");
        NSString *err = nil;
        atpCreateRecord(@"app.bsky.feed.repost", @{ @"$type": @"app.bsky.feed.repost", @"subject": @{ @"uri": ref[@"uri"], @"cid": ref[@"cid"] }, @"createdAt": nowISO() }, &err);
        if (err) return errResp(err);
        return jsonResp(statusWithFlag(statusForUri(ref[@"uri"]), @"retweeted", YES, @"retweet_count"));
    }
    if ([method isEqual:@"POST"] && ([path containsString:@"/statuses/unretweet/"] || [path containsString:@"/statuses/destroy/"])) {
        NSString *sid = [[path.lastPathComponent stringByDeletingPathExtension] copy];
        NSDictionary *ref = resolvePostRef(sid);
        NSString *err = nil; NSDictionary *post = ref ? atpGetPost(ref[@"uri"], &err) : nil;
        if ([path containsString:@"/destroy/"]) {           // delete my own post
            if (ref) atpDeleteAtUri(ref[@"uri"], &err);
        } else {                                            // remove my repost
            NSString *rpUri = post[@"viewer"][@"repost"];
            if (rpUri) atpDeleteAtUri(rpUri, &err);
        }
        return jsonResp(ref ? (id)statusForUri(ref[@"uri"]) : (id)@{});
    }
    if ([method isEqual:@"POST"] && [path containsString:@"/friendships/create"]) {
        NSString *actor = resolveActor(query[@"screen_name"] ?: query[@"user_id"], nil);
        NSString *err = nil; id prof = actor ? atpView(@"app.bsky.actor.getProfile", @{ @"actor": actor }, &err) : nil;
        NSString *did = jsonString(prof, @"did");
        if (did) atpCreateRecord(@"app.bsky.graph.follow", @{ @"$type": @"app.bsky.graph.follow", @"subject": did, @"createdAt": nowISO() }, &err);
        return jsonResp(prof ? userFromProfile(prof) : @{});
    }
    if ([method isEqual:@"POST"] && [path containsString:@"/friendships/destroy"]) {
        NSString *actor = resolveActor(query[@"screen_name"] ?: query[@"user_id"], nil);
        NSString *err = nil; id prof = actor ? atpView(@"app.bsky.actor.getProfile", @{ @"actor": actor }, &err) : nil;
        NSString *followUri = [prof isKindOfClass:NSDictionary.class] ? prof[@"viewer"][@"following"] : nil;
        if (followUri) atpDeleteAtUri(followUri, &err);
        return jsonResp(prof ? userFromProfile(prof) : @{});
    }

    // ---- OAuth bootstrap ----
    if ([method isEqual:@"POST"] && [path hasSuffix:@"/oauth/request_token"]) {
        NSString *uuid = multipartField(body, @"uuid"); if (uuid) gLastOAuthUuid = uuid;
        tblog(@"[bridge] request_token uuid=%@", gLastOAuthUuid);
        if (proxy) return (BridgeResp){ 200, @"application/json", oauthTokenJSON(NO) };
        return rawResp(@"oauth_token=bridge-req-token&oauth_token_secret=bridge-req-secret&oauth_callback_confirmed=true", @"text/plain");
    }
    if ([method isEqual:@"GET"] && [path hasSuffix:@"/oauth/authorize"]) {
        NSString *token = query[@"oauth_token"] ?: @"bridge-req-token";
        NSString *uuid = query[@"uuid"] ?: gLastOAuthUuid ?: @"";
        NSString *cb = [NSString stringWithFormat:@"atbot:///request_token?oauth_token=%@&oauth_verifier=bridgeverifier&uuid=%@",
                        token, [uuid stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet]];
        tblog(@"[bridge] authorize -> %@", cb);
        NSString *js = [NSString stringWithFormat:@"\"%@\"", [cb stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""]];
        NSString *html = [NSString stringWithFormat:
            @"<!doctype html><meta charset=utf-8><body style=\"font:15px -apple-system;padding:2em\">"
             "<script>location.href=%@</script><h2>Authorizing…</h2>"
             "<p>If nothing happens, <a href=\"%@\">return to atbot</a>.</p></body>", js, cb];
        return rawResp(html, @"text/html");
    }
    if ([method isEqual:@"POST"] && [path hasSuffix:@"/oauth/access_token"]) {
        if (proxy) return (BridgeResp){ 200, @"application/json", oauthTokenJSON(YES) };
        NSString *uid = selfUserId();
        return rawResp([NSString stringWithFormat:@"oauth_token=bridge-access-token&oauth_token_secret=bridge-access-secret&user_id=%@&screen_name=%@",
                        uid, gSessionHandle ?: gHandle ?: @"bridge.local"], @"text/plain");
    }
    // debug: current callback URL (manual delivery when the browser blocks JS redirect)
    if ([method isEqual:@"GET"] && [path hasSuffix:@"/__callback"]) {
        return rawResp([NSString stringWithFormat:@"atbot:///request_token?oauth_token=bridge-req-token&oauth_verifier=bridgeverifier&uuid=%@", gLastOAuthUuid ?: @""], @"text/plain");
    }

    // Tweetbot's own fetch of a Bluesky HLS master playlist, sent here by redirect.m:
    // rewrite it into the shape Tweetbot's m3u8 parser reads (see hlsMasterForTweetbot).
    // The upstream fetch is marked so redirect.m doesn't loop it back to us.
    if ([method isEqual:@"GET"] && [path hasSuffix:@"/__hls/playlist.m3u8"]) {
        NSURL *src = [NSURL URLWithString:query[@"url"] ?: @""];
        NSString *host = src.host.lowercaseString;
        if (![src.scheme isEqual:@"https"] || !([host isEqual:@"bsky.app"] || [host hasSuffix:@".bsky.app"]))
            return (BridgeResp){ 400, @"text/plain", [NSData data] };
        NSInteger code = 0; NSString *err = nil;
        NSData *d = httpRequestData(@"GET", src.absoluteString, @{ @"X-Atbot-Upstream": @"1" }, nil, &code, &err);
        NSString *text = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
        if (code != 200 || !text) {
            tblog(@"[bridge] hls %@ -> %ld %@", src, (long)code, err ?: @"");
            return (BridgeResp){ code >= 400 ? (int)code : 502, @"text/plain", [NSData data] };
        }
        return rawResp(hlsMasterForTweetbot(text, src), @"application/vnd.apple.mpegurl");
    }

    // Everything below reads gDID, so the session must exist first (requests can
    // arrive before the async boot login finishes).
    if (![path containsString:@"/oauth/"]) atpEnsureSession(NULL);

    // ---- account ----
    if ([path containsString:@"/account/verify_credentials"]) return jsonResp(verifyCredentialsUser());
    if ([path containsString:@"/account/update_profile"]) {
        NSString *err = nil; id me = atpView(@"app.bsky.actor.getProfile", @{ @"actor": gDID ?: @"" }, &err);
        if (!me) return errResp(err);
        return jsonResp(userFromProfile(me));
    }
    // ---- timelines ----
    if ([path containsString:@"/statuses/home_timeline"]) {
        NSString *err = nil;
        NSArray *out = pagedFeed(@"home", query, NO, viewFetch(@"app.bsky.feed.getTimeline", @{ @"limit": @(clampCount(query[@"count"])) }), &err);
        if (!out) return errResp(err);
        return jsonResp(out);
    }
    if ([path containsString:@"/statuses/user_timeline"]) {
        // Tweetbot's reply-thread loader (_PTHTweetbotStatusPossibleReplyCursor): an
        // author's timeline since <opened post id> - 1, include_rts=0, from which it keeps
        // any reply that isn't the post itself. Hand it the whole reply tree under the
        // post (its result set dedupes across the per-author calls). A plain profile
        // refresh's since_id is a real post id, so since_id + 1 never resolves for it.
        if (cardForId(query[@"user_id"])) return jsonResp(@[]); // a link card's "author" has no posts
        NSString *openedId = [query[@"include_rts"] isEqual:@"0"] ? openedIdForSinceId(query[@"since_id"]) : nil;
        if (openedId) {
            if (query[@"max_id"]) return jsonResp(@[]); // everything came on the first page
            NSString *err = nil; NSArray *replies = threadReplyStatuses(openedId, NO, &err);
            if (!replies) return errResp(err);
            return jsonResp(replies);
        }
        NSString *actor = resolveActor(query[@"screen_name"] ?: query[@"user_id"], gDID);
        NSString *err = nil;
        NSArray *out = pagedFeed([@"author:" stringByAppendingString:actor ?: @""], query, NO,
                                 viewFetch(@"app.bsky.feed.getAuthorFeed", @{ @"actor": actor ?: @"", @"limit": @(clampCount(query[@"count"])) }), &err);
        if (!out) return errResp(err);
        return jsonResp(out);
    }
    if ([path containsString:@"/statuses/mentions_timeline"]) {
        NSString *err = nil;
        NSArray *out = pagedFeed(@"mentions", query, NO, mentionsFetch(clampCount(query[@"count"]), queryId(query[@"since_id"])), &err);
        if (!out) return errResp(err);
        return jsonResp(out);
    }
    // Likes / reposts / follows / quotes for the Notifications tab (see interactionsResp).
    if ([method isEqual:@"GET"] && [path containsString:@"/tweetbot/3/interactions/"]) {
        return interactionsResp(query);
    }
    // ---- search ----
    if ([path containsString:@"/search/tweets"]) {
        NSString *q = query[@"q"] ?: @"";
        NSArray *statuses = nil; NSString *err = nil;
        // The detail view's reply lookup (_PTHTweetbotStatusReplySearchCursor):
        // q="to:<author> AND filter:replies", since_id = <post id> - 1; it keeps results
        // whose in_reply_to_status_id is the post. Everything else is a real search.
        NSString *openedId = [q containsString:@"filter:replies"] ? openedIdForSinceId(query[@"since_id"]) : nil;
        if (openedId) statuses = query[@"max_id"] ? @[] : threadReplyStatuses(openedId, YES, &err);
        else statuses = searchStatuses(q, query, &err);
        if (!statuses) return errResp(err);
        return jsonResp(@{ @"statuses": statuses,
                           @"search_metadata": @{ @"count": @(statuses.count), @"query": q, @"since_id_str": query[@"since_id"] ?: @"0" } });
    }
    if ([path containsString:@"/users/search"]) {
        NSString *err = nil; NSArray *users = searchUsers(query[@"q"] ?: @"", &err);
        if (!users) return errResp(err);
        return jsonResp(users);
    }
    // Trends: one worldwide place (Bluesky's trends aren't per-location).
    if ([path containsString:@"/trends/available"] || [path containsString:@"/trends/closest"]) {
        return jsonResp(@[@{ @"name": @"Worldwide", @"woeid": @1, @"parentid": @0, @"country": @"", @"countryCode": NSNull.null,
                             @"url": @"http://where.yahooapis.com/v1/place/1", @"placeType": @{ @"code": @19, @"name": @"Supername" } }]);
    }
    if ([path containsString:@"/trends/place"]) {
        NSString *err = nil; NSArray *trends = loadTrends(&err);
        if (!trends) return errResp(err);
        NSString *now = nowISO();
        return jsonResp(@[@{ @"trends": trends, @"as_of": now, @"created_at": now,
                             @"locations": @[@{ @"name": @"Worldwide", @"woeid": @1 }] }]);
    }
    // Saved searches (stored locally, see savedSearchCreate).
    if ([path containsString:@"/saved_searches/"]) {
        if ([path containsString:@"/saved_searches/list"]) {
            NSMutableArray *out = [NSMutableArray array];
            for (NSDictionary *s in savedSearches()) [out addObject:savedSearchJSON(s)];
            return jsonResp(out);
        }
        if ([path containsString:@"/saved_searches/create"]) {
            NSString *q = [query[@"query"] ?: @"" stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (!q.length) return errResp(@"missing query");
            return jsonResp(savedSearchCreate(q));
        }
        NSString *sid = [path.lastPathComponent stringByDeletingPathExtension];
        NSDictionary *s = savedSearchFind(sid, [path containsString:@"/saved_searches/destroy/"]);
        return s ? jsonResp(s) : notFoundResp();
    }
    // ---- single statuses (detail view refresh, quoted/linked posts) ----
    // Tweetbot re-fetches a post when its detail view opens and MERGES the result, so an
    // empty {} here wiped media, quotes and counts. Ids are ones we handed out.
    if ([method isEqual:@"GET"] && [path containsString:@"/statuses/show"]) {
        NSString *sid = query[@"id"] ?: [path.lastPathComponent stringByDeletingPathExtension];
        NSDictionary *card = cardForId(sid); // link cards aren't posts: echo what we served
        if (card) return jsonResp(card);
        NSDictionary *ref = resolvePostRef(sid);
        if (!ref) return notFoundResp();
        NSString *err = nil; NSDictionary *post = atpGetPost(ref[@"uri"], &err);
        if (!post) return err ? errResp(err) : notFoundResp();
        return jsonResp(statusFromFeedItem(ref[@"reason"] ? @{ @"post": post, @"reason": ref[@"reason"], @"_id": sid } : @{ @"post": post, @"_id": sid }));
    }
    if ([path containsString:@"/statuses/lookup"]) {
        NSArray *ids = [query[@"id"] ?: @"" componentsSeparatedByString:@","];
        NSMutableArray *uris = [NSMutableArray array];
        for (NSString *sid in ids) { NSDictionary *ref = resolvePostRef(sid); if (ref[@"uri"] && ![uris containsObject:ref[@"uri"]]) [uris addObject:ref[@"uri"]]; }
        NSDictionary *hydrated = atpGetPostsMap(uris);
        NSMutableArray *out = [NSMutableArray array];
        NSMutableDictionary *byId = [NSMutableDictionary dictionary];
        for (NSString *sid in ids) {
            if (!sid.length) continue;
            NSDictionary *s = cardForId(sid);
            if (!s) {
                NSDictionary *ref = resolvePostRef(sid); NSDictionary *post = ref[@"uri"] ? hydrated[ref[@"uri"]] : nil;
                if (post) s = statusFromFeedItem(ref[@"reason"] ? @{ @"post": post, @"reason": ref[@"reason"], @"_id": sid } : @{ @"post": post, @"_id": sid });
            }
            if (s) [out addObject:s];
            byId[sid] = s ?: NSNull.null;
        }
        // +[PTHTweetbotStatus lookup:result:] (which every search result goes through)
        // sends map=true and reads only Twitter's map shape, { id: { <id>: status | null } };
        // given an array it "fails to find" them all and the search shows nothing.
        if ([query[@"map"] isEqual:@"true"]) return jsonResp(@{ @"id": byId });
        return jsonResp(out);
    }

    // ---- lists = Bluesky saved feeds (the timeline title dropdown) ----
    if ([path containsString:@"/lists/list"]) {
        NSString *err = nil; NSArray *lists = loadLists(query[@"user_id"], &err);
        if (!lists) return errResp(err);
        return jsonResp(lists);
    }
    if ([path containsString:@"/lists/statuses"]) {
        NSDictionary *entry = resolveList(query);
        if (!entry) return errResp(@"unknown list");
        BOOL isList = [entry[@"kind"] isEqual:@"list"];
        NSString *err = nil;
        // List feeds are chronological; feed generators may be ranked (Discover).
        NSArray *out = pagedFeed(entry[@"uri"], query, !isList,
                                 viewFetch(isList ? @"app.bsky.feed.getListFeed" : @"app.bsky.feed.getFeed",
                                           @{ (isList ? @"list" : @"feed"): entry[@"uri"], @"limit": @(clampCount(query[@"count"])) }), &err);
        if (!out) return errResp(err);
        return jsonResp(out);
    }
    if ([path containsString:@"/lists/show"]) {
        NSDictionary *entry = resolveList(query);
        if (!entry) return errResp(@"unknown list");
        return jsonResp(entry[@"json"]);
    }
    if ([path containsString:@"/lists/members.json"] || [path containsString:@"/lists/subscribers.json"]) {
        NSDictionary *entry = resolveList(query);
        NSMutableArray *users = [NSMutableArray array];
        // Real members only exist for Bluesky lists; feed generators are algorithms.
        if ([entry[@"kind"] isEqual:@"list"] && [path containsString:@"/members"]) {
            id r = atpView(@"app.bsky.graph.getList", @{ @"list": entry[@"uri"], @"limit": @100 }, NULL);
            for (NSDictionary *it in ([r isKindOfClass:NSDictionary.class] ? r[@"items"] : @[])) [users addObject:userFromProfile(it[@"subject"])];
        }
        return jsonResp(@{ @"users": users, @"next_cursor": @0, @"next_cursor_str": @"0", @"previous_cursor": @0, @"previous_cursor_str": @"0" });
    }

    // ---- people: the Likes tab, Followers / Following, relationship, Retweeted by ----
    if ([path containsString:@"/favorites/list"]) {
        // getActorLikes only answers for the signed-in user: Bluesky likes aren't browsable
        // per profile, so anyone else's Likes tab is empty.
        if (![peopleActor(query[@"screen_name"] ?: query[@"user_id"]) isEqual:gDID] &&
            ![[query[@"screen_name"] lowercaseString] isEqual:gSessionHandle.lowercaseString]) return jsonResp(@[]);
        NSString *err = nil;
        NSArray *out = pagedFeed(@"likes", query, NO, likesFetch(clampCount(query[@"count"])), &err);
        if (!out) return errResp(err);
        return jsonResp(out);
    }
    if ([path containsString:@"/followers/ids"] || [path containsString:@"/friends/ids"]) {
        BOOL followers = [path containsString:@"/followers/"];
        NSString *actor = peopleActor(query[@"screen_name"] ?: query[@"user_id"]);
        if (!actor.length) return jsonResp(emptyIdsPage());
        NSString *err = nil;
        NSDictionary *page = peopleIdsPage(followers ? @"app.bsky.graph.getFollowers" : @"app.bsky.graph.getFollows",
                                           @{ @"actor": actor }, followers ? @"followers" : @"follows", query[@"cursor"], &err);
        if (!page) return errResp(err);
        return jsonResp(page);
    }
    if ([path containsString:@"/statuses/retweeters/ids"]) {
        NSDictionary *ref = resolvePostRef(query[@"id"]);
        if (!ref[@"uri"]) return jsonResp(emptyIdsPage());
        NSString *err = nil;
        NSDictionary *page = peopleIdsPage(@"app.bsky.feed.getRepostedBy", @{ @"uri": ref[@"uri"] }, @"repostedBy", query[@"cursor"], &err);
        if (!page) return errResp(err);
        return jsonResp(page);
    }
    if ([path containsString:@"/users/lookup"]) {
        return jsonResp(lookupUsers(query[@"user_id"], query[@"screen_name"]));
    }
    if ([path containsString:@"/friendships/show"]) {
        NSString *actor = query[@"target_screen_name"] ? resolveActor(query[@"target_screen_name"], nil) : peopleActor(query[@"target_id"]);
        if (!actor.length) return notFoundResp();
        NSString *err = nil; id prof = atpView(@"app.bsky.actor.getProfile", @{ @"actor": actor }, &err);
        if (![prof isKindOfClass:NSDictionary.class]) return errResp(err);
        return jsonResp(relationshipJSON(prof));
    }

    // ---- direct messages (chat.bsky.convo.*) ----
    if ([path containsString:@"/direct_messages/events/list"]) {
        NSString *err = nil;
        NSDictionary *page = dmEventsPage(query[@"cursor"], query[@"count"] ? clampCount(query[@"count"]) : 50, &err);
        if (!page) return errResp(err);
        return jsonResp(page);
    }
    if ([path containsString:@"/direct_messages/events/show"]) {
        NSDictionary *hit = dmFindEvent(query[@"id"]);
        if (!hit) return notFoundResp();
        return jsonResp(@{ @"event": dmEvent(hit[@"convo"], hit[@"msg"]) });
    }
    if ([method isEqual:@"POST"] && [path containsString:@"/direct_messages/events/new"]) {
        return dmSend(body);
    }
    if ([path containsString:@"/direct_messages/events/destroy"]) {
        // Bluesky only deletes a message for yourself, as Twitter did.
        NSDictionary *ev = dmLookupEvent(query[@"id"]);
        if (!ev) return notFoundResp();
        NSString *err = nil;
        id r = atpChat(@"POST", @"chat.bsky.convo.deleteMessageForSelf", nil, @{ @"convoId": ev[@"convoId"], @"messageId": ev[@"messageId"] }, &err);
        if (!r) return errResp(err);
        @synchronized (dmLock()) { [gDMMessages removeObjectForKey:ev[@"convoId"]]; } // refetch without it
        return (BridgeResp){ 204, @"application/json", [NSData data] };
    }

    // ---- user lookup ----
    if ([path containsString:@"/users/show"]) {
        NSDictionary *card = cardForId(query[@"user_id"]);
        if (card) return jsonResp(card[@"user"]);
        NSString *actor = resolveActor(query[@"screen_name"] ?: query[@"user_id"], gDID);
        NSString *err = nil; id me = atpView(@"app.bsky.actor.getProfile", @{ @"actor": actor ?: @"" }, &err);
        if (!me) return errResp(err);
        return jsonResp(userFromProfile(me));
    }

    // Unknown: degrade gracefully (empty list or object) so Tweetbot doesn't choke.
    tblog(@"[bridge] UNHANDLED %@ %@", method, path);
    BOOL listish = [path containsString:@"timeline"] || [path hasSuffix:@"list.json"];
    return rawResp(listish ? @"[]" : @"{}", @"application/json");
}

#pragma mark - Embedded HTTP server

static void writeAll(int fd, const void *buf, size_t len) {
    const char *p = buf; size_t off = 0;
    while (off < len) { ssize_t n = write(fd, p + off, len - off); if (n <= 0) break; off += (size_t)n; }
}

static void handleConnection(int fd) {
    @autoreleasepool {
        NSMutableData *buf = [NSMutableData data];
        char tmp[8192];
        NSInteger headerEnd = -1, contentLength = 0;
        // read until we have headers
        while (headerEnd < 0) {
            ssize_t n = read(fd, tmp, sizeof(tmp));
            if (n <= 0) { close(fd); return; }
            [buf appendBytes:tmp length:(NSUInteger)n];
            NSData *sep = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
            NSRange r = [buf rangeOfData:sep options:0 range:NSMakeRange(0, buf.length)];
            if (r.location != NSNotFound) headerEnd = (NSInteger)NSMaxRange(r);
            if (buf.length > 1 << 20 && headerEnd < 0) { close(fd); return; }
        }
        NSString *head = [[NSString alloc] initWithData:[buf subdataWithRange:NSMakeRange(0, (NSUInteger)headerEnd)] encoding:NSISOLatin1StringEncoding];
        NSArray *lines = [head componentsSeparatedByString:@"\r\n"];
        NSArray *reqline = [lines.firstObject componentsSeparatedByString:@" "];
        if (reqline.count < 2) { close(fd); return; }
        NSString *httpMethod = reqline[0];
        NSString *target = reqline[1];
        for (NSString *line in lines) {
            NSRange c = [line rangeOfString:@":"];
            if (c.location == NSNotFound) continue;
            NSString *k = [[line substringToIndex:c.location] lowercaseString];
            if ([k isEqual:@"content-length"]) contentLength = [[line substringFromIndex:c.location + 1] integerValue];
        }
        // read remaining body
        NSUInteger have = buf.length - (NSUInteger)headerEnd;
        while ((NSInteger)have < contentLength) {
            ssize_t n = read(fd, tmp, sizeof(tmp));
            if (n <= 0) break;
            [buf appendBytes:tmp length:(NSUInteger)n]; have += (NSUInteger)n;
        }
        NSData *body = contentLength > 0 ? [buf subdataWithRange:NSMakeRange((NSUInteger)headerEnd, MIN((NSUInteger)contentLength, buf.length - (NSUInteger)headerEnd))] : nil;

        // split path / query
        NSString *path = target; NSMutableDictionary *query = [NSMutableDictionary dictionary];
        NSRange q = [target rangeOfString:@"?"];
        if (q.location != NSNotFound) {
            path = [target substringToIndex:q.location];
            for (NSString *pair in [[target substringFromIndex:q.location + 1] componentsSeparatedByString:@"&"]) {
                NSArray *kv = [pair componentsSeparatedByString:@"="];
                if (kv.count >= 1 && [kv[0] length]) {
                    NSString *val = kv.count > 1 ? [[kv subarrayWithRange:NSMakeRange(1, kv.count-1)] componentsJoinedByString:@"="] : @"";
                    query[kv[0]] = [val stringByRemovingPercentEncoding] ?: val;
                }
            }
        }

        BridgeResp resp;
        @try { resp = routeRequest(httpMethod, path, query, body); }
        @catch (id e) { resp = errResp([NSString stringWithFormat:@"%@", e]); }

        // X-Access-Level: Twitter's token permission. _PTHTweetbotAccountRequestOperation turns
        // on the account's hasDirectMessageAccess only when a response says
        // "read-write-directmessages"; without it the Messages tab never loads.
        NSMutableString *out = [NSMutableString stringWithFormat:
            @"HTTP/1.1 %d %@\r\nContent-Type: %@\r\nContent-Length: %lu\r\nX-Access-Level: read-write-directmessages\r\nConnection: close\r\n\r\n",
            resp.status, resp.status == 200 ? @"OK" : @"Error", resp.contentType ?: @"application/json", (unsigned long)resp.body.length];
        NSData *headData = [out dataUsingEncoding:NSUTF8StringEncoding];
        writeAll(fd, headData.bytes, headData.length);
        if (resp.body.length) writeAll(fd, resp.body.bytes, resp.body.length);
        tblog(@"[bridge] %@ %@ -> %d", httpMethod, path, resp.status);
        close(fd);
    }
}

// Start the loopback server; returns the chosen port (0 on failure). Non-blocking:
// the accept loop runs on a background queue.
int bridge_start(void) {
    loadCredentials();
    // log in up front (best-effort; reads will lazily refresh)
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *err = nil; if (!atpEnsureSession(&err)) tblog(@"[bridge] initial login failed: %@", err);
    });

    int s = socket(AF_INET, SOCK_STREAM, 0);
    if (s < 0) { tblog(@"[bridge] socket() failed"); return 0; }
    int yes = 1; setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET; addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK); addr.sin_port = 0; // ephemeral
    if (bind(s, (struct sockaddr *)&addr, sizeof(addr)) < 0) { tblog(@"[bridge] bind() failed"); close(s); return 0; }
    socklen_t al = sizeof(addr); getsockname(s, (struct sockaddr *)&addr, &al);
    int port = ntohs(addr.sin_port);
    if (listen(s, 32) < 0) { tblog(@"[bridge] listen() failed"); close(s); return 0; }
    tblog(@"[bridge] in-process server on 127.0.0.1:%d", port);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (;;) {
            int c = accept(s, NULL, NULL);
            if (c < 0) { if (errno == EINTR) continue; break; }
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ handleConnection(c); });
        }
        close(s);
    });
    return port;
}
