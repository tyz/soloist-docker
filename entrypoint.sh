#!/bin/sh
# Store SOLOIST_API_KEY in Soloist's data directory before the daemon starts.
# Soloist uses the stored key when --api-key is absent, so the key survives
# restarts and never appears in the command line (ps). An explicit --api-key/-k
# still overrides the stored key for that run.
#
# Soloist options can also be set through SOLOIST_ARG_<name> environment
# variables, where <name> is the long option with '_' in place of '-'. They
# become arguments in front of the command line arguments; Soloist uses the last
# occurrence of an option, so an explicit argument still wins.
set -eu

data_dir=

# The options that can be set through the environment. Value options produce
# --name=value and need a non-empty value; flags produce a bare --name and must
# be empty. --api-key is deliberately absent: an environment variable would
# expose the key in the process listing, so SOLOIST_API_KEY is the only way.
value_options="device-name data-dir cache-dir cache-size audio-device pipewire-device initial-volume ws single-track"
flag_options="pair verbose"

die() {
    printf 'entrypoint: %s\n' "$*" >&2
    exit 1
}

# Print the names of the SOLOIST_ARG_* variables read from stdin, one per line,
# sorted. Only names are printed; the values are read later. The input is
# NUL-separated, so a value that contains newlines cannot split an entry.
list_arg_names() {
    awk '
        BEGIN { RS = "\0" }
        !/^SOLOIST_ARG_/ { next }
        {
            name = substr($0, 1, index($0, "=") - 1)
            # The shell cannot carry these names through its word splitting
            # (whitespace) or a glob expansion in the loop below (*, ?, [).
            if (index(name, " ") || index(name, "\t") ||
                index(name, "\n") || index(name, "\r") ||
                index(name, "*") || index(name, "?") || index(name, "[")) {
                shown = name
                gsub(/[^ -~]/, "?", shown)
                printf "entrypoint: %s contains characters that cannot be handled\n", shown > "/dev/stderr"
                bad = 1
                next
            }
            names[++count] = name
        }
        END {
            # A fixed order keeps the arguments and the first error stable
            # across runs, since the environment is an unordered list.
            for (i = 1; i <= count; i++)
                for (j = i + 1; j <= count; j++)
                    if (names[j] < names[i]) {
                        swap = names[i]
                        names[i] = names[j]
                        names[j] = swap
                    }
            for (i = 1; i <= count; i++)
                print names[i]
            if (bad)
                exit 1
        }'
}

# Set long_option from a variable suffix: cache_dir names --cache-dir. POSIX sh
# has no string substitution, so the result is built in pieces.
long_option_from_suffix() {
    long_option=
    suffix_rest=$1
    while :; do
        case $suffix_rest in
            *_*)
                long_option=$long_option${suffix_rest%%_*}-
                suffix_rest=${suffix_rest#*_}
                ;;
            *)
                long_option=$long_option$suffix_rest
                return 0
                ;;
        esac
    done
}

is_flag_option() {
    case " $flag_options " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

is_value_option() {
    case " $value_options " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

# The data directory must match the one the daemon uses; otherwise the key
# would be stored somewhere the daemon never looks.
parse_data_dir() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -D|--data-dir)
                shift
                if [ "$#" -gt 0 ]; then
                    data_dir=$1
                    shift
                fi
                continue
                ;;
            --data-dir=*)
                data_dir=${1#--data-dir=}
                ;;
            -D=*)
                data_dir=${1#-D=}
                ;;
            -D?*)
                data_dir=${1#-D}
                ;;
        esac
        shift
    done
}

# `setup-api-key` and `ctl` handle their own arguments, so they get none from
# the environment. SOLOIST_ARG_api_key is still rejected below.
pass_through=
case "${1-}" in
    setup-api-key|ctl)
        pass_through=true
        ;;
esac

command -v awk >/dev/null 2>&1 ||
    die "awk is not available; SOLOIST_ARG_* variables cannot be read"

# Read the names from /proc/self/environ: the shell discards names it cannot
# turn into variables, so `env -0` would silently miss e.g.
# SOLOIST_ARG_device-name. The redirection opens the file in this shell, not in
# awk, so /proc/self is the process that still has the original environment.
if [ -r /proc/self/environ ]; then
    arg_names=$(list_arg_names < /proc/self/environ)
else
    env -0 >/dev/null 2>&1 ||
        die "neither /proc/self/environ nor env -0 is available; SOLOIST_ARG_* variables cannot be read"
    arg_names=$(env -0 | list_arg_names)
fi

# The names contain no whitespace or glob characters, so the unquoted
# expansion yields one word per name, and eval below only sees names that
# passed the checks in the loop.
for name in $arg_names; do
    suffix=${name#SOLOIST_ARG_}
    case $suffix in
        api_key|api-key)
            die "SOLOIST_ARG_${suffix} is not supported; export SOLOIST_API_KEY" \
                "instead, the entrypoint stores it and keeps it off the command line"
            ;;
        *[!a-z0-9_]*)
            die "SOLOIST_ARG_${suffix} has an invalid suffix; only lowercase" \
                "letters, digits and underscores are supported"
            ;;
    esac

    # Read the value through the validated name; POSIX sh has no indirect
    # expansion.
    eval "value=\${${name}-}"
    # The variable has been consumed, or ignored for a pass-through command;
    # either way it is not handed to the child process.
    unset "$name"

    if [ -n "$pass_through" ]; then
        continue
    fi

    long_option_from_suffix "$suffix"
    if is_flag_option "$long_option"; then
        [ -z "$value" ] ||
            die "SOLOIST_ARG_${suffix} sets --${long_option}, which takes no value"
        set -- "--${long_option}" "$@"
    elif is_value_option "$long_option"; then
        [ -n "$value" ] ||
            die "SOLOIST_ARG_${suffix} needs a non-empty value"
        set -- "--${long_option}=${value}" "$@"
    else
        die "SOLOIST_ARG_${suffix} is not a supported Soloist long option"
    fi
done

store_key=false
if [ -n "${SOLOIST_API_KEY:-}" ]; then
    store_key=true
    for arg in "$@"; do
        case "$arg" in
            # The caller supplied a key for this run; do not overwrite the
            # stored one.
            -k|--api-key|-k=*|--api-key=*|-k?*)
                store_key=false
                break
                ;;
            # Commands that handle the key themselves or do not need it.
            setup-api-key|ctl|-h|--help|-V|--version)
                store_key=false
                break
                ;;
        esac
    done
fi

if [ "$store_key" = true ]; then
    parse_data_dir "$@"
    # The stored key and its directory are private to the container user.
    if [ -n "$data_dir" ]; then
        (umask 077; printf '%s' "$SOLOIST_API_KEY" | /app/soloist setup-api-key --data-dir "$data_dir")
    else
        (umask 077; printf '%s' "$SOLOIST_API_KEY" | /app/soloist setup-api-key)
    fi
    # The daemon reads the stored key; do not keep the secret in its
    # environment.
    unset SOLOIST_API_KEY
fi

# The arguments are built; keep internal variables out of the daemon's
# environment even when the caller exported variables with these names.
unset value name suffix long_option suffix_rest arg_names arg

exec /app/soloist "$@"
