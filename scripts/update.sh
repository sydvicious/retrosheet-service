#!/usr/bin/env bash
# Copyright (c) 2026 Syd Polk
# SPDX-License-Identifier: BSD-3-Clause
#
# Update an installation to the current checkout and the latest Retrosheet data.
# Reloads the database only when it has to:
#
#   1. refresh the Retrosheet data (scripts/fetch-data.sh)
#   2. rebuild the images from the working tree
#   3. ask the loader whether the database is current — same schema version as
#      this code, loaded by the same ETL version (parser/loader logic), AND loaded
#      from the same data (the clone's commit plus a hash of the game logs
#      fetch-data.sh downloads, which aren't in the clone)
#   4. an empty database is loaded without asking. A schema or ETL change, or a
#      database that recorded no data version, needs a full reload: say why and
#      ask. (The loader builds the new data in a side schema and swaps it in at
#      its commit, so the API/MCP keep serving the old data during the load and
#      a failed load leaves it in place.)
#   5. a data-only change is narrowed with scripts/data-changes.sh to what
#      changed — individual event files (their games), roster team-years,
#      season schedules, whole seasons where a season changed too much to do
#      file by file, reference data, game logs — and only that is reloaded
#      (the loader's --replace), without asking: one transaction, and the
#      services serve the old rows until it commits. Nothing relevant changed
#      (an upstream docs commit): the new version is just recorded. More than
#      75% of the event data to reload (seasons reloaded whole plus changed
#      event files, by size; src/etl/dataChanges.ts): offered as a full reload
#      instead, after asking.
#      Anything but "y" at a question stops the script with the database and
#      the running services untouched. So does another load already running
#      on the database (the loader allows one at a time).
#   6. bring up db/api/mcp on the new images (recreating api/mcp after a full
#      reload so PostGraphile re-introspects the schema; the only time they are
#      down, for the seconds they take to start)
#
# Usage: scripts/update.sh [--force]
#   --force   full reload without checking or asking
#
# Without a terminal on stdin the question can't be asked, so a needed full
# reload stops the script; use --force there. A partial reload asks nothing and
# runs.
#
# This script does NOT touch the service repo's git — check out / pull the code
# you want yourself first; the build reads the working tree as-is.
#
# Run from the repo directory. Honors RETROSHEET_DIR (default ./.data). On a
# REMOTE host, run it inside tmux or screen so a dropped SSH connection can't
# abort a multi-minute load:
#   tmux new -s retro './scripts/update.sh'   (reattach: tmux attach -t retro)
set -euo pipefail

FORCE=0
case "${1:-}" in
  --force) FORCE=1 ;;
  "") ;;
  *) echo "usage: $0 [--force]" >&2; exit 2 ;;
esac

: "${RETROSHEET_DIR:=./.data}"
export RETROSHEET_DIR

echo "==> Refreshing Retrosheet data ($RETROSHEET_DIR) …"
./scripts/fetch-data.sh "$RETROSHEET_DIR"

# The data's identity (scripts/data-version.sh). Empty when the data dir isn't a
# git clone, which the loader treats as "can't tell" and reloads. Exported so the
# compose file passes it to the loader.
RETROSHEET_VERSION="$(./scripts/data-version.sh "$RETROSHEET_DIR")"
export RETROSHEET_VERSION
echo "    Retrosheet data version: ${RETROSHEET_VERSION:-(not a git clone)}"

echo "==> Rebuilding images …"
# --profile etl so the loader image is rebuilt too.
docker compose --profile etl build --no-cache --pull

echo "==> Ensuring Postgres is up …"
docker compose up -d db

reload() {
  echo "==> Reloading the database …"
  docker compose run --rm loader
  echo "==> Recreating the services …"
  docker compose up -d --force-recreate api mcp
  echo "Updated and reloaded."
}

# Ask a y/N question; anything else stops the script. Without a terminal the
# question can't be asked, so stop and point at --force.
confirm() {
  if [ ! -t 0 ]; then
    echo "A reload is needed. Re-run with --force to reload." >&2
    exit 1
  fi
  read -r -p "$1 [y/N] " answer
  case "$answer" in
    y|Y|yes|YES) ;;
    *) echo "Stopped. Database and services unchanged."; exit 0 ;;
  esac
}

# A data-only change: narrow it to what changed and reload just that.
partial_reload() {
  echo "==> Working out what changed …"
  old_version="$(docker compose run --rm -T loader node dist/etl/run.js --data-version | tail -1)"
  changes="$(./scripts/data-changes.sh "$old_version" "$RETROSHEET_VERSION")"
  # Every key=value line but describe and oldfiles goes to the loader as-is.
  seasons=""; describe=""; replace_args=()
  while IFS='=' read -r key value; do
    case "$key" in
      describe) describe="$value" ;;
      oldfiles) ;;
      full) seasons="FULL" ;;
      "") ;;
      *) replace_args+=("$key=$value"); [ "$key" = seasons ] && seasons="$value" ;;
    esac
  done <<<"$changes"

  # Full when the change set is unknown or covers most of the event data
  # (data-changes.sh); describe then says which.
  if [ "$seasons" = "FULL" ]; then
    confirm "${describe:-The change set is unknown}. Reload the whole database?"
    reload
    return
  fi

  if [ "$describe" = "nothing" ]; then
    echo "==> No loaded data changed; recording data version $RETROSHEET_VERSION …"
    docker compose run --rm loader node dist/etl/run.js --replace seasons= reference=0 gamelog=0
    echo "==> Bringing up the services …"
    docker compose up -d db api mcp
    echo "Updated. Database rows unchanged."
    return
  fi

  # No question: a partial reload is one transaction, and the services serve
  # the old rows until it commits.
  echo "==> Reloading $describe …"
  # On stdin, not as arguments: a games= list can pass the 128 KiB one argument
  # may hold on Linux.
  printf '%s\n' "${replace_args[@]}" \
    | docker compose run --rm -T loader node dist/etl/run.js --replace -
  echo "==> Bringing up the services …"
  docker compose up -d db api mcp
  echo "Updated; reloaded $describe."
}

if [ "$FORCE" -eq 1 ]; then
  reload
  exit 0
fi

echo "==> Checking whether the database is current …"
set +e
docker compose run --rm loader node dist/etl/run.js --check
rc=$?
set -e

case "$rc" in
  0)
    echo "==> Bringing up the services …"
    docker compose up -d db api mcp
    echo "Updated. Database unchanged."
    ;;
  11)
    echo "==> Loading the empty database …"
    reload
    ;;
  10)
    confirm "Reload the database?"
    reload
    ;;
  12)
    confirm "The data can't be compared. Reload the database anyway?"
    reload
    ;;
  13)
    partial_reload
    ;;
  14)
    echo "Stopped. Database and services unchanged."
    exit 1
    ;;
  *)
    echo "Database check failed (exit $rc)." >&2
    exit "$rc"
    ;;
esac
