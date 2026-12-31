# Architecture

Offline tooling for patching one specific Godot-based mobile fighting game
APK (the target is identified by structural markers, never by network).
Two deliverables come out of it:

- **Mode A — patched APK**: the target APK with the runtime payload wired
  into its boot path, re-signed with the tool key.
- **Mode B — mod zip**: the same payload packaged for the game's own mod
  loader (installed into the game's user mods folder), for cases where
  re-signing the input is not desired.

The in-game payload provides an overlay menu and an adaptive autoplay agent
that reads live match state through the game's documented hook surfaces and
submits actions through the same code path the UI uses.

## Components

### core/ — Rust (cdylib + host CLI)

- `zip.rs` — archive reader/writer. Untouched entries are copied byte-for-byte
  (compressed streams are never re-encoded); replaced/added entries are written
  STORED; local records are located by their own headers (central-directory
  order is not assumed to match physical order); v1 signature files are
  stripped on patch rewrites; deterministic output timestamps.
- `identify.rs` — structural fingerprinting of the input (marker files,
  version/hotfix/roster extraction from script bytes), and selection of the
  wiring strategy.
- `inject.rs` — three wiring strategies, tried in order and fingerprint-gated:
  A: replace a dead autoload stub with the bootstrap; B/C: pattern-inject a
  boot call into one of two early-loading scripts. Idempotent (re-patch
  detects an existing marker). Output is re-opened and verified after writing.
- `movescan`/roster data — the agent discovers moves at runtime from live
  game objects; the patcher only records the roster in its report.
- `modzip.rs` — Mode B packaging (metadata + entry point + payload scripts).
- `jni_bridge.rs` — Android entry points (identify/patch/exportModzip), JSON
  results.
- `src/bin/cli.rs` — host CLI: `identify`, `patch`, `add` (generic zip
  assembly used by the build's merge step).

Linking: rustc (native) produces objects; `ld.lld` (the toolchain's rust-lld,
native aarch64) links against NDK bionic stubs via a small argument-
translating wrapper. No emulation in this path.

### app/ — Android shell (framework Java, no AndroidX)

- Single activity, programmatic UI (no XML layouts).
- SAF pick → cache copy → JNI identify → JNI patch on a worker thread →
  on-device signing → SAF save. Also exports the Mode B mod zip.
- `Signing.java` — Google apksig (Apache-2.0, dexed in from build-tools at
  package time; not vendored) signs v1+v2+v3 with `keys/tool.jks`.
- No permissions, no network code anywhere.

### payload/ — runtime scripts (embedded in the core at compile time)

- `engine.gd` — orchestrator: crash-loop guard (boot marker + auto-disable
  after an unclean session), config, subsystem wiring, hook takeover via the
  game's own extension mechanism with a direct fallback.
- `hooks.gd` — extends the game's per-match hook surface; routes tick, turn,
  and combat events to the agent; filters prediction/ghost games.
- `movedb.gd` — runtime move discovery from the fighters' live action tables,
  cached per (game version, character).
- `agent.gd` — perception (positions, health, meters, state names, projectile
  spawns), threat/punish assessment from observed state durations, candidate
  filtering by usability, heuristic scoring (threat response, punish windows,
  spacing, meter economy, anti-repeat), submission through the real UI panel
  path with per-tick retry until accepted. Singleplayer: drives both local
  sides (self-play). Multiplayer: local slot only.
- `adapt.gd` — the adaptive layer: one linear model mapping context features
  to per-action value adjustments, updated incrementally from combat rewards
  with an exploration bonus; persisted across sessions. (An untrained network
  is a random function and a pretrained one needs a dataset; a reward-updated
  linear scorer over extracted features is the reasonable no-training core.)
- `menu.gd` — code-built overlay: always-present master toggle, settings
  panel (per-side drives, self-play, aggression/defense/adaptivity sliders,
  move-DB rebuild, adaptive-model reset, session stats).
- `config.gd` / `safety.gd` — persistence and guarded-call/error-budget
  helpers. Fail-open everywhere: the game keeps running no matter what the
  payload does.

## Build pipeline (build.sh)

1. Rust core → `libpatchcore.so` (android, `--lib`) + host CLI.
2. `javac` (JDK 17) → `d8` (app classes + apksig jar) → dex.
3. `aapt2 link` (x86_64 tool under qemu-x86_64 with a Debian glibc root) →
   base APK with AXML manifest + keystore asset.
4. Merge dex + `.so` via the host CLI `add` (STORED entries).
5. `zipalign -P 16` (qemu).
6. `apksigner sign` v1+v2+v3 (host java) with `keys/tool.jks`.
7. `apksigner verify` + zip integrity.

## Update resilience

The target changes across game updates; the tool adapts by design:

- Identification and strategy selection are fingerprint-gated per input APK;
  an unrecognized structure fails loudly instead of producing a bad patch.
- The agent's move knowledge is discovered at runtime, so new characters and
  moves are absorbed without tool updates.
- All payload field access is optional-access (`Object.get` with defaults),
  so renamed/removed fields degrade instead of crashing.
- When the hook surface itself changes, the strategies report failure and the
  patcher/payload is updated — the input APK is never hand-edited.
