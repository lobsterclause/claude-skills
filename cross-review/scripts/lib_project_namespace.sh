# lib_project_namespace.sh — shared `derive_project()` for the fingerprint
# namespace (issue #39: fixing this in two scripts independently is how they
# drift; this file is sourced by fingerprint_findings.sh and
# migrate_finding_namespace.sh so there is exactly one derivation).
#
# derive_project <repo_root>
#   Echoes a namespace string that is stable per repo IDENTITY rather than
#   per checkout directory name. Two clones of the same repo (different
#   directory names) get the SAME namespace; two unrelated repos that happen
#   to share a directory basename (the bug in #39 — "api" and "api") get
#   DIFFERENT namespaces.
#
#   - Has an `origin` remote: "remote:<lowercased host>/<owner>/<repo>",
#     credentials/.git-suffix/trailing-slash stripped. Known public forge
#     protocols continue sharing one namespace. Other SSH remotes use
#     "remote-ssh:<host>//path" or "remote-ssh:<host>/~/path", so even a
#     marker-shaped HTTP URL cannot collide with them. Only the
#     HOST is lowercased — owner/repo keep exact case, matching the
#     already-shipped rule that fingerprint inputs stay case-sensitive
#     except where explicitly normalized (d619a3b, codex P2 PR #38).
#   - No `origin` remote: "path:<absolute, symlink-resolved repo root>" —
#     still unique per checkout, so two no-remote repos with the same
#     basename in different directories don't collide either.
#
#   The "remote:"/"remote-ssh:"/"path:" prefixes keep namespace kinds
#   distinct (a remote literally named "path:/foo" cannot spoof the
#   no-remote fallback).
#
# Not sourced (no shebang, no set -e of its own) — inherits the caller's
# shell options. Callers must have already verified $1 is a real directory.

derive_project() {
  local repo_root="$1" remote_url host host_lc path_part authority ssh_path forge prefix="remote"

  remote_url="$(git -C "$repo_root" remote get-url origin 2>/dev/null || true)"

  if [[ -n "$remote_url" ]]; then
    # Strip protocol (https://, http://, ssh://, git://) and any userinfo
    # (user:pass@ or x-access-token:TOKEN@) so a credential embedded in the
    # remote URL never ends up baked into a fingerprint id.
    host="$remote_url"
    host="${host#*://}"
    host="${host#*@}"
    # Public forge paths are repository slugs, not local server paths.
    # For other SSH hosts, retain an explicit root/home distinction.
    # Do not infer a forge from a path's shape or lookup server configuration.
    if [[ "$remote_url" == [sS][sS][hH]://* && "$host" == */* ]]; then
      authority="${host%%/*}"
      ssh_path="${host#*/}"
      forge="$(printf '%s' "$authority" | tr '[:upper:]' '[:lower:]')"
      case "$forge" in
        github.com|gitlab.com|bitbucket.org) ;;
        *)
          prefix="remote-ssh"
          case "$ssh_path" in
            '~/'*|'~'*/*) ;; # SSH URL's /~user/ syntax is tilde-relative
            *) host="$authority//$ssh_path" ;;
          esac
          ;;
      esac
    elif [[ "$remote_url" != *"://"* && "$host" == *:* ]]; then
      # In bracketed IPv6, internal colons are part of the host; split
      # at the colon after the closing bracket, not at the first colon.
      if [[ "$host" == \[*\]:* ]]; then
        authority="${host%%]*}]"
        ssh_path="${host#*]:}"
      else
        authority="${host%%:*}"
        ssh_path="${host#*:}"
      fi
      if [[ -n "$authority" && "$authority" != */* && -n "$ssh_path" ]]; then
        forge="$(printf '%s' "$authority" | tr '[:upper:]' '[:lower:]')"
        case "$forge" in
          github.com|gitlab.com|bitbucket.org) host="$authority/${ssh_path#/}" ;;
          *)
            prefix="remote-ssh"
            case "$ssh_path" in
              /*|'~/'*|'~'*/*) host="$authority/$ssh_path" ;;
              *) host="$authority/~/$ssh_path" ;;
            esac
            ;;
        esac
      else
        # Retain legacy handling for unsupported/local path syntax.
        # Replacement side unescaped for Bash 3.2 (#160).
        host="${host/://}"
      fi
    fi
    host="${host%/}"
    host="${host%.git}"
    # Lowercase only the host (first path component); leave owner/repo as-is.
    path_part="${host#*/}"
    host="${host%%/*}"
    if [[ "$path_part" == "$host" ]]; then
      # No slash at all — malformed/local remote with no owner/repo; fall
      # through to the path-based namespace instead of trusting this.
      remote_url=""
    else
      host_lc="$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')"
      printf '%s:%s/%s\n' "$prefix" "$host_lc" "$path_part"
      return 0
    fi
  fi

  # No usable remote — namespace on the absolute, symlink-resolved repo
  # root instead. `cd ... && pwd -P` resolves symlinks the same way
  # `git rev-parse --show-toplevel` already does for repo_root callers.
  printf 'path:%s\n' "$(cd "$repo_root" && pwd -P)"
}
