# Directory structure
#
# wt-clone creates the layout below; all other functions can be run from
# anywhere inside it (<repo>/ or any worktree) and take a worktree name as
# argument.
#
#   <repo>/
#   ├── .bare/            Bare clone; holds all branches and worktree metadata.
#   ├── .shared/          Untracked regular files (e.g. .env) shared by all
#   │   └── <file>        worktrees. Names must not clash with tracked paths.
#   ├── main/             Worktree on branch main, tracking origin/main. Made
#   │                     by wt-clone; update it with `git pull`.
#   ├── <name>/           Worktree on branch <name> (`/` becomes `-` in the
#   │                     directory name), based on origin/main but
#   │                     without upstream; the first `git push` creates and
#   │                     tracks origin/<name> (push.autoSetupRemote).
#   │   ├── <file> -> ../.shared/<file>   Symlink made by wt-create.
#   │   └── ...           Checked-out files.
#   └── <name>/           One directory per worktree.
#
# Lifecycle: wt-clone once, then per task wt-create, wt-switch between
# worktrees as needed, and wt-delete.

# Prints the repository directory (the one holding a bare `.bare`) that
# contains the current directory, searching upwards from $PWD.
_wt-root() {
  local dir="${PWD:A}"

  while true; do
    if [[ -d "$dir/.bare" &&
          "$(git -C "$dir/.bare" rev-parse --is-bare-repository 2>/dev/null)" == true ]]; then
      print -r -- "$dir"
      return 0
    fi

    [[ "$dir" == / ]] && break
    dir="${dir:h}"
  done

  echo "Error: Not inside a wt-clone repository (no .bare found)." >&2
  return 1
}

# Clones a repository into a new directory laid out for worktree-based work.
#
# Usage: wt-clone <git-url>. Creates `<repo>/` in the current directory, where
# <repo> is the URL's last path component without `.git`. Configures a fetch
# refspec on `.bare` so remote-tracking branches exist, and requires the remote
# to have a main branch. Fails if the target already exists; on a failed clone
# the empty directory is removed, while later failures leave it in place for
# inspection.
wt-clone() {
  if (( $# != 1 )); then
    echo "Usage: wt-clone <git-url>" >&2
    return 1
  fi

  local git_url="$1"
  local repo_name="${git_url:t}"
  repo_name="${repo_name%.git}"

  if [[ -z "$repo_name" || "$repo_name" == "." || "$repo_name" == ".." ]]; then
    echo "Error: Could not derive repository name from: $git_url" >&2
    return 1
  fi

  if ! command -v git >/dev/null 2>&1; then
    echo "Error: git is not installed or not in PATH." >&2
    return 1
  fi

  if [[ -e "$repo_name" || -L "$repo_name" ]]; then
    echo "Error: '$repo_name' already exists." >&2
    return 1
  fi

  if ! mkdir -- "$repo_name"; then
    echo "Error: Could not create repository directory '$repo_name'." >&2
    return 1
  fi

  if ! git clone --bare -- "$git_url" "$repo_name/.bare"; then
    echo "Error: Git clone failed." >&2
    rmdir -- "$repo_name" 2>/dev/null
    return 1
  fi

  if ! git -C "$repo_name/.bare" config remote.origin.fetch \
    '+refs/heads/*:refs/remotes/origin/*'; then
    echo "Error: Could not configure origin fetch refspec." >&2
    echo "Repository left at '$repo_name' for inspection." >&2
    return 1
  fi

  # Lets the first `git push` of a new branch create and track origin/<name>.
  if ! git -C "$repo_name/.bare" config push.autoSetupRemote true; then
    echo "Error: Could not configure push.autoSetupRemote." >&2
    echo "Repository left at '$repo_name' for inspection." >&2
    return 1
  fi

  if ! git -C "$repo_name/.bare" fetch origin; then
    echo "Error: Could not fetch remote branches." >&2
    echo "Repository left at '$repo_name' for inspection." >&2
    return 1
  fi

  # The bare clone copied main to a local branch that fetches never update.
  # -B resets it to origin/main and --track lets `git pull` keep it current.
  if ! git -C "$repo_name/.bare" worktree add --track -B main \
    "$PWD/$repo_name/main" origin/main; then
    echo "Error: Could not create main worktree." >&2
    echo "Repository left at '$repo_name' for inspection." >&2
    return 1
  fi

  if ! mkdir -- "$repo_name/.shared"; then
    echo "Error: Could not create shared directory." >&2
    echo "Repository left at '$repo_name' for inspection." >&2
    return 1
  fi

  echo
  echo "Repository initialized:"
  echo "  Repository: $repo_name/.bare"
  echo "  Main:       $repo_name/main"
  echo "  Shared:     $repo_name/.shared"
}

# Creates a worktree with a new branch based on the latest origin/main.
#
# Usage: wt-create <name>. <name> must be a valid, unused branch name; its
# directory is <name> with `/` replaced by `-` (feature/x -> feature-x). Fails
# before making changes if `.shared` contains a non-regular file or a file
# whose name is tracked by origin/main. If linking fails, the worktree and
# branch are rolled back. On success, changes into the worktree.
wt-create() {
  local root
  root="$(_wt-root)" || return 1

  ( builtin cd -q -- "$root" && _wt-create "$@" ) || return
  builtin cd -- "$root/${1//\//-}"
}

# Does the work of wt-create; must run in the repository directory.
_wt-create() {
  if (( $# != 1 )); then
    echo "Usage: wt-create <name>" >&2
    return 1
  fi

  local name="$1"
  local bare=".bare"
  local shared=".shared"

  if [[ ! -d "$bare" ||
        "$(git -C "$bare" rev-parse --is-bare-repository 2>/dev/null)" != true ]]; then
    echo "Error: No bare Git repository found at .bare." >&2
    return 1
  fi

  if [[ ! -d "$shared" ]]; then
    echo "Error: No shared directory found at .shared." >&2
    return 1
  fi

  if [[ -z "$name" || "$name" == "." || "$name" == ".." ]]; then
    echo "Error: Invalid worktree name: '$name'." >&2
    return 1
  fi

  if ! git check-ref-format --branch "$name" >/dev/null 2>&1; then
    echo "Error: '$name' is not a valid Git branch name." >&2
    return 1
  fi

  local dir="${name//\//-}"

  if [[ -e "$dir" || -L "$dir" ]]; then
    echo "Error: '$dir' already exists." >&2
    return 1
  fi

  if git -C "$bare" show-ref --verify --quiet "refs/heads/$name"; then
    echo "Error: Local branch '$name' already exists." >&2
    return 1
  fi

  echo "Fetching origin/main..."

  # No --prune: wt-delete relies on cached origin/<name> refs of branches
  # that the remote deleted after merging.
  if ! git -C "$bare" fetch origin main; then
    echo "Error: Could not fetch origin/main." >&2
    return 1
  fi

  if ! git -C "$bare" show-ref --verify --quiet \
    "refs/remotes/origin/main"; then
    echo "Error: origin/main does not exist." >&2
    return 1
  fi

  local -a shared_files
  local shared_file
  local shared_name

  # Collect and validate shared files before creating the worktree.
  shared_files=("$PWD/$shared"/*(DN))

  for shared_file in "${shared_files[@]}"; do
    # Only regular files are supported.
    # Symlinks inside .shared are not supported.
    if [[ -L "$shared_file" ]]; then
      echo "Error: Shared entry '${shared_file:t}' is a symlink." >&2
      echo "Only regular files are supported in .shared." >&2
      return 1
    fi

    if [[ ! -f "$shared_file" ]]; then
      echo "Error: Shared entry '${shared_file:t}' is not a regular file." >&2
      return 1
    fi

    shared_name="${shared_file:t}"

    if [[ -n "$(
      git -C "$bare" ls-tree --name-only origin/main -- "$shared_name"
    )" ]]; then
      echo "Error: Shared file '$shared_name' conflicts with a path tracked by origin/main." >&2
      return 1
    fi
  done

  local worktree="$PWD/$dir"

  # Create a new branch and worktree from the latest origin/main. --no-track
  # keeps origin/main from becoming the branch's upstream.
  if ! git -C "$bare" worktree add \
    --no-track \
    -b "$name" \
    "$worktree" \
    origin/main; then

    echo "Error: Could not create worktree '$name'." >&2
    echo "Check 'git -C .bare worktree list' for any partial state." >&2
    return 1
  fi

  # Link shared files into the new worktree.
  for shared_file in "${shared_files[@]}"; do
    shared_name="${shared_file:t}"

    if ! ln -s \
      "../$shared/$shared_name" \
      "$worktree/$shared_name"; then

      echo "Error: Could not link shared file '$shared_name'." >&2
      echo "Rolling back worktree creation..." >&2

      # Remove symlinks created by this function.
      local linked_file
      local linked_name

      for linked_file in "${shared_files[@]}"; do
        linked_name="${linked_file:t}"

        if [[ -L "$worktree/$linked_name" &&
              "$(readlink "$worktree/$linked_name")" == "../$shared/$linked_name" ]]; then
          rm -- "$worktree/$linked_name"
        fi
      done

      # Remove the worktree using Git.
      if git -C "$bare" worktree remove "$worktree"; then
        # Remove the branch only after successful worktree removal.
        if ! git -C "$bare" branch -D "$name"; then
          echo "Warning: Worktree removed, but branch '$name' remains." >&2
          echo "Remove it manually after inspection." >&2
        fi
      else
        echo "Warning: Automatic rollback failed." >&2
        echo "Inspect the worktree before removing it manually:" >&2
        echo "  $worktree" >&2
      fi

      return 1
    fi
  done

  echo
  echo "Worktree created:"
  echo "  Directory: $worktree"
  echo "  Branch:    $name"
  echo "  Base:      origin/main"
}

# Changes the current directory to an existing worktree, e.g. `wt-switch main`.
#
# Usage: wt-switch <name>, where <name> is a branch (feature/x) or directory
# (feature-x) name. Fails if the worktree does not exist or is not registered
# with `.bare`.
wt-switch() {
  if (( $# != 1 )); then
    echo "Usage: wt-switch <name>" >&2
    return 1
  fi

  local name="$1"
  local root
  root="$(_wt-root)" || return 1
  local worktree="$root/${name//\//-}"

  if [[ -z "$name" || "$name" == "." || "$name" == ".." ]]; then
    echo "Error: Invalid worktree name: '$name'." >&2
    return 1
  fi

  if [[ ! -d "$worktree" ]]; then
    echo "Error: Worktree '$name' does not exist." >&2
    return 1
  fi

  worktree="${worktree:A}"

  if ! git -C "$root/.bare" worktree list --porcelain |
    grep -Fxq "worktree $worktree"; then
    echo "Error: '$name' does not belong to .bare." >&2
    return 1
  fi

  builtin cd -- "$worktree"
}

# Fails unless a worktree can be deleted without losing work.
#
# Usage: _wt-check-deletable <name> <worktree>, where <worktree> is the
# worktree's resolved absolute path. Requires a clean worktree (shared symlinks
# excepted) whose branch <name> is fully contained in origin/main or in
# origin/<name> (i.e. pushed; covers squash and rebase merges). Fetches origin
# # first, without pruning, so origin/<name> survives the remote deleting it.
# Also fails if a shared symlink is missing, points elsewhere, or is tracked by
# Git, since wt-delete removes these symlinks explicitly.
_wt-check-deletable() {
  local name="$1"
  local worktree="$2"
  local bare=".bare"
  local shared=".shared"

  # Validate shared symlinks and exclude only known shared paths
  # from the working-tree status check.
  local -a status_pathspecs
  status_pathspecs=(.)

  local shared_file
  local shared_name
  local worktree_file
  local expected_target

  for shared_file in "$PWD/$shared"/*(DN); do
    if [[ ! -f "$shared_file" || -L "$shared_file" ]]; then
      echo "Error: Unsupported shared entry '${shared_file:t}'." >&2
      echo "Only regular files are supported in .shared." >&2
      return 1
    fi

    shared_name="${shared_file:t}"
    worktree_file="$worktree/$shared_name"
    expected_target="../$shared/$shared_name"

    if [[ ! -L "$worktree_file" ]]; then
      echo "Error: Expected shared symlink is missing: '$shared_name'." >&2
      return 1
    fi

    if [[ "$(readlink "$worktree_file")" != "$expected_target" ]]; then
      echo "Error: Shared symlink '$shared_name' has an unexpected target." >&2
      return 1
    fi

    if git -C "$worktree" ls-files --error-unmatch \
      -- "$shared_name" >/dev/null 2>&1; then
      echo "Error: Shared path '$shared_name' is tracked by Git." >&2
      return 1
    fi

    status_pathspecs+=(":(top,exclude,literal)$shared_name")
  done

  # Reject tracked changes and non-ignored untracked files.
  # Validated shared symlinks are intentionally excluded.
  local changes
  changes="$(
    git -C "$worktree" status \
      --porcelain \
      --untracked-files=all \
      -- "${status_pathspecs[@]}"
  )" || {
    echo "Error: Could not inspect worktree status." >&2
    return 1
  }

  if [[ -n "$changes" ]]; then
    echo "Error: Worktree '$name' contains uncommitted changes:" >&2
    printf '%s\n' "$changes" >&2
    echo "Use 'wt-delete --force $name' to discard them." >&2
    return 1
  fi

  # Refresh remote-tracking branches before checking published commits.
  echo "Fetching origin..."

  if ! git -C "$bare" fetch origin; then
    echo "Error: Could not fetch origin." >&2
    return 1
  fi

  if ! git -C "$bare" show-ref --verify --quiet \
    refs/remotes/origin/main; then
    echo "Error: origin/main does not exist." >&2
    return 1
  fi

  # Protect unpublished commits.
  if ! git -C "$bare" merge-base --is-ancestor \
    "refs/heads/$name" \
    refs/remotes/origin/main &&
     ! { git -C "$bare" show-ref --verify --quiet "refs/remotes/origin/$name" &&
         git -C "$bare" merge-base --is-ancestor \
           "refs/heads/$name" \
           "refs/remotes/origin/$name"; }; then

    echo "Error: Branch '$name' contains commits not in origin/main or origin/$name." >&2
    echo "Push them first, or use 'wt-delete --force $name' to discard them." >&2
    return 1
  fi
}

# Removes a worktree and its branch.
#
# Usage: wt-delete [--force] <name>, where <name> is a branch (feature/x) or
# directory (feature-x) name. The worktree's checked-out branch must map to
# that directory; that branch is the one deleted.
# Without --force, refuses to delete anything unless _wt-check-deletable
# passes, so no work can be lost; it then removes the shared symlinks, the
# worktree and the branch. With --force, skips those checks and discards
# uncommitted changes, untracked files and unpublished commits. If the current
# directory was inside the deleted worktree, changes to the repository directory.
wt-delete() {
  local root
  root="$(_wt-root)" || return 1

  ( builtin cd -q -- "$root" && _wt-delete "$@" ) || return
  [[ -d "$PWD" ]] || builtin cd -- "$root"
}

# Does the work of wt-delete; must run in the repository directory.
_wt-delete() {
  local force=false

  if [[ "$1" == --force ]]; then
    force=true
    shift
  fi

  if (( $# != 1 )); then
    echo "Usage: wt-delete [--force] <name>" >&2
    return 1
  fi

  local name="$1"
  local bare=".bare"
  local shared=".shared"
  local dir="${name//\//-}"
  local worktree="$PWD/$dir"

  # Validate repository structure.
  if [[ ! -d "$bare" ||
        "$(git -C "$bare" rev-parse --is-bare-repository 2>/dev/null)" != true ]]; then
    echo "Error: No bare Git repository found at .bare." >&2
    return 1
  fi

  if [[ ! -d "$shared" ]]; then
    echo "Error: No shared directory found at .shared." >&2
    return 1
  fi

  # Validate worktree name.
  if [[ -z "$name" || "$name" == "." || "$name" == ".." ]]; then
    echo "Error: Invalid worktree name: '$name'." >&2
    return 1
  fi

  if ! git check-ref-format --branch "$name" >/dev/null 2>&1; then
    echo "Error: '$name' is not a valid Git branch name." >&2
    return 1
  fi

  # Validate worktree.
  if [[ ! -d "$worktree" ]]; then
    echo "Error: Worktree '$name' does not exist." >&2
    return 1
  fi

  worktree="$(cd "$worktree" && pwd -P)" || return 1

  if [[ "$(git -C "$worktree" rev-parse --is-inside-work-tree 2>/dev/null)" != true ]]; then
    echo "Error: '$name' is not a Git worktree." >&2
    return 1
  fi

  if ! git -C "$bare" worktree list --porcelain |
    grep -Fxq "worktree $worktree"; then
    echo "Error: '$name' does not belong to .bare." >&2
    return 1
  fi

  # Ensure the expected branch is checked out.
  local branch
  branch="$(git -C "$worktree" branch --show-current)" || return 1

  if [[ -z "$branch" || "${branch//\//-}" != "$dir" ]]; then
    echo "Error: Worktree '$dir' is on branch '$branch', which does not map to it." >&2
    return 1
  fi

  # From here on, act on the actual branch (e.g. feature/x for feature-x).
  name="$branch"

  local -a remove_options
  remove_options=()

  if [[ "$force" == true ]]; then
    # Git's --force also deletes untracked files, including the shared
    # symlinks. It removes symlinks without following them, so .shared
    # stays intact.
    remove_options=(--force)
  else
    _wt-check-deletable "$name" "$worktree" || return 1

    # Remove validated shared symlinks explicitly.
    # Do not remove arbitrary files.
    local shared_file
    local shared_name

    for shared_file in "$PWD/$shared"/*(DN); do
      shared_name="${shared_file:t}"

      if ! rm -- "$worktree/$shared_name"; then
        echo "Error: Could not remove shared symlink '$shared_name'." >&2
        echo "Worktree cleanup aborted." >&2
        return 1
      fi
    done
  fi

  if ! git -C "$bare" worktree remove "${remove_options[@]}" "$worktree"; then
    echo "Error: Could not remove worktree '$name'." >&2
    echo "The local branch was not deleted." >&2
    return 1
  fi

  # Either the checks proved that the branch is integrated, or --force
  # was given.
  if ! git -C "$bare" branch -D "$name"; then
    echo "Warning: Worktree removed, but branch '$name' remains." >&2
    echo "Remove the branch manually after inspection." >&2
    return 1
  fi

  git -C "$bare" worktree prune

  echo
  echo "Worktree removed:"
  echo "  Directory: $worktree"
  echo "  Branch:    $name"
}
