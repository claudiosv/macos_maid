# Stages: shell tooling and language package managers.

stage_shell_tools() {
  # Quarantine flags on Codex/ChatGPT's computer-use helper block it from launching
  local codex="${HOME}/.config/codex/computer-use/Codex Computer Use.app"
  local chatgpt="/Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/sky/Codex Computer Use.app"
  if [[ -e "$codex" || -e "$chatgpt" ]]; then
    step "Dequarantining Codex..."
    if [[ -e "$codex" ]]; then
      run_cmd --show xattr -dr com.apple.quarantine "$codex"
    fi
    if [[ -e "$chatgpt" ]]; then
      run_cmd --show sudo xattr -dr com.apple.quarantine "$chatgpt"
    fi
  fi

  if require_cmd zsh && zsh -i -c 'command -v zimfw >/dev/null' >/dev/null 2>&1; then
    step "Upgrading Zim & Modules..."
    if "$DRY_RUN"; then
      dry "Would update zimfw"
    else
      zsh -i -c "zimfw upgrade" | grep -v "Already up to date" || true
      zsh -i -c "zimfw install" | grep -v "Already up to date" || true
      zsh -i -c "zimfw update" | grep -v "Already up to date" || true
    fi
  fi
}

stage_tex() {
  require_cmd tlmgr || return 0
  step "Updating TeX Live packages..."

  if [[ -d /usr/local/texlive ]]; then
    run_cmd sudo chown -R "$(whoami):admin" /usr/local/texlive
  fi
  run_cmd --show tlmgr update --self --all --reinstall-forcibly-removed
  run_cmd --show tlmgr update --all
  run_cmd --show tlmgr --usermode update --all
  run_cmd texhash
  run_cmd texhash ~/Library/texmf
}

stage_mamba() {
  require_cmd mamba || return 0
  step "Updating base mamba environment..."
  mamba update -n base -yq --all >/dev/null 2>&1 || true

  if "$UPDATE_MAMBA_ENVS"; then
    local -a envs=()
    local p env skip
    if require_cmd jq; then
      # Env names under .../envs/*
      mapfile -t envs < <(mamba env list --json | jq -r '.envs[] | select(test("/envs/")) | split("/")[-1]' || true)
    else
      while IFS= read -r p; do
        [[ -n ${p} ]] && envs+=("$(basename "$p")")
      done < <(mamba env list 2>/dev/null | awk '/\/envs\//{print $NF}' || true)
    fi

    if ((${#envs[@]} > 0)); then
      step "Found %d environments: %s" "${#envs[@]}" "${envs[*]}"
    fi

    for env in "${envs[@]:-}"; do
      for skip in "${MAMBA_SKIP_ENVS[@]:-}"; do
        [[ -n ${skip} && ${env} == "$skip" ]] && continue 2
      done
      step "Updating mamba env: %s" "$env"
      mamba update -n "$env" -y --all || true
    done
  fi

  step "Cleaning mamba caches..."
  mamba clean -yq --all >/dev/null 2>&1 || true
}

# Crates still installed by plain `cargo install` (cargo-binstall does not track them): suggest moving them.
suggest_binstall() {
  require_cmd cargo-binstall && require_cmd jq || return 0
  local home="${CARGO_HOME:-$HOME/.cargo}" crate
  local -a todo=()
  [[ -f "$home/.crates2.json" ]] || return 0
  # crates-v1.json is one JSON object per line; git-sourced crates are left alone
  while IFS= read -r crate; do
    [[ -n $crate && $crate != cargo-binstall ]] && todo+=("$crate")
  done < <(jq -r '.installs | keys[] | select(contains("(registry+")) | split(" ")[0]' "$home/.crates2.json" |
    grep -vxFf <(jq -r '.name' "$home/binstall/crates-v1.json" 2>/dev/null) || true)
  ((${#todo[@]} > 0)) || return 0
  step "Installed with cargo install; cargo-binstall can fetch prebuilt binaries instead:"
  for crate in "${todo[@]}"; do printf '  cargo uninstall %s && cargo binstall --no-confirm %s\n' "$crate" "$crate"; done
}

# update_rbenv_ruby: install the newest stable CRuby via rbenv, carry over the previous global's gems, make it global,
# then uninstall the previous global.
# Runs after stage_brew, so ruby-build's version list is current.
update_rbenv_ruby() {
  require_cmd rbenv || return 0
  local latest current
  latest=$(rbenv install --list 2>/dev/null | awk '/^[0-9]+\.[0-9]+\.[0-9]+$/' | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1 || true)
  current=$(rbenv global 2>/dev/null || true)
  [[ -n $latest ]] || return 0
  if [[ $latest == "$current" ]]; then
    step "Ruby %s (rbenv global) is the latest stable" "$current"
    return 0
  fi

  step "Installing Ruby %s via rbenv (global: %s)..." "$latest" "${current:-none}"
  run_cmd --show rbenv install --skip-existing "$latest"
  if ! "$DRY_RUN" && ! rbenv prefix "$latest" >/dev/null 2>&1; then
    step "Ruby %s failed to install; keeping %s as global" "$latest" "${current:-none}"
    return 0
  fi

  # Gems are per-version: reinstall the previous global's gems that the new Ruby does not already ship
  local migrate=false
  if [[ -n $current && $current != system ]] && rbenv prefix "$current" >/dev/null 2>&1; then
    migrate=true
    local -a gems=()
    mapfile -t gems < <(rbenv_missing_gems "$current" "$latest")
    if ((${#gems[@]} > 0)); then
      step "Reinstalling %d gems from Ruby %s..." "${#gems[@]}" "$current"
      run_cmd --show env RBENV_VERSION="$latest" rbenv exec gem install --no-document "${gems[@]}"
    fi
  fi

  run_cmd --show rbenv global "$latest"
  run_cmd rbenv rehash

  # Remove the previous global only once every one of its gems exists under the new Ruby
  if "$migrate"; then
    local -a left=()
    "$DRY_RUN" || mapfile -t left < <(rbenv_missing_gems "$current" "$latest")
    if ((${#left[@]} > 0)); then
      step "Keeping Ruby %s: gems not migrated: %s" "$current" "${left[*]}"
    else
      step "Uninstalling Ruby %s..." "$current"
      run_cmd --show rbenv uninstall --force "$current"
    fi
  fi
}

# rbenv_missing_gems from to: print gems installed under Ruby `from` that are absent under Ruby `to`.
rbenv_missing_gems() {
  local -a from_gems=() to_gems=()
  local g
  mapfile -t from_gems < <(RBENV_VERSION="$1" rbenv exec gem list --local --no-versions 2>/dev/null || true)
  mapfile -t to_gems < <(RBENV_VERSION="$2" rbenv exec gem list --local --no-versions 2>/dev/null || true)
  for g in "${from_gems[@]}"; do
    if [[ -n $g && " ${to_gems[*]} " != *" $g "* ]]; then printf '%s\n' "$g"; fi
  done
}

stage_language_packages() {
  if require_cmd pnpm; then
    step "Updating global pnpm packages & clearing cache..."
    run_cmd pnpm self-update
    run_cmd --show pnpm update -g
    run_cmd pnpm store prune
  fi

  if require_cmd rustup; then
    step "Updating Rust toolchains..."
    run_cmd --show rustup update
  fi

  # cargo-update is a third-party subcommand: `cargo install cargo-update`.
  # Binaries installed with cargo-binstall are upgraded through binstall (prebuilt), the rest are rebuilt.
  if require_cmd cargo-install-update; then
    step "Updating cargo-installed binaries..."
    if require_cmd cargo-binstall; then
      local -a stale=()
      mapfile -t stale < <(cargo install-update -l 2>/dev/null | awk '$NF == "Yes" {print $1}' || true)
      if ((${#stale[@]} > 0)); then
        run_cmd --show cargo binstall --no-confirm "${stale[@]}"
      fi
    else
      run_cmd --show cargo install-update -a
    fi
  fi

  suggest_binstall

  # gup (nao1215/gup) updates binaries installed with `go install`
  if require_cmd gup; then
    step "Updating Go binaries..."
    # rmapi is built from a local clone; its go.mod has `replace` directives that break `go install`
    run_cmd --show gup update --exclude rmapi
  fi

  update_rbenv_ruby

  # Skip macOS system Ruby (/usr/bin/gem): it is frozen at 2.6 and current gems no longer support it
  if require_cmd gem && [[ "$(command -v gem)" != /usr/bin/* ]]; then
    step "Updating Ruby gems..."
    # RubyGems itself: only for rbenv Rubies; Homebrew's Ruby gets its RubyGems from `brew upgrade`
    local rbenv_ruby=false
    if require_cmd rbenv && [[ "$(rbenv version-name 2>/dev/null || true)" != system ]]; then rbenv_ruby=true; fi
    if "$rbenv_ruby"; then
      local rg_have rg_latest
      rg_have=$(gem --version 2>/dev/null || true)
      rg_latest=$(gem search --remote --exact rubygems-update 2>/dev/null | awk -F'[()]' '/^rubygems-update / {print $2}' || true)
      if [[ -n $rg_latest && $rg_latest != "$rg_have" ]]; then
        step "Updating RubyGems %s -> %s..." "${rg_have:-unknown}" "$rg_latest"
        run_cmd --show gem update --system "$rg_latest" --no-document
      fi
    fi
    # Default gems (rdoc, reline, ...) belong to the Homebrew Ruby formula and are not writable: leave them to `brew upgrade`
    local -a gem_defaults=() gem_stale=() gem_todo=()
    local g
    mapfile -t gem_defaults < <(gem list --local 2>/dev/null | awk '/\(default: [^,)]*\)$/ {print $1}' || true)
    mapfile -t gem_stale < <(gem outdated 2>/dev/null | awk '{print $1}' || true)
    for g in "${gem_stale[@]}"; do
      [[ -n $g && " ${gem_defaults[*]} " != *" $g "* ]] && gem_todo+=("$g")
    done
    if ((${#gem_todo[@]} > 0)); then
      # rbenv/Homebrew gem dirs are writable; --user-install would put gems (and their executables) off PATH
      local -a gem_args=(update)
      [[ -w "$(gem env gemdir 2>/dev/null)" ]] || gem_args+=(--user-install)
      run_cmd --show gem "${gem_args[@]}" "${gem_todo[@]}"
    fi
    # rbenv's gem hook usually rehashes, but make new executables' shims certain
    if "$rbenv_ruby"; then run_cmd rbenv rehash; fi
  fi

  if require_cmd uv; then
    step "Updating uv tools & python..."
    run_cmd --show uv tool upgrade --all --pre
    run_cmd --show uv python upgrade
  fi

  step "Cleaning language package caches..."
  if require_cmd python3; then run_cmd --show python3 -m pip cache purge; fi
  # cargo-cache is a third-party subcommand: `cargo install cargo-cache`
  if require_cmd cargo-cache; then run_cmd --show cargo cache -a; fi
  if require_cmd go; then run_cmd --show go clean -modcache; fi
  if require_cmd gem; then run_cmd --show gem cleanup; fi
}
