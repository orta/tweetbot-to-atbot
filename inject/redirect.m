// redirect.m — injected into Tweetbot. Rewrites every request aimed at a
// *.twitter.com host to the local bridge (http://127.0.0.1:PORT), so Tweetbot's
// unchanged networking code ends up talking to our atproto translator.
//
// Interception point: NSURLSession's task-creation methods. Tweetbot's PTHCommon
// builds NSMutableURLRequest objects and sends them via NSURLSession, so hooking
// -dataTaskWithRequest:(completionHandler:) / -uploadTask... catches every call at
// a single unambiguous choke point (the request is already fully built there).
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import "bridge.h"

static int kBridgePort = 8080;

// File logging: NSLog from an ad-hoc-signed binary doesn't reliably reach the
// unified log, so we append to Application Support inside the sandbox container.
// Non-static so the in-process bridge (bridge.m) can log through the same file.
void tblog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    static NSString *path = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *d = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
        path = [d.firstObject stringByAppendingPathComponent:@"tweetbot-atproto.log"];
    });
    NSString *stamped = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], line];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) { [stamped writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]; }
    else { [fh seekToEndOfFile]; [fh writeData:[stamped dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
}

static BOOL isTwitterHost(NSString *host) {
    host = host.lowercaseString;
    if (!host) return NO;
    // Twitter API hosts...
    if ([host isEqualToString:@"twitter.com"] || [host hasSuffix:@".twitter.com"]) return YES;
    // ...and Tapbots' own API proxy, which is where Tweetbot actually routes OAuth
    // and REST (e.g. push.tapbots.com/tweetbot/5/oauth/request_token). The bridge's
    // path matching tolerates the /tweetbot/N prefix.
    if ([host isEqualToString:@"push.tapbots.com"]) return YES;
    return NO;
}

// Swap a target host's URL for the loopback bridge; pass others through.
static NSURL *rewriteURL(NSURL *url) {
    if (!url || !isTwitterHost(url.host)) return url;
    NSURLComponents *c = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    c.scheme = @"http";
    c.host = @"127.0.0.1";
    c.port = @(kBridgePort);
    tblog(@"REWRITE %@ -> %@", url, c.URL);
    return c.URL;
}

// A Bluesky HLS master playlist that Tweetbot is about to parse itself
// (-[PTHTweetbotMediumMovie loadStreamData:]). Its format doesn't fit Tweetbot's parser,
// so the bridge serves a rewritten copy (bridge.m hlsMasterForTweetbot). The bridge's own
// upstream fetch carries X-Atbot-Upstream and passes through.
static BOOL isBlueskyHLSMaster(NSURLRequest *req) {
    NSString *host = req.URL.host.lowercaseString;
    return ([host isEqualToString:@"bsky.app"] || [host hasSuffix:@".bsky.app"])
        && [req.URL.path.lastPathComponent isEqualToString:@"playlist.m3u8"]
        && ![req valueForHTTPHeaderField:@"X-Atbot-Upstream"];
}

// Return a request whose twitter URL is swapped for the loopback bridge, keeping
// method, headers (incl. the OAuth Authorization header, which the bridge ignores)
// and body intact. Non-twitter requests pass through untouched.
static NSURLRequest *rewriteRequest(NSURLRequest *req) {
    NSURL *url = req.URL;
    if (!url) return req;
    tblog(@"SEEN %@ %@", req.HTTPMethod ?: @"GET", url);
    if (isBlueskyHLSMaster(req)) {
        NSURLComponents *c = [NSURLComponents new];
        c.scheme = @"http"; c.host = @"127.0.0.1"; c.port = @(kBridgePort);
        c.path = @"/__hls/playlist.m3u8";
        c.percentEncodedQuery = [@"url=" stringByAppendingString:
            [url.absoluteString stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.alphanumericCharacterSet]];
        NSMutableURLRequest *m = [req mutableCopy];
        m.URL = c.URL;
        return m;
    }
    if (!isTwitterHost(url.host)) return req;
    NSMutableURLRequest *m = [req mutableCopy];
    m.URL = rewriteURL(url);
    return m;
}

// ---- NSURLSession task hooks ------------------------------------------------
static IMP orig_dataTaskReq;        // -dataTaskWithRequest:
static IMP orig_dataTaskReqCH;      // -dataTaskWithRequest:completionHandler:
static IMP orig_uploadReqData;      // -uploadTaskWithRequest:fromData:
static IMP orig_uploadReqDataCH;    // -uploadTaskWithRequest:fromData:completionHandler:

static id my_dataTaskReq(id self, SEL _cmd, NSURLRequest *req) {
    return ((id(*)(id, SEL, NSURLRequest *))orig_dataTaskReq)(self, _cmd, rewriteRequest(req));
}
static id my_dataTaskReqCH(id self, SEL _cmd, NSURLRequest *req, id ch) {
    return ((id(*)(id, SEL, NSURLRequest *, id))orig_dataTaskReqCH)(self, _cmd, rewriteRequest(req), ch);
}
static id my_uploadReqData(id self, SEL _cmd, NSURLRequest *req, NSData *body) {
    return ((id(*)(id, SEL, NSURLRequest *, NSData *))orig_uploadReqData)(self, _cmd, rewriteRequest(req), body);
}
static id my_uploadReqDataCH(id self, SEL _cmd, NSURLRequest *req, NSData *body, id ch) {
    return ((id(*)(id, SEL, NSURLRequest *, NSData *, id))orig_uploadReqDataCH)(self, _cmd, rewriteRequest(req), body, ch);
}

// ---- NSWorkspace openURL hook: the OAuth "authorize" step normally opens a URL in the
// default browser (Safari). We complete it entirely in-process instead: when we see the
// authorize URL, we ask the bridge for the callback and re-open it via our own atbot://
// scheme, so LaunchServices delivers it straight back to this running app (no browser,
// no blocked JS redirect, no manual step). Other URLs (real links in posts) pass through.
static IMP orig_openURL;
static BOOL my_openURL(id self, SEL _cmd, NSURL *url) {
    tblog(@"OPENURL %@", url);
    if (url && isTwitterHost(url.host) && [url.path containsString:@"/oauth/authorize"]) {
        NSString *cb = bridge_oauth_callback_url();
        if (cb.length) {
            NSURL *cbURL = [NSURL URLWithString:cb];
            tblog(@"authorize intercepted -> delivering callback in-app: %@", cb);
            // atbot:// is handled by this app, so this routes the GetURL event back to us.
            // Name this copy of the app (not whichever one owns the scheme) and don't bring it
            // forward: a silent re-authorization (installSilentReauth) can run in the background.
            NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
            cfg.activates = NO;
            [(NSWorkspace *)self openURLs:@[cbURL] withApplicationAtURL:NSBundle.mainBundle.bundleURL configuration:cfg
                        completionHandler:^(__unused NSRunningApplication *app, NSError *error) {
                if (!error) return;
                tblog(@"callback delivery failed (%@), retrying with openURL:", error.localizedDescription);
                dispatch_async(dispatch_get_main_queue(), ^{
                    ((BOOL(*)(id, SEL, NSURL *))orig_openURL)(self, _cmd, cbURL);
                });
            }];
            return YES;
        }
        tblog(@"authorize seen but no pending uuid; falling back to browser");
    }
    return ((BOOL(*)(id, SEL, NSURL *))orig_openURL)(self, _cmd, rewriteURL(url));
}

// Instrument -handleOAuthURL: (the OAuth callback entry) to see what URL Tweetbot
// receives from the browser redirect and whether it proceeds. Found by scanning the
// class list for whichever app class implements it.
static IMP orig_handleOAuthURL;
// id-typed objc_msgSend shims for readability.
static inline id msg0(id o, const char *s) { return ((id(*)(id, SEL))objc_msgSend)(o, sel_registerName(s)); }
static inline id msg1(id o, const char *s, id a) { return ((id(*)(id, SEL, id))objc_msgSend)(o, sel_registerName(s), a); }

static id my_handleOAuthURL(id self, SEL _cmd, id url) {
    tblog(@"handleOAuthURL: <%@> arg=%@", NSStringFromClass([self class]), url);
    // Tweetbot keys self->_authDictionary by a CLIENT-SIDE 40-char id (+[NSString uuid]
    // generated in authenticate:completion:), and the response handler looks up
    // _authDictionary[ callbackURL.uuid ][@"block"] to find the stored completion that
    // creates the account. Our OAuth callback carries a different (dashed) uuid, so that
    // lookup misses and no account is created. Fix: rewrite the callback's uuid to the
    // pending entry's real key, matched by oauth_token (which the entry carries from the
    // request_token response). We run in-process, so we can just read the ivar.
    @try {
        Ivar iv = class_getInstanceVariable(object_getClass(self), "_authDictionary");
        id authDict = iv ? object_getIvar(self, iv) : nil;
        id q = msg0(url, "queryDictionary");
        id cbUuid = q ? msg1(q, "objectForKeyedSubscript:", @"uuid") : nil;
        id cbToken = q ? msg1(q, "objectForKeyedSubscript:", @"oauth_token") : nil;
        BOOL have = (authDict && cbUuid) ? (msg1(authDict, "objectForKeyedSubscript:", cbUuid) != nil) : NO;
        if (authDict && cbToken && !have) {
            id realKey = nil;
            for (id key in (id)msg0(authDict, "allKeys")) {
                id entry = msg1(authDict, "objectForKeyedSubscript:", key);
                id tok = entry ? msg1(entry, "objectForKeyedSubscript:", @"oauth_token") : nil;
                if (tok && ((BOOL(*)(id, SEL, id))objc_msgSend)(tok, sel_registerName("isEqual:"), cbToken)) { realKey = key; break; }
            }
            if (realKey) {
                NSString *s = [url absoluteString];
                NSString *fixed = cbUuid
                    ? [s stringByReplacingOccurrencesOfString:[NSString stringWithFormat:@"uuid=%@", cbUuid]
                                                   withString:[NSString stringWithFormat:@"uuid=%@", realKey]]
                    : [s stringByAppendingFormat:@"&uuid=%@", realKey];
                id fixedURL = [NSURL URLWithString:fixed];
                if (fixedURL) {
                    tblog(@"  rewrote callback uuid %@ -> %@ (matched oauth_token)", cbUuid, realKey);
                    url = fixedURL;
                }
            } else {
                tblog(@"  no _authDictionary entry matched oauth_token=%@", cbToken);
            }
        }
    } @catch (id e) { tblog(@"  (authDict rewrite failed)"); }
    id r = ((id(*)(id, SEL, id))orig_handleOAuthURL)(self, _cmd, url);
    tblog(@"handleOAuthURL: returned %@", r);
    return r;
}
// Probe the raw GetURL apple-event handler to see the URL the app actually receives.
static IMP orig_handleURLEvent;
static void my_handleURLEvent(id self, SEL _cmd, id event, id reply) {
    @try {
        // [[event paramDescriptorForKeyword:keyDirectObject] stringValue]
        id dobj = ((id(*)(id, SEL, unsigned int))objc_msgSend)(event, sel_registerName("paramDescriptorForKeyword:"), '----');
        id s = ((id(*)(id, SEL))objc_msgSend)(dobj, sel_registerName("stringValue"));
        tblog(@"handleURLEvent: <%@> url=%@", NSStringFromClass([self class]), s);
    } @catch (__unused id e) {}
    ((void(*)(id, SEL, id, id))orig_handleURLEvent)(self, _cmd, event, reply);
}

static void swizzleFirstImplementor(SEL sel, IMP repl, IMP *outOrig, const char *label) {
    unsigned int n = 0;
    Class *classes = objc_copyClassList(&n);
    for (unsigned int i = 0; i < n; i++) {
        unsigned int mc = 0;
        Method *ms = class_copyMethodList(classes[i], &mc);
        BOOL has = NO;
        for (unsigned int j = 0; j < mc; j++) if (method_getName(ms[j]) == sel) { has = YES; break; }
        free(ms);
        if (has) {
            Method m = class_getInstanceMethod(classes[i], sel);
            *outOrig = method_setImplementation(m, repl);
            tblog(@"%s probe on %@", label, NSStringFromClass(classes[i]));
        }
    }
    free(classes);
}

static void installOAuthProbe(void) {
    swizzleFirstImplementor(@selector(handleOAuthURL:), (IMP)my_handleOAuthURL, &orig_handleOAuthURL, "handleOAuthURL");
    swizzleFirstImplementor(@selector(handleURLEvent:withReplyEvent:), (IMP)my_handleURLEvent, &orig_handleURLEvent, "handleURLEvent");
}

// ---- "Unable to Access Account" -> re-authorize without asking ------------------------
// -[PTHTweetbotAccount verifyAccess:] (Model) calls verify_credentials after 5 requests in a row
// came back 400/401/403, after Twitter error 215, and before requests that go out without OAuth
// values. Any error there runs the block the app delegate gave +[PTHTweetbotAccount
// setAuthHandler:]: an alert from +[PTHTweetbotError authenticationErrorForAccountName:] whose
// OK block ("Sign in with Twitter") is [mainWindowController authenticateAccount:completion:].
// In atbot that OAuth round trip is local and can't fail for an upstream reason (bridge.m), so
// the alert only ever costs a click. Tag that error, and run its OK block instead of showing
// it. Tweetbot's handler still allows one at a time and waits 30 s after a failed attempt.
// The sign-in's completion block (main binary, after [PTHOAuthHandler authenticate:completion:])
// starts with [NSApp activateIgnoringOtherApps:YES], to come back from the browser. Swallow that
// one activation so a re-authorization nobody asked for doesn't pull atbot to the front.
static const void *kAtbotAuthErrorKey = &kAtbotAuthErrorKey;
static CFAbsoluteTime gQuietReauthUntil; // main thread
static void (*orig_activate)(id, SEL, BOOL);
static void my_activate(id self, SEL _cmd, BOOL flag) {
    if (CFAbsoluteTimeGetCurrent() < gQuietReauthUntil) {
        gQuietReauthUntil = 0;
        tblog(@"silent re-auth: stayed in the background");
        return;
    }
    orig_activate(self, _cmd, flag);
}
static id (*orig_authenticationError)(id, SEL, id);
static id my_authenticationError(id self, SEL _cmd, id accountName) {
    id error = orig_authenticationError(self, _cmd, accountName);
    if (error) objc_setAssociatedObject(error, kAtbotAuthErrorKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return error;
}
static void (*orig_showError)(id, SEL, id, id, id);
static void my_showError(id self, SEL _cmd, id error, id viewController, id completion) {
    void (^signIn)(void) = objc_getAssociatedObject(error, kAtbotAuthErrorKey) ? msg0(error, "okBlock") : nil;
    if (!signIn) { orig_showError(self, _cmd, error, viewController, completion); return; }
    // The auth handler passes no completion, so there's nothing else to call.
    tblog(@"auth alert suppressed -> re-authorizing silently");
    dispatch_async(dispatch_get_main_queue(), ^{
        gQuietReauthUntil = CFAbsoluteTimeGetCurrent() + 15; // the round trip is local: ~1 s
        signIn();
    });
}

static void installSilentReauth(void) {
    Class err = objc_getClass("PTHTweetbotError"), ctl = objc_getClass("PTHTweetbotErrorController");
    Method make = err ? class_getClassMethod(err, sel_registerName("authenticationErrorForAccountName:")) : NULL;
    Method show = ctl ? class_getClassMethod(ctl, sel_registerName("showError:forViewController:completion:")) : NULL;
    if (!make || !show) { tblog(@"silent re-auth: methods not found (the alert stays)"); return; }
    orig_authenticationError = (id (*)(id, SEL, id))method_setImplementation(make, (IMP)my_authenticationError);
    orig_showError = (void (*)(id, SEL, id, id, id))method_setImplementation(show, (IMP)my_showError);
    Method activate = class_getInstanceMethod(NSApplication.class, @selector(activateIgnoringOtherApps:));
    if (activate) orig_activate = (void (*)(id, SEL, BOOL))method_setImplementation(activate, (IMP)my_activate);
    tblog(@"silent re-auth installed (activate hook %d)", orig_activate != NULL);
}

// ---- CloudKit neutralization -------------------------------------------------
// We strip the team-scoped iCloud entitlements (icloud-container-identifiers etc.)
// so the ad-hoc-signed app can launch, but that makes CloudKit trap (EXC_BREAKPOINT)
// the moment Tweetbot's iCloud sync touches a CKContainer — which happens when the
// timeline window opens (+[PTHCloudController container] -> CKContainer). Stub the
// container accessor to return nil so the sync layer no-ops instead of trapping.
static id my_cloud_container(__unused id self, __unused SEL _cmd) { return nil; }

static void neutralizeCloudKit(void) {
    Class cc = objc_getClass("PTHCloudController");
    if (!cc) { tblog(@"PTHCloudController not found (no CloudKit stub)"); return; }
    // class method: operate on the metaclass
    Class meta = object_getClass(cc);
    Method m = class_getClassMethod(cc, sel_registerName("container"));
    if (m) {
        method_setImplementation(m, (IMP)my_cloud_container);
        tblog(@"stubbed +[PTHCloudController container] -> nil");
    } else {
        // fall back: add it on the metaclass
        class_addMethod(meta, sel_registerName("container"), (IMP)my_cloud_container, "@@:");
        tblog(@"added +[PTHCloudController container] -> nil");
    }
}

// ---- Web permalinks ----------------------------------------------------------
// -[PTHTweetbotStatus twitterURL] builds "https://twitter.com/<screenName>/status/<id>"
// and -[PTHTweetbotUser twitterURL] "https://twitter.com/<screenName>" (Model.framework);
// they feed Copy Link / Copy Tweet / Open in Browser / share. Point them at bsky.app.
static void hookInstance(Class cls, SEL sel, IMP repl, IMP *outOrig);
static IMP orig_statusTwitterURL;
static IMP orig_userTwitterURL;

static id my_statusTwitterURL(id self, SEL _cmd) {
    @try {
        id user = ((id(*)(id, SEL))objc_msgSend)(self, sel_registerName("user"));
        NSString *handle = user ? ((id(*)(id, SEL))objc_msgSend)(user, sel_registerName("screenName")) : nil;
        NSNumber *tid = ((id(*)(id, SEL))objc_msgSend)(self, sel_registerName("originalTIDValue"));
        NSString *s = bridge_post_web_url(tid.stringValue, handle);
        NSURL *u = s ? [NSURL URLWithString:s] : nil;
        if (u) return u;
    } @catch (__unused id e) {}
    return ((id(*)(id, SEL))orig_statusTwitterURL)(self, _cmd);
}

static id my_userTwitterURL(id self, SEL _cmd) {
    @try {
        NSString *handle = ((id(*)(id, SEL))objc_msgSend)(self, sel_registerName("screenName"));
        NSURL *u = handle.length ? [NSURL URLWithString:bridge_profile_web_url(handle)] : nil;
        if (u) return u;
    } @catch (__unused id e) {}
    return ((id(*)(id, SEL))orig_userTwitterURL)(self, _cmd);
}

static void installWebURLHooks(void) {
    Class st = objc_getClass("PTHTweetbotStatus"), us = objc_getClass("PTHTweetbotUser");
    if (st) hookInstance(st, sel_registerName("twitterURL"), (IMP)my_statusTwitterURL, &orig_statusTwitterURL);
    if (us) hookInstance(us, sel_registerName("twitterURL"), (IMP)my_userTwitterURL, &orig_userTwitterURL);
    tblog(@"web URL hooks: status=%d user=%d", orig_statusTwitterURL != NULL, orig_userTwitterURL != NULL);
}

static void hookInstance(Class cls, SEL sel, IMP repl, IMP *outOrig) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { tblog(@"MISSING -%@", NSStringFromSelector(sel)); return; }
    // If this Method is already our replacement (e.g. the concrete subclass just
    // inherits the public class's now-hooked IMP), don't re-hook — that would
    // capture our own IMP as the "original" and recurse forever.
    if (method_getImplementation(m) == repl) return;
    *outOrig = method_setImplementation(m, repl);
}


// ---- Link cards --------------------------------------------------------------
// The bridge serves a post's link card (app.bsky.embed.external) as a synthetic quoted
// status, since the quote box is the only boxed sub-view Tweetbot has. Clicking a real
// quote opens that status; clicking a card should open the link. Both the timeline row
// (PTHTweetbotStatusView) and the detail header (PTHTweetbotStatusDetailStatusView)
// route the click through -_quoteClicked:.
static IMP orig_rowQuoteClicked;
static IMP orig_detailQuoteClicked;

static BOOL openLinkCard(id view) {
    @try {
        SEL statusSel = sel_registerName("status"), quoteSel = sel_registerName("quotedStatus"),
            tidSel = sel_registerName("originalTIDValue");
        id st = [view respondsToSelector:statusSel] ? ((id(*)(id, SEL))objc_msgSend)(view, statusSel) : nil;
        id q = [st respondsToSelector:quoteSel] ? ((id(*)(id, SEL))objc_msgSend)(st, quoteSel) : nil;
        NSNumber *tid = [q respondsToSelector:tidSel] ? ((id(*)(id, SEL))objc_msgSend)(q, tidSel) : nil;
        NSString *s = tid ? bridge_card_url(tid.stringValue) : nil;
        NSURL *u = s ? [NSURL URLWithString:s] : nil;
        if (!u) return NO;
        id ws = ((id(*)(id, SEL))objc_msgSend)((id)objc_getClass("NSWorkspace"), sel_registerName("sharedWorkspace"));
        ((BOOL(*)(id, SEL, id))objc_msgSend)(ws, sel_registerName("openURL:"), u);
        return YES;
    } @catch (__unused id e) {}
    return NO;
}
static void my_rowQuoteClicked(id self, SEL _cmd, id sender) {
    if (!openLinkCard(self)) ((void(*)(id, SEL, id))orig_rowQuoteClicked)(self, _cmd, sender);
}
static void my_detailQuoteClicked(id self, SEL _cmd, id sender) {
    if (!openLinkCard(self)) ((void(*)(id, SEL, id))orig_detailQuoteClicked)(self, _cmd, sender);
}
static void installLinkCardHooks(void) {
    Class row = objc_getClass("PTHTweetbotStatusView"), detail = objc_getClass("PTHTweetbotStatusDetailStatusView");
    if (row) hookInstance(row, sel_registerName("_quoteClicked:"), (IMP)my_rowQuoteClicked, &orig_rowQuoteClicked);
    if (detail) hookInstance(detail, sel_registerName("_quoteClicked:"), (IMP)my_detailQuoteClicked, &orig_detailQuoteClicked);
    tblog(@"link card hooks: row=%d detail=%d", orig_rowQuoteClicked != NULL, orig_detailQuoteClicked != NULL);
}

// ---- Reply prefix --------------------------------------------------------------
// bridge.m starts a reply's text with "@parent " (Tweetbot has no "replying to" line in
// a row; Twitter put that mention in the text). Show it as chrome instead: a grey
// "To @parent" line above the post. The grey is the field's hashtag colour:
// status_view.hashtag, .secondary_name (the @handle) and .time are all base.txt.tertiary.
// -[PTHTweetbotStatus attributedText:] (Model; -attributedText calls it too) tags the
// leading mention of the replied-to user. -[PTHTweetbotEntityTextField newDisplayText]
// paints the body/link/mention colours over the whole string; after it, the tagged
// mention is recoloured, "To " goes in front and the space after it becomes a line break.
// That only changes the display copy: the status text, its entities (the compose
// window's "Replying to" list) and Copy keep "@parent ". Clicks hit-test the displayed
// string's pth_entity attributes (link text is already swapped for display_url there),
// so the handle still opens the profile.
static NSString *const kReplyPrefixAttr = @"atbot_reply_prefix";
static IMP orig_statusAttributedText, orig_entityNewDisplayText;

static NSString *entityAttrName(void) {
    static NSString *name; static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString * __unsafe_unretained *p = (NSString * __unsafe_unretained *)dlsym(RTLD_DEFAULT, "PTHTweetbotEntityAttributeName");
        name = p && *p ? *p : @"pth_entity";
    });
    return name;
}
static long long msgLL(id o, const char *sel) {
    SEL s = sel_registerName(sel);
    return [o respondsToSelector:s] ? ((long long(*)(id, SEL))objc_msgSend)(o, s) : 0;
}
static id msgId(id o, const char *sel) {
    SEL s = sel_registerName(sel);
    return [o respondsToSelector:s] ? ((id(*)(id, SEL))objc_msgSend)(o, s) : nil;
}

static id my_statusAttributedText(id self, SEL _cmd, BOOL withPlace) {
    id s = ((id(*)(id, SEL, BOOL))orig_statusAttributedText)(self, _cmd, withPlace);
    @try {
        long long replyUser = msgLL(self, "replyUserTID");
        if (!replyUser || replyUser == msgLL(self, "userTID")) return s;
        if (![s isKindOfClass:NSAttributedString.class] || ![(NSAttributedString *)s length]) return s;
        NSRange r = { 0, 0 };
        id ent = [(NSAttributedString *)s attribute:entityAttrName() atIndex:0 effectiveRange:&r];
        // type 3 = user mention
        if (!ent || r.location != 0 || msgLL(ent, "type") != 3 || msgLL(ent, "userTID") != replyUser) return s;
        NSMutableAttributedString *m = [s isKindOfClass:NSMutableAttributedString.class] ? s : [s mutableCopy];
        [m addAttribute:kReplyPrefixAttr value:@YES range:r];
        return m;
    } @catch (__unused id e) {}
    return s;
}

// "@parent Text" -> "To @parent" U+2028 "Text", "To @parent" grey. U+2028 (line
// separator) breaks the line inside the paragraph, so Tweetbot's paragraph spacing
// doesn't open a gap under it.
static NSMutableAttributedString *replyToLine(id field, NSAttributedString *a) {
    NSRange r = { 0, 0 };
    if (![a attribute:kReplyPrefixAttr atIndex:0 effectiveRange:&r] || !r.length) return nil;
    id ap = msgId(field, "colorAppearance");
    id selected = msgId(field, "selectedEntity");
    BOOL hl = selected && selected == [a attribute:entityAttrName() atIndex:0 effectiveRange:NULL];
    NSColor *c = msgId(ap, hl ? "hashtagHighlightedColor" : "hashtagColor") ?: msgId(ap, "hashtagColor");
    if (![c isKindOfClass:NSColor.class]) c = NSColor.tertiaryLabelColor;

    NSMutableAttributedString *m = [a isKindOfClass:NSMutableAttributedString.class] ? (NSMutableAttributedString *)a : [a mutableCopy];
    [m addAttribute:NSForegroundColorAttributeName value:c range:r];
    // "To " and the break take the body's attributes (the text after the mention), minus
    // the entity, so only the handle is clickable.
    NSUInteger end = NSMaxRange(r), len = m.length;
    NSMutableDictionary *attrs = [[m attributesAtIndex:(end < len ? end : 0) effectiveRange:NULL] mutableCopy];
    [attrs removeObjectForKey:entityAttrName()];
    [attrs removeObjectForKey:kReplyPrefixAttr];
    attrs[NSForegroundColorAttributeName] = c;
    NSString *str = m.string;
    NSUInteger j = end;
    while (j < len && [str characterAtIndex:j] == ' ') j++;
    if (j < len) [m replaceCharactersInRange:NSMakeRange(end, j - end) withAttributedString:[[NSAttributedString alloc] initWithString:@"\u2028" attributes:attrs]];
    else if (j > end) [m deleteCharactersInRange:NSMakeRange(end, j - end)];
    [m insertAttributedString:[[NSAttributedString alloc] initWithString:@"To " attributes:attrs] atIndex:0];
    return m;
}

// newDisplayText returns +1 (the "new" family): pass it through as a raw pointer so ARC
// neither over-releases the original's result nor autoreleases ours.
static void *my_entityNewDisplayText(id self, SEL _cmd) {
    id d = (__bridge_transfer id)((void *(*)(id, SEL))orig_entityNewDisplayText)(self, _cmd);
    @try {
        if ([d isKindOfClass:NSAttributedString.class] && [(NSAttributedString *)d length]) {
            NSMutableAttributedString *m = replyToLine(self, d);
            if (m) d = m;
        }
    } @catch (__unused id e) {}
    return (__bridge_retained void *)d;
}

static void installReplyPrefixHooks(void) {
    Class status = objc_getClass("PTHTweetbotStatus"), field = objc_getClass("PTHTweetbotEntityTextField");
    if (status) hookInstance(status, sel_registerName("attributedText:"), (IMP)my_statusAttributedText, &orig_statusAttributedText);
    if (field) hookInstance(field, sel_registerName("newDisplayText"), (IMP)my_entityNewDisplayText, &orig_entityNewDisplayText);
    tblog(@"reply prefix hooks: status=%d field=%d", orig_statusAttributedText != NULL, orig_entityNewDisplayText != NULL);
}

// ---- Label badges ------------------------------------------------------------
// Labelers' account labels (Puzzmo's "Puzzmonaut", …) drawn after the author's name as
// pills with the labeler's avatar, like the Bluesky app's badges. bridge.m decides which
// labels show (bridge_user_labels). The name line of a timeline row or a quote is a
// PTHTweetbotUserNameLabel, an NSView with two NSTextFields: -_update fills them from
// _user (name, @handle), and -layout frames the name to the full bounds and puts the
// handle after the name's measured width + _spaceWidth. After the original -layout the
// badge view takes the handle's spot and pushes the handle right. The handle is truncated
// first, and badges that don't fit whole are dropped.

@interface AtbotLabelBadgesView : NSView
@property (nonatomic, copy) NSArray<NSDictionary *> *badges; // { name, icon, alert }
@property (nonatomic) NSUInteger visibleCount;
@property (nonatomic, strong) NSFont *font;
@property (nonatomic, strong) NSColor *color;
@end

static NSMutableDictionary<NSString *, id> *gBadgeIcons; // icon URL -> NSImage, or NSNull while loading / failed
static NSHashTable<NSView *> *gBadgeViews;               // redrawn when an icon arrives

static NSImage *badgeIcon(NSString *url) { // main thread
    if (!url.length) return nil;
    if (!gBadgeIcons) gBadgeIcons = [NSMutableDictionary dictionary];
    id hit = gBadgeIcons[url];
    if (hit) return [hit isKindOfClass:NSImage.class] ? hit : nil;
    gBadgeIcons[url] = NSNull.null;
    NSURL *u = [NSURL URLWithString:url];
    if (!u) return nil;
    [[NSURLSession.sharedSession dataTaskWithURL:u completionHandler:^(NSData *data, NSURLResponse *resp, NSError *error) {
        NSImage *img = data.length ? [[NSImage alloc] initWithData:data] : nil;
        if (!img) { tblog(@"badge icon failed: %@ %@", url, error); return; }
        dispatch_async(dispatch_get_main_queue(), ^{
            gBadgeIcons[url] = img;
            for (NSView *v in gBadgeViews) v.needsDisplay = YES;
        });
    }] resume];
    return nil;
}

static const CGFloat kBadgeGap = 4, kBadgeInset = 2, kBadgeIconGap = 3, kBadgeTrail = 6;

@implementation AtbotLabelBadgesView
- (CGFloat)pillHeight { return ceil(self.font.ascender - self.font.descender) + 2; }
- (CGFloat)widthOfBadge:(NSDictionary *)b {
    CGFloat tw = ceil([b[@"name"] sizeWithAttributes:@{ NSFontAttributeName: self.font }].width);
    return kBadgeInset + (self.pillHeight - 2 * kBadgeInset) + kBadgeIconGap + tw + kBadgeTrail;
}
// Keeps as many whole badges as fit in `available`; returns their width (0 for none).
- (CGFloat)fitInWidth:(CGFloat)available {
    CGFloat w = 0; NSUInteger n = 0;
    for (NSDictionary *b in self.badges) {
        CGFloat next = w + (n ? kBadgeGap : 0) + [self widthOfBadge:b];
        if (next > available) break;
        w = next; n++;
    }
    self.visibleCount = n;
    return w;
}
- (void)drawRect:(NSRect)dirty {
    CGFloat h = self.pillHeight, x = 0, y = floor((NSHeight(self.bounds) - h) / 2);
    NSUInteger i = 0;
    for (NSDictionary *b in self.badges) {
        if (i++ >= self.visibleCount) break;
        CGFloat w = [self widthOfBadge:b];
        NSColor *tint = [b[@"alert"] boolValue] ? NSColor.systemRedColor : self.color;
        [[tint colorWithAlphaComponent:0.14] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x, y, w, h) xRadius:h / 2 yRadius:h / 2] fill];
        CGFloat d = h - 2 * kBadgeInset;
        NSRect iconRect = NSMakeRect(x + kBadgeInset, y + kBadgeInset, d, d);
        NSBezierPath *circle = [NSBezierPath bezierPathWithOvalInRect:iconRect];
        NSImage *icon = badgeIcon(b[@"icon"]);
        if (icon) {
            [NSGraphicsContext saveGraphicsState];
            [circle addClip];
            [icon drawInRect:iconRect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
            [NSGraphicsContext restoreGraphicsState];
        } else {
            [[tint colorWithAlphaComponent:0.3] setFill];
            [circle fill];
        }
        NSDictionary *attrs = @{ NSFontAttributeName: self.font, NSForegroundColorAttributeName: tint };
        CGFloat th = [b[@"name"] sizeWithAttributes:attrs].height;
        [b[@"name"] drawAtPoint:NSMakePoint(NSMaxX(iconRect) + kBadgeIconGap, y + floor((h - th) / 2)) withAttributes:attrs];
        x += w + kBadgeGap;
    }
}
@end

static Class gNameLabelClass;
static IMP orig_nameLabelUpdate, orig_nameLabelLayout;
static const void *kBadgeViewKey = &kBadgeViewKey;

// A PTHTweetbotObject's numeric id (-tid) as a string; its return type is checked at runtime.
static NSString *objectTIDString(id obj) {
    SEL s = sel_registerName("tid");
    Method m = obj ? class_getInstanceMethod(object_getClass(obj), s) : NULL;
    if (!m) return nil;
    char rt[8] = {0};
    method_getReturnType(m, rt, sizeof rt);
    if (rt[0] == '@') return [((id(*)(id, SEL))objc_msgSend)(obj, s) description];
    if (rt[0] == 'q' || rt[0] == 'Q') return [NSString stringWithFormat:@"%lld", ((long long(*)(id, SEL))objc_msgSend)(obj, s)];
    return nil;
}

static void my_nameLabelUpdate(NSView *self, SEL _cmd) {
    ((void(*)(id, SEL))orig_nameLabelUpdate)(self, _cmd);
    @try {
        id user = ((id(*)(id, SEL))objc_msgSend)(self, sel_registerName("user"));
        NSArray *badges = user ? bridge_user_labels(objectTIDString(user)) : nil;
        AtbotLabelBadgesView *v = objc_getAssociatedObject(self, kBadgeViewKey);
        if (!badges.count && !v) return;
        if (!v) {
            v = [[AtbotLabelBadgesView alloc] initWithFrame:NSZeroRect];
            [self addSubview:v];
            objc_setAssociatedObject(self, kBadgeViewKey, v, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (!gBadgeViews) gBadgeViews = [NSHashTable weakObjectsHashTable];
            [gBadgeViews addObject:v];
        }
        v.badges = badges;
        v.hidden = !badges.count;
        v.needsDisplay = YES;
        self.needsLayout = YES;
    } @catch (__unused id e) {}
}

static void my_nameLabelLayout(NSView *self, SEL _cmd) {
    ((void(*)(id, SEL))orig_nameLabelLayout)(self, _cmd);
    AtbotLabelBadgesView *v = objc_getAssociatedObject(self, kBadgeViewKey);
    if (!v || v.hidden) return;
    @try {
        Ivar secIvar = class_getInstanceVariable(gNameLabelClass, "_secondaryNameLabel");
        Ivar spaceIvar = class_getInstanceVariable(gNameLabelClass, "_spaceWidth");
        NSView *secondary = secIvar ? object_getIvar(self, secIvar) : nil;
        if (!secondary || self.userInterfaceLayoutDirection == NSUserInterfaceLayoutDirectionRightToLeft) {
            v.frame = NSZeroRect;
            return;
        }
        CGFloat space = spaceIvar ? *(double *)((uint8_t *)(__bridge void *)self + ivar_getOffset(spaceIvar)) : 4;
        NSFont *base = ((id(*)(id, SEL))objc_msgSend)(self, sel_registerName("secondaryNameFont"));
        v.font = [NSFont systemFontOfSize:MAX(9, round((base ? base.pointSize : 13) * 0.85)) weight:NSFontWeightMedium];
        v.color = ((id(*)(id, SEL))objc_msgSend)(self, sel_registerName("secondaryNameColor")) ?: NSColor.secondaryLabelColor;
        NSRect b = self.bounds, sf = secondary.frame;
        CGFloat start = NSMinX(sf); // the name's measured width + the space
        CGFloat w = [v fitInWidth:NSMaxX(b) - start];
        v.frame = NSMakeRect(start, NSMinY(b), w, NSHeight(b));
        if (w > 0) {
            sf.origin.x = start + w + space;
            sf.size.width = MAX(0, NSMaxX(b) - sf.origin.x);
            secondary.frame = sf;
        }
        v.needsDisplay = YES;
    } @catch (__unused id e) {}
}

static void installLabelBadgeHooks(void) {
    gNameLabelClass = objc_getClass("PTHTweetbotUserNameLabel");
    if (!gNameLabelClass) return;
    hookInstance(gNameLabelClass, sel_registerName("_update"), (IMP)my_nameLabelUpdate, &orig_nameLabelUpdate);
    hookInstance(gNameLabelClass, sel_registerName("layout"), (IMP)my_nameLabelLayout, &orig_nameLabelLayout);
    tblog(@"label badge hooks: update=%d layout=%d", orig_nameLabelUpdate != NULL, orig_nameLabelLayout != NULL);
}

// ---- Author stats in the post detail header ----------------------------------
// The detail view (PTHTweetbotStatusDetailStatusView) shows the author's name and @handle
// next to the avatar, with an empty space on the right. Fill it with the author's counts,
// right-aligned on the same baselines as the two name lines:
//     Name                     56.7K followers · 890 following
//     @handle                                       7,890 posts
// The status' embedded user came from a post's author (ProfileViewBasic, no counts), so
// Tweetbot's user model has zeros. The counts come from the bridge's own users/show
// (getProfile), the same call Tweetbot makes for a profile, so this works against the
// in-process bridge and the Node prototype alike.
// Layout: the header is Auto Layout (stack views). Both lines end at the view's trailing
// edge - 10, where the "Follows you" pill (_followStatusLabel, inline 5pt after the
// @handle) also stops. The name label spans the whole row, so line 1 can't be constrained
// against it: -layout hides it when it would run into the name's text. Line 2 is
// constrained after the pill and hides when squeezed. The name always wins.

@interface AtbotStatsLabel : NSTextField
@end
@implementation AtbotStatsLabel
- (NSView *)hitTest:(NSPoint)p { return nil; } // clicks go to the header as before
@end

@interface AtbotAuthorStats : NSObject
@property (nonatomic, strong) NSTextField *countsLabel; // followers · following, on the name's baseline
@property (nonatomic, strong) NSTextField *postsLabel;  // posts, on the @handle's baseline
@property (nonatomic, copy) NSString *userId;
@property (nonatomic) BOOL loaded;
@end
@implementation AtbotAuthorStats
@end

static const CGFloat kStatsTrailing = 10, kStatsGap = 12;

static const void *kAuthorStatsKey = &kAuthorStatsKey;
static NSMutableDictionary<NSString *, NSDictionary *> *gUserStats;          // user id -> { followers, following, posts, at }
static NSMutableDictionary<NSString *, NSMutableArray *> *gUserStatsWaiters; // user id -> callbacks, while in flight
static const NSTimeInterval kUserStatsTTL = 300;

// Cached counts for a user id (maybe stale, maybe nil). A missing or stale entry is
// fetched, and `loaded` runs on the main queue with the result. Main thread only.
static NSDictionary *userStats(NSString *uid, void (^loaded)(NSDictionary *stats)) {
    if (!gUserStats) { gUserStats = [NSMutableDictionary dictionary]; gUserStatsWaiters = [NSMutableDictionary dictionary]; }
    NSDictionary *hit = gUserStats[uid];
    if (hit && -[hit[@"at"] timeIntervalSinceNow] < kUserStatsTTL) return hit;
    NSMutableArray *waiters = gUserStatsWaiters[uid];
    if (waiters) { [waiters addObject:loaded]; return hit; }
    gUserStatsWaiters[uid] = [NSMutableArray arrayWithObject:loaded];
    NSURL *u = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%d/1.1/users/show.json?user_id=%@", kBridgePort, uid]];
    [[NSURLSession.sharedSession dataTaskWithURL:u completionHandler:^(NSData *data, __unused NSURLResponse *resp, NSError *error) {
        id user = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        NSDictionary *stats = nil;
        // users/show answers an id it doesn't know with the signed-in user: only take a match.
        if ([user isKindOfClass:NSDictionary.class] && [[user[@"id_str"] description] isEqualToString:uid]
            && [user[@"followers_count"] isKindOfClass:NSNumber.class]) {
            stats = @{ @"followers": user[@"followers_count"], @"following": user[@"friends_count"] ?: @0,
                       @"posts": user[@"statuses_count"] ?: @0, @"at": NSDate.date };
        } else {
            tblog(@"author stats: no profile for %@ (%@)", uid, error ?: @"id mismatch");
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (stats) gUserStats[uid] = stats;
            NSArray *ws = gUserStatsWaiters[uid];
            [gUserStatsWaiters removeObjectForKey:uid];
            for (void (^w)(NSDictionary *) in ws) w(gUserStats[uid]);
        });
    }] resume];
    return hit;
}

// 7,890 · 12.3K · 123K · 1.2M
static NSString *compactCount(NSNumber *n) {
    double v = n.doubleValue;
    if (v < 10000) {
        static NSNumberFormatter *f; static dispatch_once_t once;
        dispatch_once(&once, ^{ f = [NSNumberFormatter new]; f.numberStyle = NSNumberFormatterDecimalStyle; });
        return [f stringFromNumber:n] ?: n.stringValue;
    }
    NSString *suffix = @"K"; double scaled = v / 1000;
    if (v >= 1e6) { suffix = @"M"; scaled = v / 1e6; }
    NSString *s = scaled >= 100 ? [NSString stringWithFormat:@"%.0f", floor(scaled)]
                                : [NSString stringWithFormat:@"%.1f", floor(scaled * 10) / 10];
    if ([s hasSuffix:@".0"]) s = [s substringToIndex:s.length - 2];
    return [s stringByAppendingString:suffix];
}

static NSAttributedString *statsLine(NSArray<NSArray *> *parts, NSFont *font, NSColor *numColor, NSColor *textColor) {
    NSFont *bold = [NSFont systemFontOfSize:font.pointSize weight:NSFontWeightSemibold];
    // Without a paragraph style the string word-wraps inside the one-line label, and the
    // wrapped tail is cut off.
    NSMutableParagraphStyle *para = [NSMutableParagraphStyle new];
    para.alignment = NSTextAlignmentRight;
    para.lineBreakMode = NSLineBreakByClipping;
    NSDictionary *plain = @{ NSFontAttributeName: font, NSForegroundColorAttributeName: textColor, NSParagraphStyleAttributeName: para };
    NSDictionary *number = @{ NSFontAttributeName: bold, NSForegroundColorAttributeName: numColor, NSParagraphStyleAttributeName: para };
    NSMutableAttributedString *s = [NSMutableAttributedString new];
    for (NSArray *p in parts) { // @[number, word]
        if (s.length) [s appendAttributedString:[[NSAttributedString alloc] initWithString:@"  ·  " attributes:plain]];
        [s appendAttributedString:[[NSAttributedString alloc] initWithString:compactCount(p[0]) attributes:number]];
        [s appendAttributedString:[[NSAttributedString alloc] initWithString:[@" " stringByAppendingString:p[1]] attributes:plain]];
    }
    return s;
}

// Show each line only if it fits whole (after the original -layout has placed everything).
static void fitAuthorStats(NSView *view, AtbotAuthorStats *a) {
    if (!a.loaded || view.userInterfaceLayoutDirection == NSUserInterfaceLayoutDirectionRightToLeft) {
        a.countsLabel.hidden = a.postsLabel.hidden = YES;
        return;
    }
    NSTextField *name = msg0(view, "usernameLabel");
    NSView *pill = msg0(view, "followStatusLabel"); // a direct subview; keeps its frame while hidden
    CGFloat end = NSMaxX(view.bounds) - kStatsTrailing;
    CGFloat nameEnd = NSMinX([view convertRect:name.bounds fromView:name]) + name.cell.cellSize.width;
    a.countsLabel.hidden = end - ceil(a.countsLabel.intrinsicContentSize.width) < nameEnd + kStatsGap;
    a.postsLabel.hidden = end - ceil(a.postsLabel.intrinsicContentSize.width) < NSMaxX(pill.frame) + kStatsGap;
}

static void renderAuthorStats(NSView *view, AtbotAuthorStats *a, NSDictionary *stats) {
    a.loaded = stats != nil;
    view.needsLayout = YES;
    if (!stats) { a.countsLabel.hidden = a.postsLabel.hidden = YES; return; }
    NSTextField *name = msg0(view, "usernameLabel"), *handle = msg0(view, "screenNameLabel");
    NSFont *base = handle.font ?: [NSFont systemFontOfSize:13];
    NSFont *font = [NSFont systemFontOfSize:MAX(10, base.pointSize - 1)];
    NSColor *numColor = name.textColor ?: NSColor.labelColor, *textColor = handle.textColor ?: NSColor.secondaryLabelColor;
    long long followers = [stats[@"followers"] longLongValue], posts = [stats[@"posts"] longLongValue];
    a.countsLabel.attributedStringValue = statsLine(@[ @[ stats[@"followers"], followers == 1 ? @"follower" : @"followers" ],
                                                      @[ stats[@"following"], @"following" ] ], font, numColor, textColor);
    a.postsLabel.attributedStringValue = statsLine(@[ @[ stats[@"posts"], posts == 1 ? @"post" : @"posts" ] ], font, numColor, textColor);
}

static AtbotAuthorStats *authorStatsFor(NSView *view) {
    AtbotAuthorStats *a = objc_getAssociatedObject(view, kAuthorStatsKey);
    if (a) return a;
    NSView *name = msg0(view, "usernameLabel"), *handle = msg0(view, "screenNameLabel"), *pill = msg0(view, "followStatusLabel");
    if (!name || !handle || !pill) return nil;
    a = [AtbotAuthorStats new];
    NSTextField *(^label)(NSView *) = ^NSTextField *(NSView *line) {
        NSTextField *f = [AtbotStatsLabel labelWithString:@""];
        f.translatesAutoresizingMaskIntoConstraints = NO;
        f.alignment = NSTextAlignmentRight;
        f.lineBreakMode = NSLineBreakByClipping;
        f.hidden = YES;
        [f setContentCompressionResistancePriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
        [f setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
        [view addSubview:f];
        [NSLayoutConstraint activateConstraints:@[
            [f.firstBaselineAnchor constraintEqualToAnchor:line.firstBaselineAnchor],
            [f.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-kStatsTrailing],
        ]];
        return f;
    };
    a.countsLabel = label(name);
    a.postsLabel = label(handle);
    [a.postsLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:pill.trailingAnchor constant:kStatsGap].active = YES;
    objc_setAssociatedObject(view, kAuthorStatsKey, a, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return a;
}

static void updateAuthorStats(NSView *view) {
    @try {
        AtbotAuthorStats *a = authorStatsFor(view);
        if (!a) return;
        id status = msg0(view, "status");
        id user = status ? msg0(status, "user") : nil;
        NSString *uid = user ? objectTIDString(user) : nil;
        NSNumber *tid = status ? msg0(status, "originalTIDValue") : nil;
        if (tid && bridge_card_url(tid.stringValue)) uid = nil; // a link card's made-up "user"
        a.userId = uid;
        if (!uid.length) { renderAuthorStats(view, a, nil); return; }
        __weak NSView *weakView = view;
        NSDictionary *stats = userStats(uid, ^(NSDictionary *loaded) {
            NSView *v = weakView;
            AtbotAuthorStats *cur = v ? objc_getAssociatedObject(v, kAuthorStatsKey) : nil;
            if ([cur.userId isEqualToString:uid]) renderAuthorStats(v, cur, loaded);
        });
        renderAuthorStats(view, a, stats);
    } @catch (id e) { tblog(@"author stats failed: %@", e); }
}

static IMP orig_detailSetStatus, orig_detailColorChanged, orig_detailFontChanged, orig_detailLayout;
static void my_detailLayout(NSView *self, SEL _cmd) {
    ((void(*)(id, SEL))orig_detailLayout)(self, _cmd);
    AtbotAuthorStats *a = objc_getAssociatedObject(self, kAuthorStatsKey);
    if (a) @try { fitAuthorStats(self, a); } @catch (__unused id e) {}
}
static void my_detailSetStatus(NSView *self, SEL _cmd, id status) {
    ((void(*)(id, SEL, id))orig_detailSetStatus)(self, _cmd, status);
    updateAuthorStats(self);
}
static void my_detailColorChanged(NSView *self, SEL _cmd) {
    ((void(*)(id, SEL))orig_detailColorChanged)(self, _cmd);
    if (objc_getAssociatedObject(self, kAuthorStatsKey)) updateAuthorStats(self);
}
static void my_detailFontChanged(NSView *self, SEL _cmd) {
    ((void(*)(id, SEL))orig_detailFontChanged)(self, _cmd);
    if (objc_getAssociatedObject(self, kAuthorStatsKey)) updateAuthorStats(self);
}

static void installAuthorStatsHooks(void) {
    Class d = objc_getClass("PTHTweetbotStatusDetailStatusView");
    if (!d) { tblog(@"PTHTweetbotStatusDetailStatusView not found (no author stats)"); return; }
    hookInstance(d, sel_registerName("setStatus:"), (IMP)my_detailSetStatus, &orig_detailSetStatus);
    hookInstance(d, sel_registerName("colorAppearanceDidChange"), (IMP)my_detailColorChanged, &orig_detailColorChanged);
    hookInstance(d, sel_registerName("fontAppearanceDidChange"), (IMP)my_detailFontChanged, &orig_detailFontChanged);
    hookInstance(d, sel_registerName("layout"), (IMP)my_detailLayout, &orig_detailLayout);
    tblog(@"author stats hooks: setStatus=%d color=%d font=%d layout=%d", orig_detailSetStatus != NULL,
          orig_detailColorChanged != NULL, orig_detailFontChanged != NULL, orig_detailLayout != NULL);
}

// ---- Tab shortcuts from any window -------------------------------------------
// View → Tabs (Timeline ⌘1 … Lists ⌘8) sends a nil-targeted -changeTab: (the item's tag
// picks the tab). Only PTHTweetbotMainViewController implements it, so it's in the
// responder chain only while a main window is key or main: with a compose / drafts /
// media / prefs window in front, or the main window minimised or closed, ⌘1 is disabled
// and does nothing. Give PTHTweetbotAppDelegate (the chain's last stop) a -changeTab: that
// brings the main window forward and hands it the action. The delegate's own
// -validateMenuItem: already answers YES for actions it doesn't special-case.

// The front-most of the delegate's main windows (one per account window), else any.
static id frontMainWindowController(id delegate) {
    NSArray *mwcs = [delegate respondsToSelector:sel_registerName("mainWindowControllers")]
        ? msg0(delegate, "mainWindowControllers") : nil;
    if (!mwcs.count) return nil;
    id app = msg0((id)objc_getClass("NSApplication"), "sharedApplication");
    for (id w in (NSArray *)msg0(app, "orderedWindows")) {
        id wc = msg0(w, "windowController");
        if (wc && [mwcs containsObject:wc]) return wc;
    }
    return mwcs.firstObject;
}

static void my_delegateChangeTab(id self, __unused SEL _cmd, id sender) {
    @try {
        id wc = frontMainWindowController(self);
        if (!wc) {
            // No main window open: same as File → New Window (needs an account).
            NSArray *accounts = msg0((id)objc_getClass("PTHTweetbotAccount"), "accounts");
            if (accounts.count) ((void(*)(id, SEL, id))objc_msgSend)(self, sel_registerName("newMainWindow:"), sender);
            wc = frontMainWindowController(self);
            if (!wc) return;
        }
        id win = msg0(wc, "window");
        if (((BOOL(*)(id, SEL))objc_msgSend)(win, sel_registerName("isMiniaturized")))
            ((void(*)(id, SEL, id))objc_msgSend)(win, sel_registerName("deminiaturize:"), nil);
        ((void(*)(id, SEL, id))objc_msgSend)(win, sel_registerName("makeKeyAndOrderFront:"), nil);
        // Call the main view controller directly (not a nil-targeted resend): the window
        // may not be key yet (deminiaturize animates), which would route back here.
        id vc = msg0(win, "contentViewController");
        if ([vc respondsToSelector:@selector(changeTab:)])
            ((void(*)(id, SEL, id))objc_msgSend)(vc, @selector(changeTab:), sender);
    } @catch (id e) { tblog(@"changeTab fallback failed: %@", e); }
}

static void installTabShortcutFallback(void) {
    Class d = objc_getClass("PTHTweetbotAppDelegate");
    if (!d) { tblog(@"PTHTweetbotAppDelegate not found (no tab-shortcut fallback)"); return; }
    BOOL added = class_addMethod(d, @selector(changeTab:), (IMP)my_delegateChangeTab, "v@:@");
    tblog(@"tab-shortcut fallback on app delegate: %d", added);
}

// ---- DM read state -> Bluesky --------------------------------------------------
// Reading a DM thread ends in -[PTHTweetbotDirectMessageThread setLastReadTID:] (markRead
// passes the newest message). Pass it on so Bluesky's unread state follows. The bridge's
// own Bluesky -> Tweetbot sync writes through the class-level _updateLastReadTID:threadKey:,
// which never calls this setter, so the two can't ping-pong.
static void (*orig_setLastReadTID)(id, SEL, long long);
static void my_setLastReadTID(id self, SEL _cmd, long long tid) {
    orig_setLastReadTID(self, _cmd, tid);
    @try {
        long long other = ((long long (*)(id, SEL))objc_msgSend)(self, sel_registerName("otherUserTID"));
        bridge_dm_mark_read(other, tid);
    } @catch (id e) { tblog(@"dm read hook failed: %@", e); }
}

static void installDMReadHook(void) {
    Class t = objc_getClass("PTHTweetbotDirectMessageThread");
    Method m = t ? class_getInstanceMethod(t, sel_registerName("setLastReadTID:")) : NULL;
    if (!m) { tblog(@"PTHTweetbotDirectMessageThread setLastReadTID: not found (no DM read sync)"); return; }
    orig_setLastReadTID = (void (*)(id, SEL, long long))method_setImplementation(m, (IMP)my_setLastReadTID);
    tblog(@"dm read hook installed");
}

// ---- A home for the account databases --------------------------------------------
// Tweetbot keeps each account's databases in <App Group container>/Library/Application
// Support/<account id>.accountd (+[PTHTweetbotAccount containerURL]). The App Group is
// Tapbots' (~/Library/Group Containers/9JTH7AWHE6.com.tapbots.Tweetbot3Mac) and we strip
// that entitlement to launch, so the sandbox can't write there. Two stores get the same
// layout inside our own sandbox container, only while their init runs:
//  * messages.sql (-[PTHTweetbotAccountMessages initWithAccount:]): without it the store
//    never finishes loading (_hasLoaded), every refresh queues behind it, and the Messages
//    tab spins forever.
//  * data.sql (-[PTHTweetbotAccountData initWithAccount:]): the `interactions` table behind
//    the Notifications tab and "Liked by" (notifications.m), plus the follower / friend /
//    block / mute id lists its loaders keep. Interaction rows name post ids from earlier
//    launches; the bridge re-serves its window on the first request of a launch so they
//    resolve again (bridge.m interactionsResp).
// Everything else kept there (drafts, filters, the account list, archived cursors) still
// can't persist: widening this would restore cached posts across launches, and the
// bridge's id registries are in-memory, so those posts would stop resolving.
static __thread BOOL tInStoreInit = NO;
static id (*orig_accountDirectory)(id, SEL);
static id my_accountDirectory(id self, SEL _cmd) {
    id dir = orig_accountDirectory(self, _cmd);
    if (!tInStoreInit) return dir;
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([dir isKindOfClass:NSString.class] && [fm isWritableFileAtPath:dir]) return dir;
    id tid = msg0(self, "tidValue");
    if (![tid respondsToSelector:@selector(stringValue)]) return dir;
    NSString *path = [[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"]
                      stringByAppendingPathComponent:[[tid stringValue] stringByAppendingPathExtension:@"accountd"]];
    [fm createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:NULL];
    return path;
}
static id (*orig_messagesInit)(id, SEL, id);
static id my_messagesInit(id self, SEL _cmd, id account) {
    tInStoreInit = YES;
    tblog(@"messages store at %@", msg0(account, "accountDirectory"));
    id r = orig_messagesInit(self, _cmd, account);
    tInStoreInit = NO;
    return r;
}
static id (*orig_accountDataInit)(id, SEL, id);
static id my_accountDataInit(id self, SEL _cmd, id account) {
    tInStoreInit = YES;
    tblog(@"account data store at %@", msg0(account, "accountDirectory"));
    id r = orig_accountDataInit(self, _cmd, account);
    tInStoreInit = NO;
    return r;
}

static void installMessagesStoreFallback(void) {
    Class acct = objc_getClass("PTHTweetbotAccount"), msgs = objc_getClass("PTHTweetbotAccountMessages");
    Class data = objc_getClass("PTHTweetbotAccountData");
    Method dir = acct ? class_getInstanceMethod(acct, sel_registerName("accountDirectory")) : NULL;
    Method init = msgs ? class_getInstanceMethod(msgs, sel_registerName("initWithAccount:")) : NULL;
    Method dataInit = data ? class_getInstanceMethod(data, sel_registerName("initWithAccount:")) : NULL;
    if (!dir || !init) { tblog(@"account store fallback: methods not found"); return; }
    orig_accountDirectory = (id (*)(id, SEL))method_setImplementation(dir, (IMP)my_accountDirectory);
    orig_messagesInit = (id (*)(id, SEL, id))method_setImplementation(init, (IMP)my_messagesInit);
    if (dataInit) orig_accountDataInit = (id (*)(id, SEL, id))method_setImplementation(dataInit, (IMP)my_accountDataInit);
    else tblog(@"account store fallback: PTHTweetbotAccountData initWithAccount: not found");
    tblog(@"account store fallback installed");
}

__attribute__((constructor))
static void tweetbot_atproto_init(void) {
    @autoreleasepool {
        // Start the in-process bridge (no external Node server) and point the
        // redirector at its loopback port. An explicit TWEETBOT_BRIDGE_PORT overrides
        // this (used in dev when running the Node bridge/ prototype standalone).
        const char *p = getenv("TWEETBOT_BRIDGE_PORT");
        if (p) {
            kBridgePort = atoi(p);
            tblog(@"using external bridge port %d (TWEETBOT_BRIDGE_PORT)", kBridgePort);
        } else {
            int port = bridge_start();
            if (port > 0) kBridgePort = port;
            else tblog(@"in-process bridge failed to start; falling back to port %d", kBridgePort);
        }

        // NSURLSession is a class cluster: instances are a private subclass that
        // may carry its own IMPs. Hook both the public class and the concrete class
        // of a real session so we can't be bypassed.
        Class pub = objc_getClass("NSURLSession");
        Class concrete = object_getClass([NSURLSession sharedSession]);
        tblog(@"concrete session class = %@", NSStringFromClass(concrete));

        NSMutableSet *seen = [NSMutableSet set];
        for (Class s in @[pub, concrete]) {
            NSString *cn = NSStringFromClass(s);
            if ([seen containsObject:cn]) continue;
            [seen addObject:cn];
            IMP o1 = NULL, o2 = NULL, o3 = NULL, o4 = NULL;
            hookInstance(s, @selector(dataTaskWithRequest:), (IMP)my_dataTaskReq, &o1);
            hookInstance(s, @selector(dataTaskWithRequest:completionHandler:), (IMP)my_dataTaskReqCH, &o2);
            hookInstance(s, @selector(uploadTaskWithRequest:fromData:), (IMP)my_uploadReqData, &o3);
            hookInstance(s, @selector(uploadTaskWithRequest:fromData:completionHandler:), (IMP)my_uploadReqDataCH, &o4);
            if (o1) orig_dataTaskReq = o1;
            if (o2) orig_dataTaskReqCH = o2;
            if (o3) orig_uploadReqData = o3;
            if (o4) orig_uploadReqDataCH = o4;
        }

        // hook NSWorkspace openURL: so the browser authorize step hits the bridge
        Class ws = objc_getClass("NSWorkspace");
        hookInstance(ws, @selector(openURL:), (IMP)my_openURL, &orig_openURL);

        installOAuthProbe();
        installSilentReauth();
        neutralizeCloudKit();
        installWebURLHooks();
        installLinkCardHooks();
        installReplyPrefixHooks();
        installLabelBadgeHooks();
        installAuthorStatsHooks();
        installTabShortcutFallback();
        installDMReadHook();
        installMessagesStoreFallback();

        tblog(@"redirector installed (NSURLSession + openURL hooks), bridge port %d", kBridgePort);
    }
}
