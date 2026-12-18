#!/usr/bin/env bash
# Integration smoke test for the will contract against a local standalone node.
#
# Exercises the full create -> check-in -> cancel lifecycle using the compiled
# WASM bindings and the installed Stellar CLI. Requires a running standalone
# node and a pinned Stellar CLI version.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

NETWORK="local"
WASM_PATH="target/wasm32v1-none/release/will.wasm"

# Isolate all stellar-cli state (keys, network config) for this run so we never
# touch the user's existing identities or network aliases, and so parallel runs
# do not interfere with each other.
CLI_CONFIG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/will-integration.XXXXXX")"
export STELLAR_CONFIG_DIR="$CLI_CONFIG_DIR"
export HOME="$CLI_CONFIG_DIR"

# Unique per-run aliases so we never collide with (or overwrite) preexisting
# identities or network aliases.
RUN_SUFFIX="$$"
IDENTITY="integration-test-$RUN_SUFFIX"
BENEFICIARY="beneficiary-tmp-$RUN_SUFFIX"

# Ownership tracking: only clean up resources this run actually created.
network_started=0
identity_created=0
beneficiary_created=0

log() {
  printf '\n\033[1;34m[integration]\033[0m %s\n' "$1"
}

# Log a lifecycle stage boundary so a failing create/check-in/cancel step is
# identifiable in CI logs.
stage() {
  printf '\n\033[1;36m[integration][stage]\033[0m %s\n' "$1"
}

# Run a lifecycle invocation, reporting the stage name and exit status on
# failure. The script runs under `set -e`, so a nonzero status here aborts the
# whole run and propagates to the caller (e.g. the CI workflow job).
run_stage() {
  local name="$1"
  shift
  stage "BEGIN $name"
  if ! "$@"; then
    local status=$?
    printf '\033[1;31m[integration][stage]\033[0m FAILED %s (exit %d)\n' "$name" "$status" >&2
    exit "$status"
  fi
  stage "OK $name"
}

cleanup() {
  local status=$?
  if [ "$beneficiary_created" -eq 1 ]; then
    log "Removing test beneficiary identity $BENEFICIARY"
    stellar keys remove "$BENEFICIARY" >/dev/null 2>&1 || true
  fi
  if [ "$identity_created" -eq 1 ]; then
    log "Removing test identity $IDENTITY"
    stellar keys remove "$IDENTITY" >/dev/null 2>&1 || true
  fi
  if [ "$network_started" -eq 1 ]; then
    log "Stopping local Soroban network"
    stellar network stop "$NETWORK" >/dev/null 2>&1 || true
  fi
  if [ -n "${CLI_CONFIG_DIR:-}" ] && [ -d "$CLI_CONFIG_DIR" ]; then
    rm -rf "$CLI_CONFIG_DIR"
  fi
  exit "$status"
}
trap cleanup EXIT

log "Building contract for wasm32v1-none (release)"
cargo build --package will --release --target wasm32v1-none

if [ ! -f "$WASM_PATH" ]; then
  echo "Expected wasm artifact not found at $WASM_PATH" >&2
  exit 1
fi

log "Starting local Soroban standalone network"
stellar network start "$NETWORK" --limits testnet >/dev/null 2>&1 || \
  stellar network start "$NETWORK"
network_started=1

log "Generating a funded identity for the test run"
stellar keys generate "$IDENTITY" --network "$NETWORK" --fund
identity_created=1

OWNER_ADDR="$(stellar keys address "$IDENTITY")"

log "Deploying will.wasm to $NETWORK"
CONTRACT_ID="$(stellar contract deploy \
  --wasm "$WASM_PATH" \
  --source "$IDENTITY" \
  --network "$NETWORK" | tail -n 1)"
echo "Deployed contract id: $CONTRACT_ID"

log "Deploying a test SEP-41 token (native XLM stand-in) to fund the will"
TOKEN_ID="$(stellar contract asset deploy \
  --asset native \
  --source "$IDENTITY" \
  --network "$NETWORK" 2>/dev/null | tail -n 1 || echo "")"

if [ -z "$TOKEN_ID" ]; then
  echo "Could not resolve a native asset contract id; aborting" >&2
  exit 1
fi

stellar keys generate "$BENEFICIARY" --network "$NETWORK" --fund
beneficiary_created=1
BENEFICIARY_ADDR="$(stellar keys address "$BENEFICIARY")"

# ---------------------------------------------------------------------------
# Custody assertions
#
# The lifecycle below moves exactly DEPOSIT_AMOUNT stroops of the test token
# from the owner into the contract on create_will, and must move exactly that
# amount back on cancel_will. We read the token balances of both parties
# before and after each step and assert the exact deltas, so a build with
# broken transfers or a wrong refund amount fails the smoke test even if the
# will still reaches the expected status.
#
# Negative fixture: set INTEGRATION_EXPECTED_REFUND to a deliberately wrong
# value to verify the refund assertion actually fires, e.g.
#
#   INTEGRATION_EXPECTED_REFUND=999 ./scripts/integration_test.sh
#
# The script must then fail with a refund-mismatch error.
# ---------------------------------------------------------------------------
DEPOSIT_AMOUNT=1000
EXPECTED_REFUND="${INTEGRATION_EXPECTED_REFUND:-$DEPOSIT_AMOUNT}"

# token_balance <address>: prints the token balance of <address> as an integer.
token_balance() {
  local addr="$1"
  local raw
  raw="$(stellar contract invoke \
    --id "$TOKEN_ID" \
    --source "$IDENTITY" \
    --network "$NETWORK" \
    -- balance --id "$addr" 2>/dev/null | tail -n 1)"
  # The CLI may print the integer directly or wrap it in quotes/JSON.
  raw="${raw//\"/}"
  raw="${raw//[[:space:]]/}"
  if ! [[ "$raw" =~ ^[0-9]+$ ]]; then
    echo "Could not parse token balance for $addr (got: '$raw')" >&2
    return 1
  fi
  printf '%s\n' "$raw"
}

# Exact signed decimal arithmetic helpers. Bash's $(( )) is limited to signed
# 64-bit integers, so SEP-41 balances above 2^63-1 would silently overflow.
# These helpers operate on arbitrary-precision decimal strings instead.

# _strip_leading_zeros <digits>: canonicalize an unsigned decimal string.
_strip_leading_zeros() {
  local s="$1"
  while [ "${#s}" -gt 1 ] && [ "${s:0:1}" = "0" ]; do
    s="${s:1}"
  done
  printf '%s' "$s"
}

# _cmp_abs <a> <b>: compare two unsigned decimal strings; prints -1, 0, or 1.
_cmp_abs() {
  local a b
  a="$(_strip_leading_zeros "$1")"
  b="$(_strip_leading_zeros "$2")"
  if [ "${#a}" -lt "${#b}" ]; then
    printf '%s' -1
  elif [ "${#a}" -gt "${#b}" ]; then
    printf '%s' 1
  elif [ "$a" = "$b" ]; then
    printf '%s' 0
  elif [[ "$a" < "$b" ]]; then
    printf '%s' -1
  else
    printf '%s' 1
  fi
}

# _add_abs <a> <b>: add two unsigned decimal strings.
_add_abs() {
  local a b carry=0 sum out="" i j da db
  a="$(_strip_leading_zeros "$1")"
  b="$(_strip_leading_zeros "$2")"
  i=$(( ${#a} - 1 ))
  j=$(( ${#b} - 1 ))
  while [ "$i" -ge 0 ] || [ "$j" -ge 0 ] || [ "$carry" -ne 0 ]; do
    da=0; db=0
    [ "$i" -ge 0 ] && da="${a:$i:1}"
    [ "$j" -ge 0 ] && db="${b:$j:1}"
    sum=$(( da + db + carry ))
    carry=$(( sum / 10 ))
    out="$(( sum % 10 ))$out"
    i=$(( i - 1 ))
    j=$(( j - 1 ))
  done
  printf '%s' "$(_strip_leading_zeros "$out")"
}

# _sub_abs <a> <b>: subtract unsigned decimal strings, requires a >= b.
_sub_abs() {
  local a b borrow=0 diff out="" i j da db
  a="$(_strip_leading_zeros "$1")"
  b="$(_strip_leading_zeros "$2")"
  i=$(( ${#a} - 1 ))
  j=$(( ${#b} - 1 ))
  while [ "$i" -ge 0 ]; do
    da="${a:$i:1}"
    db=0
    [ "$j" -ge 0 ] && db="${b:$j:1}"
    diff=$(( da - db - borrow ))
    if [ "$diff" -lt 0 ]; then
      diff=$(( diff + 10 ))
      borrow=1
    else
      borrow=0
    fi
    out="$diff$out"
    i=$(( i - 1 ))
    j=$(( j - 1 ))
  done
  printf '%s' "$(_strip_leading_zeros "$out")"
}

# _split_sign <value>: prints "<sign> <digits>" where sign is '-' or '+'.
_split_sign() {
  local v="$1"
  if [ "${v:0:1}" = "-" ]; then
    printf '%s %s' - "${v:1}"
  elif [ "${v:0:1}" = "+" ]; then
    printf '%s %s' + "${v:1}"
  else
    printf '%s %s' + "$v"
  fi
}

# exact_sub <a> <b>: print a - b using arbitrary-precision decimal arithmetic.
exact_sub() {
  local sa da sb db
  read -r sa da <<< "$(_split_sign "$1")"
  read -r sb db <<< "$(_split_sign "$2")"
  da="$(_strip_leading_zeros "$da")"
  db="$(_strip_leading_zeros "$db")"
  if [ "$sa" = "$sb" ]; then
    local cmp
    cmp="$(_cmp_abs "$da" "$db")"
    if [ "$cmp" -eq 0 ]; then
      printf '%s' 0
    elif [ "$cmp" -gt 0 ]; then
      local mag
      mag="$(_sub_abs "$da" "$db")"
      [ "$sa" = "-" ] && printf '%s' "-$mag" || printf '%s' "$mag"
    else
      local mag
      mag="$(_sub_abs "$db" "$da")"
      [ "$sa" = "-" ] && printf '%s' "$mag" || printf '%s' "-$mag"
    fi
  else
    local mag
    mag="$(_add_abs "$da" "$db")"
    [ "$sa" = "-" ] && printf '%s' "-$mag" || printf '%s' "$mag"
  fi
}

# exact_eq <a> <b>: exit 0 if the two signed decimal strings are equal.
exact_eq() {
  local sa da sb db
  read -r sa da <<< "$(_split_sign "$1")"
  read -r sb db <<< "$(_split_sign "$2")"
  da="$(_strip_leading_zeros "$da")"
  db="$(_strip_leading_zeros "$db)"
  [ "$da" = "0" ] && sa=+
  [ "$db" = "0" ] && sb=+
  [ "$sa" = "$sb" ] && [ "$da" = "$db" ]
}

# assert_delta <label> <before> <after> <expected_delta>
assert_delta() {
  local label="$1" before="$2" after="$3" expected="$4"
  local actual
  actual="$(exact_sub "$after" "$before")"
  if ! exact_eq "$actual" "$expected"; then
    echo "Custody assertion failed ($label): expected delta $expected, got $actual (before=$before after=$after)" >&2
    exit 1
  fi
  echo "  $label: delta $actual (expected $expected) OK"
}

# Offline self-test for the exact arithmetic helpers. Runs without a network or
# node so large SEP-41 balances (above signed 64-bit range) are covered in CI.
run_balance_assertion_selftest() {
  local big_before="18446744073709551615"
  local big_after="18446744073709552615"
  local huge_before="340282366920938463463374607431768211455"
  local huge_after="340282366920938463463374607431768212455"

  # Deltas above the signed 64-bit range must be computed exactly.
  assert_delta "selftest large deposit" "$big_before" "$big_after" "1000"
  assert_delta "selftest huge deposit" "$huge_before" "$huge_after" "1000"
  assert_delta "selftest large withdrawal" "$big_after" "$big_before" "-1000"

  # A one-unit discrepancy must be detected.
  if exact_eq "$(exact_sub "$big_after" "$big_before")" "1001"; then
    echo "selftest failed: one-unit discrepancy was not detected" >&2
    exit 1
  fi
  if exact_eq "$(exact_sub "$huge_after" "$huge_before")" "999"; then
    echo "selftest failed: one-unit discrepancy was not detected" >&2
    exit 1
  fi
  echo "  balance assertion selftest OK"
}

run_balance_assertion_selftest

log "Capturing pre-deposit token balances"
OWNER_BALANCE_BEFORE="$(token_balance "$OWNER_ADDR")"
CONTRACT_BALANCE_BEFORE="$(token_balance "$CONTRACT_ID")"
echo "Owner balance before: $OWNER_BALANCE_BEFORE"
echo "Contract balance before: $CONTRACT_BALANCE_BEFORE"

log "create_will: locking $DEPOSIT_AMOUNT stroops for one beneficiary, 1-day check-in / 1-day grace"
stage "BEGIN create_will"
if ! WILL_ID="$(stellar contract invoke \
  --id "$CONTRACT_ID" \
  --source "$IDENTITY" \
  --network "$NETWORK" \
  -- create_will \
  --owner "$OWNER_ADDR" \
  --tokens "[[\"$TOKEN_ID\",\"1000\"]]" \
  --beneficiaries "[{\"address\":\"$BENEFICIARY_ADDR\",\"basis_points\":10000}]" \
  --checkin_period_days 1 \
  --grace_period_days 1 \
  --guardians "[]" \
  --guardian_threshold 0 \
  --keeper_bounty_bps "null" \
  --confirmation_delay_seconds 0)"; then
  status=$?
  printf '\033[1;31m[integration][stage]\033[0m FAILED create_will (exit %d)\n' "$status" >&2
  exit "$status"
fi
stage "OK create_will"
echo "Created will id: $WILL_ID"

log "Asserting deposit custody moved exactly $DEPOSIT_AMOUNT stroops into the contract"
OWNER_BALANCE_AFTER_DEPOSIT="$(token_balance "$OWNER_ADDR")"
CONTRACT_BALANCE_AFTER_DEPOSIT="$(token_balance "$CONTRACT_ID")"
assert_delta "owner balance after deposit" \
  "$OWNER_BALANCE_BEFORE" "$OWNER_BALANCE_AFTER_DEPOSIT" "-$DEPOSIT_AMOUNT"
assert_delta "contract balance after deposit" \
  "$CONTRACT_BALANCE_BEFORE" "$CONTRACT_BALANCE_AFTER_DEPOSIT" "$DEPOSIT_AMOUNT"

log "get_will: reading back the will we just created"
WILL_AFTER_DEPOSIT="$(stellar contract invoke \
  --id "$CONTRACT_ID" \
  --source "$IDENTITY" \
  --network "$NETWORK" \
  -- get_will --will_id "$WILL_ID")"
echo "$WILL_AFTER_DEPOSIT"

# The will must record the deposited amount, matching the observed token delta.
if [[ "$WILL_AFTER_DEPOSIT" != *"$DEPOSIT_AMOUNT"* ]]; then
  echo "Will balance after deposit does not record $DEPOSIT_AMOUNT: $WILL_AFTER_DEPOSIT" >&2
  exit 1
fi
echo "  will balance after deposit agrees with token delta OK"

log "get_will_status: expect Active"
STATUS="$(stellar contract invoke \
  --id "$CONTRACT_ID" \
  --source "$IDENTITY" \
  --network "$NETWORK" \
  -- get_will_status --will_id "$WILL_ID")"
echo "Status: $STATUS"
if [[ "$STATUS" != *"Active"* ]]; then
  echo "Expected Active status

/* … truncated 2434 chars — edit only what you need near the top … */
