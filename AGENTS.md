# taplop

Zig rewrite of a Unity tactical grid game (original at https://github.com/LinusWeggeHjalsted/taplop-unity).

## Documentation

Four files, each with a clear job. Keep a fact in ONE place; never restate
settled decisions across files (that's how drift crept in before).

- **AGENTS.md** (this file) - the "how to work here" rules: build/test/commit
  workflow, code style, Zig gotchas, config format, the subsystem map. Single
  source of truth for working conventions. Read at the start of a session.
- **DESIGN.md** - settled subsystem design: architecture, invariants, the
  "why X is shaped this way." Read on demand when a task touches a
  subsystem's design, not every session. AGENTS points into it via the
  Subsystem Map below.
- **TODO.md** - active + near-term + deferred **tasks**, plus **open /
  undecided design questions** kept inline where they're being worked.
  Settled decisions do NOT live here - when a question settles, move the
  prose to DESIGN.md and leave a one-line pointer. Keeps it scannable.
- **DONE.md** - archive of completed work, resolved tech debt, and the
  "why we did X" history. Read on demand when you need the reasoning behind
  something that already landed, not every session.

Lifecycle of a fact:
  - **Open question** lives inline in TODO.md with the task that needs it.
  - **Settles** → move the design prose into DESIGN.md; in TODO.md drop to a
    pointer (`see DESIGN → <section>`) and check off the task.
  - **Task completes** → move its prose to DONE.md; in TODO.md DELETE the
    task entirely - no `[x]` one-liner, no pointer. TODO shows only work
    that is not done; DONE.md is the record. The deletion happens in the
    SAME commit that adds the DONE entry - never deferred to a later
    cleanup pass. (Sub-slice checklists: done slices are deleted the same
    way; remaining slices keep their numbering so DONE.md cross-references
    stay stable.)
  - **The last slice of a multi-slice task has a SECOND deletion site: the
    parent pointer bullet.** The slice checkoff deletes the slice block;
    the NEXT UP entry (or section intro) pointing at the slices is a
    separate deletion, and missing it is how completed tasks linger - both
    drift classes the `todo: drift cleanup` commit found (the console-input
    and web-storage NEXT UP bullets outlived their final checkoffs; the
    web-storage one kept pointing at a section the checkoff had deleted).
    Non-slice completions (a fix, a rider) have no checkoff moment at all:
    before a session's last commit, grep TODO for what the session
    finished. The mechanical residue is linted (`scripts/todo_lint.sh`).

Read AGENTS.md + TODO.md at the start of a session. Reach for DESIGN.md when
a task touches a subsystem's settled design; reach for DONE.md only when you
need the history behind something already built. Keep all four in sync with
the lifecycle above. A fact lives in ONE place: AGENTS never restates design
- it points (Subsystem Map below); DESIGN never restates a working rule - it
links to AGENTS.

Hygiene rules that keep the above true in practice:

- **Staleness is cleaned WHILE working, never deferred.** When renaming or
  removing a code symbol, grep DESIGN.md + TODO.md for stale references and
  fix them in the same commit - a doc naming a dead symbol is worse than no
  doc (it reads as truth). Same for comments the edit invalidates.
- **Prefer machine-walked truth over hand-maintained lists.** When an
  inventory/report/lookup can be DERIVED from source truth (an enum, a
  directory scan), generate it instead of curating it -
  `generated_lookups.zig`, `generated_sprite_metadata.zig`, `sound_report.zig`,
  `art_report.zig`, `gradient_report.zig`, and `tooltip_report.zig` are the pattern: new content appears automatically and
  a lie is structurally impossible. Hand-maintained duplicates of
  machine-derivable facts are drift by definition.
- **DESIGN.md + DONE.md carry generated section indexes** (the doc-side
  instance of the rule above): `scripts/doc_index.sh` regenerates the
  marker-bounded index block at the top of each (DESIGN: sections +
  subsections nested; DONE: flat, one line per archive unit; anchors, no
  line numbers - nothing goes stale). Run it in the SAME commit that
  adds, renames, or removes a `##`/`###` heading in either file - and the
  discipline is MACHINE-CHECKED (`--check`, a non-fatal advisory in
  `scripts/test.sh`, same posture as the dash sweep): the DONE index was
  once found ~295 lines stale across many sessions of forgetting, and
  the first --check run immediately caught a wrong-levels regeneration
  committed the same day - remembering is not a mechanism.
- **Hand-written counts in prose drift the same way.** A count ("Three
  landed cases") is a fact without a source: when the count changes,
  nothing points back at the prose (found: six anim-case bullets
  sitting under "Three landed cases" in DESIGN → Animation). Either
  derive the count or don't state it ("Landed cases:") - the doc-side
  instance of the machine-walked-truth rule, where the source of truth
  is the bullet list itself.
- **TODO drift is linted** (`scripts/todo_lint.sh`): checked `[x]` boxes,
  COMPLETE status words, and dangling "X below" pointers are the
  machine-checkable residue of the deletion policy above - advisory,
  surfaced by `scripts/test.sh` (the dash-sweep posture). What it cannot
  catch is stale status prose ("build not started" over built work);
  that class is only caught by reading the section a bullet points at.
- **Docs stay impersonal** - no references to the author or the author's
  system in any of the four docs: no real software names for what was
  running on the box, no specific hardware, no "the author was doing
  X". Describe the CLASS ("a GPU-heavy app", "a friend's machine")
  so the lesson generalizes and the docs stay about the project.
  Historical entries are not retroactively rewritten (DONE.md is an
  archive), but new prose follows this rule.

> **Collaboration style** (small steps, pause at checkpoints, surface
> tradeoffs, clarifying questions, stay inside the cwd) lives in
> `~/.pi/agent/APPEND_SYSTEM.md` as cross-project working conventions.

## Build & Test

- `zig build` - compile the native (raylib desktop) exe
- `zig build run` - build and run the native client
- `zig build test` - run all tests (headless; must never link raylib)
- `scripts/test.sh` - `zig build test` with an unambiguous PASS/FAIL summary.
  Prefer this over raw `zig build test`: the raw runner can print a
  `failed command: .../test ...` line on SUCCESS (exit 0) whenever a test
  writes to stderr (advisory warnings, etc.), which looks like failure. The
  script labels advisory output `[advisory, non-fatal]`, surfaces only real
  failures, and prints a final `PASS (exit 0)` / `FAIL (exit N)`. **Trust the
  exit code, not the text.** Don't fish for test binaries in `.zig-cache/o/`
  to "check" - `find` races the build and returns stale binaries; the exit
  code is authoritative. (Need the pass count for a DONE entry? It prints
  only when the run step actually executes - on a fully-cached run
  `scripts/test.sh` gets it from `zig-out/bin/test`, the stable path the
  test step installs for exactly this - never the cache.)
  `scripts/test.sh --raw` prints the full verbatim output if needed.
- OK to run these directly without asking

### Testing discipline (arena blind spots)

The suite's settled design - the four bug classes it exists to catch, the
tier conventions (where each kind of test lives), the assertion patterns
(derived expectations, exhaustiveness properties over pinned windows, the
deletion policy), and the rejected coverage-matrix - live in DESIGN →
Testing. This section holds only the working mechanics.

**Shipped campaign content is AUTHORED content** (the campaign is built
in place - the Polpat swap + the 27-test migration it forced, DONE.md).
Tests never pin its names/uuids/counts: derive handles via
`test_harness.officialCampaignDir` / `officialMissionDir(s)` (runtime
scans of the embedded map) + `file_source.officialCampaignDirs`, assert
the projection/fork/load CONTRACTS instead of specific graphs, and carry
synthetic PNG fixtures (`loaders.minimalPngHeader`) rather than shipped
art. A new surface touching campaign content starts content-agnostic on
day one - migrating after the tests pin it is the 27-failure lesson.

Most tests wrap in an `ArenaAllocator` for easy cleanup (every sub-allocation
freed at once on deinit). Arena-wrapping MASKS two classes of bug:
- **Leaks** - arena `free` is a no-op, so a forgotten `free` is invisible
  (the arena reclaims everything at deinit anyway). Under `testing.allocator`
  a forgotten free is a hard leak error.
- **Use-after-free** - arena free does nothing, so a dangling slice into
  "freed" memory stays mapped and returns stale-but-valid bytes (test passes
  silently). `testing.allocator` reclaims freed memory and may reuse it, but
  doesn't deterministically detect reads of freed memory.

**No `expectPanics` in Zig.** A fail-fast validation site (e.g.
`verifyReplayMatch`, `validatePlayerAction`) can't be unit-tested at the
panic path - `std.testing` has no `expectPanics`/`expectError` for panics
(only for `error` unions). The convention: split the legality **logic**
into a bool-returning helper (`isPlayerMoveLegal`, `skillOnBarAndOffCooldown`,
`skillTargetLegal`) and test THAT directly; the `validate*` wrapper that
formats a message + `@panic`s is a thin policy layer over it, not unit-tested
(the panic call is obvious + the bool helper is covered). This also separates
"is this legal" from "what do we do about it" - useful design discipline
independent of the test limitation.

So: once a loader is made self-owned (see DESIGN → File System & IO →
Settings ownership), its tests should run under `testing.allocator` (no
arena) so leak detection fires - this is the path that caught nothing for the
mangled-settings bug while arena-wrapped. The overlay-user-settings test in
`session_setup.zig` is the model: it builds self-owned defaults WITHOUT going
through `loadConfigWithFallback` (which intentionally leaks for process
lifetime and would flag under `testing.allocator`), then overlays + frees via
`freeSettings`, asserting no leaks. The use-after-free class is removed by
construction (owned strings, no borrows); the leak class is now catchable.

**When a new invariant lands, audit the existing fixtures.** A loader
gate or handler guard that makes previously-legal content illegal will
turn some fixtures red - trust the red, but don't rely on it: a fixture
that happens not to exercise the newly-illegal shape stays green and
silently pins the pre-rule behavior, and even the red ones need their
INTENT kept (fixtures made legal, not deleted). The deliberate step,
in the same change as the invariant: grep the test fixtures for
now-illegal content. The utility-bar load gates found three (a weapon
skill inside UnlockedSkills, a bar skill with no learned entry) - all
pre-rule junk each fixture had been carrying silently (found during
the utility-bar illegal-state repairs - DONE.md).

`loadHub` + `loadCampaign` are self-owned too (the campaign-editor slice 1
rider - see DONE.md, "campaign-editor slice 1, step 1"): every field they
return is duped into the passed allocator, freed by `freeHub`/`freeCampaign`
(tests only; production allocates into the history arenas, which absorb
them). Their tests run the ownership CONTRACT: parse sections freed BEFORE
the assertions (no borrows by construction) + the free under
`testing.allocator` (leak-checked). Loaders that still borrow into leaked
bytes (levels, themes - not yet self-owned) stay arena-wrapped; their
ownership fix is the prerequisite for leak-checked testing, landing with
the load change that touches them (see TODO → Level Editor → campaign
editor).
`scripts/test.sh`
cleans `crashes/` before and after a passing run so a panicking test's crash
dump doesn't pollute the tree.

**Sweep scripts and repeated test churn**:
- **Dry-run one-shot sweep scripts against ONE file and inspect its full
  diff before running them across the tree.** Asserted replacements catch
  VALUE errors, but nothing catches SHAPE errors - the ai_options migration
  ran on all 31 skill files with a broken doc-walk and left doubled stale
  doc comments everywhere, invisible to the compiler for several commits.
- **A sweep script's own asserts can lose its applied work.** The
  assert-then-write-all shape (collect everything, verify, write once)
  throws away every already-computed replacement when a LATER step's
  assert fails - the ButtonPayload test-migration script hit this twice
  in one session, silently rolling back applied fixes between runs.
  Write after each successful step (asserts become post-conditions of
  what landed), so a bad step aborts with the good steps landed, not
  rolled back. The compiler is the real verifier anyway - the script's
  asserts are diagnostics, not gates.
- **When the same test breaks twice for the same structural reason, fix
  the test's SHAPE, don't patch the number again.** The utility-skill
  census counts were hand-updated twice before being derived from the
  same list the picker iterates (self-updating, still catches emission
  bugs). Snapshot counts of anything that grows by design are churn.
- **When a result contradicts a previous result, distrust the HARNESS
  before revising the theory.** The campaign-editor slice 2a comptime bug
  produced two phantom-green states: a probe test silently absent from
  the binary (the stale generated-test-root - see TODO's open build bug)
  and a compile error a too-narrow grep pattern didn't classify as
  failure. A confounded experiment is worse than no experiment - it
  points the theory in a wrong direction with false confidence. Method:
  assert every element, not just the first (the [0]-only probe masked
  which elements were corrupt); grep for `error:` categories explicitly
  when claiming green; and when the same code passes then fails without
  changes, hunt the hidden state (caches, generated files, grep
  patterns) before the code.

### Commit policy

- **Commit at each TODO slice checkoff.** The TODO slice boundaries are the
  natural commit units - each slice completion is a unit that's done +
  tested + has a DONE.md entry. Committing at checkoff gives a clean,
  reversible baseline before the next slice starts (so breakages can be
  compared against it). The checkoff commit also DELETES the slice's TODO
  block entirely - the DONE entry is the record (see Documentation, the
  lifecycle rule).
- **`zig fmt --check` is the formatting commit checkpoint.** Run it before
  committing (the fix is one command: `zig fmt <file>`); `scripts/test.sh`
  surfaces findings as a non-fatal advisory, same posture as the dash
  sweep. The formatter occasionally
  produces judgment-call output (its multiline-literal table alignment);
  the escape hatch is restructuring the line (e.g. one element per line),
  not skipping the gate.
- **Prose-config files (.gitignore and friends) get APPENDED to, never
  whole-file rewritten.** A careless rewrite shuffles existing lines and
  mangles comment-to-entry attachment invisibly - .gitignore degenerated
  exactly this way once (recovered in DONE.md, "Comment-drift cleanup
  pass" - the .gitignore note); nothing checks these files, so the habit
  is the only defense.
- **Commit locally without pushing.** Local commits are free; pushing is a
  separate step. Don't hold uncommitted work across sessions - 27 files of
  uncommitted changes across multiple sessions makes it impossible to tell
  whether a breakage is from the latest change or latent prior work.
- **Commit non-slice work as it happens.** Not every commit is a TODO slice -
  doc edits, tooling, quick fixes, and small refactors land on their own
  commit when the change is coherent and self-contained, rather than batching
  them into a pile to sort out later. A good unit is "one thing that builds
  and is done"; if a change has no DONE.md entry, the commit body is the
  record (see below). Don't split a landed commit after the fact when two
  small riders share it (e.g. a cleanup pair from one reflection) - the
  split costs more than the benefit; accept the commit as is.
- **Commit message: one line by default.** Shape: `<area>: <summary>` (e.g.
  `error handling: slice 1 - modal error popup surface`). `<area>` is the
  conceptual bucket (matches AGENTS.md sections / TODO items); `<summary>` is
  a single line, imperative mood, specific enough to distinguish from
  neighboring commits. The DONE.md entry is the detailed record; the commit
  message is the index - searchable in `git log --oneline`, then DONE.md for
  the why.
- **Body only when it adds information the DONE.md entry doesn't already
  carry.** The realistic cases: a bug-fix diagnosis (repro + root cause)
  before the DONE.md entry catches up; a commit that isn't a TODO slice and
  has no DONE.md entry (a quick fix, a reverted typo) - the body is the only
  record; a decision worth recording inline before it moves to AGENTS.md. If
  the DONE.md entry exists, the body is redundant - skip it. If there's no
  DONE.md entry, the body is the record - use it. The rule is self-policing:
  if you can't point to information the body adds beyond DONE.md, don't write
  one.
- **No conventional-commit prefixes** (`feat:`, `fix:`, `chore:`). There's no
  CI gate parsing them, no release-notes generation, no semver automation.
  The area name (`error handling:`, `editor:`) is more informative than a
  type tag and costs less typing.
- **Data-file edits from manual testing get reverted or committed separately.**
  A typo introduced to test the parser (`chracter_code`, `Metadta`) must not
  leak into a real code commit - it breaks tests and is indistinguishable from
  a real content change. Revert test artifacts before committing, or commit
  them with a `test:` prefix.
- Web build: a `wasm32-emscripten` exe reusing the SAME raylib backend +
  gameLoop as native (route B). `zig build web` produces zig-out/web/taplop.html;
  `zig build emrun` serves + opens it. `scripts/web.sh` wraps both with
  emsdk-noise filtering (like `scripts/test.sh` does for tests) - prefer it
  over the raw commands. The `wasm32-freestanding` + JS-renderer target
  was deliberately removed - do not reintroduce it.
- GitHub Pages deploy: the serving source is the `gh-pages` orphan branch -
  `scripts/pages.sh` (clean-tree + stamp gated, the release.sh pattern)
  builds the release artifact, renames the html to `index.html` (Pages
  serves it for the bare directory URL), and force-pushes the branch as ONE
  rewritten commit. The ~16 MB of binaries never enter master's history
  (the machine-generated-artifacts-untracked policy applied to the deploy
  artifact).
- Release builds: `scripts/release.sh [native|web|mac|all]` - gates on a
  fully-clean tree, builds with `--cache-poison=poisoned` (configure
  re-runs, so the `game_version` stamp reflects the tree's state at THIS
  build instead of a cached snapshot - the `-dirty` staleness note on
  `computeGameVersion` in build.zig), then asserts the version string in
  the shipped artifact carries no `-dirty`/`-unofficial` suffix. Extra
  args forward to the build (`--release=fast` for an optimized artifact;
  none given prints a reminder). Mac installs to the same
  zig-out/bin/taplop path as native, so `all` builds mac LAST.
- WEB COMPILES ≠ WEB RUNS: `scripts/web.sh` only compiles. Runtime breakage
  (GLSL shaders, allocator traps, init-order) is invisible until someone
  opens the page - the web build once sat broken for 136 commits this way
  (a `page_allocator` segfault landed with the TTF wiring and nothing
  surfaced it; see DONE.md, "Web black screen"). When a change touches the
  platform seam (`src/raylib/`, `web.zig`, build.zig wiring, anything
  shader- or allocation-adjacent), spend the 30 seconds: serve the build
  (`zig build emrun`, or any static server over `zig-out/web/`) and DRIVE
  the page through the web console channel - `window.taplopConsole(
  'help\nreport ui\n')` then `window.taplopConsoleOutput()` is the
  minimal smoke, and full UI flows are drivable the same way (AGENTS →
  Running the Game → Driving the web build; the main-menu-loads eyeball
  is the weaker fallback). Runtime web bugs can be debugged
  WITHOUT a browser: `node zig-out/web/taplop.js` runs the emcc output
  headlessly - `std.debug.print` works there, so early-boot code paths
  (anything before GL init) can be probed like a native CLI. That
  technique diagnosed the 136-commit black screen entirely outside a
  browser.
- macOS build: `zig build -Dtarget=aarch64-macos` cross-compiles from a
  Linux host (Apple Silicon; raylib's macOS path uses the lazy
  `xcode_frameworks` .tbd-stub package - fetched once, then offline; our
  build.zig.zon declares the same package so the exe's link step gets the
  framework search paths raylib's own module doesn't propagate - see
  DONE.md, mac port). The build also links the OpenGL framework
  explicitly (the dev diag's glGetString needs it; raylib itself goes
  through its glad loader).
  Produces `zig-out/bin/taplop` PLUS the double-clickable
  `zig-out/taplop.app/` bundle (minimal Info.plist, no icon yet, unsigned -
  a browser-downloaded copy needs `xattr -cr taplop.app` once; codesigning
  needs a mac host). **MAC COMPILES ≠ MAC RUNS** (the same lesson as web):
  the binary is only validated when someone opens it on real hardware -
  the runtime checklist lives in TODO (macOS native port). Persistent dir
  on mac: `~/Library/Application Support/taplop/` - see DESIGN → File
  System & IO → Persistent path.
- Windows build: `zig build -Dtarget=x86_64-windows-gnu` cross-compiles from
  a Linux host (Zig's bundled MinGW - no Windows toolchain needed),
  producing zig-out/bin/taplop.exe (+ .pdb) alongside the native exe.
  The supported floor is Windows 10+, 64-bit (the stack would likely run
  on 7 SP1 - GLFW 3.5's own floor - but that is an unstated bonus, not a
  claim; the reasoning: DONE.md, "windows port: the cross-build + the
  wine smoke"). WINDOWS COMPILES ≠ WINDOWS RUNS (the mac lesson, third
  platform): `printf 'help\nquit\n' | wine zig-out/bin/taplop.exe`
  smoke-tests boot + the console channel + GL-under-Mesa from the Linux
  box, but real validation is the Win10 checklist (TODO → Platform Layer
  → Windows port). The exe is CONSOLE-subsystem: double-clicking opens a
  terminal window next to the game - expected for dev builds; the
  distribution-time subsystem choice is tracked in that TODO item.
- **CONSOLE COMPILES ≠ CONSOLE RUNS** (the same lesson, at home): the
  console channel's stdout/TTY behavior is invisible to the headless
  suite - no test can see a prompt, a boot hint, or output interleaving.
  Behavioral changes to the channel (or anything stdout-adjacent) get the
  30-second smoke runs against the REAL binary: piped
  (`printf 'help\nquit\n' | ./zig-out/bin/taplop` - commands must work,
  prompts must NOT print) and interactive via a pty
  (`printf '<cmds>\n' | script -qec ./zig-out/bin/taplop /dev/null` -
  boot hint + prompts must print; the pty also exercises the TTY gate,
  which a plain pipe can't). Case study: the console prompt's first
  commit shipped an ungated boot prompt with 824 tests passing; the
  piped run caught it in seconds (DONE.md, "console: help + inputs").
- **`.zig-cache` grows unbounded** (one directory per build variant - it
  accumulated to 90 GB on a 234 GB disk before being noticed). Prune it
  (`rm -rf .zig-cache`) when disk gets tight or every few months: a fresh
  cache is only ~350 MB (one native build + one test run), and a cold
  full rebuild is ~40 s - pruning is cheap, letting it pile up is not.
- Test discovery is automatic: build.zig generates `src/generated_test_root.zig`
  (gitignored) importing every `src/**/*.zig`, and `addTest` uses it as root. Any
  `test` block in any src file is picked up with no manual wiring. The directory
  walks in build.zig register configure-time dependencies
  (`b.dependOnDirectoryContents` per visited directory, `b.dependOnFileContents`
  per PNG) so adding/removing/renaming source, content, or art files retriggers
  configure - the 0.17 build system caches the configure phase and never
  re-runs build.zig unless a declared dependency changed (history + rationale:
  DONE.md, "build: configure-cache deps for generated files"). These
  registrations are load-bearing: a new walk or generator must register its own
  inputs or its output goes silently stale. Note this means the test build
  compiles the whole tree, including files main.zig may not reach directly.
  EXCEPTION: `native.zig`, `web.zig`, and the whole
  `src/raylib/` directory are excluded
  from the scan because they link raylib and the test build must stay headless.
  `web.zig` is also excluded (same reason).

## Running the Game (the Console Channel)

The game is drivable from a script through the console channel (stdin on
native, the JS shims on web - see Driving the web build below) - the
settled design lives in DESIGN → Input → Console input; this section
is the agent's OPERATING MANUAL. Every runtime verification of UI/flow
work goes through it: the suite cannot see prompts, popups, spacing, or
anything interactive (CONSOLE COMPILES/RUNS ≠ works - the same class as
WEB COMPILES ≠ RUNS). `zig build` first.

### Launching a drive

- **`scripts/drive.sh '<commands>'` is the one-shot wrapper** - the
  rules below baked in so they are structural, not prose: it rebuilds
  first (`zig build`), drives with a fresh scratch data dir (`--data-dir`
  to reuse one across runs), auto-appends `quit` so the exe always
  exits, applies the `timeout` hang guard (default 60s, `--timeout N`),
  warns about a live instance, and propagates the exit code (124 = a
  hung run). The commands are one argument; literal newlines work.
  Prefer `click_action` over carried coordinates (the semantic click
  verb - a resolved click cannot misfire across native/web layouts).
- **Rebuild before driving** (`zig build`, not just `zig build test`):
  the test suite rebuilds the test binary only, so `zig-out/bin/taplop`
  can be a STALE exe - a drive after test-only changes "verifies" code
  the binary does not contain (hit once mid-session: the drive passed,
  the fix wasn't in the exe). `drive.sh` makes this structural; the
  bullet stays because the raw pattern below still exists.
- **Close any running instance first** (yours or a player's) - a second
  instance's `initWindow` can hang indefinitely against a live one's
  render loop (observed with an uncapped-fps instance saturating GL/X;
  the second exe spins in window init forever). `timeout` is the hang
  guard, but a hung boot tells you nothing - check for a live instance
  before diagnosing the build. `drive.sh` warns; it does not gate. A
  hung-boot stretch with NO live instance can also be GPU/driver
  contention from ANY heavy app on the box - not just another game
  instance (hit once: five consecutive drives hung with a clean tree
  while an unrelated GPU-heavy game ran; the stretch ended when it
  closed - stash-tested HEAD and a standalone
  stdio probe both implicated nothing). The FIRST question when drives
  hang: is something GPU-heavy running right now? A live instance
  may not be findable via pgrep.
- `printf '<commands>\nquit\n' | timeout 60 ./zig-out/bin/taplop` - the
  native window opens + renders real frames (a human can watch); commands
  drain one per frame; `timeout` is the hang guard. Prompts + the boot
  hint print only on a TTY (piped runs are silent). `help` prints the
  command list; `inputs` every key id.
- **Persistent drive for multi-step flows** (rebooting the exe between
  every probe wastes the whole session on boot + navigation): launch the
  game ONCE as a background process reading commands from a FIFO, then
  feed it incrementally for as long as the session needs:

  ```bash
  rm -f /tmp/taplop-in /tmp/taplop-out.log && mkfifo /tmp/taplop-in
  # The keeper holds the FIFO's write end open - without it, every
  # `printf > fifo` would block until a reader appears, and the game
  # would see stdin EOF the moment the keeper's write end closed.
  sleep 100000 > /tmp/taplop-in &
  timeout 900 ./zig-out/bin/taplop --data-dir /tmp/taplop-drive     < /tmp/taplop-in > /tmp/taplop-out.log 2>&1 &
  ```

  Per step: `printf '<commands>\n' > /tmp/taplop-in; sleep N; tail
  /tmp/taplop-out.log`. Output ACCUMULATES in the log - the native
  analog of the web mailbox contract: poll whenever, read what you
  missed since the last tail; nothing is lost between agent calls.
  Commands drain one per frame exactly like a piped run; `quit` ends
  the session (kill the keeper afterward); the `timeout` wrapper is
  both the hang guard and the session's lifespan cap. Every one-shot
  rule still applies (scratch dir, rebuild before driving, close any
  live instance first).
- Runs sharing a command prefix are deterministic: a `report ui` from
  one run yields the coordinates a follow-up run (same prefix + more
  commands) can click. NEVER script coordinates from memory - fresh
  report, then click (the 4-5c lesson: a restructure moved the "+" cell).
- A drive that can trigger a popup must still EXIT - check the exit
  code, not just the output (the hung-run lesson).
- Piped runs write REAL FILES into the persistent dir
  (`~/.local/share/taplop/`; `$XDG_DATA_HOME/taplop` when set) - the
  player's PERSONAL files live there. ALWAYS drive with a scratch dir
  (`--data-dir /tmp/taplop-drive`, or `$TAPLOP_DATA`) so drives never
  touch the real one (the hard way: a cleanup glob after a
  personal-dir drive once deleted real saves). Never
  broad-glob the real dir - check mtimes before removing anything
  there.

### Driving the web build

The web build is drivable the same way (the JS shims riding the FS
marker seam - DESIGN → Input → Console input → Web console seam): `zig
build web`, serve `zig-out/web/` (`zig build emrun` or any static
server), open the page, and drive via script evaluation:

- `window.taplopConsole(text)` stages a script - the SAME command
  vocabulary (multi-line fine; the trailing newline is optional, the
  shim adds it). One command per frame exactly like native, so a
  script plays out over wall-clock frames; `wait idle` holds across
  real-clock waits.
- `window.taplopConsoleOutput()` takes the output delivery (read +
  clear): the MAILBOX contract - a report survives unread for however
  many frames pass between two agent calls, so poll whenever, never
  per-frame.
- The tab must stay VISIBLE: a hidden tab stops rAF and the drain with
  it.
- `quit` is a noticed no-op on web (one sink note; close the tab to end
  the session). No prompts on web.

This is the WEB COMPILES ≠ WEB RUNS verification surface: after any
platform-seam change (`src/raylib/`, web.zig, build.zig wiring), serve
+ drive (help → report ui → move + press/release on a reported button →
report level) instead of trusting the compile - the console channel
replaced the flaky synthetic-canvas-click workaround.

### The vocabulary (agent-relevant semantics)

- `move <x> <y>` (reference-space pixels), `press`/`release <id>` (W3C
  key codes - KeyA, Enter, ArrowUp - or left/right/middle), `type
  <text>` (the text widget's char queue), `action <name>` (a semantic
  action - the payload-less keybind vocabulary; contexts are
  screen-gated at consumption).
- `wait <n>` (n frames) / `wait idle` (hold while the game is ACTIVELY
  processing - a draining stack or ticking wait; a drained or
  input-paused game - any overlay, a modal popup - RELEASES; it cannot
  stall, and a popup is recoverable via `action dismiss_error` or a
  console click on its Dismiss button).
- `report ui` - the interactive surfaces with click-point centers.
  `report level` - the level's turn phase + the move-range highlights
  WITH screen centers (click a highlight to move the player). `dump
  <path>` - read-only reflection over the FrameState (`history.current_state`,
  `history.session`, ...); struct values inside slices render as
  opaque type names - address fields directly (entities[1].position).

### Drive-authoring rules (the hard-won ones)

- One command per frame, and the queue is read ahead: within a run a
  later command cannot adapt to an earlier one's OUTPUT. Plan with
  reports from prior runs.
- An expanding section pushes every LATER strip down (and the content
  overflows the windowed panel): click the lowest-expanding strip
  first + re-report after any layout-shifting click. Both editors'
  inspector scrolls by wheel over its panel.
- Gameplay drives: enemies act only when AGGROED (an inactive enemy's
  turn never joins the cascade - move within the enemy's own
  aggro_range). A click-driven action drains INLINE
  (`pushPlayerActionAndDrain` - the whole cascade completes inside the
  click's frame); `action skip` pushes WITHOUT draining (the enemy turn
  spans frames over real-clock waits). A mid-drain frozen stack needs
  skip, not a click.

## Code Style

- Verbose naming everywhere: `ScreenPosition` not `ScreenPos`, `index` not `idx`, `allocator` not `alloc`
- Multiline function signatures - one parameter per line when long
- All gameplay logic uses integers. Floats only for input, settings, rendering
- No abbreviations
- **Em-dashes, en-dashes, and ellipses are ALLOWED while working - the
  sweep normalizes before commit.** Write naturally; avoiding them
  per-token costs more than the cleanup. `scripts/dash_sweep.sh`
  replaces em-dash (U+2014) and en-dash (U+2013) with `-` and ellipsis
  (U+2026) with `...` across every tracked file - RUN IT BEFORE COMMITTING
  (it is cheap; `--check` is the gate and exits 1 on findings, so a clean
  commit needs a clean check). Shipped text stays plain by construction:
  the tree is normalized at every commit. Rendering: the atlas bakes the
  font's FULL cmap coverage (`src/font_codepoints.zig` - DESIGN → Platform
  Seam → SDF text outline), so covered punctuation renders correctly; a
  codepoint the font lacks still draws `?`, and the committed-plain rule
  keeps the tree inside the covered set in practice. `scripts/test.sh`
  surfaces findings as a non-fatal advisory (the commit checkpoint) - a
  hard gate was deliberately rejected: failing a build over prose
  punctuation would reintroduce the per-token avoidance the relax removed.
- **Minimize `pub`.** Mark a symbol `pub` only if another file imports it;
  everything else is `fn`/`const` (file-private). The compiler errors on
  unused file-private symbols, so this turns it into a free dead-code detector.
  A `pub` symbol is presumed to be API - nothing flags an unused one - so
  dead `pub` scaffolding (`computeFrameLength`, `DecorationId`) can linger
  across redesigns. The machine-walked check is
  `scripts/unused_pub_report.sh` (Dev Tools below) - the discipline plus
  the report is the lever. If a symbol needs to be `pub` for a
  test (`test "..."` blocks in the same file can see file-private symbols, so
  this is rare), keep it `pub` but note why.

### Config-layer allocation + error convention

Allocation failure in parser.zig / loaders.zig / file_source.zig never
surfaces as an error return - those sites `catch @panic` inline (the
dominant tree convention; the core - state.zig, event_push - does the
same). Loader error returns carry INPUT problems (validation) only, so
every error return needs its errdefer cleanup + a leak-checked
malformed-fixture test (parse → expectError → freeParsedSections under
`testing.allocator`; the loadCampaign tests are the model). Settled
design + the fallback-swallow rationale: DESIGN → Error Handling → OOM
never propagates as a config-layer error.

### Code Comments

Comments describe the code AS IT IS - never an imagined future state. This
is the rule that prevents drift: a comment written as "lands later" / "wired
later" / "for now" rots the moment the work lands, because nothing points
back at the comment to update it. When moving or renaming a fn, its `///`
moves with it - an orphaned doc at the old site misleads exactly like a
stale one (the review's drift catalog was full of both).

- **TODO.md owns all forward-looking notes.** No `TODO`/`FIXME`/`HACK`
  markers, no "will eventually"/"lands when"/"revisit" prose in code. If a
  gap is worth tracking, it lives in TODO.md; the code says nothing about it.
  A runtime stub may use a descriptive panic message (e.g.
  `"editor event handler not yet implemented"`), but that's a diagnostic,
  not a comment.
- **File-level `//!` header** on every file with a distinct architectural
  role: one short paragraph - what the file owns, key invariants - plus an
  `DESIGN → <section>` link where a settled design lives. `src/raylib/backend.zig`
  is the model. Skill/effect files are exempt: each is self-documenting via a
  `///` doc on its `pub const skill`/`pub const effect`.
- **`///` doc comments** on public types/fns/fields with non-obvious meaning:
  WHAT + WHY, not HOW.
- **Inline `//` only for the non-obvious** - a tricky invariant, a tiebreak
  convention, a "why this not the obvious thing". Not for restating what the
  next line does.
- **Link, don't restate settled decisions.** Instead of a 5-line inline
  explanation of the replay cache, write `// Reconstruction cache - see
  DESIGN → File System & IO`. Same single-source-of-truth rule as the .md
  files: the design lives in DESIGN.md, the code points at it.

### Belong, don't fit

When adding something, find where the design would have put it - the seam
that already exists for this kind of problem (the Subsystem Map + the
relevant DESIGN section answer "where?"). "Making it fit" - adapters,
one-off flags, a special case in someone else's code, a seam built at the
same time as its one consumer - defers a design decision into many small
future payments, and the fit is invisible to the compiler (`walkingDistance`
survived many sessions this way).

- **Fit smells**: a name needing vocabulary the design doesn't use
  (adapter/shim/compat/legacy/special); a comment justifying the thing's
  EXISTENCE rather than describing it; a flag consumed in exactly one place;
  a seam with one implementation and one consumer, born together.
- **Belonging tests**: would the design have specified it before the need
  arose? If it vanished, would the design feel incomplete (belongs) or get
  cleaner (fits)? Is it riding a seam that existed for other reasons?
- **Precedents**: mac Command → the backend key table (the site that owns
  physical-key→id mapping), not a platform field threaded through bindings;
  console input reusing `applyAction` instead of a second dispatch path; the
  dispatch convergence - bindings fire by design, not by remembered wiring
  (the ctrl+S missing-dispatch-line bug class is what "fit" looks like).
- Fitting is legitimate as acknowledged debt: tracked in TODO.md, never
  annotated "for now" in code (see Code Comments above).

## Config File Format

- `.txt` files with CamelCase section headers and snake_case keys; headers
  are whitelisted PER FORMAT (the `*_sections` lists in parser.zig - the
  parser takes the format's list as its grammar, so a header-shaped line
  outside the list, or any junk line outside a Layout, errors. See DESIGN
  → File System & IO → Config grammar)
- `#` comment lines are skipped outside Layout sections (inside a Layout,
  `#` is an ordinary tile character)
- Values separated by space, can contain spaces: `player_name New Player`
- Blank lines separate entry groups within sections
- Enum values must match code exactly (lowercase)
- Layout sections are raw character grids, not key-value; the opening line
  carries the row count (`Layout 12` - the editor's level writer emits it;
  bare `Layout` is the legacy grammar kept for pre-count files, ending at
  the next recognized header). See DESIGN → File System & IO → Config
  grammar

## Zig Gotchas

- ArrayList is unmanaged: `.empty`, pass allocator to each call. The struct
  now also carries a `pointer_stability` SafetyLock field (leak/alias
  tracking), so a manual `.{ .items = ..., .capacity = ... }` literal misses
  it - initialize lists with `.empty` (or add `.pointer_stability = .{}`).
  `clearRetainingCapacity` POISONS the bytes (`@memset` of `undefined` -
  std's own doc: "invalidates all element pointers"), so a slice into
  `items` taken before the clear reads garbage after (found as the web
  feeder's return-a-line-then-clear shape: every command fed from the
  script's last line handed the parser garbage; the reset must run after
  the slice's consumer, not inside the fn that returns it).
- ArrayList has no `.writer()` - use `.print(allocator, fmt, args)` and `.appendSlice(allocator, items)` directly
- PriorityQueue: `.empty`, `.push(allocator, item)`, `.pop()`, `.deinit(allocator)`
- Dir.writeFile takes an options struct: `.{ .sub_path = path, .data = data }`
- File I/O needs Io handle: `std.Io.Threaded.init(allocator, .{})`, `std.Io.Dir.cwd()`
- No `std.enums.count()` - use `@typeInfo(MyEnum).@"enum".field_names.len`
- No default parameter values - `fn f(x: i32 = 0)` is a compile error. Use
  a required param + callers pass the default, or an optional `?T` the
  caller fills with `null`.
- `///` doc comments are valid ONLY on declarations (top-level consts,
  fns, types, fields). Inside a function body it's always `//` - a `///`
  there is "expected statement, found a document comment".
- `opaque` is a reserved keyword (opaque types) - don't name a variable it.
- **`break` inside a switch prong inside a loop exits the LOOP, not the
  switch** - there is no "break out of the switch" in Zig (switch prongs
  are not loops), so `if (wrong) break;` inside a prong silently abandons
  every later iteration. Inside a `for` loop use `continue` to skip the
  rest of the iteration (hit as a two-red-test scan bug; the wrong guess
  reads natural because C-family `break` does exit `switch`).
- **`@typeInfo` is struct-of-arrays since 0.17**: `.fields` is gone -
  struct/union/enum info exposes `field_names` / `field_types` /
  `field_values` as parallel slices, so loops zip them
  (`inline for (info.field_names, info.field_types) |name, type|`),
  indexed access picks the slice you need. std.meta.fields was removed;
  std.meta.fieldNames/fieldTypes remain but are deprecated AND their
  result is not comptime-resolvable as an `inline for` condition - use
  `@typeInfo(T).@"enum".field_names` directly (the tag accessor is the
  quoted identifier `@"enum"`, and `field_names` elements are
  `[:0]const u8`: they coerce element-wise in loops but NOT as a direct
  `[]const u8` array initializer - copy per element for typed arrays).
- **Array multiplication (`[1]u8{0} ** 8`) is removed since 0.17** - use
  `@splat`. @splat takes its result type from the result location (field
  init, typed const, fn arg); in an `++` chain there is none, so spell it
  `@as([8]u8, @splat(0))`. String repetition (`"x" ** 200`) has no
  replacement - `&@as([200]u8, @splat('x'))`.
- **allocator.dupeZ / fmt.bufPrintZ are gone** - `dupeSentinel(u8, s, 0)`
  and `mem.printSentinel(&buf, fmt, args, 0)`.
- **By-value extern-struct arguments on aarch64 - a 0.16.0 compiler bug,
  fixed in the 0.17.0 release:** Zig 0.16.0 lowered the caller side of a
  by-value extern-struct parameter (raylib's `Color`, `Rectangle`, ...) to
  an out-of-bounds 8-byte load from the 4-byte object - IR-level poison,
  which licensed LLVM to DELETE the stores building the value, silently
  passing uninitialized (or `undef`) memory to the C call. The trigger shape
  was an if/else EXPRESSION whose branches are calls returning the extern
  struct by value, with the extern call as the value's only consumer. The
  source-level avoidance (pre-select the plain source value, then convert
  once - the `drawNineSlice`/`drawTextLabel` tint shape) stays as harmless
  style; mac runtime validation on real aarch64 hardware is still pending
  (TODO → macOS native port). History: DONE → "mac 9-slice panels - ROOT
  CAUSE FOUND" (the upstream report kit from that investigation lives
  outside the repo).
- **`std.Io.Threaded.init(allocator, .{})` spawns children with an EMPTY
  environment** - the options' `environ` field defaults to `.empty`, so a
  child process (e.g. `xdg-open`) gets no PATH/DISPLAY/DBUS and fails
  with a baffling exit code while the spawn itself "succeeds". When
  spawning, pass the process environ explicitly (the C `environ` global,
  reachable only in libc builds; start.zig wires no environ source
  otherwise). Related trap: `std.process.run` NEVER errors on a nonzero
  child exit - check `result.term` or "success" is a false positive.
  Found as the repo-link bug (xdg-open exit 3 from the game, exit 0 from
  any shell); the spawn design was then removed entirely in favor of the
  clipboard - history in DONE.md.
- **Comptime-built arrays over `StaticStringMap` key slices mis-materialize
  (Zig 0.17.1)**: comptime arrays (fixed-size OR `++`-grown) whose elements
  are slices into `generated_assets` map keys read back as 0xaa undefined
  fill at runtime when the slice has a non-zero start offset - and
  unreliably even for start-0 slices in some array shapes (elements beyond
  the first lost). Isolated during campaign-editor slice 2a
  (`official_mission_dir_paths`; DONE.md has the full debugging record).
  The reliable shapes: the map's OWN keys (every `map.get` depends on
  them), and RUNTIME slicing of those keys (plain pointer arithmetic on
  lowered static data). So: derive lists from the embedded map at RUNTIME
  (the `officialMissionDirPaths` scan is the pattern), and keep comptime
  walks to VALUE payloads (u32 counts, not string slices). A comptime
  `++`-grown block over the same keys can also corrupt a SIBLING block's
  materialization - two comptime scans over one map is twice the risk.
- `std.heap.page_allocator` is UNUSABLE on wasm32-emscripten: on wasm it is
  BrkAllocator, which grows memory via the raw `@wasmMemoryGrow` intrinsic
  behind emscripten's back - the JS heap views detach and SAFE_HEAP bounds
  go stale, so the first access to page-allocated memory reports a
  segfault. On web, ALL allocation goes through libc; transient untracked
  buffers use `src/transient_allocator.zig` (c_allocator on emscripten,
  page_allocator on native). Never call `std.heap.page_allocator` directly
  from shared code. Full why: DESIGN → Platform Seam → Allocator rule for
  emscripten.
- **`std.meta.eql` and `std.testing.expectEqual` compare slices BY
  POINTER** (`.slice => a.ptr == b.ptr and a.len == b.len`): two
  byte-identical slices built at different addresses compare UNEQUAL.
  For value comparison of anything containing slices (element lists,
  tooltips, spans) use `std.testing.expectEqualDeep` (len + element-wise
  deep). Found via the 4-5d emission-identity contract test: identical
  tooltip rows from two emissions compared false under `eql` and true
  under `expectEqualDeep`.

## Dev Tools

Dev-only keybinds (skip level, future debug tools) are gated by a build
option, not a runtime flag:

- `-Ddev-mode` build option (in `build.zig`), defaulted to
  `optimize == .debug`. So `zig build run` (debug) gets dev tools for free;
  `-Ddev-mode=true -Doptimize=ReleaseFast` opts in for a near-release build.
  Dev mode follows the optimize level, so the web build (which defaults to
  Debug like every `zig build` target) has it ON unless you pass
  `--release=fast`; a release web build is clean (no dev tools compiled in).
  Exposed to
code via `@import("build_info").dev_mode` (comptime-constant per build,
  threaded through the shared `build_info_module` used by exe + wasm +
  tests).
- `-Dweb-debug-runtime` build option (in `build.zig`), defaulted false. The
  web Debug build strips emscripten's expensive runtime-debug features
  (ASSERTIONS, SAFE_HEAP, source maps) by default to speed up the emcc link
  (the dominant web-build cost). Pass `-Dweb-debug-runtime=true` to restore
  them for browser-devtools work (source maps, null-pointer checks, etc.).
- **Diagnostics log** (`src/diagnostics.zig` - the raylib-free type:
  buffer + section policy + flush scheduling, unit-tested headless;
  `src/raylib/diagnostics.zig` - the GL-touching probe sites that
  gather values; not on web): best-effort writes to
  `logs/diagnostics.txt` in the persistent dir, rewritten whole at the
  END-OF-FRAME safe point (after present - never mid-draw). Holds
  boot-time GL context info (window points vs framebuffer pixels, GL
  vendor/renderer/version/GLSL via a direct `glGetString` call - the macos
  build links the OpenGL framework for this in build.zig) plus ONE-SHOT draw
  probes: the first plain sprite draw (the known-working control - fires on
  slots/health bars in-game) and the first 9-slice panel draw (full draw
  state: texture, tint, destination, all nine pieces) + the render-target
  pixel readback on the frame a probe armed. Activation is RUNTIME:
  dev-mode builds default active, and the `--diagnostics` CLI flag turns
  it on in ANY build - plain release included (the binary that exhibits
  a bug produces its own data). Purpose: hardware troubleshooting without
  a Terminal (the mac bring-up; future player bug reports). Extend by
  adding a probe site + a `Diagnostics.record*` section; never let a
  diagnostics write surface as a crash (best-effort `catch return` on
  every write). Settled design: DESIGN → Platform Seam → Diagnostics.
  `-fsanitize=undefined` stays on regardless (raylib's C objects reference
  UBSan symbols). The sdf_atlas_generator also builds in Debug (not
  ReleaseFast) for faster clean builds; the SDF generation run is a few
  seconds slower but only runs once per clean build.
- The BINDING ships in `data/default_settings.txt` regardless (so the
  settings file stays the source of truth and a future binding-UI sees one
  set). The gate is at the HANDLER site (`if (build_info.dev_mode and ...)`),
  so in a non-dev build the binding parses + maps to a `PlayerInput` flag but
  the flag is never consumed - a no-op. `translateInput` stays build-agnostic
  (pure binding→action); policy lives in the consumption layer.
- `skip_level` (ctrl+Enter): an idle input (`IdleInput.skip_level`) handled
  in `handleIdleInput`. Pushes `end_level` with the default continuation -
  the normal next-level / mission-end cascade (same path the options-menu
  exit uses). Level-only (`current.screen == .level`); `handleIdleInput`
  only runs with an empty stack + no active wait, so it never interleaves
  with a draining enemy turn. Replay-safe by construction (a normal recorded
  event). See DESIGN → Input (hybrid precedence) for why ctrl+Enter doesn't
  also fire the plain-Enter `confirm`/`dismiss_error` bindings.
- **Doc-symbol staleness checker** (`scripts/doc_symbol_check.sh`): every
  backticked dot-path in AGENTS/DESIGN/TODO checked against the source tree -
  STALE (member name in no .zig file) + MOVED (member exists but not in the
  file the doc names - the recorded drift class). Advisory by default,
  `--strict` for a gate. Convention it settles: TODO prose naming a
  NOT-YET-LANDED symbol uses the bare name - a backticked dot-path is the
  checker's "exists today" signal. DONE.md is not scanned (history
  legitimately names dead symbols).
- **Unused-pub report** (`scripts/unused_pub_report.sh`): the machine-walked
  minimize-pub check - walks pub fn/var + typed consts under src/ (raylib
  seam excluded), reports DEAD (deletion candidates - declaration is the
  only occurrence), UNUSED (de-pub candidates - internal-only), TEST-ONLY
  (keep pub + note why). Run it when touching pub surface; the findings
  list informs, each de-pub/delete is a per-symbol decision. Known blind
  spots (types consumed unnamed, namespace contracts) are documented in
  the script header.

## Key Files

- `src/main.zig` - platform-agnostic composition root: the uncapped game
  loop (`gameLoop`/`run`), the per-iteration `update` step that ties input +
  event processing together, and the round-trip reconstruction test. Config
  loading lives in `session_setup.zig` (raylib-free).
- `src/session_setup.zig` - session startup: loading all config (settings,
  color themes, weapon types, salvage tables, tips) + `SessionSetup`/
  `createSessionSetup`/`fixupPointers`/`freeSessionSetup` (the web re-boot's
  teardown: the tracked startup memory `StartupMemory` + the history deinit)
  + `FrameState`. The entry files (`native.zig`/`web.zig`) call
  `createSessionSetup` then hand the result to `main.run`/`main.frame`.
- `src/test_harness.zig` - reusable harness for `processEvent` handler tests
  (`Harness.init` + `newHistory` + `runToIdle`); test build only.
- `src/event_handlers.zig` - the thin `processEvent` dispatch: pop +
  record/replay bookkeeping, the start_level/start_hub checkpoint policy,
  the editor arm's cache-needing inline cases, and the routing to the
  category handlers. (The round-trip reconstruction test lives in
  `main.zig`.)
- `src/handlers/meta.zig` - `handleMetaEvent` (the `.meta_event` arm):
  session flow - menus, saves, campaign/hub/mission/level lifecycle,
  editor framing, waits.
- `src/handlers/level.zig` - `handleLevelEvent`/`handleSubLevelEvent`
  (the `.level_event`/`.sub_level_event` arms): turn flow + combat
  primitives, enemy AI, anim/pacing constants.
- `src/event_push.zig` - the event-stack push utilities (`pushEvents`/
  `pushPlayerSkillUse`/`pushPlayerAction`, the two-sided funnel gate: the
  input-side compile-time gate + the machinery-side runtime refusal of
  player orchestrators) shared by the handlers, input_handlers, main.zig,
  and the tests.
- `src/editor/planning.zig` - the pure editor click planners
  (`planEditor*Actions`, one per tool) + editor selection algebra, shared by
  the editor handlers and the input-side no-op gate
  (see DESIGN → Level Editor → Active-tool model).
- `src/editor/handlers.zig` - `handleEditorEvent` (the `.editor_event`
  arm's state transform, minus the cache-needing framing events handled
  inline in the dispatch) + the editor session helpers (playtest data,
  player import, palette defaults, fresh-mission open, decoration
  registry) + selection-mutation + template/layer edit helpers.
- `src/handlers/shared.zig` - cross-category handler helpers (entity
  accessors, the recoverable reconstruction-read failure, config-key
  validation + warning surfacing, campaign load, gameplay start batch,
  move-highlight refresh + prepared-skill cancel).
- `src/handlers/player_input.zig` - `handlePlayerInputEvent`, the
  `.player_input_event` arm (player-initiated orchestrator actions).
- `src/handlers/player.zig` - the `.player_event` + `.super_event` arms
  (player verbs, entity↔PlayerData sync) + gear/salvage helpers + clone
  harvest math.
- `src/input_handlers.zig` - input consumption: `handleAnytimeInput`,
  `handleIdleInput`, `resolveTileCursor`, the text-field commit sites, the
  keybind-edit mutation machinery (`applyKeybindEdit`/`removeKeybindBinding`/
  `rebuildInputBindings`), the per-action sound choke point
  (`dispatchFiredActionSounds`), and session-log dev tooling (dumpEventLog,
  build-version warn, timestamp formatter).
- `src/input_gestures.zig` - pointer gesture resolution: the drag
  lifecycle + click intents, camera pan, settings sliders, right-click
  inspect, and the editor viewport gestures (right-click delete, marquee,
  selection move drag).
- `src/editor/mission_io.zig` - editor mission save/export/import (uuid
  resolution, stem-namespace normalization + the referenced-art carry on
  save, STORE zip bundling, the web import marker poll) + the
  mission list/sprite rescans + the validation-replay write
  (`writeValidationReplay`, the one handler-owned side effect - the
  end_validation success path calls it gated `!replaying`).
- `src/campaign_editor/` - the campaign editor's module family (the
  src/editor/ sibling): `handlers.zig` (the open/close framing + the
  fresh-campaign default + the drill-in opens (`openHubEditor` +
  `openMissionEditorHandoff`, the slice-5 mission hand-off)) + `hub_handlers.zig` (the hub editor drill-in's
  HubEditorEvent arms - copy-on-write over the hub list, writing
  through into the authored grid) + `load.zig` (the INVERSE PROJECTION -
  campaign.txt v5 (the Missions edge table) + every hub.txt + the mission
  table into the authored CampaignEditor graph; the open-from-dir path of
  `open_campaign_editor`)
  + `io.zig` (the import copy + the save orchestration incl. the
  official-origin fork rule - see DESIGN → Campaigns & the Campaign
  Editor → The editor save model; the hand-off save's identity seam
  `campaignMissionSaveTarget` + the campaign export/import zip
  round trip) + the file-level Validate
  (`validateSavedCampaign` - the save-first, certify-the-saved-files
  contract).
  The state type is `types.CampaignEditor` (the parallel-editor settle).
- `src/view.zig` - `view()` (builds ViewState each frame from GameState +
  SessionState + the per-frame arena) + world drawable builders (tiles,
  overlays, entities, decoration pieces, ground items, flag poles, occlusion
  insets, health bars) + camera math (computeCamera, tileToScreen) +
  sprite/flag frame/pivot constants.
- `src/native.zig` - native exe entry (raylib); `src/web.zig` - web (emscripten)
  exe entry (the in-memory persistent mount + emscripten main-loop driver +
  the Import Game re-boot + the web audio queue watchdog - see DESIGN →
  Platform Seam → Web audio onset latency - + the web console channel's
  wiring: the marker poll, the feeder call, the mailbox delivery, the JS
  shims - see DESIGN → Input → Console input → Web console seam);
  `src/raylib/backend.zig` - the raylib platform backend (window/clock/
  render target/render driver, the duck-typed `RaylibBackend` interface) +
  `src/raylib/input_poll.zig` (the key/mouse mapping tables + the per-frame
  edge/position/char-queue read) + `src/raylib/audio.zig` (the layered-cue
  sound caches + the ambient-music intensity stack) +
  `src/raylib/textures.zig` (the lazy sprite caches + outline/inset mask
  generation + opaque-bounds scans) + `src/raylib/text.zig` (the SDF
  text-outline pipeline + text drawing; the codepoint source is
  `src/font_codepoints.zig`, the cmap reader both the build-time atlas
  generator and the contract tests use) +
  `src/raylib/conversions.zig` (shared Color/rect raylib conversions) +
  `src/browser_url.zig` (the upstream-repo link click: web opens a new
  tab via the emscripten seam - `window.open` with `'_blank'`, spec-
  guaranteed never to navigate the game tab; native queues a clipboard
  copy on SessionState that frame() drains to the backend's raylib
  clipboard; the URL is the `origin` remote derived at build time -
  build.zig computeRepoUrl) +
  `src/raylib/diagnostics.zig` (the GL-gathering probe sites for the
  diagnostics log - see Dev Tools; the type is raylib-free
  `src/diagnostics.zig`) + `src/raylib/evdev_guard.zig` (the interposed
  `open`/`open64` - the evdev joystick-claim guard, the bundled-GLFW
  media-key crash fix; classifier half is the raylib-free
  `src/evdev_guard.zig`; DESIGN → Platform Seam → Evdev joystick-claim
  guard) + `src/raylib/draw.zig` (the world +
  UI element drawing passes). The ONLY directory whose files import raylib;
  the test-root scan skips it wholesale (see DESIGN → Platform Seam)
- `src/state.zig` - GameState, GameStateHistory (+ SessionState, undo/redo/
  replay timeline: recordEvent/discardFutureTimeline/replayTo/
  reconstructFromEventLog/validatePlayerAction, + the debounced settings
  persistence: PendingWrite/writeSettingsToFile/markSettingsDirty), Screen,
  + `deinit` (the teardown's history free - see DESIGN → File System & IO →
  Web storage model)
- `src/types.zig` - all game data types, Entity with getEffective* methods
- `src/events.zig` - event hierarchy (Meta, Super, Player, Level, SubLevel,
  Editor, PlayerInput, ReplayViewer categories)
- `src/parser.zig` - generic config-file format layer: `Section`/
  `EntryGroup`/`KeyValuePair` types, `parseConfigFile` (the per-format
  section-header grammar - the expected-headers parameter is both grammar
  and validation) + the `*_sections` lists, `validateFileFormatVersion`/
  `validateKeys`, value coercion (`asU32`/`asBool`/`asColor`/`parseEnum`),
  `findSection`/`findValue`, and the shared `file_format_version`
  constants. The format layer the other three build on.
- `src/loaders.zig` - game-content loaders (config sections → typed
  `types.*`): `loadLevel`/`loadHub`/`loadMission`/`loadCampaign`/
  `loadPlayerSave`/`loadSettings`/`loadWeaponTypeDefinition`/
  `loadColorThemeDefinitions`/`loadSalvageDefinitions`/`loadDecorationRegistry`/
  `loadPlayerLoadout`/`loadUpgradeModel`, decoration footprint/anchor validation,
  editor dedup
  (`buildEditorMission`)/instantiation (`instantiateEditorLevel`), the
  `free*`/`clone*`/equality helpers, balance bounds (`boundedU32`/`max_*`),
  custom-sprite PNG dim resolution.
- `src/writers.zig` - save/settings writers (typed objects → config text):
  `writePlayerSave`/`writeSettings`/`writePlayerSaveToFile`. The inverse of
  `loaders.zig`.
- `src/upgrade.zig` - the cost-curve upgrade price model (the shared
  10-slot curve, the per-capacity rung slicing, the per-stat multiplier,
  the salvage-ratio split): pure integer/rational math over the
  history-resident `types.UpgradeModel`. See DESIGN → Gear Upgrading.
- `src/console.zig` - the console input channel (native stdin + the web
  JS seam - see DESIGN → Input → Console input): the command parser, the
  SPSC reader→game queue, the per-frame command drain + PlatformInput
  merge, the applyAction fold, the dump routing, and the web halves (the
  output sink + the no-spin line feeder). Raylib-free.
- `src/dump_walker.zig` - `dump <path>` reflection over the live object
  graph: a path is a Zig member-access expression (fields, union tags,
  indexes) evaluated read-only against the FrameState root. Never follows
  pointers, never calls methods - see DESIGN → Input → Console input →
  dump paths for the safety invariants + rendering rules.
- `src/session_log_bundle.zig` - the session-log BUNDLE (the folder
  artifact: session_log.txt + a ReconstructionCache manifest + `content/`
  byte copies of every reconstruction read; writer via FileSource, loader via
  std.Io.Dir with per-copy sha256 verification). See DESIGN → Logging &
  Replay → Session-log bundle.
- `src/session_log.zig` - session-log serializer/deserializer
  (`writeEventLog`/`loadEventLog`/`SessionLog`, comptime-generic over the
  `Event` union) + the shared session-log timestamp formatter. See
  DESIGN → Logging & Replay.
- `src/validation_replay.zig` - the validation-replay artifact's pure
  machinery: structural loader + turn derivation + medal targets + the
  personal-best overwrite decision. See DESIGN → Custom Missions & Online
  Services → Validation replay.
- `src/functions.zig` - pathfinding (A*), chebyshevDistance, helpers
- `src/ui.zig` - the facade: re-exports every pub symbol of `src/ui/` so
  consumers keep `ui.X` (see DESIGN → UI Framework)
- `src/ui/element.zig` - the UiElement union + variants, Rect algebra
  (Row/Grid), layout constants, FontMetrics, hit-testing, wrapRow
- `src/ui/state.zig` - UiState (classes 2-4 of the UI state classification - see DESIGN → UI Framework → UI state classification) + drag/click/marquee types; the class-1 surface state lives on GameState (`types.UiSurfaceState` + `Editor.picker`)
- `src/ui/text_input.zig` - the text-field widget core + routing
- `src/ui/keybind_edit.zig` - the keybinds tab's edit state machine (listening/
  picker/pending) + the translateInput capture seam (`routeKeybindCapture`) -
  see DESIGN → UI Framework → Settings screen
- `src/ui/tooltip.zig` - tooltip placement + content builders
- `src/ui/emit.zig` - shared builder primitives (buttons/headers/number
  labels, sprite-id resolution, material icons)
- `src/ui/editor_shell.zig` - the editor's always-present structural UI:
  the tool palette (bottom bar), level tabs, Test/Validate primary
  actions, palette group math
- `src/ui/editor_inspector.zig` - buildEditorInspectorPanel +
  buildEditorMetadataSidebar, the inspector target inference, the field
  emitters, textEditPressProceeds
- `src/ui/editor_pickers.zig` - the centered pickers (skill / sprite /
  theme / footprint editor) + the official sprite tables
- `src/ui/bottom_bar.zig` - the in-game bottom bar
- `src/ui/panels.zig` - in-game middle panels (inventory/gear/skills/
  entity inspect/vendor/custom missions) + slot-content support
- `src/ui/screens.zig` - error popup, top bar, mission complete/fail
- `src/ui/options_menu.zig` + `src/ui/main_menu.zig` - the options-menu
  overlay + the title screen (one surface per file, the siblings'
  granularity - the split of the six-surface menus.zig)
- `src/ui/browsers.zig` - the load-save browser, the editor browser
  (mission list tab), + the campaign browser (the world map's picker):
  one row/scrollback machinery (the generic `buildListBrowserContent` +
  the shared `emitRowWindow` the custom-missions middle panel also
  rides), N surfaces; the shared scrollbar emitter lives in emit.zig
- `src/ui/world_map.zig` - the world-map overlay's surface (the
  campaign graph's read-side mirror: background, hub icons, bezier
  edges, the top-left campaign button that opens the campaign browser)
- `src/ui/campaign_geometry.zig` - the shared campaign-map geometry
  (`mapToScreen` + `deriveEdgeGeometry`'s three edge-shape classes + the
  view constants) - the ONE implementation behind "one data model, two
  renderers" (buildWorldMap + the campaign editor's view)
- `src/ui/campaign_editor.zig` - the campaign editor's map view (the
  static slice-3b render of the authored graph; the mission-geometry
  resolution - endpoint classes, ghost fallbacks, auto-spread, orphan
  ghosting - feeds campaign_geometry)
- `src/ui/hub_editor.zig` - the hub editor drill-in's structural UI
  (the world-map return button; the palette/inspector/metadata mirror
  their src/ui/ siblings as the editing slices land). The world scene
  is view.zig's `buildHubEditorScene`
- `src/ui/credits.zig` + `src/ui/tips.zig` - the credits screen + the
  tips overlay
- `src/ui/settings.zig` - the settings screen (two tabs: controls + the
  keybinds tab's rebinding list - see keybind_edit.zig)
- `src/input.zig` - input pipeline, translateInput, bindings
- `src/combat_log.zig` - combat-log projection (projectCombatLog + combatLogTier)
- `src/file_source.zig` - unified file I/O (FileSource: embedded map +
  persistent dir + future VFS; the web seams: browser download/upload JS,
  the game import marker + staging temp, the artifact-name listing
  exclusion set; see DESIGN → File System & IO)
- `src/game_zip.zig` - the game-folder zip round trip (Export Game's
  writer + Import Game's overlay machinery + marker poll - see DESIGN →
  File System & IO → Web storage model)
- `src/content_hash.zig` - mission content identity (the challenge hash
  over the artifact set minus records - configs + the mission folder's PNGs;
  see DESIGN → Custom Missions & Online Services → Content identity for the
  artifact-scope rule + the two-axis doctrine). The whole-artifact version
  hash lands with the server seam.
- `src/crash_dump.zig` - custom panic namespace installed in both entry files;
  dumps the live session as a session-log bundle to `crashes/crash_*/`
  before `@trap`. See
  DESIGN → Error Handling → Crash dump.
- `src/diagnostics.zig` - the raylib-free diagnostics type (buffer + section
  one-shot policy + end-of-frame flush scheduling), runtime-gated by the
  `--diagnostics` CLI flag (dev-mode default). See DESIGN → Platform Seam →
  Diagnostics.
- `src/deep_copy.zig` - comptime-generic `deepCopy`/`deepEqual`/
  `firstDiffField` over GameState + Event; `deepEqual` backs replay
  verification (`verifyReplayMatch`). See DESIGN → Determinism & Tiebreaking.
- `src/tween.zig` - pure easing fns (`easeOutCubic`); read by `view()` for
  one-shot anim interpolation. See DESIGN → Animation.
- `src/skill.zig` - the Skill interface (Skill struct, AiOption, the
  ai_options_fn signature + the pass-scoped EvalFrame, deals_damage +
  self_centered flags). See DESIGN → Architecture (AI rating scale + AI
  cast selection)
- `src/skill_helpers.zig` - skill building blocks (targeting/lookup helpers
  shared by most skill recipes) + the enhancement-enchantment machinery
  (`bestCastsWithVirtualEffect` + `simDifferentialGain`). See DESIGN →
  Architecture (AI rating scale, the virtual-effect sim differential)
- `src/ai_threat.zig` - AI range/threat math (shared by the enemy AI and
  defensive skills' rating fns). See DESIGN → Architecture (AI threat model)
- `src/ai_select.zig` - the ONE enemy cast-selection algorithm
  (`bestCasts` + `optionsFor`, the pass-scoped `EvalFrame` memoization +
  cycle guard) shared by `enemy_turn_attack` and enhancement
  enchantments' ratings. See DESIGN → Architecture (AI rating scale + AI
  cast selection)
- `src/ai_movement.zig` - AI movement-mode selection (how a non-player
  entity moves each turn). See DESIGN → Architecture (AI movement modes)
- `src/effect.zig` - the Effect interface with 18 callbacks (interception +
  on-effect/turn/attack hooks + outgoing/incoming pairs for damage/stun/effect/
  knockback/collision + onRetreat + onOpponentDeath)
- `src/skills/` - one file per skill (every file in the directory is a
  skill; the SkillId scan in build.zig assumes exactly that)
- `src/effects/` - one file per effect (same convention as src/skills/)

## Subsystem Map

One line per subsystem, pointing into DESIGN.md (settled design) and the key
source file(s). Read DESIGN → <section> when a task touches that subsystem.
Working rules (build/test/commit, code style, Zig gotchas, config format)
stay here in AGENTS; this map is the seam between the two.

- **Platform seam (raylib)** - DESIGN → Platform Seam (raylib): native/web
  driver split, budget-driven drain, render gating, letterbox, two-camera
  model, camera pan, render target resolution, SDF text outline, allocator
  rule for emscripten, web audio onset latency watchdog. Key:
  `src/raylib/` (backend.zig), `native.zig`, `web.zig`, `transient_allocator.zig`,
  `tools/sdf_atlas_generator.zig`.
- **Audio** - DESIGN → Audio: sound as side effect, sfx queue + looping music
  stream, button press/release model, backend cache + init-order gotchas.
- **Animation** - DESIGN → Animation: looping vs one-shot anims, the
  replay-purity invariant (clock read in `frame()` only), animation clock,
  frame rate.
- **Replay & side effects** - DESIGN → Replay & Side Effects: pure state
  transforms in handlers, side effects gated `!replaying`, transient state
  off GameState, undo mid-drain.
- **Versioning** - DESIGN → Versioning: `game_version` (advisory) vs
  `file_format_version` (hard gate); per-type constants in parser.zig.
- **Logging & replay** - DESIGN → Logging & Replay: one log
  (`event_history`), session dump, combat-log projection, reconstruction.
- **Determinism & tiebreaking** - DESIGN → Determinism & Tiebreaking:
  natural-stack replay verification, player-action legality validation,
  explicit tiebreak conventions.
- **Input** - DESIGN → Input: modifier-subset binding match, engine-owned
  key repeat, settings persistence + binding overlay, debounced writes,
  console input (the scripted input channel - native stdin + the web JS
  seam, the web build's driving surface). Key: `src/input.zig`,
  `src/console.zig` (the shared pipeline), `src/native.zig` (reader
  thread) + `src/web.zig` (shims + feeder) at the platform seams.
- **Error handling** - DESIGN → Error Handling: unrecoverable vs
  recoverable, the popup surface, three recoverable contexts, B-simple
  recording, crash dump.
- **File system & IO** - DESIGN → File System & IO: single-file exe,
  FileSource (VFS/persistent/embedded), embedding, persistent path, raylib
  seam, settings ownership, reconstruction cache, web session-scoped
  storage (an in-memory persistent mount, no browser storage, +
  Import/Export Game).
- **Custom missions & online services** - DESIGN → Custom Missions & Online
  Services: dreams, browser, content identity/hash, balance bounds, turn
  counters + author medals, auth/server seam.
- **Campaigns & the campaign editor** - DESIGN → Campaigns & the Campaign
  Editor: the hub/mission graph model (missions as unique hub→hub edges),
  campaign/hub/mission file formats, NPC = type + position, discovery +
  travel, the world-map mirror, the campaign view + hub drill-in + mission
  hand-off. Design settled, NOT YET BUILT - slices + open questions in
  TODO → Level Editor → campaign editor.
- **Clones (clone system)** - DESIGN → Clones: mission-completion material
  harvesting, the pickup accumulator, clone keying + overwrite rule.
  Key: `src/handlers/level.zig` (end_level completion flow),
  `src/handlers/player.zig` (clone harvest math).
- **Gear upgrading** - DESIGN → Gear Upgrading: the upgrade economy
  (clone-derived income model as the audit reference, the two anchors as
  tuning targets, the shared doubling cost curve sliced per stat
  capacity, the per-stat multiplier dial, drops-as-pre-bought-rungs), the
  hub vendor panel. Builds on DESIGN → Clones; implementation
  underway (TODO → Gear Upgrading). Key: `src/upgrade.zig`.
- **Post-game rewards & cosmetics** - DESIGN → Post-game Rewards &
  Cosmetics: the post-campaign material sink - central-hub decoration
  customization (buy-once-place-freely), weapon skins (per-type registry,
  item-flag unlocks incl. custom-mission-shipped art), the static tier
  price ladder, the saturating material-add guard. Low priority (TODO →
  Post-game Rewards & Cosmetics).
- **Architecture** - DESIGN → Architecture: Elm-like update/view, event
  stack, generic verbs vs skill recipes, orchestrator convention, arenas,
  PlayerData/Entity sync, level editor.
- **Decorations & footprint** - DESIGN → Decorations & Footprint: multi-tile
  props, footprint vs overhang, per-bbox-tile split + sort assignment,
  color, multi-sprite layers.
- **Entity & UI coloring** - DESIGN → Entity & UI Coloring: team gradients,
  entity color_index + layers, weapon/health-bar coloring, fixed UI palette.
- **Memory & budget** - DESIGN → Memory & Budget: arena backing, history
  residency, level caps, safety ceiling, asset-memory levers.
- **UI framework** - DESIGN → UI Framework: ViewState, flat UiElement list,
  Rect algebra, builders, text coloring + measurement seam.
- **Testing** - DESIGN → Testing: the four bug classes, tier conventions
  (inline pure-fn tests / handler drain tests via the harness / skill
  contracts / UI structure tests), assertion patterns (derived
  expectations, exhaustiveness properties, awkward values), deletion
  policy, the rejected coverage matrix. Working mechanics (test.sh,
  discovery, arena blind spots) stay in AGENTS → Build & Test. Key:
  `src/test_harness.zig`, `src/handler_tests_*.zig`, `src/skill_tests.zig`.
