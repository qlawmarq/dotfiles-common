# Shared settings operations for the Codex module.
REPO_SETTINGS="$CODEX_COMMON_DIR/config.toml"
LIVE_SETTINGS="${CODEX_HOME:-$HOME/.codex}/config.toml"

codex_config_request() (
    directory="$1" method="$2" params="$3"
    mkfifo "$directory/request" "$directory/response" || exit 1
    exec 3<>"$directory/request" 4<>"$directory/response"
    (
        exec 3>&- 4>&-
        cd "$directory" || exit 1
        CODEX_HOME="$directory" exec codex app-server --stdio
    ) <&3 >&4 &
    server=$!
    trap 'kill "$server" 2>/dev/null; wait "$server" 2>/dev/null; rm -f "$directory/request" "$directory/response"' EXIT

    printf '%s\n' '{"id":0,"method":"initialize","params":{"clientInfo":{"name":"dotfiles","version":"1"}}}' >&3
    while IFS= read -r -t 15 line <&4; do
        if jq -e '.id == 0' >/dev/null <<<"$line"; then
            jq -e '.result' >/dev/null <<<"$line" || exit 1
            break
        fi
    done
    printf '%s\n' '{"method":"initialized"}' >&3
    jq -cn --arg method "$method" --argjson params "$params" \
        '{id:1,method:$method,params:$params}' >&3 || exit 1
    while IFS= read -r -t 15 line <&4; do
        if jq -e '.id == 1' >/dev/null <<<"$line"; then
            jq -ce '.result' <<<"$line"
            exit $?
        fi
    done
    exit 1
)

codex_read_config() {
    codex_config_request "$1" config/read '{"includeLayers":true}' |
        jq -ce '[.layers[] | select(.name.type == "user") | .config][0] // {}'
}

codex_write_config() {
    local directory="$1" edits="$2" params
    params=$(jq -c '{edits: [to_entries[] | {keyPath:.key,value:.value,mergeStrategy:"replace"}]}' <<<"$edits") || return 1
    codex_config_request "$directory" config/batchWrite "$params" >/dev/null
}
