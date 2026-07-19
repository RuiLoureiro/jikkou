#!/usr/bin/env bash
#
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) The original authors
#
# Licensed under the Apache Software License version 2.0, available at http://www.apache.org/licenses/LICENSE-2.0
#
# Verifies every `jikkou ...` command documented in skills/ still parses against
# the real CLI, so skill docs can't silently drift from the actual command surface.
#
# A documented command is extracted from two places:
#   - inline code spans, e.g. `jikkou get kafka topics`
#   - fenced code blocks, e.g. a ```bash block containing a `jikkou ...` line
#
# Extracted commands are reduced to their leading subcommand chain (options,
# placeholders such as <kind>, and uppercase value tokens such as JSON are
# dropped) and that chain is walked one token at a time against `--help`
# output from the real binary: at each level we confirm the next token is a
# listed subcommand, until we consume the whole chain or reach a leaf command
# (a command with no further subcommands, where any remaining tokens are
# positional/option values rather than subcommands, so we stop there).
#
# We deliberately do not just run `<command> --help` and check its exit code:
# picocli (which jikkou is built on) treats `--help`/`-h` as an immediate
# short-circuit that prints help for the deepest *valid* command prefix it
# managed to resolve and always exits 0 - even when the remaining tokens
# (e.g. a renamed/removed kind) are garbage. That would make every stale
# command silently pass.
#
# Usage:
#   ./e2e/verify-skill-commands.sh [skills-dir]
#
# Env:
#   JIKKOU_BIN  path to the jikkou binary to test against (default: jikkou)
set -euo pipefail

SKILLS_DIR="${1:-skills}"
JIKKOU_BIN="${JIKKOU_BIN:-jikkou}"

if ! command -v "$JIKKOU_BIN" >/dev/null 2>&1; then
  echo "error: '$JIKKOU_BIN' not found on PATH (set JIKKOU_BIN to the binary path)" >&2
  exit 1
fi

fail=0

# Associative arrays need bash 4+ (macOS system bash is 3.2 — use brew bash there).
declare -A LEVEL_CACHE   # prefix ("get kafka") -> "LEAF" or space-separated subcommand names

# validate_chain TOKEN...
# Walks the subcommand tree one token at a time. Returns 0 if every token up
# to a leaf command (or the end of the chain) is a real subcommand.
# Prints the invalid token (if any) to stdout for diagnostics.
validate_chain() {
  local -a prefix=()
  local tok key status help_out help_exit

  for tok in "$@"; do
    key="root:${prefix[*]}"
    if [[ -z "${LEVEL_CACHE[$key]+set}" ]]; then
      help_exit=0
      help_out="$("$JIKKOU_BIN" "${prefix[@]}" --help 2>&1)" || help_exit=$?
      if [[ $help_exit -ne 0 ]]; then
        LEVEL_CACHE[$key]="ERROR"
      elif grep -q 'COMMANDS:' <<<"$help_out"; then
        LEVEL_CACHE[$key]="$(grep -oE '^  [a-z][a-z0-9-]*  ' <<<"$help_out" | awk '{print $1}' | sort -u | tr '\n' ' ')"
      else
        LEVEL_CACHE[$key]="LEAF"
      fi
    fi
    status="${LEVEL_CACHE[$key]}"

    if [[ "$status" == "ERROR" ]]; then
      echo "$tok"
      return 1
    fi
    if [[ "$status" == "LEAF" ]]; then
      # Remaining tokens (if any) are positional/option values, not subcommands.
      return 0
    fi
    if [[ " $status " == *" $tok "* ]]; then
      prefix+=("$tok")
    else
      echo "$tok"
      return 1
    fi
  done
  return 0
}

# extract_chain "raw candidate text after 'jikkou '"
# Prints the leading run of lowercase, hyphenated subcommand-looking tokens,
# stopping at the first option (-x/--x), placeholder (<x>), or other token
# that cannot be a subcommand name.
extract_chain() {
  local -a words
  IFS=' ' read -ra words <<<"$1"
  local -a chain=()
  local w
  for w in "${words[@]}"; do
    if [[ "$w" =~ ^[a-z][a-z0-9]*(-[a-z0-9]+)*$ ]]; then
      chain+=("$w")
    else
      break
    fi
  done
  echo "${chain[*]}"
}

# Candidate raw command strings, one per line:
#   1. inline code spans starting with `jikkou `
#   2. fenced-code-block lines starting with jikkou (comments stripped)
candidates="$(
  {
    # `|| true` on both: grep exits 1 on "no match", which would otherwise
    # become the group's (and the substitution's) exit status and silently
    # kill the script under set -e/pipefail even when all commands are valid.
    grep -rohE '`jikkou [^`]*`' "$SKILLS_DIR" --include='*.md' \
      | sed -E 's/^`//; s/`$//' || true
    grep -rhoE '^[[:space:]]*jikkou[[:space:]].*' "$SKILLS_DIR" --include='*.md' \
      | sed -E 's/#.*//' || true
  } | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' | sort -u
)"

while IFS= read -r cmd; do
  [ -z "$cmd" ] && continue
  rest="${cmd#jikkou}"
  rest="$(sed -E 's/^[[:space:]]+//' <<<"$rest")"
  chain="$(extract_chain "$rest")"
  [ -z "$chain" ] && continue

  read -ra chain_tokens <<<"$chain"
  bad_tok="$(validate_chain "${chain_tokens[@]}")" && ok=1 || ok=0
  if [ "$ok" -ne 1 ]; then
    echo "FAIL: jikkou $chain  (invalid subcommand: '$bad_tok')  [from: $cmd]"
    fail=1
  fi
done <<<"$candidates"

if [ "$fail" -ne 0 ]; then
  echo "Skill docs reference jikkou commands that no longer parse." >&2
  exit 1
fi
echo "All skill-documented jikkou commands parse."
