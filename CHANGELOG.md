# Changelog

## 1.1.0 — 2026-12-09

Performance and packaging release.

- **Native host.** Added `scripts/desktop.cs`, a single-file C# implementation of the whole
  protocol, compiled locally by `scripts/build.ps1` with the `csc.exe` that ships in
  .NET Framework. Cold start drops from 2.5 s to 68 ms and resident memory from 88 MB to 16 MB.
  The PowerShell helper remains as a transparent fallback when the build cannot run.
- **Faster screenshots.** The encoder now chooses JPEG quality 88 for images of 0.3 MP and
  larger, and PNG below that. Full-screen capture at 1600 px: 427 ms → ~100 ms, 1.5 MB → ~260 KB.
- **Cheaper downscaling.** Bilinear instead of high-quality bicubic, which is indistinguishable
  at display scale and saves another ~30 ms per capture.
- **Cheaper probe.** `screen_info` no longer resolves a process name for every visible window.
- Packaging: MIT license, English and Chinese READMEs, keywords, build script, changelog.

## 1.0.0 — 2026-11-21

First working release.

- 12 tools: capture, layout probe, mouse move/click/drag/scroll, Unicode typing, key chords,
  window list/activate, clipboard read/write.
- Long-lived helper process with a one-shot fallback; base64 JSON lines over stdio.
- Screenshot scaling with an explicit image→screen coordinate mapping, and an optional
  labelled coordinate grid.
