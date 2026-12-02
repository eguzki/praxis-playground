#!/usr/bin/env bash
#
# EXPERIMENTAL-LOCAL-POLICY build - the experimental-ratelimit build with the
# praxis-policy-* crates (the policy engine) swapped for a LOCAL checkout via
# [patch.crates-io].
#
# Same host-built gateway as build/build-experimental.sh (praxis-ai main +
# panic=unwind + feature overlay), but instead of the praxis-policy-* release
# that praxis-ai's dependency graph resolves, the build compiles a snapshot of
# your policy working tree. Use this to exercise in-development policy changes
# (e.g. the ratelimit/limitador plugin) through the real gateway.
#
# How the swap works:
#   * [patch.crates-io] only applies when the patched version satisfies the
#     dependents' requirements - whatever version praxis-ai's Cargo.lock
#     resolves for praxis-policy (crates.io today; the git-pinned core decides
#     the requirement). The snapshot's workspace version is aligned to that
#     resolved version, so the patch always matches. Your checkout is never
#     modified - the alignment happens on the copy in build/.praxis-policy.
#   * Only the 7 crates in the gateway's dependency graph are patched:
#     praxis-policy{,-core,-orchestration,-apl-core,-apl-cmf,-apl-runtime,
#     -builtins}. Everything else in the policy workspace comes along as
#     unpatched path deps of those crates.
#   * WATCH THE BUILD LOG: an unused patch is only a WARNING ("patch ...
#     was not used in the crate graph"), and the build succeeds against the
#     released policy instead of yours. The version alignment above exists
#     precisely to keep that from happening.
#
# The snapshot is taken at build time - policy edits require re-running this
# script (there is no live sync). The praxis-ai checkout (build/.praxis-ai) is
# shared with build-experimental.sh; each script resets the overlay before
# building, so the two builds can be interleaved.
#
# Usage:
#   ./build/build-experimental-local-policy.sh
#   POLICY_DIR=/path/to/policy ./build/build-experimental-local-policy.sh
#   PRAXIS_AI_REF=<sha|branch> ./build/build-experimental-local-policy.sh
#
# Run it with ./build/run-experimental.sh (unchanged - it just runs $GATEWAY_BIN).
#
# Prereqs: as for build-experimental.sh, plus tar.
#
set -euo pipefail

cd "$(dirname "$0")/.."   # repo root
REPO_ROOT="$PWD"

PRAXIS_AI_REPO="${PRAXIS_AI_REPO:-https://github.com/praxis-proxy/ai.git}"
# For a reproducible demo build, pin this to a specific main commit.
PRAXIS_AI_REF="${PRAXIS_AI_REF:-main}"
PRAXIS_AI_DIR="${PRAXIS_AI_DIR:-$REPO_ROOT/build/.praxis-ai}"
FEATURES="${FEATURES:-full,experimental-ratelimit}"

# Local policy checkout to compile into the gateway.
POLICY_DIR="${POLICY_DIR:-$HOME/git/praxis-proxy/policy}"
# Build-time snapshot of it (gitignored); the version alignment happens here.
POLICY_BUILD_DIR="$REPO_ROOT/build/.praxis-policy"

step() { printf "\n\033[1;34m==>\033[0m %s\n" "$*"; }
die()  { printf "\033[1;31mERROR:\033[0m %s\n" "$*" >&2; exit 1; }

# --- Toolchain / native deps checks ------------------------------------------
command -v git   >/dev/null 2>&1 || die "git not found"
command -v cargo >/dev/null 2>&1 || die "cargo not found - install Rust (rustup)"
command -v tar   >/dev/null 2>&1 || die "tar not found"

rust_ver="$(rustc --version 2>/dev/null | awk '{print $2}')"
rust_major="${rust_ver%%.*}"; rust_rest="${rust_ver#*.}"; rust_minor="${rust_rest%%.*}"
if [ -n "${rust_minor:-}" ] && { [ "${rust_major:-0}" -lt 1 ] || { [ "${rust_major:-0}" -eq 1 ] && [ "${rust_minor:-0}" -lt 96 ]; }; }; then
  printf "\033[1;33mWARN:\033[0m rustc %s < 1.96 (local policy MSRV); run \`rustup update\` if the build fails.\n" "$rust_ver" >&2
fi
missing=""
for t in protoc cmake pkg-config; do command -v "$t" >/dev/null 2>&1 || missing="$missing $t"; done
[ -n "$missing" ] && printf "\033[1;33mWARN:\033[0m missing native build deps:%s (needed by Limitador's tonic/prost graph)\n" "$missing" >&2

# --- Validate the local policy checkout --------------------------------------
step "Using local policy checkout: $POLICY_DIR"
[ -d "$POLICY_DIR/crates/ppe" ] || die "$POLICY_DIR does not look like the policy repo (crates/ppe not found)"
POLICY_BRANCH="$(git -C "$POLICY_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "detached")"
POLICY_COMMIT="$(git -C "$POLICY_DIR" rev-parse --short HEAD 2>/dev/null || echo "unknown")"
printf "  branch %s @ %s (uncommitted changes are included in the snapshot)\n" "$POLICY_BRANCH" "$POLICY_COMMIT"

# --- Resolve the praxis-ai checkout ------------------------------------------
step "Resolving praxis-ai (${PRAXIS_AI_REPO} @ ${PRAXIS_AI_REF})"
if [ -d "$PRAXIS_AI_DIR/.git" ]; then
  # Discard the previous build's overlay edits + lock updates so switching to
  # the fetched ref can't conflict; the overlay re-applies cleanly afterwards.
  git -C "$PRAXIS_AI_DIR" checkout -- Cargo.toml server/Cargo.toml filters/Cargo.toml Cargo.lock 2>/dev/null || true
  git -C "$PRAXIS_AI_DIR" fetch --depth 1 origin "$PRAXIS_AI_REF"
  git -C "$PRAXIS_AI_DIR" checkout -q FETCH_HEAD
  printf "  reused %s\n" "$PRAXIS_AI_DIR"
elif [ -d "$PRAXIS_AI_DIR" ] && [ -n "$(ls -A "$PRAXIS_AI_DIR" 2>/dev/null)" ]; then
  printf "  using existing non-git checkout at %s (overlay reset may be skipped)\n" "$PRAXIS_AI_DIR"
else
  git clone --depth 1 --branch "$PRAXIS_AI_REF" "$PRAXIS_AI_REPO" "$PRAXIS_AI_DIR" 2>/dev/null \
    || git clone "$PRAXIS_AI_REPO" "$PRAXIS_AI_DIR"
  git -C "$PRAXIS_AI_DIR" checkout -q "$PRAXIS_AI_REF" 2>/dev/null || true
  printf "  cloned into %s\n" "$PRAXIS_AI_DIR"
fi

# --- Apply the shared experimental-ratelimit overlay --------------------------
step "Applying experimental-ratelimit overlay"
PRAXIS_AI_SOURCE_DIR="$PRAXIS_AI_DIR" "$REPO_ROOT/build/praxis/apply-experimental-ratelimit-patches.sh"

# --- Snapshot the policy checkout and align its version ----------------------
step "Snapshotting policy tree -> $POLICY_BUILD_DIR (version aligned to the resolved graph)"
rm -rf "$POLICY_BUILD_DIR"
mkdir -p "$POLICY_BUILD_DIR"
tar -C "$POLICY_DIR" --exclude=.git --exclude=target -cf - . | tar -C "$POLICY_BUILD_DIR" -xf -
python3 -I - "$POLICY_BUILD_DIR/Cargo.toml" "$PRAXIS_AI_DIR/Cargo.lock" <<'PY'
import re, sys, tomllib
manifest, lockpath = sys.argv[1], sys.argv[2]

# The version the gateway graph resolves for praxis-policy (from praxis-ai's
# committed lock). The patch must offer a version satisfying the same
# requirement, so the snapshot is aligned to exactly this version.
lock = tomllib.load(open(lockpath, "rb"))
target = next((p["version"] for p in lock.get("package", [])
               if p.get("name") == "praxis-policy"), None)
if target is None:
    sys.exit(f"ERROR: praxis-policy not found in {lockpath}; cannot determine the version to patch at")

s = open(manifest).read()
m = re.search(r'(?m)^version = "([^"]*)"$', s)
if not m:
    sys.exit("ERROR: workspace version line not found; policy Cargo.toml shifted")
current = m.group(1)

if current == target:
    print(f"version: snapshot is {current} - already matches the resolved graph", file=sys.stderr)
    sys.exit(0)

# 1. [workspace.package] version (members inherit it via version.workspace = true).
s, n1 = re.subn(r'(?m)^version = "[^"]*"$', f'version = "{target}"', s, count=1)
# 2. Internal workspace.dependencies entries (praxis-policy* = { path, version }).
#    Path deps ignore the version for resolution; it only has to not lie about
#    what would be published. Rewritten anyway so the tree stays consistent.
s, n2 = re.subn(r'(?m)^(praxis-policy[a-z-]* = \{[^\n]*?version = ")[^"]+(")',
                lambda mm: mm.group(1) + target + mm.group(2), s)
if n1 != 1:
    sys.exit("ERROR: expected exactly one workspace version line; policy Cargo.toml shifted")
if n2 < 7:
    sys.exit(f"ERROR: expected >=7 internal praxis-policy* dep entries, found {n2}; policy Cargo.toml shifted")
open(manifest, "w").write(s)
print(f"version: {current} -> {target} (aligned to the version the gateway graph resolves)", file=sys.stderr)
PY

# --- Patch praxis-ai to use the snapshot --------------------------------------
step "Adding [patch.crates-io] to praxis-ai (7 praxis-policy-* crates -> snapshot)"
python3 -I - "$PRAXIS_AI_DIR/Cargo.toml" "$POLICY_BUILD_DIR" <<'PY'
import sys
path, policy_dir = sys.argv[1], sys.argv[2]
s = open(path).read()
if "[patch.crates-io]" in s:
    sys.exit("ERROR: [patch.crates-io] already present; the overlay reset did not run?")
crates = {
    "praxis-policy": "crates/ppe",
    "praxis-policy-core": "crates/ppe-core",
    "praxis-policy-orchestration": "crates/ppe-orchestration",
    "praxis-policy-apl-core": "crates/ppe-apl-core",
    "praxis-policy-apl-cmf": "crates/ppe-apl-cmf",
    "praxis-policy-apl-runtime": "crates/ppe-apl-runtime",
    "praxis-policy-builtins": "crates/builtins",
}
lines = [
    "",
    "# [playground overlay] LOCAL POLICY - swap the praxis-policy-* crates for a",
    "# snapshot of a local policy checkout (see build-experimental-local-policy.sh).",
    "# The snapshot's version is aligned to the one this lock resolves so the",
    "# patch actually applies (an unused patch is only a warning in cargo).",
    "[patch.crates-io]",
]
lines += [f'{name} = {{ path = "{policy_dir}/{sub}" }}' for name, sub in crates.items()]
open(path, "a").write("\n".join(lines) + "\n")
print("patch: 7 crates -> " + policy_dir, file=sys.stderr)
PY

# --- Build --------------------------------------------------------------------
step "Building praxis-ai (release, --features $FEATURES) - first build ~5-10 min"
BUILD_LOG="$REPO_ROOT/build/local-policy-build.log"
if ! ( cd "$PRAXIS_AI_DIR" && cargo build --release --features "$FEATURES" --bin praxis-ai 2>&1 | tee "$BUILD_LOG" ); then
  die "cargo build failed - see $BUILD_LOG"
fi
# An unused patch is only a WARNING in cargo - the build would silently compile
# the RELEASED policy instead of the local one. Fail loudly if that happened.
if grep -q "was not used in the crate graph" "$BUILD_LOG"; then
  die "[patch.crates-io] was NOT used - cargo compiled the released policy, not the local snapshot (see $BUILD_LOG)"
fi
GATEWAY_BIN="$PRAXIS_AI_DIR/target/release/praxis-ai"
[ -x "$GATEWAY_BIN" ] || die "expected binary not found at $GATEWAY_BIN"

# --- Record selection in .env -------------------------------------------------
step "Writing .env"
cat > "$REPO_ROOT/.env" <<EOF
# Generated by build/build-experimental-local-policy.sh - DO NOT EDIT BY HAND.
# Re-run ./build/build-experimental-local-policy.sh to regenerate.
#
# EXPERIMENTAL-LOCAL-POLICY build (HOST-RUN): experimental-ratelimit with the
# praxis-policy-* crates compiled from $POLICY_DIR
# (branch $POLICY_BRANCH @ $POLICY_COMMIT, snapshot in build/.praxis-policy).
# The gateway runs on the host; mock-llm + jwt-issuer run in compose.
GATEWAY_BIN=${GATEWAY_BIN}
PRAXIS_CONFIG=config/praxis/ratelimit-limitador.yaml
RUST_LOG=info
INFERENCE_SIM_VERSION=v0.1.1
MOCKSERVER_VERSION=8.0.0
EOF

step "Done."
printf "    Binary: %s\n" "$GATEWAY_BIN"
printf "    Policy: %s (branch %s @ %s)\n" "$POLICY_DIR" "$POLICY_BRANCH" "$POLICY_COMMIT"
printf "    Config: config/praxis/ratelimit-limitador.yaml (+ ratelimit-policy.yaml)\n"
printf "    Next:   make jwt-tokens && ./build/run-experimental.sh start && make test\n"
printf "    NOTE:   policy edits are picked up only by re-running this script.\n"
