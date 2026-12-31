// Switchboard's Chrome engine: CEF (Chromium Embedded Framework) behind a plain C API.
//
// libsbcef.dylib sits in Contents/Frameworks. SessionsCEF.swift opens it with dlopen at the first
// Chrome tab, so the app links nothing of CEF and costs nothing until a Chrome tab opens. This file
// loads "Chromium Embedded Framework.framework" itself (cef_load_library).
//
// Event loop: CEF's UI thread is the main thread (no multi_threaded_message_loop on macOS), with
// external_message_pump: CEF says when it wants work (OnScheduleMessagePumpWork) and we call
// CefDoMessageLoopWork from a run loop block in the common modes (not the main queue: a nested
// loop inside a main-queue block holds the main queue), plus a 30 Hz timer. NSApplication gets the
// CefAppProtocol methods at run time, on the NSApplication class, so Ghostty's app class and its
// KVO observers stay as they are.
//
// Context menus are our own NSMenu, shown from a run loop block after CEF's callback returned, so
// CEF keeps working while the menu is open (Chromium's own menu runs inside CefDoMessageLoopWork,
// which cannot run again until the menu closes).

#import <Cocoa/Cocoa.h>
#include <crt_externs.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <map>
#include <string>
#include <vector>

#include "include/cef_app.h"
#include "include/cef_application_mac.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_keyboard_handler.h"
#include "include/cef_parser.h"
#include "include/wrapper/cef_library_loader.h"

extern "C" {
/// Events to Swift (see SessionsCEF.Ev).
typedef void (*sbcef_event_fn)(void* ctx, int event, const char* text, int a, int b);
/// A decision Swift makes now: 1 = cancel (Swift handled it).
typedef int (*sbcef_decide_fn)(void* ctx, int kind, const char* url, int a, int b);
/// A string Swift answers now (malloc'd, freed here), or NULL.
typedef char* (*sbcef_ask_fn)(void* ctx, int kind, const char* text, int a);
/// A popup (target=_blank, window.open): the host view of a new tab, or NULL to cancel.
typedef void* (*sbcef_popup_fn)(void* ctx, const char* url, int disposition, int user_gesture);
typedef void (*sbcef_result_fn)(void* ctx, int ok, const char* json);
typedef struct {
  sbcef_event_fn event;
  sbcef_decide_fn decide;
  sbcef_ask_fn ask;
  sbcef_popup_fn popup;
} sbcef_callbacks;
}

enum {
  EV_ADDRESS = 1, EV_TITLE = 2, EV_LOADING = 3, EV_ERROR = 4, EV_CRASH = 5, EV_CREATED = 6, EV_CLOSED = 7,
  EV_PROGRESS = 8, EV_LOADEND = 9, EV_FAVICON = 10, EV_FIND = 11, EV_BINDING = 12, EV_MENU = 13,
  EV_JSDIALOG = 14, EV_FILEDIALOG = 15, EV_BEFOREUNLOAD = 16, EV_DOWNLOAD = 17, EV_MENU_OPEN = 18,
};
enum { DECIDE_BROWSE = 1, DECIDE_OPEN_URL = 2 };
enum { ASK_DOWNLOAD_PATH = 1 };
enum { MENU_NEW_TAB = 1, MENU_SYSTEM = 2, MENU_COPY_LINK = 3, MENU_INSPECT = 4 };

// MARK: - NSApplication: CefAppProtocol at run time

static BOOL gHandlingSendEvent = NO;
static IMP gOrigSendEvent = nullptr;

static BOOL sb_isHandlingSendEvent(id, SEL) { return gHandlingSendEvent; }
static void sb_setHandlingSendEvent(id, SEL, BOOL v) { gHandlingSendEvent = v; }
static void sb_sendEvent(id self, SEL cmd, NSEvent* e) {
  BOOL was = gHandlingSendEvent;
  gHandlingSendEvent = YES;
  ((void (*)(id, SEL, NSEvent*))gOrigSendEvent)(self, cmd, e);
  gHandlingSendEvent = was;
}

static void adoptCefAppProtocol() {
  Class c = [NSApplication class];
  class_addMethod(c, @selector(isHandlingSendEvent), (IMP)sb_isHandlingSendEvent, "c@:");
  class_addMethod(c, @selector(setHandlingSendEvent:), (IMP)sb_setHandlingSendEvent, "v@:c");
  Method m = class_getInstanceMethod(c, @selector(sendEvent:));
  gOrigSendEvent = method_setImplementation(m, (IMP)sb_sendEvent);
  class_addProtocol(c, @protocol(CrAppProtocol));
  class_addProtocol(c, @protocol(CrAppControlProtocol));
  class_addProtocol(c, @protocol(CefAppProtocol));
}

// MARK: - Message pump

static bool gStarted = false;
static bool gInWork = false;
static bool gShuttingDown = false;
static NSTimer* gTimer = nil;
static sbcef_callbacks gCB = {};
/// A key the page did not take (its NSEvent): Swift says 1 when it was Switchboard's (⌃G, ⌘J…).
typedef int (*sbcef_key_fn)(void* nsevent);
static sbcef_key_fn gKeyFn = nullptr;

static void doWork() {
  if (!gStarted || gShuttingDown || gInWork) return;
  gInWork = true;
  @autoreleasepool { CefDoMessageLoopWork(); }
  gInWork = false;
}

/// Runs a block on the main run loop, in the common modes, outside whatever runs now.
static void later(void (^b)(void)) {
  CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, b);
  CFRunLoopWakeUp(CFRunLoopGetMain());
}

class SBApp : public CefApp, public CefBrowserProcessHandler {
 public:
  std::vector<std::pair<std::string, std::string>> switches;
  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }
  void OnBeforeCommandLineProcessing(const CefString& type, CefRefPtr<CefCommandLine> cl) override {
    if (!type.empty()) return;
    for (auto& s : switches) {
      if (s.second.empty()) cl->AppendSwitch(s.first);
      else cl->AppendSwitchWithValue(s.first, s.second);
    }
  }
  void OnScheduleMessagePumpWork(int64_t delay_ms) override {
    int64_t d = delay_ms < 0 ? 0 : (delay_ms > 1000 / 30 ? 1000 / 30 : delay_ms);
    later(^{
      if (d == 0) { doWork(); return; }
      NSTimer* t = [NSTimer timerWithTimeInterval:d / 1000.0 repeats:NO block:^(NSTimer*) { doWork(); }];
      [[NSRunLoop mainRunLoop] addTimer:t forMode:NSRunLoopCommonModes];
    });
  }
  IMPLEMENT_REFCOUNTING(SBApp);
};
static CefRefPtr<SBApp> gApp;

/// Edit commands, in the frame that has the keyboard (sbcef_view_cmd 10…16 and the Edit keys).
enum { EDIT_UNDO = 10, EDIT_REDO, EDIT_COPY, EDIT_CUT, EDIT_PASTE, EDIT_SELECT_ALL, EDIT_PASTE_PLAIN };
static bool editFrame(CefRefPtr<CefBrowser> b, int edit) {
  CefRefPtr<CefFrame> f = b->GetFocusedFrame();
  if (!f) f = b->GetMainFrame();
  if (!f) return false;
  switch (edit) {
    case EDIT_UNDO: f->Undo(); return true;
    case EDIT_REDO: f->Redo(); return true;
    case EDIT_COPY: f->Copy(); return true;
    case EDIT_CUT: f->Cut(); return true;
    case EDIT_PASTE: f->Paste(); return true;
    case EDIT_SELECT_ALL: f->SelectAll(); return true;
    case EDIT_PASTE_PLAIN: f->PasteAndMatchStyle(); return true;
  }
  return false;
}

// MARK: - One browser

@class SBCefHostView;
static std::vector<CefRefPtr<CefBrowser>> gBrowsers;
static int gDoCloseCalls = 0;

/// Menu items: a tag, and what it does.
@interface SBMenuTarget : NSObject
@property(nonatomic) NSInteger chosen;
- (void)pick:(NSMenuItem*)item;
@end
@implementation SBMenuTarget
- (void)pick:(NSMenuItem*)item { self.chosen = item.tag; }
@end

class SBClient : public CefClient, public CefLifeSpanHandler, public CefDisplayHandler, public CefLoadHandler,
                 public CefRequestHandler, public CefDevToolsMessageObserver, public CefContextMenuHandler,
                 public CefFindHandler, public CefJSDialogHandler, public CefDialogHandler, public CefDownloadHandler,
                 public CefFocusHandler, public CefKeyboardHandler {
 public:
  __weak SBCefHostView* host = nil;
  void* ctx = nullptr;
  CefRefPtr<CefBrowser> browser;
  CefRefPtr<CefRegistration> devtoolsReg;
  struct Pending { int id; sbcef_result_fn cb; void* ctx; };
  std::vector<Pending> pending;
  int nextId = 1000;
  std::vector<std::string> events;  // DevTools events kept for checks (last 300)
  std::map<int, CefRefPtr<CefJSDialogCallback>> jsDialogs;
  std::map<int, CefRefPtr<CefFileDialogCallback>> fileDialogs;
  int nextDialog = 1;
  bool noMenu = false;  // Phone: an iPhone has no right-click menu (a long press made one)

  void emit(int ev, const std::string& text, int a = 0, int b = 0) {
    if (gCB.event && ctx) gCB.event(ctx, ev, text.c_str(), a, b);
  }

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
  CefRefPtr<CefContextMenuHandler> GetContextMenuHandler() override { return this; }
  CefRefPtr<CefFindHandler> GetFindHandler() override { return this; }
  CefRefPtr<CefJSDialogHandler> GetJSDialogHandler() override { return this; }
  CefRefPtr<CefDialogHandler> GetDialogHandler() override { return this; }
  CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }
  CefRefPtr<CefFocusHandler> GetFocusHandler() override { return this; }
  CefRefPtr<CefKeyboardHandler> GetKeyboardHandler() override { return this; }

  // Keys. The page has each key first. A key the page leaves comes back here (OnKeyEvent), and the
  // Edit keys are done here then: copy, cut, paste, paste as plain text, select all, undo, redo,
  // in the frame that has the keyboard. Chrome does them from its Edit menu; CEF with a parent
  // view sends a key the page leaves nowhere, so ⌘C copied nothing (Calvin, 2026-12-01: "Command
  // C, copy to clipboard, does not work in the built-in browser"). Keys by the character the
  // layout types (Dvorak too), never the key code. Each key down is also kept for checks, with
  // the DevTools events ("pre": before the page, "after": the page left it).
  /// A key down or up from the keyboard. CEF also makes a key down of ⌘, ⇧, ⌥ or ⌃ alone; its
  /// NSEvent is a FlagsChanged one, and asking that for its characters throws, which ended the
  /// app (2026-12-01: ⌘ pressed in a Chrome tab).
  static bool isKeyEvent(NSEvent* ev) {
    return ev && (ev.type == NSEventTypeKeyDown || ev.type == NSEventTypeKeyUp);
  }
  void noteKey(const char* when, const CefKeyEvent& e, NSEvent* ev, const char* did) {
    if (e.type != KEYEVENT_RAWKEYDOWN || !isKeyEvent(ev)) return;
    CefRefPtr<CefDictionaryValue> d = CefDictionaryValue::Create();
    d->SetString("when", when);
    d->SetString("key", ev.charactersIgnoringModifiers.UTF8String ?: "");
    d->SetInt("mods", (int)e.modifiers);
    d->SetBool("editable", e.focus_on_editable_field != 0);
    d->SetString("did", did);
    CefRefPtr<CefValue> v = CefValue::Create();
    v->SetDictionary(d);
    events.push_back("{\"method\":\"sb.key\",\"params\":" + CefWriteJSON(v, JSON_WRITER_DEFAULT).ToString() + "}");
    if (events.size() > 300) events.erase(events.begin());
  }
  bool OnPreKeyEvent(CefRefPtr<CefBrowser>, const CefKeyEvent& e, CefEventHandle os, bool*) override {
    noteKey("pre", e, (__bridge NSEvent*)os, "");
    return false;
  }
  bool OnKeyEvent(CefRefPtr<CefBrowser> b, const CefKeyEvent& e, CefEventHandle os) override {
    NSEvent* ev = (__bridge NSEvent*)os;
    if (e.type != KEYEVENT_RAWKEYDOWN || !isKeyEvent(ev)) return false;
    const char* did = editKey(b, ev);
    // Switchboard's own keys (⌃G search, ⌘J, ⌘S, ⌘1…): the page had them first and left them
    // (Calvin, 2026-12-04: "Control-G inside the browser should work inside the browser, and
    // then if the browser doesn't catch it, then you can handle it from there.").
    if (!*did && gKeyFn && gKeyFn((__bridge void*)ev)) did = "switchboard";
    // Any other ⌘ key the page left goes to the app's menu, as in Chrome (⌘Q, ⌘H, ⌘M, ⌘, …):
    // Chromium's view takes every ⌘ key before the menu sees it. From a run loop block, after
    // CEF's callback returned (a menu item may quit, which waits for CEF).
    if (!*did && (ev.modifierFlags & NSEventModifierFlagCommand)) {
      later(^{ [[NSApp mainMenu] performKeyEquivalent:ev]; });
      did = "menu";
    }
    noteKey("after", e, ev, did);
    return *did != 0;
  }
  /// The Edit key this event is, done in the focused frame: its name, or "" (not an Edit key).
  static const char* editKey(CefRefPtr<CefBrowser> b, NSEvent* ev) {
    NSEventModifierFlags m = ev.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagShift |
                                                 NSEventModifierFlagOption | NSEventModifierFlagControl);
    NSString* k = ev.charactersIgnoringModifiers.lowercaseString;
    const NSEventModifierFlags cmd = NSEventModifierFlagCommand, shift = NSEventModifierFlagShift,
                               opt = NSEventModifierFlagOption;
    struct { NSEventModifierFlags mods; NSString* key; int edit; const char* name; } keys[] = {
        {cmd, @"c", EDIT_COPY, "copy"}, {cmd, @"x", EDIT_CUT, "cut"}, {cmd, @"v", EDIT_PASTE, "paste"},
        {cmd, @"a", EDIT_SELECT_ALL, "selectall"}, {cmd, @"z", EDIT_UNDO, "undo"},
        {cmd | shift, @"z", EDIT_REDO, "redo"}, {cmd | shift | opt, @"v", EDIT_PASTE_PLAIN, "pasteplain"},
    };
    for (auto& e : keys)
      if (m == e.mods && [k isEqualToString:e.key]) return editFrame(b, e.edit) ? e.name : "";
    return "";
  }

  // A page that loads does not take the keyboard (you may be typing in the terminal); a click in
  // it, or Switchboard giving it the keyboard, does.
  bool OnSetFocus(CefRefPtr<CefBrowser>, FocusSource source) override { return source == FOCUS_SOURCE_NAVIGATION; }

  // Life span

  void OnAfterCreated(CefRefPtr<CefBrowser> b) override {
    if (browser) return;
    browser = b;
    gBrowsers.push_back(b);
    devtoolsReg = b->GetHost()->AddDevToolsMessageObserver(this);
    // CEF's view came at the size asked for, which may be old by now: it fills its place.
    id hostObj = host;
    NSView* hv = (NSView*)hostObj;
    for (NSView* v in hv.subviews) {
      v.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
      v.frame = hv.bounds;
    }
    emit(EV_CREATED, "");
  }
  // false here would make CEF send performClose: to the browser's top-level window: closing a tab
  // would close the whole Switchboard window. true, and the browser's view leaves its parent,
  // which ends the browser (OnBeforeClose follows).
  bool DoClose(CefRefPtr<CefBrowser> b) override {
    gDoCloseCalls++;
    NSView* v = (__bridge NSView*)b->GetHost()->GetWindowHandle();
    [v removeFromSuperview];
    return true;
  }
  void OnBeforeClose(CefRefPtr<CefBrowser> b) override {
    for (auto it = gBrowsers.begin(); it != gBrowsers.end(); ++it)
      if ((*it)->IsSame(b)) { gBrowsers.erase(it); break; }
    if (browser && browser->IsSame(b)) {
      devtoolsReg = nullptr;
      browser = nullptr;
      emit(EV_CLOSED, "");
    }
  }
  bool OnBeforePopup(CefRefPtr<CefBrowser> b, CefRefPtr<CefFrame>, int, const CefString& url, const CefString&,
                     WindowOpenDisposition disposition, bool gesture, const CefPopupFeatures&, CefWindowInfo& wi,
                     CefRefPtr<CefClient>& client, CefBrowserSettings&, CefRefPtr<CefDictionaryValue>&, bool*) override;

  // Display

  void OnAddressChange(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> f, const CefString& url) override {
    if (f->IsMain()) emit(EV_ADDRESS, url.ToString());
  }
  void OnTitleChange(CefRefPtr<CefBrowser>, const CefString& title) override { emit(EV_TITLE, title.ToString()); }
  void OnFaviconURLChange(CefRefPtr<CefBrowser>, const std::vector<CefString>& urls) override {
    if (!urls.empty()) emit(EV_FAVICON, urls[0].ToString());
  }
  void OnLoadingProgressChange(CefRefPtr<CefBrowser>, double progress) override {
    emit(EV_PROGRESS, "", (int)(progress * 1000));
  }

  // Load

  void OnLoadingStateChange(CefRefPtr<CefBrowser>, bool loading, bool back, bool fwd) override {
    emit(EV_LOADING, "", (loading ? 1 : 0) | (back ? 2 : 0) | (fwd ? 4 : 0));
  }
  void OnLoadEnd(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> f, int status) override {
    if (f->IsMain()) emit(EV_LOADEND, f->GetURL().ToString(), status);
  }
  void OnLoadError(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> f, ErrorCode code, const CefString& text,
                   const CefString& url) override {
    emit(EV_ERROR, url.ToString() + "\n" + text.ToString(), (int)code, f->IsMain() ? 1 : 0);
  }

  // Requests

  bool OnBeforeBrowse(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> f, CefRefPtr<CefRequest> r, bool gesture,
                      bool redirect) override {
    if (!gCB.decide || !ctx) return false;
    int flags = (gesture ? 1 : 0) | (redirect ? 2 : 0) | (f->IsMain() ? 4 : 0);
    return gCB.decide(ctx, DECIDE_BROWSE, r->GetURL().ToString().c_str(), flags, (int)r->GetTransitionType()) == 1;
  }
  bool OnOpenURLFromTab(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, const CefString& url, WindowOpenDisposition d,
                        bool gesture) override {
    if (!gCB.decide || !ctx) return false;
    return gCB.decide(ctx, DECIDE_OPEN_URL, url.ToString().c_str(), (int)d, gesture ? 1 : 0) == 1;
  }
  void OnRenderProcessTerminated(CefRefPtr<CefBrowser>, TerminationStatus status, int code, const CefString& text) override {
    emit(EV_CRASH, text.ToString(), (int)status, code);
  }

  // DevTools

  void OnDevToolsMethodResult(CefRefPtr<CefBrowser>, int id, bool ok, const void* result, size_t size) override {
    for (auto it = pending.begin(); it != pending.end(); ++it) {
      if (it->id != id) continue;
      std::string s(result ? (const char*)result : "", result ? size : 0);
      auto p = *it;
      pending.erase(it);
      if (p.cb) p.cb(p.ctx, ok ? 1 : 0, s.c_str());
      return;
    }
  }
  void OnDevToolsEvent(CefRefPtr<CefBrowser>, const CefString& method, const void* params, size_t size) override {
    std::string m = method.ToString();
    std::string p(params ? (const char*)params : "", params ? size : 0);
    // A page script's message (Runtime.addBinding): Swift gets it now.
    if (m == "Runtime.bindingCalled") { emit(EV_BINDING, p); return; }
    // The rest is kept for checks, without the console's own lines (Runtime.enable sends each).
    if (m == "Runtime.consoleAPICalled" || m == "Runtime.exceptionThrown" || m.rfind("Page.", 0) == 0) return;
    events.push_back("{\"method\":\"" + m + "\",\"params\":" + (p.empty() || size > 4000 ? "null" : p) + "}");
    if (events.size() > 300) events.erase(events.begin());
  }

  // Context menu: our own NSMenu, after CEF's callback returned.

  bool RunContextMenu(CefRefPtr<CefBrowser> b, CefRefPtr<CefFrame>, CefRefPtr<CefContextMenuParams> params,
                      CefRefPtr<CefMenuModel> model, CefRefPtr<CefRunContextMenuCallback> callback) override;

  // Find

  void OnFindResult(CefRefPtr<CefBrowser>, int, int count, const CefRect&, int ordinal, bool final) override {
    emit(EV_FIND, final ? "final" : "", count, ordinal);
  }

  // JavaScript alert / confirm / prompt and "leave this page?": Switchboard's own sheets.

  bool OnJSDialog(CefRefPtr<CefBrowser>, const CefString& origin, JSDialogType type, const CefString& message,
                  const CefString& prompt, CefRefPtr<CefJSDialogCallback> callback, bool&) override {
    int id = nextDialog++;
    jsDialogs[id] = callback;
    CefRefPtr<CefDictionaryValue> d = CefDictionaryValue::Create();
    d->SetString("origin", origin);
    d->SetString("message", message);
    d->SetString("default", prompt);
    CefRefPtr<CefValue> v = CefValue::Create();
    v->SetDictionary(d);
    emit(EV_JSDIALOG, CefWriteJSON(v, JSON_WRITER_DEFAULT).ToString(), id, (int)type);
    return true;
  }
  bool OnBeforeUnloadDialog(CefRefPtr<CefBrowser>, const CefString& message, bool reload,
                            CefRefPtr<CefJSDialogCallback> callback) override {
    int id = nextDialog++;
    jsDialogs[id] = callback;
    emit(EV_BEFOREUNLOAD, message.ToString(), id, reload ? 1 : 0);
    return true;
  }

  // Choose a file (input type=file): Switchboard's own panel.

  bool OnFileDialog(CefRefPtr<CefBrowser>, FileDialogMode mode, const CefString&, const CefString&,
                    const std::vector<CefString>&, const std::vector<CefString>&, const std::vector<CefString>&,
                    CefRefPtr<CefFileDialogCallback> callback) override {
    int id = nextDialog++;
    fileDialogs[id] = callback;
    emit(EV_FILEDIALOG, "", id, (int)mode);
    return true;
  }

  // Downloads: into the folder Swift says (~/Downloads, a new name when the name is taken).

  bool OnBeforeDownload(CefRefPtr<CefBrowser>, CefRefPtr<CefDownloadItem> item, const CefString& name,
                        CefRefPtr<CefBeforeDownloadCallback> callback) override {
    char* path = gCB.ask && ctx ? gCB.ask(ctx, ASK_DOWNLOAD_PATH, name.ToString().c_str(), 0) : nullptr;
    if (!path) return false;
    callback->Continue(path, false);
    free(path);
    return true;
  }
  void OnDownloadUpdated(CefRefPtr<CefBrowser>, CefRefPtr<CefDownloadItem> item, CefRefPtr<CefDownloadItemCallback>) override {
    if (item->IsComplete()) emit(EV_DOWNLOAD, item->GetFullPath().ToString(), 1);
    else if (item->IsCanceled()) emit(EV_DOWNLOAD, item->GetFullPath().ToString(), 0);
  }

  IMPLEMENT_REFCOUNTING(SBClient);
};

// The view the Swift side places in the layout. The browser's own NSView is its only subview.
@interface SBCefHostView : NSView
@property(nonatomic) CefRefPtr<SBClient> client;
@property(nonatomic, copy) NSString* firstURL;
@property(nonatomic) BOOL created;
@end

@implementation SBCefHostView
- (BOOL)isFlipped { return YES; }
- (void)createBrowserIfNeeded {
  if (self.created || !gStarted) return;
  self.created = YES;
  NSRect b = self.bounds;
  CefWindowInfo info;
  info.SetAsChild((__bridge void*)self, CefRect(0, 0, (int)MAX(1, b.size.width), (int)MAX(1, b.size.height)));
  CefBrowserSettings settings;
  CefBrowserHost::CreateBrowser(info, self.client, self.firstURL.length ? self.firstURL.UTF8String : "about:blank",
                                settings, nullptr, nullptr);
}
// Chromium decides by itself whether the page is shown (document.visibilityState, and whether it
// draws at all). Its WebContentsViewCocoa asks again only when Chromium's occlusion checker posts a
// change of the window's "occluded" mark, or when the view moves or is hidden; the checker looks
// again only when something makes it (key, main, order, move, AppKit's own occlusion notice), and
// reads AppKit's occlusion state at that moment. So both can be out of date: on the QA copy a
// window kept its mark after it was no longer shown, also when the page moved out and back in.
// On Calvin's Mac (2026-12-29) a page stayed "hidden" in the session in front for 10 minutes,
// never drew (no first paint, also for a page loaded then) and showed the browser's empty
// background. So when this view joins a window, and when its window changes occlusion or becomes
// key or main, Chromium looks again: its checker re-reads the window, then the page's view
// re-reads its state (it sends Chromium only a change, so a page that shows is untouched).
static NSString* const kSBResync = @"SBCefResync";

- (void)viewWillMoveToWindow:(NSWindow*)newWindow {
  [super viewWillMoveToWindow:newWindow];
  if (newWindow != self.window) [self sendMouseExit];
  NSNotificationCenter* nc = NSNotificationCenter.defaultCenter;
  NSArray* names = @[ NSWindowDidChangeOcclusionStateNotification, NSWindowDidBecomeKeyNotification,
                      NSWindowDidBecomeMainNotification ];
  if (self.window)
    for (NSString* n in names) [nc removeObserver:self name:n object:self.window];
  if (newWindow)
    for (NSString* n in names) [nc addObserver:self selector:@selector(windowChanged:) name:n object:newWindow];
}
- (void)viewDidMoveToWindow {
  [super viewDidMoveToWindow];
  if (self.window) {
    [self createBrowserIfNeeded];
    [self resyncVisibility];
    [self rehoverSoon];
  }
}
- (void)windowChanged:(NSNotification*)n {
  // Chromium's own occlusion notices (and ours) carry a userInfo: they are answers, not changes.
  if (n.userInfo.count) return;
  [self resyncVisibility];
}
- (void)resyncVisibility {
  NSWindow* w = self.window;
  if (!w) return;
  // The checker takes any occlusion notice without its own mark as a reason to look again (on
  // the next turn of the run loop); its answer goes to the page's view when the mark changes.
  [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidChangeOcclusionStateNotification
                                                    object:w
                                                  userInfo:@{kSBResync : @YES}];
  // After that pass, the page's view reads its state again (also when the mark did not change
  // but the view missed it).
  __weak SBCefHostView* weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
    [weakSelf updateChromiumVisibility];
  });
}
- (void)updateChromiumVisibility {
  if (!self.window) return;
  Class cls = NSClassFromString(@"WebContentsViewCocoa");
  SEL sel = NSSelectorFromString(@"updateWebContentsVisibility");
  NSMutableArray<NSView*>* stack = [NSMutableArray arrayWithArray:self.subviews];
  while (stack.count) {
    NSView* v = stack.lastObject;
    [stack removeLastObject];
    if (cls && [v isKindOfClass:cls]) {
      if ([v respondsToSelector:sel]) ((void (*)(id, SEL))objc_msgSend)(v, sel);
      continue;
    }
    [stack addObjectsFromArray:v.subviews];
  }
}
- (void)dealloc {
  [NSNotificationCenter.defaultCenter removeObserver:self];
}
// CEF's own view (CefBrowserHostView, with Chromium's views in it) always fills this view. It comes
// as a subview a moment after CreateBrowser, at the size this view had when the browser was asked
// for: a tab that loads before it shows (behind others, or brought back at launch) was asked for at
// its first size (400 × 400), and this view had its real size by the time CEF's view came. Nothing
// sized that view again, so the page drew in a 400 × 400 box at the top left and laid itself out at
// that size (Calvin's Mac, 2026-11-30). Each new subview, and each change of size, fits it now.
- (void)fitSubviews {
  for (NSView* v in self.subviews) {
    v.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    if (!NSEqualRects(v.frame, self.bounds)) v.frame = self.bounds;
  }
}
- (void)didAddSubview:(NSView*)v {
  [super didAddSubview:v];
  [self fitSubviews];
  [self rehoverSoon];
}
// Hover. Chromium's page view hears about the mouse from its tracking area, and AppKit sends a
// tracking area an exit only when the pointer leaves it, and an enter only when the pointer comes
// in. Moving the page between places (Bigger and Smaller: the page view leaves the window and
// joins it again in its new place) does neither: the page view gets no exit when it leaves, and
// when it comes back with the pointer already inside or already outside, AppKit takes that as
// the start state and sends nothing. So the page kept the hover of the row it had under the
// pointer before the move, also with the pointer then on another pane, and the row now under the
// pointer showed no hover until the pointer moved (Calvin's screen recording, 2026-12-30, build
// 297: Inbox rows on Capture). Chromium itself sends an exit only when its view is hidden. So
// this view tells the page: an exit when it leaves its window, and an enter and a move where the
// pointer is when it is back in place (Chromium ignores the move in a window that is not in
// front, as it does a real one).
- (NSView*)renderView {
  Class cls = NSClassFromString(@"RenderWidgetHostViewCocoa");
  if (!cls) return nil;
  NSMutableArray<NSView*>* stack = [NSMutableArray arrayWithArray:self.subviews];
  while (stack.count) {
    NSView* v = stack.lastObject;
    [stack removeLastObject];
    if ([v isKindOfClass:cls]) return v;
    [stack addObjectsFromArray:v.subviews];
  }
  return nil;
}
- (NSEvent*)mouseEventOfType:(NSEventType)type inWindow:(NSWindow*)w {
  NSPoint p = w.mouseLocationOutsideOfEventStream;
  NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
  if (type == NSEventTypeMouseMoved)
    return [NSEvent mouseEventWithType:type location:p modifierFlags:NSEvent.modifierFlags timestamp:now
                          windowNumber:w.windowNumber context:nil eventNumber:0 clickCount:0 pressure:0];
  return [NSEvent enterExitEventWithType:type location:p modifierFlags:NSEvent.modifierFlags timestamp:now
                            windowNumber:w.windowNumber context:nil eventNumber:0 trackingNumber:0 userData:nil];
}
- (void)sendMouseExit {
  NSWindow* w = self.window;
  NSView* rv = [self renderView];
  if (!w || !rv || NSEvent.pressedMouseButtons) return;
  [rv mouseExited:[self mouseEventOfType:NSEventTypeMouseExited inWindow:w]];
}
- (void)rehoverSoon {
  // After the layout of the new place, and after the page's view read its visibility again.
  __weak SBCefHostView* weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
    [weakSelf rehover];
  });
}
- (void)rehover {
  NSWindow* w = self.window;
  NSView* rv = [self renderView];
  if (!w || !rv || rv.isHiddenOrHasHiddenAncestor || NSEvent.pressedMouseButtons) return;
  // Only when the pointer is on this window (not on a window in front of it, or another tab's).
  if ([NSWindow windowNumberAtPoint:NSEvent.mouseLocation belowWindowWithWindowNumber:0] != w.windowNumber) return;
  NSPoint p = [rv convertPoint:w.mouseLocationOutsideOfEventStream fromView:nil];
  if (!NSPointInRect(p, rv.visibleRect)) return;
  [rv mouseEntered:[self mouseEventOfType:NSEventTypeMouseEntered inWindow:w]];
  [rv mouseMoved:[self mouseEventOfType:NSEventTypeMouseMoved inWindow:w]];
}
- (void)setFrameSize:(NSSize)size {
  [super setFrameSize:size];
  [self fitSubviews];
}
- (void)layout {
  [super layout];
  [self fitSubviews];
}
- (void)resizeSubviewsWithOldSize:(NSSize)old {
  [self fitSubviews];
}
@end

bool SBClient::OnBeforePopup(CefRefPtr<CefBrowser> b, CefRefPtr<CefFrame>, int, const CefString& url, const CefString&,
                             WindowOpenDisposition disposition, bool gesture, const CefPopupFeatures&, CefWindowInfo& wi,
                             CefRefPtr<CefClient>& client, CefBrowserSettings&, CefRefPtr<CefDictionaryValue>&, bool*) {
  // A new tab next to this one, with the page's opener kept (an OAuth popup talks back to it).
  void* v = gCB.popup && ctx ? gCB.popup(ctx, url.ToString().c_str(), (int)disposition, gesture ? 1 : 0) : nullptr;
  if (!v) return true;  // Swift sent it elsewhere (your own browser) or there is no browser
  SBCefHostView* h = (__bridge SBCefHostView*)v;
  h.created = YES;
  NSRect r = h.bounds;
  wi.SetAsChild(v, CefRect(0, 0, (int)MAX(1, r.size.width), (int)MAX(1, r.size.height)));
  client = h.client;
  return false;
}

bool SBClient::RunContextMenu(CefRefPtr<CefBrowser> b, CefRefPtr<CefFrame>, CefRefPtr<CefContextMenuParams> params,
                              CefRefPtr<CefMenuModel> model, CefRefPtr<CefRunContextMenuCallback> callback) {
  if (noMenu) { callback->Cancel(); return true; }
  NSMenu* menu = [[NSMenu alloc] initWithTitle:@""];
  menu.autoenablesItems = NO;
  SBMenuTarget* target = [SBMenuTarget new];
  target.chosen = 0;
  auto add = [&](NSString* title, NSInteger tag, BOOL enabled) {
    NSMenuItem* it = [[NSMenuItem alloc] initWithTitle:title action:@selector(pick:) keyEquivalent:@""];
    it.target = target;
    it.tag = tag;
    it.enabled = enabled;
    [menu addItem:it];
  };
  std::string link = params->GetLinkUrl().ToString();
  if (!link.empty()) {
    add(@"Open Link in New Tab", -MENU_NEW_TAB, YES);
    add(@"Open Link in Your Browser", -MENU_SYSTEM, YES);
    add(@"Copy Link", -MENU_COPY_LINK, YES);
    [menu addItem:[NSMenuItem separatorItem]];
  }
  BOOL lastSep = YES;
  for (size_t i = 0; i < model->GetCount(); i++) {
    if (model->GetTypeAt(i) == MENUITEMTYPE_SEPARATOR) {
      if (!lastSep) [menu addItem:[NSMenuItem separatorItem]];
      lastSep = YES;
      continue;
    }
    if (model->GetTypeAt(i) == MENUITEMTYPE_SUBMENU || !model->IsVisibleAt(i)) continue;
    NSString* label = [@(model->GetLabelAt(i).ToString().c_str()) stringByReplacingOccurrencesOfString:@"&" withString:@""];
    add(label, model->GetCommandIdAt(i), model->IsEnabledAt(i));
    lastSep = NO;
  }
  if (!lastSep) [menu addItem:[NSMenuItem separatorItem]];
  add(@"Inspect Element", -MENU_INSPECT, YES);
  NSPoint at = NSMakePoint(params->GetXCoord(), params->GetYCoord());
  SBCefHostView* h = host;
  CefRefPtr<SBClient> self_ = this;
  CefRefPtr<CefBrowser> br = b;
  emit(EV_MENU_OPEN, "");
  later(^{
    // Outside CefDoMessageLoopWork: CEF keeps working while the menu tracks.
    if (h.window) [menu popUpMenuPositioningItem:nil atLocation:at inView:h];
    NSInteger tag = target.chosen;
    if (tag > 0) { callback->Continue((int)tag, EVENTFLAG_NONE); return; }
    callback->Cancel();
    if (tag == -MENU_INSPECT) {
      CefWindowInfo wi;
      CefBrowserSettings bs;
      br->GetHost()->ShowDevTools(wi, nullptr, bs, CefPoint((int)at.x, (int)at.y));
    } else if (tag < 0) {
      self_->emit(EV_MENU, link, (int)-tag);
    }
  });
  return true;
}

// MARK: - C API

static std::string dataRoot;

static CefRefPtr<SBClient> clientOf(void* view) { return view ? ((__bridge SBCefHostView*)view).client : nullptr; }

extern "C" {

/// Swift's handler for keys a page did not take (see OnKeyEvent).
__attribute__((visibility("default"))) void sbcef_set_key_fn(sbcef_key_fn fn) { gKeyFn = fn; }

/// Load the framework and start CEF. cache_root: a folder of its own (cookies, cache, logins).
/// switches: "name=value\nname\n…" extra Chromium switches. Returns 1 when CEF runs.
__attribute__((visibility("default"))) int sbcef_start(const char* cache_root, const char* switches, const sbcef_callbacks* cb) {
  if (gStarted) return 1;
  if (cb) gCB = *cb;
  NSString* fw = [[NSBundle mainBundle].privateFrameworksPath stringByAppendingPathComponent:@"Chromium Embedded Framework.framework"];
  NSString* lib = [fw stringByAppendingPathComponent:@"Chromium Embedded Framework"];
  if (!cef_load_library(lib.fileSystemRepresentation)) { NSLog(@"sbcef: could not load %@", lib); return 0; }
  adoptCefAppProtocol();

  gApp = new SBApp();
  std::string sw = switches ? switches : "";
  size_t pos = 0;
  while (pos < sw.size()) {
    size_t nl = sw.find('\n', pos);
    std::string line = sw.substr(pos, nl == std::string::npos ? std::string::npos : nl - pos);
    pos = nl == std::string::npos ? sw.size() : nl + 1;
    if (line.empty()) continue;
    size_t eq = line.find('=');
    if (eq == std::string::npos) gApp->switches.push_back({line, ""});
    else gApp->switches.push_back({line.substr(0, eq), line.substr(eq + 1)});
  }

  dataRoot = cache_root ? cache_root : "";
  CefMainArgs args(*_NSGetArgc(), *_NSGetArgv());
  CefSettings s;
  s.no_sandbox = true;
  s.external_message_pump = true;
  s.multi_threaded_message_loop = false;
  // No browser_subprocess_path: CEF finds "<app> Helper.app" and its (GPU), (Renderer), (Plugin)
  // and (Alerts) twins in Contents/Frameworks by itself. A path given here makes every child
  // process run the plain helper.
  CefString(&s.framework_dir_path) = fw.UTF8String;
  CefString(&s.main_bundle_path) = [NSBundle mainBundle].bundlePath.UTF8String;
  CefString(&s.root_cache_path) = dataRoot;
  CefString(&s.cache_path) = dataRoot + "/Default";
  CefString(&s.locale) = "en-US";
  s.persist_session_cookies = true;
  CefString(&s.log_file) = dataRoot + "/cef.log";
  s.log_severity = LOGSEVERITY_WARNING;
  if (!CefInitialize(args, s, gApp.get(), nullptr)) { NSLog(@"sbcef: CefInitialize failed"); return 0; }
  gStarted = true;
  gTimer = [NSTimer timerWithTimeInterval:1.0 / 30 repeats:YES block:^(NSTimer*) { doWork(); }];
  [[NSRunLoop mainRunLoop] addTimer:gTimer forMode:NSRunLoopCommonModes];
  return 1;
}

/// A browser view (an NSView, retained: the caller releases it). It creates its browser when it
/// first joins a window (a popup's view gets its browser from the page that opened it).
__attribute__((visibility("default"))) void* sbcef_view_new(const char* url, void* ctx) {
  SBCefHostView* v = [[SBCefHostView alloc] initWithFrame:NSMakeRect(0, 0, 400, 400)];
  CefRefPtr<SBClient> c = new SBClient();
  c->host = v;
  c->ctx = ctx;
  v.client = c;
  v.firstURL = url ? @(url) : @"about:blank";
  return (__bridge_retained void*)v;
}

/// Make the view's browser now, also when the view is in no window (a tab behind others loads as
/// WebKit's do).
__attribute__((visibility("default"))) void sbcef_view_create(void* view) {
  if (view) [(__bridge SBCefHostView*)view createBrowserIfNeeded];
}

/// Phone on or off: no context menu while it is on.
__attribute__((visibility("default"))) void sbcef_view_set_phone(void* view, int on) {
  auto c = clientOf(view);
  if (c) c->noMenu = on != 0;
}

/// The view's tab is gone: no more events to it.
__attribute__((visibility("default"))) void sbcef_view_detach(void* view) {
  auto c = clientOf(view);
  if (c) c->ctx = nullptr;
}

__attribute__((visibility("default"))) void sbcef_view_load(void* view, const char* url) {
  auto c = clientOf(view);
  if (!c) return;
  SBCefHostView* v = (__bridge SBCefHostView*)view;
  if (c->browser) c->browser->GetMainFrame()->LoadURL(url);
  else if (!v.created) v.firstURL = @(url);
}

/// 0 back, 1 forward, 2 reload, 3 stop, 4 DevTools window, 5 close DevTools, 6 reload past the cache,
/// 7 close the browser, 8 the page takes the keyboard focus, 9 it lets it go; in the frame that has
/// the keyboard: 10 undo, 11 redo, 12 copy, 13 cut, 14 paste, 15 select all, 16 paste as plain text.
__attribute__((visibility("default"))) void sbcef_view_cmd(void* view, int cmd) {
  auto c = clientOf(view);
  if (!c || !c->browser) return;
  auto b = c->browser;
  switch (cmd) {
    case 0: b->GoBack(); break;
    case 1: b->GoForward(); break;
    case 2: b->Reload(); break;
    case 3: b->StopLoad(); break;
    case 4: {
      CefWindowInfo wi;
      CefBrowserSettings bs;
      b->GetHost()->ShowDevTools(wi, nullptr, bs, CefPoint());
      break;
    }
    case 5: b->GetHost()->CloseDevTools(); break;
    case 6: b->ReloadIgnoreCache(); break;
    case 7: b->GetHost()->CloseBrowser(true); break;
    case 8: b->GetHost()->SetFocus(true); break;
    case 9: b->GetHost()->SetFocus(false); break;
    default: editFrame(b, cmd); break;
  }
}

/// Bits: 1 has a browser, 2 DevTools open, 4 loading, 8 can go back, 16 can go forward.
__attribute__((visibility("default"))) int sbcef_view_state(void* view) {
  auto c = clientOf(view);
  if (!c || !c->browser) return 0;
  auto b = c->browser;
  return 1 | (b->GetHost()->HasDevTools() ? 2 : 0) | (b->IsLoading() ? 4 : 0) | (b->CanGoBack() ? 8 : 0) |
         (b->CanGoForward() ? 16 : 0);
}

/// The page's zoom: CEF's level (0 is 100%, each step is ×1.2).
__attribute__((visibility("default"))) void sbcef_view_zoom(void* view, double level) {
  auto c = clientOf(view);
  if (c && c->browser) c->browser->GetHost()->SetZoomLevel(level);
}

/// Find on the page (results come as EV_FIND); an empty text stops finding.
__attribute__((visibility("default"))) void sbcef_view_find(void* view, const char* text, int forward, int next) {
  auto c = clientOf(view);
  if (!c || !c->browser) return;
  if (!text || !*text) { c->browser->GetHost()->StopFinding(true); return; }
  c->browser->GetHost()->Find(text, forward != 0, false, next != 0);
}

/// The answer to a page's dialog (EV_JSDIALOG, EV_BEFOREUNLOAD, EV_FILEDIALOG): ok, and the text
/// typed (a prompt) or the chosen files, one per line.
__attribute__((visibility("default"))) void sbcef_view_reply(void* view, int id, int ok, const char* text) {
  auto c = clientOf(view);
  if (!c) return;
  auto j = c->jsDialogs.find(id);
  if (j != c->jsDialogs.end()) {
    j->second->Continue(ok != 0, text ? text : "");
    c->jsDialogs.erase(j);
    return;
  }
  auto f = c->fileDialogs.find(id);
  if (f != c->fileDialogs.end()) {
    std::vector<CefString> paths;
    std::string all = text ? text : "";
    size_t pos = 0;
    while (ok && pos < all.size()) {
      size_t nl = all.find('\n', pos);
      std::string p = all.substr(pos, nl == std::string::npos ? std::string::npos : nl - pos);
      if (!p.empty()) paths.push_back(p);
      pos = nl == std::string::npos ? all.size() : nl + 1;
    }
    if (ok) f->second->Continue(paths); else f->second->Cancel();
    c->fileDialogs.erase(f);
  }
}

/// A DevTools protocol method on the page (Emulation.*, Page.captureScreenshot, Runtime.evaluate …).
/// params: a JSON object or NULL. The result JSON comes back on the main thread.
__attribute__((visibility("default"))) int sbcef_view_devtools(void* view, const char* method, const char* params,
                                                               sbcef_result_fn cb, void* ctx) {
  auto c = clientOf(view);
  if (!c || !c->browser) return 0;
  CefRefPtr<CefDictionaryValue> dict;
  if (params && *params) {
    CefRefPtr<CefValue> v = CefParseJSON(CefString(params), JSON_PARSER_RFC);
    if (v && v->GetType() == VTYPE_DICTIONARY) dict = v->GetDictionary();
  }
  int id = c->nextId++;
  c->pending.push_back({id, cb, ctx});
  int got = c->browser->GetHost()->ExecuteDevToolsMethod(id, method, dict);
  if (!got) { c->pending.pop_back(); return 0; }
  return got;
}

/// DevTools events since the last call, one JSON object per line (the caller frees it).
__attribute__((visibility("default"))) char* sbcef_view_events(void* view) {
  auto c = clientOf(view);
  std::string out;
  if (c) { for (auto& e : c->events) { out += e; out += "\n"; } c->events.clear(); }
  return strdup(out.c_str());
}

__attribute__((visibility("default"))) int sbcef_browser_count(void) { return (int)gBrowsers.size(); }

/// For the log: each open browser's page and where its view is (the caller frees it).
__attribute__((visibility("default"))) char* sbcef_open_browsers(void) {
  std::string out;
  for (auto& b : gBrowsers) {
    NSView* v = (__bridge NSView*)b->GetHost()->GetWindowHandle();
    out += b->GetMainFrame()->GetURL().ToString();
    out += v ? (v.window ? " (in a window)" : (v.superview ? " (no window)" : " (no parent)")) : " (no view)";
    out += b->IsLoading() ? " loading; " : "; ";
  }
  return strdup(out.c_str());
}

/// Before the app quits: close every browser (OnBeforeClose follows for each). Returns how many.
__attribute__((visibility("default"))) int sbcef_close_all(void) {
  int n = (int)gBrowsers.size();
  for (auto& b : std::vector<CefRefPtr<CefBrowser>>(gBrowsers)) {
    if (b->GetHost()->HasDevTools()) b->GetHost()->CloseDevTools();
    b->GetHost()->CloseBrowser(true);
  }
  return n;
}

/// The app quits: CEF shuts down (the browsers closed before, see sbcef_close_all).
__attribute__((visibility("default"))) void sbcef_shutdown(void) {
  if (!gStarted) return;
  size_t left = gBrowsers.size();
  NSDate* t0 = [NSDate date];
  gShuttingDown = true;
  [gTimer invalidate];
  gTimer = nil;
  CefShutdown();
  gStarted = false;
  NSString* line = [NSString stringWithFormat:@"%@ shutdown: DoClose calls %d; %zu browsers open at CefShutdown, which took %.0f ms\n",
                    [NSDate date], gDoCloseCalls, left, -[t0 timeIntervalSinceNow] * 1000];
  NSString* path = [NSString stringWithFormat:@"%s/shutdown.log", dataRoot.c_str()];
  NSFileHandle* h = [NSFileHandle fileHandleForWritingAtPath:path];
  if (!h) { [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil]; h = [NSFileHandle fileHandleForWritingAtPath:path]; }
  [h seekToEndOfFile];
  [h writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
  [h closeFile];
}

}  // extern "C"
