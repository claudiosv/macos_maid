# Stages: macOS and Homebrew updates.

stage_macos_updates() {
  require_cmd softwareupdate || return 0
  step "Checking macOS updates..."
  # Kick the background daemon to prep future updates
  run_cmd --bg sudo softwareupdate --background --force

  local su_output
  su_output="$(sudo softwareupdate --list --all 2>&1 || true)"
  verbose "$su_output"

  if grep -Fq "No new software available" <<<"$su_output"; then
    step "macOS is already up to date."
  elif "$DO_UPDATES"; then
    step "Installing macOS updates..."
    # --show so you can see the Apple progress bar
    run_cmd --show sudo softwareupdate --install --all --agree-to-license
  else
    step "macOS updates are available:"
    printf '%s\n' "$su_output"
    step "DO_UPDATES is false. Skipping install..."
  fi
}

# Xcode (only if xcodes is present and some Xcode is installed): install the latest release when it is not installed.
stage_xcode() {
  require_cmd xcodes || return 0
  grep -q . < <(xcodes installed 2>/dev/null) || return 0
  step "Checking Xcode version..."
  local latest
  # Skip betas, release candidates and GM seeds, as `xcodes install --latest` does
  latest="$(xcodes list 2>/dev/null | grep -vE 'Beta|Release Candidate|GM' | grep -E '^[0-9]' | tail -n 1 || true)"
  verbose "Latest Xcode: $latest"
  [[ -n $latest ]] || return 0
  local version="${latest%% *}"
  if [[ $latest != *"(Installed)"* ]]; then
    if ! "$DO_UPDATES"; then
      step "A newer Xcode is available: %s" "$latest"
      step "DO_UPDATES is false. Skipping install..."
      return 0
    fi
    step "Installing Xcode %s..." "$version"
    run_cmd --show xcodes install --latest --select --experimental-unxip --empty-trash
  else
    step "Xcode is already up to date."
  fi
  "$DO_UPDATES" || return 0
  run_cmd --show sudo xcodes select "$version"
  run_cmd --show sudo xcodebuild -license accept
  run_cmd --show xcodebuild -runFirstLaunch
}

# upgrade_chrome_and_restart: upgrade the google-chrome cask, then restart Chrome if it was running.
upgrade_chrome_and_restart() {
  local was_running=false
  pgrep -xi "Google Chrome" >/dev/null && was_running=true
  step "Upgrading: google-chrome"
  run_cmd --show brew upgrade --cask --greedy --no-ask google-chrome || true
  if "$was_running"; then
    quit_app "Google Chrome" true || true
    relaunch_app "Google Chrome" "/Applications/Google Chrome.app"
  fi
}

# upgrade_filtered kind(formula|cask) exclude...: upgrade outdated packages except the excluded ones.
upgrade_filtered() {
  local kind="$1"
  shift
  local -a exclude=("$@") outdated=() todo=() flags=()
  local pkg
  if [[ "$kind" == "cask" ]]; then flags=(--cask --greedy); else flags=(--formula); fi

  if ((${#exclude[@]} == 0)); then
    run_cmd --show brew upgrade "${flags[@]}" --no-ask || true
    return 0
  fi

  while IFS= read -r pkg; do
    [[ -n ${pkg} ]] && outdated+=("$pkg")
  done < <(brew outdated "${flags[@]}" --greedy --quiet || true)

  for pkg in "${outdated[@]}"; do
    if [[ " ${exclude[*]} " != *" ${pkg} "* ]]; then todo+=("$pkg"); fi
  done

  local chrome_done=false
  if [[ "$kind" == "cask" && " ${todo[*]} " == *" google-chrome "* ]]; then
    chrome_done=true
    upgrade_chrome_and_restart
    local -a rest=()
    for pkg in "${todo[@]}"; do
      [[ "$pkg" == "google-chrome" ]] || rest+=("$pkg")
    done
    todo=("${rest[@]}")
  fi

  if ((${#todo[@]} > 0)); then
    step "Upgrading: %s" "${todo[*]}"
    run_cmd --show brew upgrade "${flags[@]}" --no-ask "${todo[@]}" || true
  elif ! "$chrome_done"; then
    step "No %ss to upgrade" "$kind"
  fi
}

stage_brew() {
  require_cmd brew || return 0
  step "Updating Homebrew..."
  run_cmd brew update

  step "Upgrading formulae..."
  upgrade_filtered formula "${EXCLUDE_FORMULAE[@]}"

  step "Upgrading Homebrew casks..."
  upgrade_filtered cask "${EXCLUDE_CASKS[@]}"

  step "Cleaning Homebrew cache..."
  run_cmd --show brew tap --repair
  run_cmd brew cleanup --scrub --prune=all
  run_cmd --show brew services cleanup

  local bcache
  bcache="$(brew --cache 2>/dev/null || true)"
  if [[ -n "$bcache" ]]; then safe_rm "$bcache"; fi

  run_cmd --show brew doctor

  step "Done brewing..."
}
