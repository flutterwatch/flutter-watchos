#!/usr/bin/env bash
# Copyright 2026 The FlutterWatch Authors. All rights reserved.
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.

set -e

# Needed because if it is set, cd may print the path it changed to.
unset CDPATH

FLUTTER_REPO="https://github.com/flutter/flutter.git"

# Progress and error lines go to stderr, as stock's wrapper sends them: stdout
# belongs to the tool, and an IDE reads `--machine` and `daemon` output there.

if [[ -z "$BIN_DIR" ]]; then
  >&2 echo "BIN_DIR is not set."
  exit 1
fi
ROOT_DIR="$(cd "${BIN_DIR}/.." ; pwd -P)"
FLUTTER_DIR="$ROOT_DIR/flutter"
SNAPSHOT_PATH="$ROOT_DIR/bin/cache/flutter-watchos.snapshot"

FLUTTER_EXE="$FLUTTER_DIR/bin/flutter"
DART_EXE="$FLUTTER_DIR/bin/cache/dart-sdk/bin/dart"

function tool_revision() {
  if [[ -d "$ROOT_DIR/.git" ]] && git --git-dir="$ROOT_DIR/.git" rev-parse HEAD >/dev/null 2>&1; then
    git --git-dir="$ROOT_DIR/.git" rev-parse HEAD
    return
  fi

  (
    cd "$ROOT_DIR" || exit 1
    {
      find bin lib -type f -not -path 'bin/cache/*' 2>/dev/null
      printf '%s\n' pubspec.yaml pubspec.lock
    } | while IFS= read -r file; do
      if [[ -f "$file" ]]; then
        shasum "$file"
      fi
    done | shasum | awk '{print $1}'
  )
}

# Prints the tag Flutter reads its version from when commit $1 is checked out:
# the one at that commit or, for a commit between two releases, the newest.
# With neither, Flutter calls itself 0.0.0-unknown, and pub refuses every
# package that asks for a Flutter version.
function flutter_tag() {
  local tags commit ref tag
  # In version order, so without a match the loop ends at the newest. An
  # annotated tag has a second line, `<tag>^{}`, with the commit it points at.
  # From /, because ls-remote goes by the settings of the repository it is run
  # in, and that is the user's app.
  tags="$(git -C / ls-remote --tags --sort=v:refname "$FLUTTER_REPO" '[0-9]*.*.*')" || return 1
  while read -r commit ref; do
    tag="${ref#refs/tags/}"
    if [[ "$commit" == "$1" ]]; then
      break
    fi
  done <<< "$tags"
  echo "${tag%^\{\}}"
}

function update_flutter() {
  if [[ -e "$FLUTTER_DIR" && ! -d "$FLUTTER_DIR/.git" ]]; then
    >&2 echo "$FLUTTER_DIR is not a git directory. Remove it and try again."
    exit 1
  fi

  # bin/internal/flutter.version pins the Flutter SDK to a single commit
  # SHA — the whole file is the revision.
  local version="$(cat "$ROOT_DIR/bin/internal/flutter.version" | tr -d '[:space:]')"
  local tag

  if [[ ! -d "$FLUTTER_DIR" ]]; then
    >&2 echo "Setting up flutter-watchos (first run)..."
    >&2 echo "Downloading Flutter SDK source..."
    # Only that tag: every other one, and the default branch, would bring a
    # source tree of its own.
    tag="$(flutter_tag "$version")"
    git -c advice.detachedHead=false clone --depth=1 --quiet --branch "$tag" \
      "$FLUTTER_REPO" "$FLUTTER_DIR"

    # Invalidate the cache.
    rm -fr "$ROOT_DIR/bin/cache"
  fi

  # GIT_DIR and GIT_WORK_TREE are used in the git command.
  export GIT_DIR="$FLUTTER_DIR/.git"
  export GIT_WORK_TREE="$FLUTTER_DIR"

  # Update flutter repo if needed.
  if [[ "$version" != "$(git rev-parse HEAD)" ]]; then
    >&2 echo "Updating Flutter SDK to pinned revision..."
    git reset --hard --quiet
    git clean -xdf --quiet
    tag="$(flutter_tag "$version")"
    git fetch --depth=1 --quiet "$FLUTTER_REPO" "$version" "+refs/tags/$tag:refs/tags/$tag"
    git checkout --quiet "$version"

    # Invalidate the cache.
    rm -fr "$ROOT_DIR/bin/cache"
  fi

  if [[ "$version" != "$(git rev-parse HEAD)" ]]; then
    >&2 echo "Something went wrong when upgrading the Flutter SDK." \
         "Remove directory $FLUTTER_DIR and try again."
    exit 1
  fi

  unset GIT_DIR
  unset GIT_WORK_TREE

  # NOTE: The Flutter SDK is intentionally NOT patched by flutter-watchos.
  # All watchOS-specific behavior lives in (a) the engine artifact (Dart VM
  # + Impeller-on-Metal renderer with a software fallback + embedder
  # patches, shipped as pre-built bundles) and (b) this CLI. The Flutter SDK
  # checkout above is bit-for-bit identical to the pinned commit in
  # bin/internal/flutter.version.

  # Invalidate the flutter cache.
  local stamp_path="$FLUTTER_DIR/bin/cache/flutter_tools.stamp"
  if [[ ! -f "$stamp_path" ]]; then
    bootstrap_flutter_tool
  else
    local v="$(cat "$stamp_path")"
    v="${v%%:*}"
    if [[ "$version" != "$v" ]]; then
      bootstrap_flutter_tool
    fi
  fi
}

function bootstrap_flutter_tool() {
  local log_file
  log_file="$(mktemp -t flutter-watchos-bootstrap.XXXXXX)"
  >&2 echo "Bootstrapping Flutter SDK (one-time setup, this may take a few minutes)..."
  if ! "$FLUTTER_EXE" --version >"$log_file" 2>&1; then
    echo "Flutter SDK bootstrap failed. Captured output:" >&2
    cat "$log_file" >&2
    rm -f "$log_file"
    exit 1
  fi
  rm -f "$log_file"
}

function setup_proxy_root() {
  local proxy_root="$ROOT_DIR/proxy_root"
  mkdir -p "$proxy_root/bin"

  # proxy_root/packages → flutter/packages
  local packages_link="$proxy_root/packages"
  rm -f "$packages_link"
  ln -sf "$FLUTTER_DIR/packages" "$packages_link"

  # proxy_root/bin/dart → flutter dart binary
  local dart_link="$proxy_root/bin/dart"
  rm -f "$dart_link"
  ln -sf "$FLUTTER_DIR/bin/cache/dart-sdk/bin/dart" "$dart_link"

  # proxy_root/bin/flutter → shell script calling flutter-watchos
  local flutter_proxy="$proxy_root/bin/flutter"
  cat > "$flutter_proxy" << ENDSCRIPT
#!/bin/bash
exec "$ROOT_DIR/bin/flutter-watchos" "\$@"
ENDSCRIPT
  chmod +x "$flutter_proxy"

  # proxy_root/bin/cache/dart-sdk and proxy_root/bin/cache/flutter.version.json
  # → the vendored SDK's, where an IDE given proxy_root as its Flutter SDK
  # looks for the Dart SDK and the Flutter version. -n replaces an existing
  # link to a directory instead of following it.
  mkdir -p "$proxy_root/bin/cache"
  ln -sfn "$FLUTTER_DIR/bin/cache/dart-sdk" "$proxy_root/bin/cache/dart-sdk"
  ln -sfn "$FLUTTER_DIR/bin/cache/flutter.version.json" \
    "$proxy_root/bin/cache/flutter.version.json"
}

function update_flutter_watchos() {
  mkdir -p "$ROOT_DIR/bin/cache"

  local revision="$(tool_revision)"
  local stamp_path="$ROOT_DIR/bin/cache/flutter-watchos.stamp"
  local package_config_path="$ROOT_DIR/.dart_tool/package_config.json"
  local needs_pub_get="false"

  if [[ ! -f "$ROOT_DIR/pubspec.lock" || ! -f "$package_config_path"
        || "$ROOT_DIR/pubspec.yaml" -nt "$stamp_path" ]]; then
    needs_pub_get="true"
  fi

  # Rebuild the snapshot whenever any CLI source file is newer than the existing
  # snapshot, so local edits to lib/ or bin/ are picked up without a manual
  # cache wipe. (find -newer is empty when nothing is stale.)
  local sources_changed="false"
  if [[ -f "$SNAPSHOT_PATH" ]]; then
    if [[ -n "$(find "$ROOT_DIR/lib" "$ROOT_DIR/bin" -name '*.dart' -newer "$SNAPSHOT_PATH" -print -quit 2>/dev/null)" ]]; then
      sources_changed="true"
    fi
  fi

  if [[ ! -f "$SNAPSHOT_PATH" || ! -s "$stamp_path" || "$revision" != "$(cat "$stamp_path")"
        || "$needs_pub_get" == "true" || "$sources_changed" == "true" ]]; then
    if [[ "$needs_pub_get" == "true" ]]; then
      >&2 echo "Running pub get..."
      (cd "$ROOT_DIR" && "$FLUTTER_EXE" pub get --offline >&2) || \
      (cd "$ROOT_DIR" && "$FLUTTER_EXE" pub get >&2) || {
        >&2 echo "Error: Unable to resolve flutter-watchos dependencies."
        exit 1
      }
    fi

    >&2 echo "Compiling flutter-watchos..."
    "$DART_EXE" --disable-dart-dev --no-enable-mirrors \
                --snapshot="$SNAPSHOT_PATH" --packages="$ROOT_DIR/.dart_tool/package_config.json" \
                "$ROOT_DIR/bin/flutter_watchos.dart" >&2

    echo "$revision" > "$stamp_path"
  fi
}

function exec_snapshot() {
  "$DART_EXE" --disable-dart-dev --packages="$ROOT_DIR/.dart_tool/package_config.json" "$SNAPSHOT_PATH" "$@"
}
