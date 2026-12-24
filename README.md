# NppZenHankaku for Nextpad++ (macOS)

macOS port of the Windows Notepad++ plugin **NppZenHankaku** (MIT,
RivieraSystems 2026). Converts between full-width (zenkaku) and half-width
(hankaku) characters — all / alphanumerics / katakana (incl. dakuten combos and
combining U+3099) / symbols / spaces — on the selection(s) or the whole
document. Multiple and rectangular selections, carets, virtual space and
scroll position are preserved; each conversion is one undo step.

Menu: Plugins ▸ NppZenHankaku (10 commands; English labels on macOS — the
Windows build is Japanese-only UI). Toolbar buttons for Full→Half (All) and
Half→Full (All) with light/dark icons.

## Port notes

- `converter.cpp` is pure Unicode mapping logic and compiles untouched;
  upstream's converter tests run via ctest.
- The Windows `DbcsCodec` (ANSI/CP932) path drops out — buffers are always
  UTF-8 on this host.
- Toolbar icons ship as PNGs; the host probes `han_dark.png`/`zen_dark.png`
  for dark mode itself.
- No 1.1.5-only API — works on host 1.1.3+.

## Build

```sh
cmake -B build -DCMAKE_BUILD_TYPE=Release
make -C build -j8 && ctest --test-dir build
make -C build install   # → ~/Library/Application Support/Nextpad++/plugins/NppZenHankaku/
```
