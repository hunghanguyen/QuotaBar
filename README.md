# QuotaBar

A lightweight, native macOS menu bar utility that displays rolling **5-hour** and **weekly** usage quotas for **Claude** (Claude Code / `claude.ai` subscription) and **Antigravity** (**Gemini Models**) at a glance.

Built with **Swift 6**, **AppKit**, and **SwiftUI** — zero third-party dependencies, no Dock icon (`LSUIElement`), and ~15–25 MB memory footprint.

---

## Features

- **Menu Bar Progress Rings:** Two Retina-crisp circular rings on the macOS menu bar showing **5-hour `% remaining`** (fuel-gauge style: 100% full → drains to 0%) for **Claude (`C`)** and **Antigravity Gemini (`A`)**, automatically adapting to macOS Light and Dark modes.
- **Minimal by Default, Optional `%`:** Displays clean rings only by default, with a one-click toggle inside the popover to show or hide `%` values next to each ring (persisted via `UserDefaults`).
- **Color-Coded Severity:**
  - Green: `> 30%` remaining
  - Amber / Orange: `11% – 30%` remaining
  - Red: `≤ 10%` remaining (at `0%`, the ring track highlights red so exhaustion is unmistakable)
  - Muted gray with `!`: unavailable / error with no cached value
- **Detailed Click Popover:**
  - **Claude:** Plan badge (e.g., `Team`, `Pro`, `Max`), 5-hour limit & weekly limit progress bars, and local-timezone reset countdowns.
  - **Antigravity (Gemini Models):** 5-hour limit & weekly limit progress bars and local-timezone reset countdowns.
  - Quick toggles for **Show % in menu bar**, **Launch at Login** (`SMAppService`), manual refresh, and **Quit**.
- **Smart Auto-Refresh & Resilience:**
  - Refreshes automatically every **3 minutes**.
  - Refreshes immediately when opening the popover (with a 15-second debounce on healthy Claude fetches to avoid rate limits).
  - Refreshes after macOS wakes from sleep (with a 60-second cooldown).
  - Fetches both providers concurrently and independently — if one fails or hits HTTP `429`, the other still updates normally and cached values remain visible alongside a subtle warning banner.
  - Honors `Retry-After` headers and applies exponential backoff (`5m → 10m → 20m`, capped at `30m`) on Claude HTTP `429` responses.

---

## Preview (Layout)

**Menu Bar (compact default vs `%` remaining enabled):**
```text
(◔ C) (◔ A)          or          (◔ C) 63%  (◔ A) 87%
```

**Click Popover:**
```text
┌──────────────────────────────────────┐
│ QuotaBar                2p trước  [↻]│
├──────────────────────────────────────┤
│ ● Claude  [Team]                     │
│   5h limit              100% còn lại │
│   [██████████████████████████████]   │
│   Chưa bắt đầu phiên                 │
│                                      │
│   Weekly limit           58% còn lại │
│   [█████████████████░░░░░░░░░░░░░]   │
│   Reset sau 18g 02p · T4 10:59       │
├──────────────────────────────────────┤
│ ● Antigravity  [Gemini]              │
│   5h limit               87% còn lại │
│   [██████████████████████████░░░░]   │
│   Reset sau 2g 55p                   │
│                                      │
│   Weekly limit           43% còn lại │
│   [█████████████░░░░░░░░░░░░░░░░░]   │
│   Reset sau 5n 16g · T2 08:44        │
├──────────────────────────────────────┤
│ Hiện % trên menu bar          [○──]  │
│ Mở cùng macOS                 [○──]  │
├──────────────────────────────────────┤
│                              [Thoát] │
└──────────────────────────────────────┘
```

---

## Requirements

- **macOS 14.0+** (Sonoma or newer, Apple Silicon / Intel)
- **Swift 6** (Xcode or Xcode Command Line Tools)
- Active local login for at least one provider:
  - **Claude:** signed in via [Claude Code](https://docs.anthropic.com/en/docs/claude-code) (`claude`)
  - **Antigravity:** signed in via Antigravity CLI (`agy`)

---

## Build & Install

Clone the repository and run the bundle script:

```bash
git clone https://github.com/hunghanguyen/QuotaBar.git
cd QuotaBar

# Build and install to /Applications/QuotaBar.app
./scripts/build-app.sh --install

# Launch the app
open /Applications/QuotaBar.app
```

To build only locally without installing to `/Applications`:

```bash
./scripts/build-app.sh
open build/QuotaBar.app
```

*(Tip: Running from `/Applications/QuotaBar.app` enables the **Launch at Login** toggle via `SMAppService`.)*

---

## Development & Testing

QuotaBar is organized as a zero-dependency Swift Package Manager project:

```text
QuotaBar/
├── Package.swift
├── Sources/
│   ├── QuotaBarCore/
│   │   ├── Models/        # QuotaWindow, ProviderQuota, ProviderState, QuotaSeverity
│   │   ├── Formatting/    # ISO-8601 parsing, Vietnamese reset countdowns, tooltips
│   │   ├── Services/      # ProcessRunner, ClaudeQuotaService, AntigravityQuotaService, LaunchAtLoginService
│   │   ├── Store/         # @MainActor QuotaStore (3m polling, debounce, 429 backoff, wake cooldown)
│   │   └── UI/            # MenuBarRingRenderer, PopoverView, StatusBarController
│   └── QuotaBar/
│       └── main.swift     # NSApplication (.accessory) & AppDelegate entry point
├── Tests/
│   └── QuotaBarTests/     # Unit tests (models, formatters, services, store, Retina renderer)
└── scripts/
    └── build-app.sh       # Release build, .app assembly, Info.plist, ad-hoc codesign, --install
```

Run the full unit test suite:

```bash
swift test
```

---

## How Quota Data Is Fetched & Privacy

- **Zero tokens consumed:** Neither provider runs model inference.
- **Claude:** Reads the existing Claude Code OAuth credential from macOS Keychain (`Claude Code-credentials` via `/usr/bin/security`, with fallback to `~/.claude/.credentials.json`) into memory only, then queries `GET https://api.anthropic.com/api/oauth/usage` using an **ephemeral `URLSession`** (`cachePolicy = .reloadIgnoringLocalCacheData`, `httpShouldHandleCookies = false`). Access tokens are never logged, cached to disk, or persisted in `UserDefaults`, and are sanitized out of error strings.
- **Antigravity:** Discovers the `agy` binary (`~/.local/bin/agy`, `/opt/homebrew/bin/agy`, `/usr/local/bin/agy`, or `PATH`), runs `agy usage --json` asynchronously with a 15-second timeout, and extracts the **Gemini Models** `5h` and `weekly` buckets (`% remaining = remaining_fraction * 100`).
- **Claude conversion:** Anthropic's `/api/oauth/usage` reports `utilization` (`% used`), which QuotaBar converts to `% remaining = 100 - utilization` so both rings use the same intuitive fuel-gauge scale.
- **No telemetry:** QuotaBar communicates only with Anthropic's usage endpoint and your local `agy` CLI.
