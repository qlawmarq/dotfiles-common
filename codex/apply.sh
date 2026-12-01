# Sourced by the platform Codex module.
. "$CODEX_COMMON_DIR/lib.sh" || exit 1

if ! command_exists codex || ! codex --version; then
    print_error 'A working Codex CLI is required.'
    exit 1
fi

if ! command_exists jq; then
    print_error 'jq is required. Install it through the system package module.'
    exit 1
fi

umask 077
mkdir -p "$(dirname "$LIVE_SETTINGS")" || exit 1
WORK=$(mktemp -d "$(dirname "$LIVE_SETTINGS")/.dotfiles-stage.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/repo" "$WORK/user" || exit 1
cp "$REPO_SETTINGS" "$WORK/repo/config.toml" || exit 1

if [ -L "$LIVE_SETTINGS" ]; then
    print_error "Resolve the configuration symlink before applying: $LIVE_SETTINGS"
    exit 1
fi

if [ -f "$LIVE_SETTINGS" ]; then
    cp "$LIVE_SETTINGS" "$WORK/original" || exit 1
    cp "$WORK/original" "$WORK/user/config.toml" || exit 1
else
    cp "$REPO_SETTINGS" "$WORK/user/config.toml" || exit 1
fi

if ! REPO=$(codex_read_config "$WORK/repo") || ! LIVE=$(codex_read_config "$WORK/user"); then
    print_error 'Could not read Codex configuration.'
    exit 1
fi

# Match Claude Code's settings merge. Own permissions and preserve local
# preferences. Retire only the Azure provider and profile managed here.
EDITS=$(jq -cn --argjson repo "$REPO" --argjson live "$LIVE" --argjson notify "${CODEX_DEFAULT_NOTIFY:-null}" '
    $repo
    | if $live | has("file_opener") then del(.file_opener) else . end
    | if $notify != null and ($live | has("notify") | not) then .notify = $notify else . end
    | if $notify == null and $live.notify == ["bash", "-lc", "afplay /System/Library/Sounds/Ping.aiff"]
      then .notify = null else . end
    | . + {model:null, model_reasoning_effort:null, default_permissions:null}
    | if $live.model_provider == "azure" then .model_provider = null else . end
    | if $live.profile == "azure-openai" then .profile = null else . end
    | if $live.profiles["azure-openai"] != null then .["profiles.azure-openai"] = null else . end
    | if $live.model_providers.azure != null then .["model_providers.azure"] = null else . end
    | with_entries(select(.value != $live[.key] or (.key | contains("."))))
') || exit 1

if [ "$EDITS" != '{}' ] && ! codex_write_config "$WORK/user" "$EDITS"; then
    print_error 'Could not update Codex configuration.'
    exit 1
fi

if [ -f "$WORK/original" ]; then
    if ! cmp -s "$LIVE_SETTINGS" "$WORK/original"; then
        print_error 'Codex configuration changed during application. Run again.'
        exit 1
    fi
    if cmp -s "$WORK/original" "$WORK/user/config.toml"; then
        print_info 'Codex configuration is already current.'
        exit 0
    fi
    BACKUP_DIR="$(dirname "$LIVE_SETTINGS")/.dotfiles-backups"
    mkdir -p "$BACKUP_DIR" || exit 1
    BACKUP=$(mktemp "$BACKUP_DIR/config-$(date +%Y%m%d-%H%M%S).XXXXXX") || exit 1
    cp "$WORK/original" "$BACKUP" || exit 1
    print_info "Previous configuration saved to $BACKUP"
elif [ -e "$LIVE_SETTINGS" ] || [ -L "$LIVE_SETTINGS" ]; then
    print_error 'Codex configuration appeared during application. Run again.'
    exit 1
fi

if ! mv "$WORK/user/config.toml" "$LIVE_SETTINGS"; then
    print_error 'Could not install Codex configuration.'
    exit 1
fi

print_success "Codex configuration applied to $LIVE_SETTINGS"
