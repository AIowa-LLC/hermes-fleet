#!/bin/bash
# C1 static phase — repository guards that need no simulator.
#   xcodegen generate -> drift gate -> FleetUI module boundary ->
#   theme call-site audit -> public-safety residue guard -> gitleaks
# Used standalone by CI (job: static-guards) and by c1_ci_validate.sh.
set -u
cd "$(dirname "$0")/.." || exit 1
REPO="$(pwd)"
FAIL=0
STATIC_RESULTS=$(mktemp -d /tmp/hermes-c1-static.XXXXXX) || exit 1
echo "Static evidence: $STATIC_RESULTS"
declare -a FAILURES=()
note() { printf '\n=== %s ===\n' "$1"; }
ok()   { printf 'PASS  %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); FAILURES+=("$1"); printf 'FAIL  %s\n' "$1"; }

# --- 1. xcodegen generate ----------------------------------------------------
note "xcodegen generate"
if xcodegen generate >"$STATIC_RESULTS/c1_xcodegen.log" 2>&1; then
  ok "xcodegen generate succeeded"
else
  bad "xcodegen generate FAILED"; tail -5 "$STATIC_RESULTS/c1_xcodegen.log"
fi

# --- 1b. xcodegen drift gate --------------------------------------------------
note "xcodegen drift gate (project.yml authoritative)"
if bash scripts/xcodegen_drift_gate.sh >"$STATIC_RESULTS/c1_drift.log" 2>&1; then
  ok "xcodegen drift gate: committed project matches project.yml"
else
  # Print the whole drift (bounded) so a machine without xcodegen can see the
  # generated change; the last ten lines alone hide which entries moved.
  bad "xcodegen DRIFT: HermesFleetApp.xcodeproj does not match project.yml"; head -n 1500 "$STATIC_RESULTS/c1_drift.log"
fi

# --- module-boundary check ----------------------------------------------------
note "Module boundary: no 'import FleetNetworking' in FleetUI sources"
UI_SOURCES=$(find Packages/FleetUI/Sources -name '*.swift')
HITS=$(grep -nE '^\s*import\s+FleetNetworking\b' $UI_SOURCES 2>/dev/null || true)
if [ -z "$HITS" ]; then
  ok "FleetUI has 0 'import FleetNetworking' (M0 hard guard preserved)"
else
  bad "FleetUI imports FleetNetworking:"; echo "$HITS"
fi

# --- Dynamic Type source audit -------------------------------------------------
if bash scripts/font_style_audit.sh && bash scripts/font_style_audit_test.sh; then
  ok "font style audit: maintained text uses Dynamic Type"
else
  bad "font style audit FAILED"
fi

# --- extension-safe module boundary --------------------------------------------
if python3 scripts/extension_boundary_guard.py && bash scripts/extension_boundary_guard_test.sh; then
  ok "extension boundary: shared kit remains independent of app/UI/networking/persistence"
else
  bad "extension boundary validation FAILED"
fi

# --- cache failure-policy guard (P0.4b) ---------------------------------------
note "Cache failure policy: no force-try in FleetServiceGraph.swift"
HITS=$(grep -nE '\btry!|\bfatalError[[:space:]]*\(|\bpreconditionFailure[[:space:]]*\(' HermesFleetApp/FleetServiceGraph.swift 2>/dev/null || true)
if [ -z "$HITS" ]; then
  ok "FleetServiceGraph.swift has 0 'try!' (cache open recovers instead of trapping)"
else
  bad "FleetServiceGraph.swift uses force-try:"; echo "$HITS"
fi

# --- theme call-site audit ----------------------------------------------------
note "Theme call-site audit"
if bash scripts/theme_callsite_audit.sh >"$STATIC_RESULTS/c1_theme.log" 2>&1; then
  ok "theme call-site audit: runtime product colors use FleetThemeValues"
else
  bad "theme call-site audit FAILED"; cat "$STATIC_RESULTS/c1_theme.log"
fi

# --- privacy manifest and required-reason audit -------------------------------
note "Privacy manifest validation"
if bash scripts/privacy_manifest_validate.sh >"$STATIC_RESULTS/c1_privacy_manifest.log" 2>&1; then
  ok "privacy manifest: present, well-formed, and truthful"
else
  bad "privacy manifest validation FAILED"; cat "$STATIC_RESULTS/c1_privacy_manifest.log"
fi

if bash scripts/privacy_manifest_validate_test.sh >"$STATIC_RESULTS/c1_privacy_manifest_test.log" 2>&1; then
  ok "privacy manifest fail-closed tests: disappearance/malformed content rejected"
else
  bad "privacy manifest fail-closed tests FAILED"; cat "$STATIC_RESULTS/c1_privacy_manifest_test.log"
fi

note "Required-reason API audit"
if bash scripts/privacy_required_reason_audit.sh >"$STATIC_RESULTS/c1_privacy_reason.log" 2>&1; then
  ok "required-reason API audit: declarations match production use"
else
  bad "required-reason API audit FAILED"; cat "$STATIC_RESULTS/c1_privacy_reason.log"
fi

if bash scripts/privacy_required_reason_audit_test.sh >"$STATIC_RESULTS/c1_privacy_reason_test.log" 2>&1; then
  ok "required-reason scanner positive/negative fixtures: complete API table covered"
else
  bad "required-reason scanner tests FAILED"; cat "$STATIC_RESULTS/c1_privacy_reason_test.log"
fi

# --- launch-override + OSLog privacy source guard (P0.3d) ----------------------
note "Security hygiene source guard"
if python3 scripts/security_hygiene_guard.py >"$STATIC_RESULTS/c1_security_hygiene.log" 2>&1; then
  ok "security hygiene: lock override DEBUG-only; no sensitive 'privacy: .public' log interpolations"
else
  bad "security hygiene guard FAILED"; cat "$STATIC_RESULTS/c1_security_hygiene.log"
fi

if python3 scripts/security_hygiene_guard_test.py >"$STATIC_RESULTS/c1_security_hygiene_test.log" 2>&1; then
  ok "security hygiene guard fixtures: unguarded reads and public URL logs rejected"
else
  bad "security hygiene guard fixture tests FAILED"; cat "$STATIC_RESULTS/c1_security_hygiene_test.log"
fi

# --- release preflight contract ----------------------------------------------
note "Release preflight contract"
if bash scripts/release_preflight_contract_test.sh >"$STATIC_RESULTS/c1_release_preflight.log" 2>&1; then
  ok "release preflight: archive/export/signing contract fails closed"
else
  bad "release preflight contract tests FAILED"; cat "$STATIC_RESULTS/c1_release_preflight.log"
fi

# --- private working-directory helper -----------------------------------------
note "Private working-directory helper"
if bash scripts/private_dir_lib_test.sh >"$STATIC_RESULTS/c1_private_dir.log" 2>&1; then
  ok "private dirs: symlink, squatted-dir and concurrent-run cases fail closed"
else
  bad "private working-directory tests FAILED"; cat "$STATIC_RESULTS/c1_private_dir.log"
fi

# --- public-safety private denylist fail-closed ---------------------------------
note "Public-safety denylist fail-closed"
if bash scripts/public_safety_guard_denylist_test.sh >"$STATIC_RESULTS/c1_guard_denylist.log" 2>&1; then
  ok "public-safety guard: malformed, empty, absent and matching denylists fail closed"
else
  bad "public-safety denylist tests FAILED"; cat "$STATIC_RESULTS/c1_guard_denylist.log"
fi

if bash scripts/public_safety_guard_home_path_test.sh >"$STATIC_RESULTS/c1_guard_home_path.log" 2>&1; then
  ok "public-safety guard: allowlisted placeholders cannot hide disallowed home paths"
else
  bad "public-safety home-path tests FAILED"; cat "$STATIC_RESULTS/c1_guard_home_path.log"
fi

# --- supported workflows reach no predictable shared temp path --------------------
note "Temp-path surface guard"
if python3 scripts/temp_path_surface_guard_test.py >"$STATIC_RESULTS/c1_temp_surface_test.log" 2>&1 \
   && python3 scripts/temp_path_surface_guard.py >"$STATIC_RESULTS/c1_temp_surface.log" 2>&1; then
  ok "temp paths: scripts reachable from Makefile/CI/current docs use no predictable shared temp path"
else
  bad "temp-path surface guard FAILED"; cat "$STATIC_RESULTS/c1_temp_surface_test.log" "$STATIC_RESULTS/c1_temp_surface.log"
fi

# --- package runner fail-closed contract ------------------------------------
note "Package runner fail-closed contract"
if bash scripts/c1_packages_contract_test.sh >"$STATIC_RESULTS/c1_packages_contract.log" 2>&1; then
  ok "package runner rejects failed, missing, and partial test summaries"
else
  bad "package runner contract tests FAILED"; cat "$STATIC_RESULTS/c1_packages_contract.log"
fi

# --- xcresult retry parser contract ------------------------------------------
note "xcresult retry parser contract"
if python3 scripts/c1_xcresult_parse_test.py >"$STATIC_RESULTS/c1_xcresult_parse.log" 2>&1; then
  ok "xcresult retry parser: final-attempt and recovered-flake semantics verified"
else
  bad "xcresult retry parser contract tests FAILED"; cat "$STATIC_RESULTS/c1_xcresult_parse.log"
fi

# --- public-safety residue guard ----------------------------------------------
note "public-safety residue guard"
if bash scripts/public_safety_guard.sh >"$STATIC_RESULTS/c1_guard.log" 2>&1; then
  ok "public-safety guard: tracked tree clean"
else
  bad "public-safety guard FAILED"; tail -20 "$STATIC_RESULTS/c1_guard.log"
fi

# --- secrets scan (gitleaks) --------------------------------------------------
note "gitleaks detect"
# Scan the WORKING TREE (--no-git). Rationale: in CI's depth-1 checkout the
# old tip-commit git scan silently collapsed to a whole-tree scan anyway
# (shallow clone -> no parent to diff against), so --no-git is the honest
# equivalent of what CI always scanned — and its fingerprints are stable
# across checkouts, unlike git-mode fingerprints that embed the introducing
# commit SHA (unstable on PR merge commits). Known-good exceptions live in
# .gitleaks.toml (currently one: the RFC 6455 sample nonce, a generic-api-key
# false positive).
# A full local git-history scan would additionally flag F2's known
# fixture-password and approval-fixture noise in superseded commits (files no
# longer contain those strings at HEAD) — not a leak, not a gate concern.
# Scan EXACTLY the tracked tree at HEAD: extract via git archive into a temp
# dir and --no-git scan that. This is deterministic in any clone (shallow or
# full — the old git-mode tip scan silently collapsed to a whole-tree scan in
# CI's depth-1 checkout anyway), never touches untracked build artifacts, and
# yields stable fingerprints (no introducing-commit SHA embedded).
GL_DIR=$(mktemp -d /tmp/c1_gitleaks_tree.XXXXXX)
if git -C "$REPO" archive HEAD | tar -x -C "$GL_DIR" 2>/dev/null; then
  if command -v gitleaks >/dev/null 2>&1 && (cd "$GL_DIR" && gitleaks detect --source . --no-git --no-banner) >"$STATIC_RESULTS/c1_gitleaks.log" 2>&1; then
    ok "gitleaks: no leaks found (tracked tree at HEAD)"
    rm -rf "$GL_DIR"
  else
    bad "gitleaks FAILED"; tail -15 "$STATIC_RESULTS/c1_gitleaks.log"; rm -rf "$GL_DIR"
  fi
else
  bad "gitleaks FAILED: could not extract tracked tree (git archive)"; rm -rf "$GL_DIR"
fi

# --- Summary -------------------------------------------------------------------
printf '\n=====================================\n'
printf 'C1 static phase: FAIL=%d\n' "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf 'Failures:\n'
  for f in "${FAILURES[@]}"; do printf '  - %s\n' "$f"; done
  exit 1
fi
exit 0
