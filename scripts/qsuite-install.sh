#!/usr/bin/env bash
set -euo pipefail

usage() {
    can <<EOF
Usage: $0 [OPTIONS]

All arguments are optional. Missing values will be prompted interactively.

Options:
  --type TYPE          Repository type: client, server, or pentesting
  --host HOST          Host name (flake output) to install
  --disk DISK          Target disk (e.g., /dev/nvme0n1)
  --repo URL           Flake URL (default: github:QF0xB/dotfiles)
  --rev REV            Flake ref/rev (default: master)
  --restore FILE       Restore /persist from ZFS snapshot stream file
EOF
    exit 1
}

yesno() {
    local prompt="$1"
    local default="${2:-}"

    while true; do
        local prompt_text="$prompt [y/n]"
        [[ -n "$default" ]] && prompt_text="$prompt_text (default: $default)"
        read -rp "$prompt_text " yn
        yn="${yn:-$default}"
        case "$yn" in
            [Yy]*) return 0;;
            [Nn]*) return 1;;
            *) echo "Please answer yes or no.";;
        esac
    done
}

# Validate and set defaults based on repo type
configure_for_type() {
    local repo_type="$1"

    case "$repo_type" in
        client|pentesting)
            echo "Configuring for $repo_type: Using impermanence setup" >&2
            ;;
        server)
            echo "Configuring for server: Using standard ZFS (no impermanence)" >&2
            ENCRYPT="${ENCRYPT:-0}"
            ;;
        *)
            echo "Error: Invalid repository type: $repo_type" >&2
            echo "Valid types: client, server, pentesting" >&2
            exit 1
            ;;
    esac
}

# Convert flake URL to git URL for cloning/validation
flake_to_git_url() {
  local flake_url="$1"
  
  # Handle github:user/repo format - convert to git@github.com
  if [[ "$flake_url" =~ ^github:([^/]+)/(.+)$ ]]; then
    local user="${BASH_REMATCH[1]}"
    local repo="${BASH_REMATCH[2]}"
    repo="${repo%%.git*}"
    repo="${repo%%\?*}"
    echo "git@github.com:${user}/${repo}.git"
    return 0
  fi
  
  # If already in git+ssh:// format, extract git@github.com URL
  if [[ "$flake_url" =~ ^git\+ssh://git@github\.com/([^/]+)/(.+)$ ]]; then
    local user="${BASH_REMATCH[1]}"
    local repo="${BASH_REMATCH[2]}"
    repo="${repo%%.git*}"
    repo="${repo%%\?*}"
    echo "git@github.com:${user}/${repo}.git"
    return 0
  fi
  
  # If it's already in git@ format, return as-is
  if [[ "$flake_url" =~ ^git@github\.com:([^/]+)/(.+)$ ]]; then
    local repo="${BASH_REMATCH[2]}"
    if [[ "$repo" =~ \.git$ ]]; then
      echo "$flake_url"
    else
      echo "${flake_url}.git"
    fi
    return 0
  fi
  
  # Handle git+https:// format - convert to SSH
  if [[ "$flake_url" =~ ^git\+https?://github\.com/([^/]+)/(.+)$ ]]; then
    local user="${BASH_REMATCH[1]}"
    local repo="${BASH_REMATCH[2]}"
    repo="${repo%%.git*}"
    repo="${repo%%\?*}"
    echo "git@github.com:${user}/${repo}.git"
    return 0
  fi
  
  # Handle https://github.com format - convert to SSH
  if [[ "$flake_url" =~ ^https?://github\.com/([^/]+)/(.+)$ ]]; then
    local user="${BASH_REMATCH[1]}"
    local repo="${BASH_REMATCH[2]}"
    repo="${repo%%.git*}"
    repo="${repo%%\?*}"
    echo "git@github.com:${user}/${repo}.git"
    return 0
  fi
  
  # Fallback: return as-is
  echo "$flake_url"
}

# Validate that repository and branch/rev exist
# Returns the git URL via a variable reference (so logs are preserved)
validate_repo_and_branch() {
  local repo_url="$1"
  local rev="$2"
  local -n git_url_out="$3"  # Use nameref to return the git URL
  
  echo "Validating repository and branch..."
  
  # Convert flake URL to git URL
  local git_url
  git_url=$(flake_to_git_url "$repo_url")
  
  echo "Testing if repository is accessible: $git_url"

  # Test if repository is accessible
  if ! git ls-remote --exit-code "$git_url" >/dev/null 2>&1; then
    echo "Error: Repository not found or not accessible: $git_url" >&2
    echo "Please check:" >&2
    echo "  - The repository URL is correct" >&2
    echo "  - You have SSH access to the repository (for private repos)" >&2
    echo "  - Your SSH keys are set up correctly" >&2
    exit 1
  fi

  echo "Testing if branch/rev exists: $rev"
  
  # Test if branch/rev exists
  if ! git ls-remote --exit-code --heads --tags "$git_url" "$rev" >/dev/null 2>&1; then
    # Try as a commit hash (shallow check - just verify it's a valid ref format)
    if ! git ls-remote --exit-code "$git_url" "$rev" >/dev/null 2>&1; then
      echo "Error: Branch/tag/commit '$rev' not found in repository: $git_url" >&2
      echo "Please check that the branch, tag, or commit exists." >&2
      exit 1
    fi
  fi
  
  echo "✓ Repository and branch validated successfully"
  
  # Return the git URL via nameref
  git_url_out="$git_url"
}

clone_repository() {
  local git_url="$1"
  local rev="$2"
  local target_dir="${3:-}"

  # Extract repo name from git URL for default target directory
  if [[ -z "$target_dir" ]]; then
    if [[ "$git_url" =~ ([^/]+)\.git$ ]]; then
      target_dir="${BASH_REMATCH[1]}"
    else
      target_dir="repo"
    fi
  fi

  echo "Cloning repository: $git_url (rev: $rev) to $target_dir"
  
  # Clone the repository
  if ! git clone --depth 1 --branch "$rev" "$git_url" "$target_dir" 2>/dev/null; then
    # Try without branch (might be a commit hash or tag)
    if ! git clone --depth 1 "$git_url" "$target_dir" 2>/dev/null; then
      echo "Error: Failed to clone repository: $git_url" >&2
      exit 1
    fi
    
    # If we cloned without branch, try to checkout the specific rev
    if [[ -d "$target_dir/.git" ]]; then
      (cd "$target_dir" && git fetch --depth 1 origin "$rev" 2>/dev/null && git checkout "$rev" 2>/dev/null || true)
    fi
  fi
  
  echo "$target_dir"
}

# Convert flake URL to SSH format for nixos-install (git+ssh://)
# This ensures private repos work without using HTTPS/API
flake_to_install_url() {
  local flake_url="$1"
  local rev="$2"
  
  # Handle github:user/repo format - convert to git+ssh://
  if [[ "$flake_url" =~ ^github:([^/]+)/(.+)$ ]]; then
    local user="${BASH_REMATCH[1]}"
    local repo="${BASH_REMATCH[2]}"
    repo="${repo%%.git*}"
    repo="${repo%%\?*}"
    echo "git+ssh://git@github.com/${user}/${repo}?ref=${rev}"
    return 0
  fi
  
  # If already in git+ssh:// format, just add ref if not present
  if [[ "$flake_url" =~ ^git\+ssh:// ]]; then
    if [[ "$flake_url" =~ \?ref= ]]; then
      echo "$flake_url"
    else
      echo "${flake_url}?ref=${rev}"
    fi
    return 0
  fi
  
  # If it's already in git@ format, convert to git+ssh://
  if [[ "$flake_url" =~ ^git@github\.com:([^/]+)/(.+)$ ]]; then
    local user="${BASH_REMATCH[1]}"
    local repo="${BASH_REMATCH[2]}"
    repo="${repo%%.git*}"
    echo "git+ssh://git@github.com/${user}/${repo}?ref=${rev}"
    return 0
  fi
  
  # Handle git+https:// format - convert to SSH
  if [[ "$flake_url" =~ ^git\+https?://github\.com/([^/]+)/(.+)$ ]]; then
    local user="${BASH_REMATCH[1]}"
    local repo="${BASH_REMATCH[2]}"
    repo="${repo%%.git*}"
    repo="${repo%%\?*}"
    echo "git+ssh://git@github.com/${user}/${repo}?ref=${rev}"
    return 0
  fi
  
  # Handle https://github.com format - convert to SSH
  if [[ "$flake_url" =~ ^https?://github\.com/([^/]+)/(.+)$ ]]; then
    local user="${BASH_REMATCH[1]}"
    local repo="${BASH_REMATCH[2]}"
    repo="${repo%%.git*}"
    repo="${repo%%\?*}"
    echo "git+ssh://git@github.com/${user}/${repo}?ref=${rev}"
    return 0
  fi
  
  # Fallback: return as-is (might be a path or other format)
  echo "$flake_url"
}

# Check if we need to enter nix shell (before argument parsing to preserve args)
if ! command -v disko >/dev/null 2>&1; then
  # Re-execute with nix shell, preserving all original arguments
  exec nix shell \
    nixpkgs#util-linux \
    nixpkgs#zfs \
    nixpkgs#cryptsetup \
    nixpkgs#git \
    nixpkgs#disko \
    --command bash "$0" "$@"
fi

# Parse command-line arguments
REPO_TYPE=""
HOST=""
DISK=""
REPO=""
REV=""
RESTORE=""

while [[ $# -gt 0 ]]; do
    case $1 in
        --type)
            REPO_TYPE="$2"
            shift 2
            ;;
        --host)
            HOST="$2"
            shift 2
            ;;
        --disk)
            DISK="$2"
            shift 2
            ;;
        --repo)
            REPO="$2"
            shift 2
            ;;
        --rev)
            REV="$2"
            shift 2
            ;;
        --restore)
            RESTORE="$2"
            shift 2
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage
            ;;
    esac
done

# Prompt for missing values (or all if --interactive is set)
if [[ -z "$REPO_TYPE" ]]; then
    default_choice=""
    echo "Repository type:"
    echo "  1) client (desktop/laptop with impermanence)"
    echo "  2) server (standard ZFS, no impermanence)"
    echo "  3) pentesting (with impermanence)"
    prompt="Select type [1-3]"
    [[ -n "${default_choice:-}" ]] && prompt="$prompt (default: $default_choice)"
    prompt="$prompt: "
    while true; do
        read -rp "$prompt" choice
        choice="${choice:-${default_choice:-}}"
        case "$choice" in
            1) REPO_TYPE="client"; break;;
            2) REPO_TYPE="server"; break;;
            3) REPO_TYPE="pentesting"; break;;
            *) echo "Please enter 1, 2, or 3.";;
        esac
    done
fi

if [[ -z "$REPO" ]]; then
    default_repo=""
    [[ -n "$REPO_TYPE" ]] && case "$REPO_TYPE" in
        client) default_repo="github:QF0xB/qnix-client";;
        server) default_repo="github:QF0xB/qnix-server";;
        pentesting) default_repo="github:QF0xB/qnix-pentesting";;
    esac
    prompt="Flake URL"
    [[ -n "$default_repo" ]] && prompt="$prompt [default: $default_repo]"
    prompt="$prompt: "
    read -rp "$prompt" input_repo
    REPO="${input_repo:-$default_repo}"

    if [[ -z "$REPO" ]]; then
        echo "Error: Flake URL must not be empty." >&2
        exit 1
    fi
fi

if [[ -z "$REV" ]]; then
    default_rev="main"
    prompt="Flake ref/rev"
    [[ -n "$default_rev" ]] && prompt="$prompt [default: $default_rev]"
    prompt="$prompt: "
    read -rp "$prompt" input_rev
    REV="${input_rev:-$default_rev}"
fi

# Validate repository and branch exist before proceeding
# Get the git URL (logs are preserved, git URL returned via variable)
validate_repo_and_branch "$REPO" "$REV" GIT_URL

# Clone repository using the validated git URL
CLONED_DIR=$(clone_repository "$GIT_URL" "$REV")