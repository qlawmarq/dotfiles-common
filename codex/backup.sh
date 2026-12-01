# Sourced by the platform Codex module.
. "$CODEX_COMMON_DIR/lib.sh" || exit 1

if [ ! -f "$LIVE_SETTINGS" ]; then
    print_warning "Configuration not found at $LIVE_SETTINGS"
    exit 0
fi
if ! command_exists codex || ! command_exists jq; then
    print_error 'Codex CLI and jq are required.'
    exit 1
fi
if ! confirm 'Back up Codex permission settings into the common submodule?'; then
    print_info 'Skipped'
    exit 0
fi

umask 077
WORK=$(mktemp -d "$CODEX_COMMON_DIR/.dotfiles-stage.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/repo" "$WORK/user" || exit 1
cp "$LIVE_SETTINGS" "$WORK/user/config.toml" || exit 1
cp "$REPO_SETTINGS" "$WORK/original" || exit 1
cp "$WORK/original" "$WORK/repo/config.toml" || exit 1

# Export only the allowlisted permission values. Local paths and credentials
# do not enter the repository.
if ! LIVE=$(codex_read_config "$WORK/user"); then
    print_error 'Could not read Codex configuration.'
    exit 1
fi
EDITS=$(jq -c '
    {
        approval_policy: (.approval_policy | select(. == "on-request" or . == "never") // null),
        approvals_reviewer: (.approvals_reviewer | select(. == "user" or . == "auto_review") // null),
        sandbox_mode: (.sandbox_mode | select(. == "read-only" or . == "workspace-write") // null),
        "sandbox_workspace_write.network_access": .sandbox_workspace_write.network_access
    }
    | with_entries(select(.value != null and (.key != "sandbox_workspace_write.network_access" or (.value | type) == "boolean")))
' <<<"$LIVE") || exit 1

if [ "$EDITS" != '{}' ] && ! codex_write_config "$WORK/repo" "$EDITS"; then
    print_error 'Could not back up Codex configuration.'
    exit 1
fi
if ! cmp -s "$WORK/original" "$REPO_SETTINGS"; then
    print_error 'Repository configuration changed during backup. Run again.'
    exit 1
fi
if cmp -s "$WORK/original" "$WORK/repo/config.toml"; then
    print_info 'Shared Codex configuration is already current.'
    exit 0
fi
chmod 644 "$WORK/repo/config.toml" && mv "$WORK/repo/config.toml" "$REPO_SETTINGS" || exit 1
print_success "Backed up Codex permissions to $REPO_SETTINGS"
print_info 'Commit shared settings changes in modules/common before updating either dotfiles repository.'
