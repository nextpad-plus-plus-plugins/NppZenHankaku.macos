// NppZenHankaku — macOS port of the Windows Notepad++ plugin (MIT,
// RivieraSystems 2026). Converts between full-width (zenkaku) and half-width
// (hankaku) characters — all / alphanumerics / katakana (incl. dakuten combos
// and combining U+3099) / symbols / spaces — on the selection(s) or the whole
// document, preserving multiple + rectangular selections, carets and scroll.
//
// Port notes vs. the Windows source (src/PluginDefinition.cpp):
//  * converter.cpp is pure Unicode mapping logic and compiles untouched.
//  * DbcsCodec (the ANSI/CP932 byte-level path) drops out entirely — buffers
//    are always UTF-8 on this host, so codec == utf8Codec() unconditionally.
//  * Menu labels and alerts are English here (the Windows build is
//    Japanese-only UI).
//  * Toolbar icons: the Windows .ico resources are shipped as PNGs; the host
//    takes a filename hint in NPPM_ADDTOOLBARICON_FORDARKMODE's lParam and
//    probes <hint>_dark.png for dark mode itself.
//  * The selection/caret/rectangle restore logic is plain Scintilla and ports
//    verbatim (back-to-front single-undo batch, caret tracking through the
//    converter's position mapping, virtual-space re-application).
// All messages used are old-stock — no 1.1.5-only API; works on 1.1.3+.
#import <Cocoa/Cocoa.h>
#include "Scintilla.h"
#include "NppPluginInterfaceMac.h"
#include "converter.h"
#include <algorithm>
#include <cstring>
#include <exception>
#include <string>
#include <vector>

namespace {

constexpr Sci_Position kMaxConvertBytes = 64 * 1024 * 1024;   // 64MB guard
// Merge window for edits (0 = never widen a replacement over unchanged bytes,
// so markers/indicators between conversions are never swallowed).
constexpr size_t kEditMergeGap = 0;
constexpr size_t kMaxEditCount = 4096;

constexpr int kFuncCount = 11;
NppData nppData;
FuncItem funcItem[kFuncCount];

intptr_t npp(uint32_t msg, uintptr_t w, intptr_t l) {
    return nppData._sendMessage(nppData._nppHandle, msg, w, l);
}
NppHandle getCurrentScintilla() {
    int which = -1;
    npp(NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    if (which == -1) return 0;
    return which == 0 ? nppData._scintillaMainHandle : nppData._scintillaSecondHandle;
}
intptr_t sciMsg(NppHandle h, uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(h, msg, w, l);
}
Sci_Position sciGet(NppHandle h, uint32_t msg, Sci_Position w = 0) {
    return (Sci_Position)sciMsg(h, msg, (uintptr_t)w);
}

void alert(NSString *text, NSAlertStyle style) {
    NSAlert *a = [[NSAlert alloc] init];
    a.alertStyle = style;
    a.messageText = @"NppZenHankaku";
    a.informativeText = text;
    [a runModal];
}

// Reads document bytes [begin, end) (stringresult: buffer needs the NUL slot).
bool readRange(NppHandle h, Sci_Position begin, Sci_Position end, std::string &out) {
    const Sci_Position length = end - begin;
    if (length <= 0) return false;
    out.assign((size_t)length + 1, '\0');
    sciMsg(h, SCI_SETTARGETRANGE, (uintptr_t)begin, end);
    sciMsg(h, SCI_GETTARGETTEXT, 0, (intptr_t)out.data());
    out.resize((size_t)length);
    return true;
}

struct SelectionState {
    Sci_Position start = 0, end = 0, anchor = 0, caret = 0;
    Sci_Position anchorSpace = 0, caretSpace = 0;
};
struct RectangleState {
    bool active = false;
    Sci_Position anchor = 0, caret = 0, anchorSpace = 0, caretSpace = 0;
};

// Edits arrive in ascending document order; applying back-to-front keeps the
// byte positions of unprocessed edits valid. One undo action for the batch.
void applyEdits(NppHandle h, const std::vector<ConvertEdit> &edits) {
    sciMsg(h, SCI_BEGINUNDOACTION);
    for (auto it = edits.rbegin(); it != edits.rend(); ++it) {
        sciMsg(h, SCI_SETTARGETRANGE, (uintptr_t)it->begin, (intptr_t)it->end);
        sciMsg(h, SCI_REPLACETARGET, it->text.size(), (intptr_t)it->text.c_str());
    }
    sciMsg(h, SCI_ENDUNDOACTION);
}

void applyConversion(ConvertMode mode, ConvertCategory category) {
    NppHandle h = getCurrentScintilla();
    if (!h) return;

    if (sciMsg(h, SCI_GETREADONLY)) {
        alert(@"Read-only documents cannot be converted.", NSAlertStyleInformational);
        return;
    }

    RectangleState rect;
    rect.active = sciMsg(h, SCI_SELECTIONISRECTANGLE) != 0;
    if (rect.active) {
        rect.anchor = sciGet(h, SCI_GETRECTANGULARSELECTIONANCHOR);
        rect.caret = sciGet(h, SCI_GETRECTANGULARSELECTIONCARET);
        rect.anchorSpace = sciGet(h, SCI_GETRECTANGULARSELECTIONANCHORVIRTUALSPACE);
        rect.caretSpace = sciGet(h, SCI_GETRECTANGULARSELECTIONCARETVIRTUALSPACE);
    }

    const size_t selectionCount = (size_t)sciMsg(h, SCI_GETSELECTIONS);
    if (selectionCount == 0) return;
    const Sci_Position mainSelection = sciGet(h, SCI_GETMAINSELECTION);

    std::vector<SelectionState> selections(selectionCount);
    for (size_t i = 0; i < selectionCount; ++i) {
        const Sci_Position n = (Sci_Position)i;
        SelectionState &s = selections[i];
        s.start = sciGet(h, SCI_GETSELECTIONNSTART, n);
        s.end = sciGet(h, SCI_GETSELECTIONNEND, n);
        s.anchor = sciGet(h, SCI_GETSELECTIONNANCHOR, n);
        s.caret = sciGet(h, SCI_GETSELECTIONNCARET, n);
        s.anchorSpace = sciGet(h, SCI_GETSELECTIONNANCHORVIRTUALSPACE, n);
        s.caretSpace = sciGet(h, SCI_GETSELECTIONNCARETVIRTUALSPACE, n);
    }

    // One empty selection → whole document. Multiple empty carets never fall
    // back to whole-document (that would be an accident), nor does a width-0
    // rectangle (which looks like one empty selection).
    std::vector<ConvertRange> ranges;
    if (!rect.active && selectionCount == 1 && selections[0].start == selections[0].end) {
        const Sci_Position length = sciGet(h, SCI_GETLENGTH);
        if (length > kMaxConvertBytes) {
            alert(@"The text to convert is too large (limit: 64 MB).", NSAlertStyleWarning);
            return;
        }
        ConvertRange range;
        range.begin = 0;
        if (!readRange(h, 0, length, range.bytes)) return;
        ranges.push_back(std::move(range));
    } else {
        std::vector<SelectionState> ordered;
        for (const SelectionState &s : selections)
            if (s.start != s.end) ordered.push_back(s);
        if (ordered.empty()) return;

        std::sort(ordered.begin(), ordered.end(),
                  [](const SelectionState &a, const SelectionState &b) { return a.start < b.start; });

        Sci_Position total = 0;
        for (size_t i = 0; i < ordered.size(); ++i) {
            if (i > 0 && ordered[i].start < ordered[i - 1].end) {
                alert(@"Selections overlap.\nRemove the overlap and try again.",
                      NSAlertStyleInformational);
                return;
            }
            total += ordered[i].end - ordered[i].start;
        }
        if (total > kMaxConvertBytes) {
            alert(@"The text to convert is too large (limit: 64 MB).", NSAlertStyleWarning);
            return;
        }
        for (const SelectionState &s : ordered) {
            ConvertRange range;
            range.begin = (size_t)s.start;
            if (!readRange(h, s.start, s.end, range.bytes)) continue;
            ranges.push_back(std::move(range));
        }
    }
    if (ranges.empty()) return;

    // Buffers are always UTF-8 on this host — the Windows DbcsCodec path
    // (ANSI/CP932 documents) does not exist here.
    const TextCodec *codec = &utf8Codec();

    // Remember the first visible DOCUMENT line (wrap-safe) and x offset.
    const intptr_t firstVisibleLine = sciMsg(h, SCI_GETFIRSTVISIBLELINE);
    const intptr_t firstVisibleDocLine = sciMsg(h, SCI_DOCLINEFROMVISIBLE, (uintptr_t)firstVisibleLine);
    const intptr_t xOffset = sciMsg(h, SCI_GETXOFFSET);

    // Track every anchor/caret through the conversion. For rectangles only
    // the two defining points are tracked — Scintilla rederives the rows.
    std::vector<size_t> positions;
    if (rect.active) {
        positions.push_back((size_t)rect.anchor);
        positions.push_back((size_t)rect.caret);
    } else {
        positions.reserve(selectionCount * 2);
        for (const SelectionState &s : selections) {
            positions.push_back((size_t)s.anchor);
            positions.push_back((size_t)s.caret);
        }
    }

    const std::vector<ConvertEdit> edits = convertZenHankakuRanges(
        ranges, mode, category, *codec, kEditMergeGap, kMaxEditCount, &positions);
    if (edits.empty()) return;

    applyEdits(h, edits);

    if (rect.active) {
        sciMsg(h, SCI_SETRECTANGULARSELECTIONANCHOR, (uintptr_t)positions[0]);
        sciMsg(h, SCI_SETRECTANGULARSELECTIONANCHORVIRTUALSPACE, (uintptr_t)rect.anchorSpace);
        sciMsg(h, SCI_SETRECTANGULARSELECTIONCARET, (uintptr_t)positions[1]);
        sciMsg(h, SCI_SETRECTANGULARSELECTIONCARETVIRTUALSPACE, (uintptr_t)rect.caretSpace);
    } else {
        // Restore selections in their original order (keeps the main index).
        for (size_t i = 0; i < selectionCount; ++i) {
            const Sci_Position newAnchor = (Sci_Position)positions[i * 2];
            const Sci_Position newCaret = (Sci_Position)positions[i * 2 + 1];
            sciMsg(h, i == 0 ? SCI_SETSELECTION : SCI_ADDSELECTION,
                   (uintptr_t)newCaret, newAnchor);
        }
        // Scintilla may fold overlapping restored selections; only touch what
        // actually exists.
        const size_t restoredCount = (size_t)sciMsg(h, SCI_GETSELECTIONS);
        for (size_t i = 0; i < restoredCount && i < selectionCount; ++i) {
            if (selections[i].anchorSpace == 0 && selections[i].caretSpace == 0) continue;
            sciMsg(h, SCI_SETSELECTIONNANCHORVIRTUALSPACE, (uintptr_t)i, selections[i].anchorSpace);
            sciMsg(h, SCI_SETSELECTIONNCARETVIRTUALSPACE, (uintptr_t)i, selections[i].caretSpace);
        }
        if (mainSelection < (Sci_Position)restoredCount)
            sciMsg(h, SCI_SETMAINSELECTION, (uintptr_t)mainSelection);
    }

    const intptr_t restoredLine = sciMsg(h, SCI_VISIBLEFROMDOCLINE, (uintptr_t)firstVisibleDocLine);
    sciMsg(h, SCI_SETFIRSTVISIBLELINE, (uintptr_t)restoredLine);
    sciMsg(h, SCI_SETXOFFSET, (uintptr_t)xOffset);
}

void runConversion(ConvertMode mode, ConvertCategory category) {
    try {
        applyConversion(mode, category);
    } catch (const std::exception &ex) {
        alert([NSString stringWithUTF8String:ex.what()] ?: @"Conversion failed.", NSAlertStyleCritical);
    } catch (...) {
        alert(@"An unknown error occurred during conversion.", NSAlertStyleCritical);
    }
}

void convertToHankakuAll() { runConversion(ConvertMode::ToHankaku, ConvertCategory::All); }
void convertToHankakuAlphaNum() { runConversion(ConvertMode::ToHankaku, ConvertCategory::AlphaNum); }
void convertToHankakuKatakana() { runConversion(ConvertMode::ToHankaku, ConvertCategory::Katakana); }
void convertToHankakuSymbol() { runConversion(ConvertMode::ToHankaku, ConvertCategory::Symbol); }
void convertToHankakuSpace() { runConversion(ConvertMode::ToHankaku, ConvertCategory::Space); }
void convertToZenkakuAll() { runConversion(ConvertMode::ToZenkaku, ConvertCategory::All); }
void convertToZenkakuAlphaNum() { runConversion(ConvertMode::ToZenkaku, ConvertCategory::AlphaNum); }
void convertToZenkakuKatakana() { runConversion(ConvertMode::ToZenkaku, ConvertCategory::Katakana); }
void convertToZenkakuSymbol() { runConversion(ConvertMode::ToZenkaku, ConvertCategory::Symbol); }
void convertToZenkakuSpace() { runConversion(ConvertMode::ToZenkaku, ConvertCategory::Space); }

void setCommand(size_t index, const char *name, PFUNCPLUGINCMD pFunc) {
    strncpy(funcItem[index]._itemName, name, sizeof(funcItem[index]._itemName) - 1);
    funcItem[index]._pFunc = pFunc;
    funcItem[index]._init2Check = false;
    funcItem[index]._pShKey = nullptr;
}

} // namespace

NPP_EXPORT void setInfo(struct NppData data) {
    nppData = data;
    // Windows buttons sit on commands 0 and 6; same layout here.
    setCommand(0, "Fullwidth → Halfwidth (All)", convertToHankakuAll);
    setCommand(1, "Fullwidth → Halfwidth (Alphanumerics)", convertToHankakuAlphaNum);
    setCommand(2, "Fullwidth → Halfwidth (Katakana)", convertToHankakuKatakana);
    setCommand(3, "Fullwidth → Halfwidth (Symbols)", convertToHankakuSymbol);
    setCommand(4, "Fullwidth → Halfwidth (Spaces)", convertToHankakuSpace);
    setCommand(5, "---", nullptr);   // separator
    setCommand(6, "Halfwidth → Fullwidth (All)", convertToZenkakuAll);
    setCommand(7, "Halfwidth → Fullwidth (Alphanumerics)", convertToZenkakuAlphaNum);
    setCommand(8, "Halfwidth → Fullwidth (Katakana)", convertToZenkakuKatakana);
    setCommand(9, "Halfwidth → Fullwidth (Symbols)", convertToZenkakuSymbol);
    setCommand(10, "Halfwidth → Fullwidth (Spaces)", convertToZenkakuSpace);
}
NPP_EXPORT const char *getName(void) { return "NppZenHankaku"; }
NPP_EXPORT struct FuncItem *getFuncsArray(int *count) {
    *count = kFuncCount;
    return funcItem;
}
NPP_EXPORT void beNotified(SCNotification *n) {
    if (!n) return;
    if (n->nmhdr.code == NPPN_TBMODIFICATION) {
        // PNG hints; the host probes han_dark.png / zen_dark.png for dark mode
        // and reloads on theme change by itself.
        npp(NPPM_ADDTOOLBARICON_FORDARKMODE, (uintptr_t)funcItem[0]._cmdID, (intptr_t)"han.png");
        npp(NPPM_ADDTOOLBARICON_FORDARKMODE, (uintptr_t)funcItem[6]._cmdID, (intptr_t)"zen.png");
    }
}
NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) { return 1; }
