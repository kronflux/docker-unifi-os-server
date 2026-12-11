# shellcheck shell=bash
# Helpers for Java .properties files and for values that go into them.
#
# Edits keep the file's inode, owner and mode, change only the named key and
# leave every other line as it was, because the file belongs to the UniFi
# Network application and may be bind-mounted on its own.

# prop_escape <value>: the value as it must be written after "key=". Fails for
# characters outside printable ASCII, which the format cannot hold verbatim.
prop_escape() {
    local value="$1" out='' char i
    [[ "$value" =~ ^[\ -~]*$ ]] || return 1
    for ((i = 0; i < ${#value}; i++)); do
        char="${value:i:1}"
        # shellcheck disable=SC1003 # a single backslash is meant
        case "$char" in
            '\' | ':' | '=' | '#' | '!') out+="\\$char" ;;
            ' ')
                if [ "$i" -eq 0 ]; then out+='\ '; else out+=' '; fi
                ;;
            *) out+="$char" ;;
        esac
    done
    printf '%s' "$out"
}

# The awk program shared by prop_get, prop_set and prop_remove. It follows the
# format's rules for comments, key terminators and continuation lines.
# PROP_MODE is get, set or remove; PROP_KEY the key; PROP_LINE the new line.
_prop_awk() {
    PROP_MODE="$1" PROP_KEY="$2" PROP_LINE="${3:-}" awk '
        function key_of(line,    i, c, key) {
            sub(/^[ \t\f]+/, "", line)
            if (line == "" || line ~ /^[#!]/) return ""
            key = ""
            for (i = 1; i <= length(line); i++) {
                c = substr(line, i, 1)
                if (c == "\\") { key = key c substr(line, i + 1, 1); i++; continue }
                if (c == "=" || c == ":" || c == " " || c == "\t" || c == "\f") break
                key = key c
            }
            return key
        }
        function value_of(line,    i, c) {
            sub(/^[ \t\f]+/, "", line)
            for (i = 1; i <= length(line); i++) {
                c = substr(line, i, 1)
                if (c == "\\") { i++; continue }
                if (c == "=" || c == ":" || c == " " || c == "\t" || c == "\f") break
            }
            line = substr(line, i)
            sub(/^[ \t\f]*[=:]?[ \t\f]*/, "", line)
            return line
        }
        function continues(line,    n) {
            n = 0
            while (n < length(line) && substr(line, length(line) - n, 1) == "\\") n++
            return n % 2
        }
        BEGIN { mode = ENVIRON["PROP_MODE"]; want = ENVIRON["PROP_KEY"]; continuation = 0; ours = 0; done = 0 }
        {
            if (!continuation) ours = (key_of($0) == want)
            if (ours) {
                if (mode == "get" && !continuation) found = value_of($0)
                if (mode == "set" && !continuation && !done) { print ENVIRON["PROP_LINE"]; done = 1 }
            } else if (mode != "get") {
                print
            }
            continuation = continues($0)
        }
        END {
            if (mode == "set" && !done) print ENVIRON["PROP_LINE"]
            if (mode == "get") printf "%s", found
        }
    ' "$4"
}

# _prop_rewrite <file> <content>: replaces the content through the same inode.
# The new content is first written to a private file beside it, so that a full
# disk is noticed before the real file is emptied. Where no file can be
# created beside it, such as a single file mounted from the host, the content
# is written directly.
_prop_rewrite() {
    local staged
    if staged="$(mktemp "$1.XXXXXX" 2>/dev/null)"; then
        if { [ -z "$2" ] || printf '%s\n' "$2" >"$staged"; } && cat "$staged" >"$1"; then
            rm -f "$staged"
            return 0
        fi
        rm -f "$staged"
        return 1
    fi
    if [ -n "$2" ]; then
        printf '%s\n' "$2" >"$1"
    else
        : >"$1"
    fi
}

# prop_get <file> <key>: prints the raw value of the key, or nothing.
prop_get() {
    [ -f "$1" ] || return 0
    _prop_awk get "$2" '' "$1"
}

# prop_set <file> <key> <value>: sets the key in an existing file.
prop_set() {
    local file="$1" key="$2" escaped content
    [ -f "$file" ] && [ ! -L "$file" ] || return 1
    [[ "$key" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
    escaped="$(prop_escape "$3")" || return 1
    content="$(_prop_awk set "$key" "$key=$escaped" "$file")" || return 1
    _prop_rewrite "$file" "$content"
}

# prop_remove <file> <key>: removes the key; a missing file or key is fine.
prop_remove() {
    local file="$1" key="$2" content
    [ -e "$file" ] || return 0
    [ -f "$file" ] && [ ! -L "$file" ] || return 1
    content="$(_prop_awk remove "$key" '' "$file")" || return 1
    # Leave the file alone when the key was not there.
    if [ "$content" != "$(cat -- "$file")" ]; then
        _prop_rewrite "$file" "$content"
    fi
}

# prop_create <file> <uid> <gid>: creates an empty file with mode 0640 and the
# given numeric owner when it does not exist.
prop_create() {
    local file="$1"
    [ ! -L "$file" ] || return 1
    [ ! -e "$file" ] || return 0
    [[ "$2" =~ ^[0-9]+$ && "$3" =~ ^[0-9]+$ ]] || return 1
    (umask 077 && : >"$file") || return 1
    chown "$2:$3" "$file" || return 1
    chmod 0640 "$file"
}

# read_secret <VAR>: prints the value of VAR, or the content of the file named
# by FILE__VAR without one trailing line ending (LF or CRLF). Returns 2 when
# both are set and 3 when the file cannot be read. Prints nothing on failure.
read_secret() {
    local name="$1" file_name="FILE__$1" value file
    value="${!name-}"
    file="${!file_name-}"
    if [ -n "$value" ] && [ -n "$file" ]; then
        return 2
    fi
    if [ -n "$file" ]; then
        [ -f "$file" ] && [ -r "$file" ] || return 3
        value="$(cat -- "$file" && printf 'x')" || return 3
        value="${value%x}"
        value="${value%$'\n'}"
        value="${value%$'\r'}"
    fi
    printf '%s' "$value"
}
