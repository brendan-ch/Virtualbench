#include <ApplicationServices/ApplicationServices.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define VMCPAX_VERSION_STRING "VMCPAX 1"
#define DUMP_MAX_DEPTH 6
#define DUMP_MAX_COUNT 500

static void cfstr(CFTypeRef ref, char *buf, size_t n) {
    buf[0] = 0;
    if (!ref || CFGetTypeID(ref) != CFStringGetTypeID()) return;
    CFStringGetCString((CFStringRef)ref, buf, (CFIndex)n, kCFStringEncodingUTF8);
}

typedef struct {
    char *data;
    size_t len;
    size_t cap;
} Buf;

static void bufReserve(Buf *b, size_t extra) {
    if (b->len + extra + 1 <= b->cap) return;
    size_t cap = b->cap ? b->cap : 1024;
    while (b->len + extra + 1 > cap) cap *= 2;
    b->data = realloc(b->data, cap);
    b->cap = cap;
}

static void bufAppendN(Buf *b, const char *s, size_t n) {
    bufReserve(b, n);
    memcpy(b->data + b->len, s, n);
    b->len += n;
    b->data[b->len] = 0;
}

static void bufAppend(Buf *b, const char *s) {
    bufAppendN(b, s, strlen(s));
}

static void bufPrintf(Buf *b, const char *fmt, ...) {
    char stack[256];
    va_list args;
    va_start(args, fmt);
    int n = vsnprintf(stack, sizeof stack, fmt, args);
    va_end(args);
    if (n < 0) return;
    if ((size_t)n < sizeof stack) {
        bufAppendN(b, stack, (size_t)n);
        return;
    }
    char *heap = malloc((size_t)n + 1);
    va_start(args, fmt);
    vsnprintf(heap, (size_t)n + 1, fmt, args);
    va_end(args);
    bufAppendN(b, heap, (size_t)n);
    free(heap);
}

static void bufAppendJSONString(Buf *b, CFTypeRef ref) {
    char raw[512];
    cfstr(ref, raw, sizeof raw);
    bufAppend(b, "\"");
    for (const unsigned char *p = (const unsigned char *)raw; *p; p++) {
        unsigned char ch = *p;
        switch (ch) {
            case '"': bufAppend(b, "\\\""); break;
            case '\\': bufAppend(b, "\\\\"); break;
            case '\n': bufAppend(b, "\\n"); break;
            case '\r': bufAppend(b, "\\r"); break;
            case '\t': bufAppend(b, "\\t"); break;
            default:
                if (ch < 0x20) {
                    bufPrintf(b, "\\u%04x", ch);
                } else {
                    char one[2] = { (char)ch, 0 };
                    bufAppend(b, one);
                }
        }
    }
    bufAppend(b, "\"");
}

static void bufAppendJSONValue(Buf *b, CFTypeRef value) {
    if (!value) {
        bufAppend(b, "null");
        return;
    }
    if (CFGetTypeID(value) == CFStringGetTypeID()) {
        bufAppendJSONString(b, value);
        return;
    }
    if (CFGetTypeID(value) == CFNumberGetTypeID()) {
        double d = 0;
        CFNumberGetValue((CFNumberRef)value, kCFNumberDoubleType, &d);
        if (d == (double)(long long)d) {
            bufPrintf(b, "%lld", (long long)d);
        } else {
            bufPrintf(b, "%.6g", d);
        }
        return;
    }
    if (CFGetTypeID(value) == CFBooleanGetTypeID()) {
        bufAppend(b, CFBooleanGetValue((CFBooleanRef)value) ? "true" : "false");
        return;
    }
    bufAppend(b, "null");
}

typedef struct {
    AXUIElementRef el;
    int depth;
} Node;

static void emitElement(Buf *out, AXUIElementRef el) {
    CFTypeRef role = NULL, subrole = NULL, title = NULL, value = NULL;
    CFTypeRef description = NULL, pos = NULL, size = NULL;
    CFArrayRef actions = NULL;
    AXUIElementCopyAttributeValue(el, kAXRoleAttribute, &role);
    AXUIElementCopyAttributeValue(el, kAXSubroleAttribute, &subrole);
    AXUIElementCopyAttributeValue(el, kAXTitleAttribute, &title);
    AXUIElementCopyAttributeValue(el, kAXValueAttribute, &value);
    AXUIElementCopyAttributeValue(el, kAXDescriptionAttribute, &description);
    AXUIElementCopyAttributeValue(el, kAXPositionAttribute, &pos);
    AXUIElementCopyAttributeValue(el, kAXSizeAttribute, &size);
    AXUIElementCopyAttributeNames(el, &actions);

    CGPoint p = {0, 0};
    CGSize s = {0, 0};
    if (pos && CFGetTypeID(pos) == AXValueGetTypeID())
        AXValueGetValue((AXValueRef)pos, kAXValueCGPointType, &p);
    if (size && CFGetTypeID(size) == AXValueGetTypeID())
        AXValueGetValue((AXValueRef)size, kAXValueCGSizeType, &s);

    bufAppend(out, "{\"role\":");
    bufAppendJSONString(out, role);
    if (subrole && CFGetTypeID(subrole) == CFStringGetTypeID()) {
        bufAppend(out, ",\"subrole\":");
        bufAppendJSONString(out, subrole);
    }
    bufAppend(out, ",\"title\":");
    bufAppendJSONString(out, title);
    bufAppend(out, ",\"value\":");
    bufAppendJSONValue(out, value);
    if (description && CFGetTypeID(description) == CFStringGetTypeID()) {
        bufAppend(out, ",\"description\":");
        bufAppendJSONString(out, description);
    }
    bufPrintf(out, ",\"pos\":[%.1f,%.1f],\"size\":[%.1f,%.1f],\"actions\":[", p.x, p.y, s.width, s.height);
    if (actions && CFGetTypeID(actions) == CFArrayGetTypeID()) {
        for (CFIndex i = 0; i < CFArrayGetCount(actions); i++) {
            if (i > 0) bufAppend(out, ",");
            bufAppendJSONString(out, CFArrayGetValueAtIndex(actions, i));
        }
    }
    bufAppend(out, "]}");

    if (role) CFRelease(role);
    if (subrole) CFRelease(subrole);
    if (title) CFRelease(title);
    if (value) CFRelease(value);
    if (description) CFRelease(description);
    if (pos) CFRelease(pos);
    if (size) CFRelease(size);
    if (actions) CFRelease(actions);
}

typedef void (^ElementVisitor)(AXUIElementRef el, int depth);

static void forEachElement(pid_t pid, ElementVisitor visit) {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    CFTypeRef windows = NULL;
    AXError e = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, &windows);
    if (e != kAXErrorSuccess || !windows) {
        fprintf(stderr, "AXWindows error %d\n", e);
        CFRelease(app);
        return;
    }

    size_t cap = 64, head = 0, tail = 0;
    Node *queue = malloc(sizeof(Node) * cap);
    for (CFIndex i = 0; i < CFArrayGetCount(windows); i++) {
        AXUIElementRef window = (AXUIElementRef)CFRetain(CFArrayGetValueAtIndex(windows, i));
        if (tail == cap) {
            cap *= 2;
            queue = realloc(queue, sizeof(Node) * cap);
        }
        queue[tail++] = (Node){ window, 0 };
    }
    CFRelease(windows);

    while (head < tail) {
        Node n = queue[head++];
        AXUIElementRef el = n.el;
        visit(el, n.depth);
        if (n.depth < DUMP_MAX_DEPTH) {
            CFTypeRef children = NULL;
            AXError ce = AXUIElementCopyAttributeValue(el, kAXChildrenAttribute, &children);
            if (ce == kAXErrorSuccess && children && CFGetTypeID(children) == CFArrayGetTypeID()) {
                CFIndex count = CFArrayGetCount(children);
                while (tail + (size_t)count > cap) {
                    cap *= 2;
                    queue = realloc(queue, sizeof(Node) * cap);
                }
                for (CFIndex i = 0; i < count; i++) {
                    AXUIElementRef child = (AXUIElementRef)CFRetain(CFArrayGetValueAtIndex(children, i));
                    queue[tail++] = (Node){ child, n.depth + 1 };
                }
            }
            if (children) CFRelease(children);
        }
        CFRelease(el);
    }
    free(queue);
    CFRelease(app);
}

static void dump(pid_t pid) {
    __block Buf out = {0};
    bufAppend(&out, "[");
    __block long count = 0;
    forEachElement(pid, ^(AXUIElementRef el, int depth) {
        if (count >= DUMP_MAX_COUNT) return;
        if (count > 0) bufAppend(&out, ",");
        emitElement(&out, el);
        count++;
        (void)depth;
    });
    bufAppend(&out, "]\n");
    fwrite(out.data, 1, out.len, stdout);
    free(out.data);
}

static void clickTo(pid_t pid, double x, double y) {
    CGPoint pt = { x, y };
    CGEventRef m = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, pt, 0);
    CGEventRef d = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDown, pt, 0);
    CGEventRef u = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseUp, pt, 0);
    CGEventPostToPid(pid, m);
    usleep(120000);
    CGEventPostToPid(pid, d);
    usleep(80000);
    CGEventPostToPid(pid, u);
    CFRelease(m);
    CFRelease(d);
    CFRelease(u);
}

static void elementFrame(AXUIElementRef el, CGPoint *p, CGSize *s) {
    CFTypeRef pos = NULL, size = NULL;
    AXUIElementCopyAttributeValue(el, kAXPositionAttribute, &pos);
    AXUIElementCopyAttributeValue(el, kAXSizeAttribute, &size);
    if (pos && CFGetTypeID(pos) == AXValueGetTypeID())
        AXValueGetValue((AXValueRef)pos, kAXValueCGPointType, p);
    if (size && CFGetTypeID(size) == AXValueGetTypeID())
        AXValueGetValue((AXValueRef)size, kAXValueCGSizeType, s);
    if (pos) CFRelease(pos);
    if (size) CFRelease(size);
}

typedef struct {
    const char *role;
    const char *title;
    AXUIElementRef match;
    Buf *listing;
} FindContext;

static int hasPressAction(AXUIElementRef el) {
    CFArrayRef actions = NULL;
    int found = 0;
    if (AXUIElementCopyActionNames(el, &actions) == kAXErrorSuccess && actions &&
        CFGetTypeID(actions) == CFArrayGetTypeID()) {
        for (CFIndex i = 0; i < CFArrayGetCount(actions); i++) {
            CFTypeRef action = CFArrayGetValueAtIndex(actions, i);
            if (action && CFGetTypeID(action) == CFStringGetTypeID() &&
                CFStringCompare((CFStringRef)action, kAXPressAction, 0) == kCFCompareEqualTo) {
                found = 1;
                break;
            }
        }
    }
    if (actions) CFRelease(actions);
    return found;
}

static void findVisit(AXUIElementRef el, int depth, void *rawContext) {
    FindContext *ctx = rawContext;
    CFTypeRef role = NULL, title = NULL, description = NULL;
    char roleBuf[128] = "", titleBuf[256] = "", descBuf[256] = "";
    AXUIElementCopyAttributeValue(el, kAXRoleAttribute, &role);
    AXUIElementCopyAttributeValue(el, kAXTitleAttribute, &title);
    AXUIElementCopyAttributeValue(el, kAXDescriptionAttribute, &description);
    cfstr(role, roleBuf, sizeof roleBuf);
    cfstr(title, titleBuf, sizeof titleBuf);
    cfstr(description, descBuf, sizeof descBuf);
    if (titleBuf[0] || hasPressAction(el)) {
        if (ctx->listing->len > 0) bufAppend(ctx->listing, ", ");
        bufPrintf(ctx->listing, "%s '%s'", roleBuf, titleBuf[0] ? titleBuf : descBuf);
    }
    // macOS 27 Calculator (and other modern apps) label buttons through
    // AXDescription with an empty AXTitle — accept that as the title.
    if (!ctx->match && strcmp(roleBuf, ctx->role) == 0 &&
        (strcmp(titleBuf, ctx->title) == 0 ||
         (titleBuf[0] == 0 && descBuf[0] && strcmp(descBuf, ctx->title) == 0))) {
        ctx->match = (AXUIElementRef)CFRetain(el);
    }
    if (role) CFRelease(role);
    if (title) CFRelease(title);
    if (description) CFRelease(description);
    (void)depth;
}

/// BFS over the AX tree that stops early once the match is found. Returns
/// 0 on success (context->match set), -1 when the tree could not be read
/// at all (Accessibility missing or no windows), 1 when the element is
/// simply absent (context->listing filled with what was there).
static int findElement(pid_t pid, const char *role, const char *title,
                       AXUIElementRef *out, Buf *listing) {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    CFTypeRef windows = NULL;
    AXError e = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, &windows);
    if (e != kAXErrorSuccess || !windows) {
        fprintf(stderr, "AXWindows error %d (element '%s' with role %s)\n", e, title, role);
        CFRelease(app);
        return -1;
    }

    FindContext ctx = { role, title, NULL, listing };
    size_t cap = 64, head = 0, tail = 0;
    Node *queue = malloc(sizeof(Node) * cap);
    for (CFIndex i = 0; i < CFArrayGetCount(windows); i++) {
        AXUIElementRef window = (AXUIElementRef)CFRetain(CFArrayGetValueAtIndex(windows, i));
        if (tail == cap) {
            cap *= 2;
            queue = realloc(queue, sizeof(Node) * cap);
        }
        queue[tail++] = (Node){ window, 0 };
    }
    CFRelease(windows);
    CFRelease(app);

    int result = 1;
    while (head < tail) {
        Node n = queue[head++];
        findVisit(n.el, n.depth, &ctx);
        if (ctx.match) {
            for (size_t i = head; i < tail; i++) CFRelease(queue[i].el);
            tail = head;
            CFRelease(n.el);
            break;
        }
        if (n.depth < DUMP_MAX_DEPTH) {
            CFTypeRef children = NULL;
            AXError ce = AXUIElementCopyAttributeValue(n.el, kAXChildrenAttribute, &children);
            if (ce == kAXErrorSuccess && children && CFGetTypeID(children) == CFArrayGetTypeID()) {
                CFIndex count = CFArrayGetCount(children);
                while (tail + (size_t)count > cap) {
                    cap *= 2;
                    queue = realloc(queue, sizeof(Node) * cap);
                }
                for (CFIndex i = 0; i < count; i++) {
                    AXUIElementRef child = (AXUIElementRef)CFRetain(CFArrayGetValueAtIndex(children, i));
                    queue[tail++] = (Node){ child, n.depth + 1 };
                }
            }
            if (children) CFRelease(children);
        }
        CFRelease(n.el);
    }
    free(queue);

    if (ctx.match) {
        *out = ctx.match;
        result = 0;
    }
    return result;
}

static int doPress(pid_t pid, const char *role, const char *title, int forceClick) {
    Buf listing = {0};
    AXUIElementRef el = NULL;
    int found = findElement(pid, role, title, &el, &listing);
    if (found != 0) {
        fprintf(stderr, "element not found: %s '%s'\navailable: %s\n",
                role, title, listing.len ? listing.data : "(no titled elements)");
        free(listing.data);
        return 4;
    }
    free(listing.data);

    if (!forceClick) {
        AXError e = AXUIElementPerformAction(el, kAXPressAction);
        if (e == kAXErrorSuccess) {
            printf("pressed %s '%s' via AXPress\n", role, title);
            CFRelease(el);
            return 0;
        }
    }
    CGPoint p = {0, 0};
    CGSize s = {0, 0};
    elementFrame(el, &p, &s);
    double cx = p.x + s.width / 2;
    double cy = p.y + s.height / 2;
    clickTo(pid, cx, cy);
    printf("pressed %s '%s' via CGEventPostToPid at %.1f,%.1f\n", role, title, cx, cy);
    CFRelease(el);
    return 0;
}

static int lowerCode(char c) {
    switch (c) {
        case 'a': return 0;  case 'b': return 11; case 'c': return 8;
        case 'd': return 2;  case 'e': return 14; case 'f': return 3;
        case 'g': return 5;  case 'h': return 4;  case 'i': return 34;
        case 'j': return 38; case 'k': return 40; case 'l': return 37;
        case 'm': return 46; case 'n': return 45; case 'o': return 31;
        case 'p': return 35; case 'q': return 12; case 'r': return 15;
        case 's': return 1;  case 't': return 17; case 'u': return 32;
        case 'v': return 9;  case 'w': return 13; case 'x': return 7;
        case 'y': return 16; case 'z': return 6;
    }
    return -1;
}

static int keyCodeFor(unsigned char c, unsigned char *shift) {
    *shift = 0;
    if (c == '\t') return 48;
    if (c == '\r' || c == '\n') return 36;
    if (c >= 'a' && c <= 'z') return lowerCode((char)c);
    if (c >= 'A' && c <= 'Z') {
        *shift = 1;
        return lowerCode((char)(c - 'A' + 'a'));
    }
    if (c >= '1' && c <= '9') {
        static const int digits[9] = { 18, 19, 20, 21, 23, 22, 26, 28, 25 };
        return digits[c - '1'];
    }
    switch (c) {
        case '0': return 29;
        case ' ': return 49;
        case '-': return 27;
        case '=': return 24;
        case '[': return 33;
        case ']': return 30;
        case '\\': return 42;
        case ';': return 41;
        case '\'': return 39;
        case '`': return 50;
        case ',': return 43;
        case '.': return 47;
        case '/': return 44;
        case '!': *shift = 1; return 18;
        case '@': *shift = 1; return 19;
        case '#': *shift = 1; return 20;
        case '$': *shift = 1; return 21;
        case '%': *shift = 1; return 21;
        case '^': *shift = 1; return 22;
        case '&': *shift = 1; return 26;
        case '*': *shift = 1; return 28;
        case '(': *shift = 1; return 25;
        case ')': *shift = 1; return 29;
        case '_': *shift = 1; return 27;
        case '+': *shift = 1; return 24;
        case '{': *shift = 1; return 33;
        case '}': *shift = 1; return 30;
        case '|': *shift = 1; return 42;
        case ':': *shift = 1; return 41;
        case '"': *shift = 1; return 39;
        case '~': *shift = 1; return 50;
        case '<': *shift = 1; return 43;
        case '>': *shift = 1; return 47;
        case '?': *shift = 1; return 44;
    }
    return -1;
}

static int doType(pid_t pid, const char *text) {
    int posted = 0, skipped = 0;
    for (const unsigned char *p = (const unsigned char *)text; *p; p++) {
        unsigned char shift = 0;
        int code = keyCodeFor(*p, &shift);
        if (code < 0) {
            skipped++;
            continue;
        }
        CGEventFlags flags = shift ? kCGEventFlagMaskShift : 0;
        CGEventRef down = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)code, true);
        CGEventRef up = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)code, false);
        if (shift) {
            CGEventSetFlags(down, flags);
            CGEventSetFlags(up, flags);
        }
        CGEventPostToPid(pid, down);
        usleep(30000);
        CGEventPostToPid(pid, up);
        usleep(30000);
        CFRelease(down);
        CFRelease(up);
        posted++;
    }
    printf("typed %d characters via CGEventPostToPid (%d skipped)\n", posted, skipped);
    return posted > 0 || skipped == 0 ? 0 : 1;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: %s version | dump PID | press PID ROLE TITLE | "
                        "press-click PID ROLE TITLE | type PID TEXT\n", argv[0]);
        return 2;
    }
    if (strcmp(argv[1], "version") == 0) {
        printf("%s\n", VMCPAX_VERSION_STRING);
        return 0;
    }
    if (strcmp(argv[1], "dump") == 0) {
        if (argc < 3) return 2;
        dump((pid_t)atoi(argv[2]));
        return 0;
    }
    if (strcmp(argv[1], "press") == 0) {
        if (argc < 5) return 2;
        return doPress((pid_t)atoi(argv[2]), argv[3], argv[4], 0);
    }
    if (strcmp(argv[1], "press-click") == 0) {
        if (argc < 5) return 2;
        return doPress((pid_t)atoi(argv[2]), argv[3], argv[4], 1);
    }
    if (strcmp(argv[1], "type") == 0) {
        if (argc < 4) return 2;
        return doType((pid_t)atoi(argv[2]), argv[3]);
    }
    fprintf(stderr, "unknown mode %s\n", argv[1]);
    return 2;
}
