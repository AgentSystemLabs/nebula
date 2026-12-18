# Dev helpers for working from a checkout. (End users install via install.sh.)
#
# Ways to run code you just wrote:
#   make dev      isolated instance — own daemon, own data; your real sessions untouched
#                 (first run copies your real projects, worktrees and settings in,
#                 so it looks like yours — `make dev-reset` re-copies)
#   make browser  the same isolated instance, served into a browser tab via ttyd
#   make dev-watch  `make dev` that rebuilds on every save and relaunches the TUI in
#                 place onto the new build; dev sessions keep running through it
#   make dev-attach  a second TUI on the instance one of those already has up, from
#                 another terminal or an ssh login; builds and reloads nothing
#
# Quitting any of them leaves the dev daemon and its sessions running, as quitting
# a real nebula does, and the next run moves that daemon onto its own build.
# `make dev-stop` is what ends it. One run per checkout at a time: a second refuses.
#
# Each checkout gets its own instance, keyed to its path, so the main clone and
# every worktree can run at once without sharing a daemon, a DB, or a port.
# `make dev-ls` shows them all.
#   make install  put it in ~/.cargo/bin for real use (then `make kill` to cut over)
#   make cycle    install + kill + prune + dev in one go — the re-runnable full cutover
#   make prune    drop stale build artifacts (every hash of a crate but the newest KEEP
#                 and whatever those still depend on)

PREFIX      ?= $(HOME)/.cargo/bin
RELEASE_BIN := target/release/nebula
DEBUG_BIN   := target/debug/nebula

# The dev instance is a second, complete nebula: its own socket, DB, and
# settings — and one *per checkout*, so the main clone and every worktree can
# run at the same time. Sharing them is worse than a port clash: two checkouts
# on one runtime dir means the second TUI silently attaches to the first's
# daemon and you drive the other checkout's binary, while `dev-prep` below
# SIGTERMs whichever daemon got there first.
#
# The slot is the checkout's directory name plus a hash of its absolute path,
# so two worktrees with the same name in different repos still separate. The
# runtime dir takes the hash alone — it holds a unix socket, and SUN_LEN (104
# bytes on macOS) is not a budget a long worktree name should be spending.
DEV_SLOT    := $(shell printf '%s' '$(CURDIR)' | shasum | cut -c1-8)
DEV_RUNTIME := /tmp/nebula-dev-$(DEV_SLOT)
DEV_DATA    := $(HOME)/.nebula-dev/$(notdir $(CURDIR))-$(DEV_SLOT)
# `make dev SEED=0` skips the first-run copy and starts the dev instance empty.
SEED ?= 1
# `make prune KEEP=1` keeps only the newest build of every crate (default 3: the
# `cargo build`, `cargo test` and `cargo check` variants all stay warm).
KEEP ?= 3
# `make dev AGENT=/bin/cat` stubs agents out, so nothing spawns a real claude —
# including the warm-slot prewarm, which launches one before you create any
# agent at all. Unset (the default) means real agents, exactly like production.
AGENT ?=
# Left empty on purpose: `nebula browser` then takes 7681 when it is free and
# a free port otherwise, printing which — so a `make browser` per checkout all
# serve at once. `make browser PORT=8080` pins it (and fails if 8080 is taken,
# which is what you want when you have an ssh tunnel pointed at it).
PORT ?=

# Every dev-instance run goes through this: its own socket dir and its own DB,
# so nothing here can touch the real daemon's state.
DEV_ENV = NEBULA_RUNTIME_DIR=$(DEV_RUNTIME) NEBULA_DATA_DIR=$(DEV_DATA) \
	$(if $(AGENT),NEBULA_AGENT_CMD=$(AGENT))
# The pid of the shell whose run (`dev`, `dev-watch`, `browser`) has the dev
# TUI up, so a second run from this checkout refuses instead of reloading the
# daemon out from under it. In the data dir rather than the runtime dir:
# macOS's tmp cleaner would take it from a run left up for three days.
DEV_RUN = $(DEV_DATA)/dev-run.pid
# Move a running dev daemon onto this build with its sessions; with none up,
# `reload` does nothing.
DEV_RELOAD = $(DEV_ENV) $(DEBUG_BIN) reload >/dev/null || { \
	echo 'the dev daemon is still on its old build, sessions and all. `make dev-stop` stops it and them (`nebula kill` would stop your real daemon), then run this again.' >&2; \
	exit 1; }
# A run leaves its daemon up when it ends, and the next run moves it onto its
# build. A stub run is the exception and stops the daemon on its way in and
# out: a reloaded daemon keeps the environment it was spawned with, so a stub
# daemon left up would hand the stub to every later run's agents.
DEV_STOP_STUB = $(if $(AGENT),@$(MAKE) --no-print-directory dev-stop)

.DEFAULT_GOAL := help
.PHONY: help dev dev-watch dev-attach browser dev-prep dev-seed dev-reset dev-ls dev-stop build install kill prune cycle check fmt lint test ci clean shot perf

help: ## Show this help
	@grep -hE '^[a-z][a-z-]*:.*?## ' $(MAKEFILE_LIST) \
		| awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-11s\033[0m %s\n", $$1, $$2}'

# --- running your changes ----------------------------------------------------

dev: dev-prep ## Run the latest code in an isolated instance (own daemon + data)
	@echo "dev instance [$(notdir $(CURDIR))] → runtime $(DEV_RUNTIME), data $(DEV_DATA)"
	-@echo $$$$ >$(DEV_RUN); $(DEV_ENV) $(DEBUG_BIN); rm -f $(DEV_RUN)
	$(DEV_STOP_STUB)

# The watcher (scripts/dev-watch.sh) rebuilds on each save and reports to
# a status file the TUI polls; on `ready` the TUI execs the new binary over
# itself, same window, same alternate screen, selection restored. A change
# outside nebula-tui/nebula-fuzzy also moves the dev daemon onto the new
# binary with `nebula reload` first, sessions kept. The TUI owns the
# terminal, so the watcher's build output goes to dev-watch.log; a failed
# build flashes its first error in the TUI and leaves it running.
dev-watch: dev-prep ## `make dev` that rebuilds on save and relaunches the TUI onto it
	@echo "dev instance [$(notdir $(CURDIR))] → runtime $(DEV_RUNTIME), data $(DEV_DATA)"
	@echo "watching sources; build log: $(DEV_RUNTIME)/dev-watch.log"
	@mkdir -p -m 700 $(DEV_RUNTIME) && rm -f $(DEV_RUNTIME)/dev-watch.status
	-@echo $$$$ >$(DEV_RUN); \
		$(DEV_ENV) scripts/dev-watch.sh $(DEV_RUNTIME)/dev-watch.status $(DEV_RUNTIME)/dev-watch.log & \
		watcher=$$!; \
		$(DEV_ENV) NEBULA_DEV_WATCH=$(DEV_RUNTIME)/dev-watch.status $(DEBUG_BIN); \
		kill $$watcher 2>/dev/null; \
		rm -f $(DEV_RUN)
	$(DEV_STOP_STUB)

# A second client of the dev daemon that is already up, for another terminal
# or an ssh login. It skips dev-prep on purpose: no build, no reload, no run
# pid, so the run that owns the instance is left alone. With no daemon up it
# refuses, since the TUI would otherwise start one behind that run's back. A
# daemon reload (dev-watch after a save outside the TUI crates) drops this
# TUI; run it again to get back in.
dev-attach: ## Open a second TUI on this checkout's running dev instance
	@ps -p "$$(cat $(DEV_RUNTIME)/daemon.pid 2>/dev/null)" -o command= 2>/dev/null | grep -q 'nebula daemon' || { \
		echo "this checkout's dev instance is not up: start it with \`make dev\` or \`make dev-watch\`" >&2; exit 1; }
	@$(DEV_ENV) $(DEBUG_BIN)

# `nebula browser` shells out to ttyd and serves *this* binary
# (`current_exe`, not whatever `nebula` is on PATH), so the tab gets the build
# below rather than the installed release. ttyd hands its environment to the
# command it runs, so $(DEV_ENV) reaches the TUI in the tab and the browser
# instance stays as isolated as `make dev`. Needs ttyd on PATH — the binary
# says how to install it if it is missing. Ctrl+C here stops ttyd.
browser: dev-prep ## Serve the latest code into a browser tab via ttyd (PORT= to pin)
	@echo "dev instance → runtime $(DEV_RUNTIME), data $(DEV_DATA)"
	-@echo $$$$ >$(DEV_RUN); $(DEV_ENV) $(DEBUG_BIN) browser $(if $(PORT),--port $(PORT)); rm -f $(DEV_RUN)
	$(DEV_STOP_STUB)

# Refuse a second run, build, move the daemon onto the build, and seed:
# everything `dev`, `dev-watch` and `browser` need before they can hand the
# terminal over.
dev-prep:
	@# A second run would reload the daemon out from under the first, whose
	@# TUI has no way back onto the socket it lost. The pid only counts while
	@# it is still the shell that wrote it there.
	@pid=$$(cat $(DEV_RUN) 2>/dev/null); \
	if [ -n "$$pid" ] && ps -ww -p "$$pid" -o command= 2>/dev/null | grep -qF '$(DEV_RUN)'; then \
		echo "this checkout's dev instance is already up (pid $$pid): use that one, or quit it first" >&2; \
		exit 1; \
	fi
	@mkdir -p $(DEV_DATA)
	cargo build
	@# Load-bearing: on macOS the first exec of a freshly relinked binary
	@# pays for signature validation and can stall for seconds. Paying it here
	@# keeps the daemon spawn inside the TUI's 3s connect deadline
	@# (nebula-tui/src/ipc.rs) instead of failing with "daemon did not come up".
	@$(DEBUG_BIN) --version >/dev/null
	@# Also load-bearing: a dev daemon an earlier run left up is still
	@# executing the OLD code, and connecting to it is precisely how "I
	@# rebuilt and my change isn't there" happens. So move it onto the binary
	@# above with its sessions. A stub run stops it instead (DEV_STOP_STUB).
	@# The MAKE variable stays inside DEV_STOP_STUB: a recipe line that
	@# names it runs even under `make -n`.
	$(DEV_STOP_STUB)
	@$(if $(AGENT),:,$(DEV_RELOAD))
	@$(if $(filter 0,$(SEED)),true,$(MAKE) --no-print-directory dev-seed)

# A blank dev instance is useless for eyeballing a change — you'd re-add every
# project by hand first. So the first `make dev` snapshots the real DB and
# settings, minus `agents` and `terminals`: those rows are the live sessions
# the real daemon owns, and the dev daemon must not resume them. `.backup`
# reads the WAL, so the copy is consistent even with the real daemon running.
# The real dir is where `directories::ProjectDirs::from("dev","nebula","nebula")`
# puts it (nebula-core/src/paths.rs); keep the two in step.
dev-seed: ## Copy real projects/settings into the dev instance (only if it has no DB yet)
	@[ ! -e $(DEV_DATA)/nebula.db ] || exit 0; \
	case "$$(uname -s)" in \
		Darwin) real="$$HOME/Library/Application Support/dev.nebula.nebula";; \
		*)      real="$${XDG_DATA_HOME:-$$HOME/.local/share}/nebula";; \
	esac; \
	if [ ! -f "$$real/nebula.db" ]; then \
		echo "no real nebula data at $$real — dev instance starts empty"; exit 0; fi; \
	if ! command -v sqlite3 >/dev/null 2>&1; then \
		echo "sqlite3 not on PATH — dev instance starts empty"; exit 0; fi; \
	mkdir -p $(DEV_DATA); \
	sqlite3 "$$real/nebula.db" ".backup '$(DEV_DATA)/nebula.db'"; \
	sqlite3 $(DEV_DATA)/nebula.db "DELETE FROM agents; DELETE FROM terminals;"; \
	for f in config.json config.local.json reviewed.json; do \
		if [ -f "$$real/$$f" ]; then cp "$$real/$$f" $(DEV_DATA)/; fi; \
	done; \
	echo "seeded dev instance from $$real (projects, worktrees, settings — no sessions)"

dev-reset: dev-stop ## Wipe this checkout's dev data; the next `make dev` re-seeds it
	rm -rf $(DEV_DATA)

# The SCREENSHOT HARNESS: an isolated nebula against a demo repo, a stand-in `gh`, a private tmux,
# captured to design-screenshots/<scene>.{txt,ansi,png}. `KEYS="Tab j"` walks somewhere first;
# scenes live in scripts/shot/scenes/. Needs tmux; Pillow is installed into a venv on first run.
shot: ## Screenshot the debug TUI with demo data (SCENE=open-prs KEYS="…")
	scripts/shot/shot.sh $(SCENE)

# The LATENCY HARNESS: the same isolation as `make shot`, against a clone of this repository, with the
# INPUT LATENCY PROBE on (NEBULA_PERF_LOG). Drives scripts/perf/scenario.steps — every view, modal and
# verb — and prints per step how long the key held the loop, how long it waited for its frame, how long
# the screen took to settle, and the TUI's and daemon's peak RSS. `make perf BIN=target/release/nebula`
# measures the release build; `python3 scripts/perf/report.py BEFORE AFTER` compares two runs.
perf: ## Measure input latency per action in the debug TUI (BIN=… OUT=… PERF_DUMP=1)
	cargo build -q
	scripts/perf/run.sh

# Slots accumulate: a worktree you deleted leaves its DB behind under
# ~/.nebula-dev. This lists every one with its daemon's state, so you can see
# what is still running and `rm -rf` what is not.
dev-ls: ## List every checkout's dev instance and whether its daemon is up
	@for d in $(HOME)/.nebula-dev/*-*/; do \
		[ -d "$$d" ] || continue; \
		slot=$${d%/}; slot=$${slot##*-}; \
		pidfile=/tmp/nebula-dev-$$slot/daemon.pid; \
		state=stopped; \
		if [ -f "$$pidfile" ] && ps -p "$$(cat $$pidfile 2>/dev/null)" -o command= 2>/dev/null \
			| grep -q 'nebula daemon'; then state=running; fi; \
		printf '  %-8s %-40s %s\n' "$$state" "$$(basename $$d)" "$$d"; \
	done

# The pidfile outlives the process it names, so confirm the pid is still a
# nebula daemon before signalling it — otherwise a recycled pid means killing
# some unrelated process of the user's. SIGTERM (not KILL) so the daemon runs
# its normal shutdown and takes its PTY children with it. Then wait for it to
# be gone: a TUI started while it is still shutting down spawns a daemon of
# its own that dies on the pidfile lock, leaving the run with none.
dev-stop: ## Stop the dev daemon and its sessions (quitting a dev run leaves both up)
	@pidfile=$(DEV_RUNTIME)/daemon.pid; \
	[ -f $$pidfile ] || exit 0; \
	pid=$$(cat $$pidfile 2>/dev/null); \
	case "$$pid" in ''|*[!0-9]*) exit 0;; esac; \
	alive() { ps -p $$pid -o command= 2>/dev/null | grep -q 'nebula daemon'; }; \
	alive || exit 0; \
	kill $$pid 2>/dev/null || true; \
	n=0; while alive && [ $$n -lt 100 ]; do sleep 0.1; n=$$((n + 1)); done; \
	if alive; then echo "the dev daemon (pid $$pid) is still shutting down after 10s" >&2; fi

# --- installing for real use -------------------------------------------------

build: ## Release build
	cargo build --release

# The cp+mv two-step is load-bearing on macOS: overwriting the installed
# binary in place reuses its inode, and the kernel's cached code signature
# for that inode no longer matches the new contents — every exec then dies
# with SIGKILL (exit 137). A fresh inode forces signature re-validation.
install: build ## Install to $(PREFIX) — warns if the live daemon is now stale
	cp $(RELEASE_BIN) $(PREFIX)/nebula.new
	mv $(PREFIX)/nebula.new $(PREFIX)/nebula
	@$(PREFIX)/nebula --version
	@$(PREFIX)/nebula _stale-daemon-note

kill: ## Stop every session and the daemon — the cutover step after `make install`
	$(PREFIX)/nebula kill

# Every distinct build configuration gets its own hash under target/: a
# version bump at release re-hashes every workspace crate, and `cargo build`,
# `cargo test`, `cargo check` and `cargo clippy` each hash separately again.
# On macOS every hash also keeps its object files beside the binary
# (`split-debuginfo=unpacked`, the dev default) — ~200MB per build of
# nebula_tui alone — and nothing ever removes the old ones: ten days of
# sessions grew target/ to 41GB and filled the disk (2026-08-29). This keeps
# the newest KEEP builds of every crate, plus every build those depend on, and
# drops the rest, under cargo's own build lock so it waits for a running build
# instead of deleting under it. The dependency walk matters: one build holds
# several hashes under one crate name (thiserror 1 and 2, a build script's
# compile and run), and evicting those made every `make cycle` recompile
# nix, thiserror, ratatui and the nebula crates above them. `make clean` is
# still the full reset.
prune: ## Drop stale build artifacts — all but the newest KEEP (3) builds of every crate and their deps
	python3 scripts/prune-target.py --keep $(KEEP)

# The whole cutover as one command, safe to re-run as often as you like:
# install first, so a build that fails stops here with every session still
# alive; then kill the real daemon (it is now running the old binary — the
# STALE DAEMON NOTE `install` just printed says as much); then `prune`, now
# that the release build just made is the newest and the killed sessions
# hold no build lock; then `dev`, which builds the debug binary and hands the
# terminal to the isolated dev instance. `nebula kill` exits 0 and says "no
# nebula daemon running" when there is nothing to stop, so the first run on a
# cold machine goes through too. The kill stops every real session — run
# this from a terminal outside nebula, not from a session it would take down
# with it. Recipe lines rather than prerequisites so `make -j` cannot
# reorder the four.
cycle: ## Install, kill the real daemon, prune stale builds, run the dev instance — re-run whenever
	@$(MAKE) --no-print-directory install
	@$(MAKE) --no-print-directory kill
	@$(MAKE) --no-print-directory prune
	@$(MAKE) --no-print-directory dev

# --- checks ------------------------------------------------------------------

check: ## Typecheck the workspace (fastest feedback)
	cargo check --workspace --all-targets

fmt: ## Format the workspace
	cargo fmt --all

# Not `-D warnings` by default, so a lint a new toolchain adds doesn't fail
# the gate on its own; the workspace does clear that bar today, so keep it
# that way. CI runs no clippy at all. `make lint STRICT=1` opts into the
# stricter gate.
lint: ## Clippy over the workspace (STRICT=1 to fail on warnings)
	cargo clippy --workspace --all-targets $(if $(STRICT),-- -D warnings)

test: ## Full test suite (e2e_pty spawns real daemons — slow)
	cargo test --workspace

ci: ## The whole gate: fmt check, clippy, tests
	cargo fmt --all -- --check
	@$(MAKE) --no-print-directory lint
	@$(MAKE) --no-print-directory test

clean: ## Remove build artifacts
	cargo clean
