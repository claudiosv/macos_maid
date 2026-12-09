#!/usr/bin/env bats

# Every command that could touch the machine is a logging stub, so runs are safe.
setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  STUB="$BATS_TEST_TMPDIR/bin"
  CALLS="$STUB/calls"
  mkdir -p "$STUB" "$BATS_TEST_TMPDIR/home"
  ln -s "$BASH" "$STUB/bash"
  for c in sudo xcodebuild softwareupdate brew killall defaults qlmanage atsutil tmutil \
    dscacheutil rm zsh osascript gem pnpm uv python3 go docker podman rustup cargo cargo-install-update gup mamba tlmgr sleep; do
    cat >"$STUB/$c" <<'STUB_EOF'
#!/usr/bin/env bash
echo "$(basename "$0") $*" >>"$(dirname "$0")/calls"
if [[ "$(basename "$0") $*" == *"--list"* ]]; then echo "${STUB_SU_OUT-}"; fi
STUB_EOF
    chmod +x "$STUB/$c"
  done
  printf '#!/usr/bin/env bash\necho Darwin\n' >"$STUB/uname"
  chmod +x "$STUB/uname"
  : >"$CALLS"
  export HOME="$BATS_TEST_TMPDIR/home" PATH="$STUB:/usr/bin:/bin"
  export STUB_SU_OUT="Software Update Tool

Software Update found the following new or updated software:
* Label: macOS 99"
}

# 3>&- so backgrounded children (sudo keep-alive) do not hold bats open
maid() { bash "$ROOT/maid.sh" "$@" 3>&-; }

@test "--help and --version exit 0" {
  run maid --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--dry-run"* ]]
  run maid --version
  [ "$status" -eq 0 ]
}

@test "--dry-run removes nothing and installs nothing" {
  run maid --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"Dry-run complete"* ]]
  ! grep -q '^rm ' "$CALLS"
  ! grep -q -e '--install' "$CALLS"
}

@test "updates install by default" {
  run maid
  [ "$status" -eq 0 ]
  grep -q -e 'softwareupdate --install' "$CALLS"
}

@test "--no-updates skips the install" {
  run maid --no-updates
  [ "$status" -eq 0 ]
  ! grep -q -e '--install' "$CALLS"
}

@test "stages run in a normal run" {
  run maid
  [ "$status" -eq 0 ]
  grep -q '^rm ' "$CALLS"
  grep -q '^dscacheutil -flushcache' "$CALLS"
}

@test "docker and podman are pruned when running" {
  run maid
  [ "$status" -eq 0 ]
  grep -q '^docker system prune -f' "$CALLS"
  grep -q '^podman system prune -f' "$CALLS"
  grep -q '^podman volume prune -f' "$CALLS"
}

@test "rust toolchains and cargo binaries are updated" {
  run maid
  [ "$status" -eq 0 ]
  grep -q '^rustup update' "$CALLS"
  grep -q '^cargo install-update -a' "$CALLS"
}

@test "go binaries are updated with gup" {
  run maid
  [ "$status" -eq 0 ]
  grep -q '^gup update' "$CALLS"
}

@test "cargo binstall upgrades outdated binaries" {
  ln -s "$STUB/go" "$STUB/cargo-binstall"
  printf '#!/usr/bin/env bash\necho "cargo $*" >>"$(dirname "$0")/calls"\n[[ "$*" == *-l* ]] && printf "Package Installed Latest Needs update\\nripgrep v1 v2 Yes\\nfd v3 v3 No\\n"\nexit 0\n' >"$STUB/cargo"
  run maid
  [ "$status" -eq 0 ]
  grep -q '^cargo binstall --no-confirm ripgrep$' "$CALLS"
  ! grep -q '^cargo install-update -a' "$CALLS"
}

@test "crates installed by cargo install get a binstall suggestion" {
  command -v jq >/dev/null || skip "jq not installed"
  ln -s "$STUB/go" "$STUB/cargo-binstall"
  # jq and grep are not stubbed; expose them next to the stubs
  for t in jq grep; do ln -s "$(command -v $t)" "$STUB/$t"; done
  mkdir -p "$HOME/.cargo/binstall"
  echo '{"installs":{"ripgrep 1.0.0 (registry+https://x)":{},"fd 1.0.0 (registry+https://x)":{},"gitty 1.0.0 (git+https://x#abc)":{}}}' >"$HOME/.cargo/.crates2.json"
  echo '{"name":"fd"}' >"$HOME/.cargo/binstall/crates-v1.json"
  run maid
  [ "$status" -eq 0 ]
  [[ "$output" == *"cargo uninstall ripgrep && cargo binstall --no-confirm ripgrep"* ]]
  [[ "$output" != *"uninstall fd"* ]]
  [[ "$output" != *"gitty"* ]]
}

@test "outdated Xcode is upgraded with xcodes" {
  printf '#!/usr/bin/env bash\necho "xcodes $*" >>"$(dirname "$0")/calls"\ncase "$1" in installed) echo "26.0 (Selected)";; list) printf "26.0 (26A1) (Installed)\\n26.1 (26B1)\\n26.2 Beta (26C1)\\n";; esac\n' >"$STUB/xcodes"
  chmod +x "$STUB/xcodes"
  for t in grep tail; do ln -s "$(command -v $t)" "$STUB/$t"; done
  run maid
  [ "$status" -eq 0 ]
  grep -q '^xcodes install --latest --select --experimental-unxip --empty-trash$' "$CALLS"
  grep -q '^sudo xcodes select 26.1$' "$CALLS"
  grep -q '^sudo xcodebuild -license accept$' "$CALLS"
  grep -q '^xcodebuild -runFirstLaunch$' "$CALLS"
}

@test "orphaned brew services are cleaned up" {
  run maid
  [ "$status" -eq 0 ]
  grep -q '^brew services cleanup$' "$CALLS"
}

@test "gem update skips default gems and installs to the user dir" {
  printf '#!/usr/bin/env bash\necho "gem $*" >>"$(dirname "$0")/calls"\ncase "$1" in list) printf "rdoc (default: 7.0.4)\\nbashly (1.0.0)\\n";; outdated) printf "rdoc (7.0.4 < 8.1.0)\\nbashly (1.0.0 < 1.1.0)\\n";; esac\n' >"$STUB/gem"
  for t in awk; do ln -s "$(command -v $t)" "$STUB/$t"; done
  run maid
  [ "$status" -eq 0 ]
  grep -q '^gem update --user-install bashly$' "$CALLS"
}

@test "rbenv Ruby gets RubyGems updated and shims rehashed" {
  printf '#!/usr/bin/env bash\necho "gem $*" >>"$(dirname "$0")/calls"\ncase "$1" in --version) echo 4.0.20;; search) echo "rubygems-update (4.1.1)";; esac\n' >"$STUB/gem"
  printf '#!/usr/bin/env bash\necho "rbenv $*" >>"$(dirname "$0")/calls"\ncase "$1" in version-name|global) echo 4.0.0;; install) echo 4.0.0;; esac\n' >"$STUB/rbenv"
  chmod +x "$STUB/rbenv"
  for t in awk sort tail; do ln -s "$(command -v $t)" "$STUB/$t"; done
  run maid
  [ "$status" -eq 0 ]
  grep -q '^gem update --system 4.1.1 --no-document$' "$CALLS"
  grep -q '^rbenv rehash$' "$CALLS"
}
