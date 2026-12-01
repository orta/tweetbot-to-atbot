// notifications.m — the Notifications tab: Tweetbot's own Activity view, revived.
//
// Tweetbot 3.5.8 still ships everything Tapbots unplugged when Twitter cut off activity
// data in 2018; only the glue between the parts is gone:
//  * Model: PTHTweetbotCurrentUserNotificationsCursor (-[PTHTweetbotCurrentUser
//    notificationsCursor]) pages statuses/mentions_timeline like the Mentions cursor, then
//    (processItems:type:block:) reads up to 1024 rows of the account's local `interactions`
//    table for the loaded mentions' date window, drops mentions / replies (the timeline has
//    them), hydrates the rest (users/lookup, statuses/lookup) and collates everything into
//    PTHTweetbotCurrentUserCollatedInteraction items: one per status (-status), or one per
//    run of likes / retweets / follows on the same target (-interactions).
//  * The table lives in data.sql and is filled from push.tapbots.com/tweetbot/3/interactions/
//    <account id>.json (bridge.m interactionsResp, from listNotifications). redirect.m gives
//    data.sql a writable home.
//  * Main binary: PTHTweetbotCollatedActivityCell draws a collated item ("<name> and 61
//    others liked:", the avatar stack, the post) via -initWithColorGroupName:,
//    -setInteraction: and +cellHeightForInteraction:width:. Nothing creates it any more.
// So the Mentions tab is handed the notifications cursor, the list shows a status item as
// its status (normal status cells, actions, detail view), and the rest get the activity cell.
// `defaults write io.orta.atbot atbotMentionsOnly -bool yes` restores the plain Mentions tab.

#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>

void tblog(NSString *fmt, ...);

static Class gCollatedClass;       // PTHTweetbotCurrentUserCollatedInteraction (Model)
static Class gActivityCellClass;   // PTHTweetbotCollatedActivityCell (main binary)

static inline id nmsg0(id o, const char *s) { return ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName(s)); }

static BOOL notificationsEnabled(void) {
    return ![[NSUserDefaults standardUserDefaults] boolForKey:@"atbotMentionsOnly"];
}

// A collated item that groups interactions (likes / retweets / follows), not a status.
static BOOL isActivityItem(id item) {
    return gCollatedClass && gActivityCellClass && [item isKindOfClass:gCollatedClass] && !nmsg0(item, "status");
}

// ---- The Mentions tab gets the notifications cursor ----------------------------------
// -[PTHTweetbotMentionsViewController initWithTweetbotUser:] is
// [super initWithTweetbotCursor:[user mentionsCursor]]. Answer that one call with the
// notifications cursor; every other mentionsCursor caller (unread badges, dock / menu bar
// counts) keeps the real one. -[…NotificationsCursor updateLastReadTID:] forwards to the
// mentions cursor, so read state stays shared.
static __thread BOOL tInMentionsInit;
static id (*orig_mentionsInit)(id, SEL, id);
static id my_mentionsInit(id self, SEL _cmd, id user) {
    tInMentionsInit = YES;
    id r = orig_mentionsInit(self, _cmd, user);
    tInMentionsInit = NO;
    return r;
}
static id (*orig_mentionsCursor)(id, SEL);
static id my_mentionsCursor(id self, SEL _cmd) {
    if (tInMentionsInit && notificationsEnabled()) {
        id c = nmsg0(self, "notificationsCursor");
        if (c) { tblog(@"notifications: Mentions tab uses %@", NSStringFromClass([c class])); return c; }
    }
    return orig_mentionsCursor(self, _cmd);
}

// ---- Items: statuses stay statuses ---------------------------------------------------
// -[PTHTweetbotCursorController createItemsFromCursor] copies the cursor's items (plus a
// "loading older" row). Status controllers expect PTHTweetbotStatus items everywhere
// (cells, keyboard actions, the detail view, read markers), so a collated item that wraps
// a status is listed as the status itself (same tid). Interaction groups stay as they are.
static id (*orig_createItems)(id, SEL);
static id my_createItems(id self, SEL _cmd) {
    id items = orig_createItems(self, _cmd);
    if (!gCollatedClass || ![items isKindOfClass:NSArray.class]) return items;
    NSMutableArray *out = nil;
    NSArray *list = items;
    for (NSUInteger i = 0; i < list.count; i++) {
        id it = list[i];
        if (![it isKindOfClass:gCollatedClass]) continue;
        id status = nmsg0(it, "status");
        if (!status) continue;
        if (!out) out = [list mutableCopy];
        out[i] = status;
    }
    return out ?: items;
}

// ---- Rows: interaction groups get the activity cell ------------------------------------
static id itemAtRow(id ctrl, NSInteger row) {
    NSArray *items = nmsg0(ctrl, "items");
    return ([items isKindOfClass:NSArray.class] && row >= 0 && (NSUInteger)row < items.count) ? items[row] : nil;
}

static CGFloat (*orig_heightOfRow)(id, SEL, NSTableView *, NSInteger);
static CGFloat my_heightOfRow(id self, SEL _cmd, NSTableView *tv, NSInteger row) {
    id item = itemAtRow(self, row);
    if (!isActivityItem(item)) return orig_heightOfRow(self, _cmd, tv, row);
    return ((CGFloat (*)(id, SEL, id, CGFloat))objc_msgSend)(gActivityCellClass, sel_registerName("cellHeightForInteraction:width:"), item, NSWidth(tv.bounds));
}

// PTHColorGroupTableViewCell -colorNamed: looks up "<group>_cell.<name>" in Colors.plist, so
// group "standard_cell.notification" reads the theme's standard_cell.notification_cell.* keys
// (action_text, detail_text, time, the action images). The activity cell's action text is
// coloured with its textLabel's colour: a group without a text colour makes -setInteraction:
// throw (nil attribute value; "standard_cell" does that). Take the first group that has one.
static NSString *gActivityColorGroup;
static NSView *newActivityCell(void) {
    NSArray *groups = gActivityColorGroup ? @[gActivityColorGroup] : @[@"standard_cell.notification", @"standard"];
    for (NSString *group in groups) {
        NSView *cell = ((id (*)(id, SEL, id))objc_msgSend)([gActivityCellClass alloc], sel_registerName("initWithColorGroupName:"), group);
        NSTextField *label = [cell respondsToSelector:sel_registerName("textLabel")] ? nmsg0(cell, "textLabel") : nil;
        if (!label.textColor) continue;
        if (!gActivityColorGroup) { gActivityColorGroup = group; tblog(@"notifications: activity cell colour group %@", group); }
        return cell;
    }
    tblog(@"notifications: no colour group gives the activity cell a text colour");
    return nil;
}

static NSString *const kActivityCellId = @"AtbotCollatedActivityCell";
static id (*orig_viewForRow)(id, SEL, NSTableView *, NSTableColumn *, NSInteger);
static id my_viewForRow(id self, SEL _cmd, NSTableView *tv, NSTableColumn *col, NSInteger row) {
    id item = itemAtRow(self, row);
    if (!isActivityItem(item)) return orig_viewForRow(self, _cmd, tv, col, row);
    NSView *cell = [tv makeViewWithIdentifier:kActivityCellId owner:self];
    if (!cell) {
        cell = newActivityCell();
        if (!cell) return [NSTableCellView new];
        cell.identifier = kActivityCellId;
    }
    // The avatar stack's click pushes the user's profile through -viewController.
    if ([cell respondsToSelector:sel_registerName("setViewController:")])
        ((void (*)(id, SEL, id))objc_msgSend)(cell, sel_registerName("setViewController:"), self);
    if ([cell respondsToSelector:sel_registerName("setSelected:")])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(cell, sel_registerName("setSelected:"), tv.selectedRow == row);
    // This runs inside AppKit's layout pass, where an uncaught exception kills the app.
    @try {
        ((void (*)(id, SEL, id))objc_msgSend)(cell, sel_registerName("setInteraction:"), item);
    } @catch (NSException *e) {
        tblog(@"notifications: setInteraction: threw %@ for %@", e, item);
        return [NSTableCellView new];
    }
    return cell;
}

// ---- Opening an activity row ------------------------------------------------------------
// -[PTHTweetbotCursorController viewStatusDetails:] (Return, the context menu) only knows
// status and user cells, and the activity cell's own -mouseDown: only handles its avatars
// (each pushes that user's profile). Opening a row shows what it's about: the post for a
// like / retweet / quote, the newest follower's profile for a follow.
static BOOL openActivity(id ctrl, id item) {
    id last = [nmsg0(item, "interactions") lastObject]; // sorted oldest -> newest
    id status = [last respondsToSelector:sel_registerName("targetStatus")] ? nmsg0(last, "targetStatus") : nil;
    if (status && [ctrl respondsToSelector:sel_registerName("pushStatusDetail:completion:")]) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(ctrl, sel_registerName("pushStatusDetail:completion:"), status, nil);
        return YES;
    }
    id user = [last respondsToSelector:sel_registerName("sourceUser")] ? nmsg0(last, "sourceUser") : nil;
    if (user && [ctrl respondsToSelector:sel_registerName("pushUserProfile:completion:")]) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(ctrl, sel_registerName("pushUserProfile:completion:"), user, nil);
        return YES;
    }
    return NO;
}

static id selectedItem(id ctrl) {
    NSTableView *tv = nmsg0(ctrl, "tableView");
    return [tv isKindOfClass:NSTableView.class] ? itemAtRow(ctrl, tv.selectedRow) : nil;
}

static void (*orig_viewStatusDetails)(id, SEL, id);
static void my_viewStatusDetails(id self, SEL _cmd, id sender) {
    id item = selectedItem(self);
    if (isActivityItem(item) && openActivity(self, item)) return;
    orig_viewStatusDetails(self, _cmd, sender);
}

// Tweet → View Details is validated against the selected status cell; allow it for an
// activity row too (the other status actions stay off).
static BOOL (*orig_validateMenuItem)(id, SEL, NSMenuItem *);
static BOOL my_validateMenuItem(id self, SEL _cmd, NSMenuItem *mi) {
    if (mi.action == sel_registerName("viewStatusDetails:") && isActivityItem(selectedItem(self))) return YES;
    return orig_validateMenuItem(self, _cmd, mi);
}

static void (*orig_activityMouseDown)(id, SEL, NSEvent *);
static void my_activityMouseDown(NSView *self, SEL _cmd, NSEvent *event) {
    BOOL onAvatar = NO;
    NSStackView *avatars = [self respondsToSelector:sel_registerName("avatarStackView")] ? nmsg0(self, "avatarStackView") : nil;
    if ([avatars isKindOfClass:NSStackView.class]) {
        NSPoint p = [avatars convertPoint:event.locationInWindow fromView:nil];
        for (NSView *v in avatars.arrangedSubviews) if (NSPointInRect(p, v.frame)) onAvatar = YES;
    }
    BOOL contextClick = (event.modifierFlags & NSEventModifierFlagControl) != 0;
    orig_activityMouseDown(self, _cmd, event); // selects the row (tracks until mouse up) or opens an avatar
    if (onAvatar || contextClick || event.clickCount != 1) return;
    id ctrl = [self respondsToSelector:sel_registerName("viewController")] ? nmsg0(self, "viewController") : nil;
    id item = [self respondsToSelector:sel_registerName("interaction")] ? nmsg0(self, "interaction") : nil;
    if (ctrl && isActivityItem(item)) openActivity(ctrl, item);
}

// ---- Keeping the tab fresh --------------------------------------------------------------
// Nothing refreshed the notifications cursor after its first load: the controller loads a
// cursor once, when it is set (-setTweetbotCursor: -> -loadNewerIfNeeded), and the Mentions
// tab used to stay fresh only because -[PTHTweetbotAccountsController _refreshIfNeeded]
// polls every account's home and *mentions* cursors (about once a minute). The unread dot
// still counts that polled mentions cursor, so a new mention lit the dot while the tab
// couldn't show it, and the read marker (forwarded to the mentions cursor) never got past
// it. So:
//  * when the mentions cursor holds a newer post than the tab, the notifications cursor
//    loads newer too, once per new post. A quote reaches the tab through the interactions
//    table, which Tweetbot refreshes at most every 150 s, so a quote can lag behind;
//  * showing the tab loads newer, unless it loaded in the last 20 s (the controller's own
//    floor: under it -loadNewer only flashes the spinner).
static Class gNotificationsCursorClass, gMentionsCursorClass;

static long long tidOf(id obj) {
    SEL s = sel_registerName("tid");
    return [obj respondsToSelector:s] ? ((long long (*)(id, SEL))objc_msgSend)(obj, s) : 0;
}

static BOOL cursorFlag(id cursor, const char *name) {
    SEL s = sel_registerName(name);
    return [cursor respondsToSelector:s] && ((BOOL (*)(id, SEL))objc_msgSend)(cursor, s);
}

// The newest post a cursor holds. Interaction groups don't count: their tid is the time of
// their newest like / follow, not a post.
static long long newestStatusTID(id cursor) {
    NSArray *items = nmsg0(cursor, "items");
    if (![items isKindOfClass:NSArray.class]) return 0;
    long long best = 0;
    for (id it in items) {
        id status = it;
        if (gCollatedClass && [it isKindOfClass:gCollatedClass] && !(status = nmsg0(it, "status"))) continue;
        best = MAX(best, tidOf(status));
    }
    return best;
}

static const void *kRequestedTIDKey = &kRequestedTIDKey;
static void mentionsCursorDidUpdate(id mentions) {
    id account = nmsg0(mentions, "account");
    id user = account ? nmsg0(account, "currentUser") : nil;
    // The ivar, not -notificationsCursor, which would create one for an account without the tab.
    Ivar iv = user ? class_getInstanceVariable(object_getClass(user), "_notificationsCursor") : NULL;
    id notes = iv ? object_getIvar(user, iv) : nil;
    if (![notes isKindOfClass:gNotificationsCursorClass] || !cursorFlag(notes, "hasRefreshed")) return;
    if (cursorFlag(notes, "isLoadingNewer")) return; // that load may predate the post: try on the next update
    long long want = newestStatusTID(mentions);
    if (want <= newestStatusTID(notes)) return;
    if ([objc_getAssociatedObject(notes, kRequestedTIDKey) longLongValue] >= want) return; // already asked for it
    objc_setAssociatedObject(notes, kRequestedTIDKey, @(want), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    tblog(@"notifications: Mentions has %lld and the tab doesn't, loading newer", want);
    ((void (*)(id, SEL, id))objc_msgSend)(notes, sel_registerName("loadNewer:"), nil); // a nil block is fine
}

static void (*orig_cursorViewDidAppear)(id, SEL);
static void my_cursorViewDidAppear(id self, SEL _cmd) {
    orig_cursorViewDidAppear(self, _cmd);
    id cursor = nmsg0(self, "tweetbotCursor");
    if (![cursor isKindOfClass:gNotificationsCursorClass] || !cursorFlag(cursor, "hasRefreshed") || cursorFlag(cursor, "isLoadingNewer")) return;
    double since = ((double (*)(id, SEL))objc_msgSend)(cursor, sel_registerName("lastLoadNewerInterval"));
    if (since <= 20) return;
    tblog(@"notifications: tab shown %.0f s after its last load, loading newer", since);
    ((void (*)(id, SEL))objc_msgSend)(self, sel_registerName("loadNewer"));
}

// The header says what the tab now is.
static id my_mentionsInitTitled(id self, SEL _cmd, id user) {
    id r = my_mentionsInit(self, _cmd, user);
    if (r && notificationsEnabled() && [r respondsToSelector:sel_registerName("navItem")]) {
        id nav = nmsg0(r, "navItem");
        if ([nav respondsToSelector:@selector(setTitle:)]) ((void (*)(id, SEL, id))objc_msgSend)(nav, @selector(setTitle:), @"Notifications");
    }
    return r;
}

// All or nothing: the Mentions tab must not get collated items without the code that
// lists and draws them.
typedef struct { const char *cls, *sel; IMP repl; IMP *orig; Method m; } Hook;

__attribute__((constructor))
static void atbot_notifications_init(void) {
    @autoreleasepool {
        gCollatedClass = objc_getClass("PTHTweetbotCurrentUserCollatedInteraction");
        gActivityCellClass = objc_getClass("PTHTweetbotCollatedActivityCell");
        gNotificationsCursorClass = objc_getClass("PTHTweetbotCurrentUserNotificationsCursor");
        gMentionsCursorClass = objc_getClass("PTHTweetbotCurrentUserMentionsCursor");
        BOOL ready = gCollatedClass && gActivityCellClass && gNotificationsCursorClass && gMentionsCursorClass
            && class_getClassMethod(gActivityCellClass, sel_registerName("cellHeightForInteraction:width:"))
            && class_getInstanceMethod(gActivityCellClass, sel_registerName("setInteraction:"))
            && class_getInstanceMethod(gActivityCellClass, sel_registerName("initWithColorGroupName:"));
        Hook hooks[] = {
            { "PTHTweetbotMentionsViewController", "initWithTweetbotUser:", (IMP)my_mentionsInitTitled, (IMP *)&orig_mentionsInit },
            { "PTHTweetbotCurrentUser", "mentionsCursor", (IMP)my_mentionsCursor, (IMP *)&orig_mentionsCursor },
            { "PTHTweetbotCursorController", "createItemsFromCursor", (IMP)my_createItems, (IMP *)&orig_createItems },
            { "PTHTweetbotCursorController", "tableView:heightOfRow:", (IMP)my_heightOfRow, (IMP *)&orig_heightOfRow },
            { "PTHTweetbotCursorController", "tableView:viewForTableColumn:row:", (IMP)my_viewForRow, (IMP *)&orig_viewForRow },
            { "PTHTweetbotCursorController", "viewStatusDetails:", (IMP)my_viewStatusDetails, (IMP *)&orig_viewStatusDetails },
            { "PTHTweetbotStatusCursorController", "validateMenuItem:", (IMP)my_validateMenuItem, (IMP *)&orig_validateMenuItem },
            { "PTHTweetbotCollatedActivityCell", "mouseDown:", (IMP)my_activityMouseDown, (IMP *)&orig_activityMouseDown },
            { "PTHTweetbotCursorController", "viewDidAppear", (IMP)my_cursorViewDidAppear, (IMP *)&orig_cursorViewDidAppear },
        };
        const size_t n = sizeof hooks / sizeof hooks[0];
        for (size_t i = 0; i < n; i++) {
            Class c = objc_getClass(hooks[i].cls);
            hooks[i].m = c ? class_getInstanceMethod(c, sel_registerName(hooks[i].sel)) : NULL;
            if (!hooks[i].m) { tblog(@"notifications: -[%s %s] not found", hooks[i].cls, hooks[i].sel); ready = NO; }
        }
        if (!ready) { tblog(@"notifications: Tweetbot's activity pieces are missing; Mentions stays as is"); return; }
        for (size_t i = 0; i < n; i++) *hooks[i].orig = method_setImplementation(hooks[i].m, hooks[i].repl);
        NSString *__unsafe_unretained const *didUpdate = (NSString *__unsafe_unretained const *)dlsym(RTLD_DEFAULT, "PTHTweetbotCursorDidUpdateNotification");
        [NSNotificationCenter.defaultCenter addObserverForName:(didUpdate && *didUpdate) ? *didUpdate : @"PTHTweetbotCursorDidUpdateNotification"
                                                        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            if ([note.object isKindOfClass:gMentionsCursorClass] && notificationsEnabled()) mentionsCursorDidUpdate(note.object);
        }];
        tblog(@"notifications hooks installed");
    }
}
