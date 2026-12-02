#!/usr/bin/env bash
#
# List background (&) and suspended (Ctrl-Z) jobs across tmux windows and panes
# by inspecting each pane TTY's OS process groups.
#
# Intended to be called directly or via the `tmux_jobs` alias.

set -Eeuo pipefail

readonly SCOPE_ALL_SESSIONS="all"
readonly SCOPE_CURRENT_SESSION="current-session"

readonly MODE_LIST="list"
readonly MODE_INTERACTIVE="interactive"

readonly NUMBERING_NONE="unnumbered"
readonly NUMBERING_INDEXED="indexed"

readonly STATE_RUNNING="Running"
readonly STATE_STOPPED="Stopped"

readonly LOG_LEVEL_INFO=1
readonly LOG_LEVEL_DEBUG=2
readonly LOG_LEVEL_TRACE=3

readonly PS_METADATA_FIELD_COUNT=7
readonly FIELD_DELIMITER=$'\x1f'

readonly C_GREYBRIGHT=$'\033[1;30m'
readonly C_REDBRIGHT=$'\033[1;31m'
readonly C_GREENBRIGHT=$'\033[1;32m'
readonly C_YELLOWBRIGHT=$'\033[1;33m'
readonly C_BLUEBRIGHT=$'\033[1;34m'
readonly C_WHITEBRIGHT=$'\033[1;37m'
readonly C_RESET=$'\033[0m'

SESSION_SCOPE="${SCOPE_ALL_SESSIONS}"
RUN_MODE="${MODE_LIST}"
VERBOSE=0

echo_info() {
    if [[ ${VERBOSE} -ge ${LOG_LEVEL_INFO} ]]; then
        echo "$@"
    fi
}

echo_debug() {
    if [[ ${VERBOSE} -ge ${LOG_LEVEL_DEBUG} ]]; then
        echo "$@"
    fi
}

echo_trace() {
    if [[ ${VERBOSE} -ge ${LOG_LEVEL_TRACE} ]]; then
        echo "$@"
    fi
}

echo_warn() {
    echo "${C_YELLOWBRIGHT}Warning:${C_RESET} $*" >&2
}

usage() {
    cat <<EOF
Usage: $(basename "${0}") [options]

List background (&) and suspended (Ctrl-Z) jobs across tmux windows and panes.

Options:
  -a, --all               Check all sessions on the tmux server (default)
  -s, --current-session   Only check panes in the current tmux session
  -i, --interactive       Prompt with a numbered list to switch to a pane
  -v, --verbose           Increase verbosity (-v, -vv, -vvv)
  -h, --help              Show this help message
EOF
}

# Query tmux for panes in the requested session scope and discard dead panes
# (e.g. panes kept open by `remain-on-exit on`) that no longer own a TTY.
collect_live_panes() {
    local session_scope="${1}"
    local -n out_live_panes="${2}"

    local -a list_args=()
    if [[ "${session_scope}" == "${SCOPE_CURRENT_SESSION}" ]]; then
        if [[ -z "${TMUX:-}" ]]; then
            echo "${C_REDBRIGHT}Error:${C_RESET} --current-session requires running inside a tmux session." >&2
            exit 1
        fi
        local -a display_args=(-p '#{session_id}')
        if [[ -n "${TMUX_PANE:-}" ]]; then
            display_args=(-t "${TMUX_PANE}" -p '#{session_id}')
        fi
        local current_session_id
        if ! current_session_id="$(tmux display-message "${display_args[@]}" 2>&1)"; then
            echo "${C_REDBRIGHT}Error:${C_RESET} Failed to determine current tmux session: ${current_session_id}" >&2
            exit 1
        fi
        list_args=(-s -t "${current_session_id}")
    else
        list_args=(-a)
    fi

    local pane_format
    pane_format=$'#{pane_dead}\t#{pane_tty}\t#{pane_id}\t#{session_name}:#{window_index}.#{pane_index}\t#{window_name}\t#{pane_pid}'

    local raw_panes
    if ! raw_panes="$(tmux list-panes "${list_args[@]}" -F "${pane_format}" 2>&1)"; then
        if [[ "${raw_panes}" == *"no server running"* || "${raw_panes}" == *"error connecting to"* ]]; then
            echo "${C_REDBRIGHT}Error:${C_RESET} No running tmux server found." >&2
        else
            echo "${C_REDBRIGHT}Error:${C_RESET} Failed to list tmux panes: ${raw_panes}" >&2
        fi
        exit 1
    fi

    if [[ -z "${raw_panes}" ]]; then
        return
    fi

    local pane_dead pane_tty pane_id pane_target window_name pane_pid
    while IFS= read -r raw_line; do
        if [[ -z "${raw_line}" ]]; then
            continue
        fi
        IFS=$'\t' read -r pane_dead pane_tty pane_id pane_target window_name pane_pid <<<"${raw_line}"
        if [[ "${pane_dead}" == "1" || -z "${pane_tty}" ]]; then
            echo_trace "Skipping dead pane ${pane_target} (${pane_id})"
            continue
        fi
        out_live_panes+=("${pane_tty}"$'\t'"${pane_id}"$'\t'"${pane_target}"$'\t'"${window_name}"$'\t'"${pane_pid}")
    done <<<"${raw_panes}"
}

# Cross-reference live pane TTYs with `ps` to identify process groups that are
# not in their terminal's foreground process group (and are not waiting shells).
find_background_jobs() {
    local -n in_live_panes="${1}"
    local -n out_job_records="${2}"

    if [[ ${#in_live_panes[@]} -eq 0 ]]; then
        return
    fi

    local tty_list
    tty_list="$(
        printf '%s\n' "${in_live_panes[@]}" |
            awk -F'\t' '{ sub("^/dev/", "", $1); print $1 }' |
            paste -sd, -
    )"
    echo_debug "Checking ${#in_live_panes[@]} live pane(s) across TTYs: ${tty_list}"

    local -a records=()
    mapfile -t records < <(
        awk \
            -v header_fields="${PS_METADATA_FIELD_COUNT}" \
            -v state_running="${STATE_RUNNING}" \
            -v state_stopped="${STATE_STOPPED}" \
            -v out_delim="${FIELD_DELIMITER}" \
            '
            FNR == NR {
                split($0, fields, "\t")
                short_tty = fields[1]
                sub("^/dev/", "", short_tty)
                pane_id_by_tty[short_tty] = fields[2]
                target_by_tty[short_tty] = fields[3]
                window_by_tty[short_tty] = fields[4]
                root_pid_by_tty[short_tty] = fields[5]
                next
            }
            {
                proc_tty = $1
                proc_pid = $2
                parent_by_pid[proc_pid] = $3
                pgid_by_pid[proc_pid] = $4
                tpgid_by_pid[proc_pid] = $5
                stat_by_pid[proc_pid] = $6
                etime_by_pid[proc_pid] = $7
                tty_by_pid[proc_pid] = proc_tty

                command_line = $0
                strip_pattern = "^[[:space:]]*([^[:space:]]+[[:space:]]+){" header_fields "}"
                sub(strip_pattern, "", command_line)
                gsub(out_delim, " ", command_line)
                args_by_pid[proc_pid] = command_line

                all_pids[++proc_count] = proc_pid
                if ($4 == $5) {
                    fg_pids[++fg_count] = proc_pid
                }
            }
            END {
                # Walk parent PIDs upward from every foreground process so that
                # parent or nested interactive shells waiting on a foreground
                # command are not mistaken for background jobs.
                for (idx = 1; idx <= fg_count; idx++) {
                    ancestor_pid = fg_pids[idx]
                    while ((ancestor_pid in parent_by_pid) && !in_fg_ancestor_chain[ancestor_pid]) {
                        in_fg_ancestor_chain[ancestor_pid] = 1
                        ancestor_pid = parent_by_pid[ancestor_pid]
                    }
                }

                # Deduplicate by (TTY, PGID) so pipelines and worker pools show
                # one entry per shell job, preferring the process group leader.
                for (idx = 1; idx <= proc_count; idx++) {
                    proc_pid = all_pids[idx]
                    proc_tty = tty_by_pid[proc_pid]
                    proc_pgid = pgid_by_pid[proc_pid]

                    if (!(proc_tty in pane_id_by_tty)) {
                        continue
                    }
                    if (stat_by_pid[proc_pid] ~ /^Z/) {
                        continue
                    }
                    if (proc_pgid == tpgid_by_pid[proc_pid]) {
                        continue
                    }
                    if (proc_pid == root_pid_by_tty[proc_tty] || in_fg_ancestor_chain[proc_pid]) {
                        continue
                    }

                    group_key = proc_tty SUBSEP proc_pgid
                    if (!(group_key in rep_pid_by_group) || proc_pid == proc_pgid) {
                        rep_pid_by_group[group_key] = proc_pid
                    }
                    if (!(group_key in seen_group)) {
                        ordered_groups[++job_count] = group_key
                        seen_group[group_key] = 1
                    }
                }

                for (idx = 1; idx <= job_count; idx++) {
                    rep_pid = rep_pid_by_group[ordered_groups[idx]]
                    proc_tty = tty_by_pid[rep_pid]
                    job_state = (stat_by_pid[rep_pid] ~ /^T/) ? state_stopped : state_running
                    window_label = "(" window_by_tty[proc_tty] ")"
                    gsub(out_delim, " ", window_label)

                    printf "%s%s%s%s%s%s%s%s%s%s%s%s%s\n",
                        pane_id_by_tty[proc_tty], out_delim,
                        target_by_tty[proc_tty], out_delim,
                        window_label, out_delim,
                        job_state, out_delim,
                        rep_pid, out_delim,
                        etime_by_pid[rep_pid], out_delim,
                        args_by_pid[rep_pid]
                }
            }
            ' \
            <(printf '%s\n' "${in_live_panes[@]}") \
            <(ps -t "${tty_list}" -o tty=,pid=,ppid=,pgid=,tpgid=,stat=,etime=,args=)
    )
    if [[ ${#records[@]} -gt 0 ]]; then
        out_job_records+=("${records[@]}")
    fi
}

# Format and print all discovered background jobs with aligned columns, applying
# ANSI colors only when stdout is connected to a terminal.
render_jobs_table() {
    local numbering_mode="${1}"
    local -n in_targets="${2}"
    local -n in_windows="${3}"
    local -n in_states="${4}"
    local -n in_pids="${5}"
    local -n in_etimes="${6}"
    local -n in_commands="${7}"

    local job_count="${#in_targets[@]}"
    local target_width=1
    local window_width=1
    local state_width=1
    local pid_width=1
    local etime_width=1

    # Measure column widths first so ANSI escape sequences do not skew alignment.
    local idx
    for ((idx = 0; idx < job_count; idx++)); do
        ((${#in_targets[idx]} > target_width)) && target_width=${#in_targets[idx]}
        ((${#in_windows[idx]} > window_width)) && window_width=${#in_windows[idx]}
        ((${#in_states[idx]} > state_width)) && state_width=${#in_states[idx]}
        ((${#in_pids[idx]} > pid_width)) && pid_width=${#in_pids[idx]}
        ((${#in_etimes[idx]} > etime_width)) && etime_width=${#in_etimes[idx]}
    done

    local index_width="${#job_count}"
    local c_grey="" c_green="" c_yellow="" c_blue="" c_white="" c_reset=""
    if [[ -t 1 ]]; then
        c_grey="${C_GREYBRIGHT}"
        c_green="${C_GREENBRIGHT}"
        c_yellow="${C_YELLOWBRIGHT}"
        c_blue="${C_BLUEBRIGHT}"
        c_white="${C_WHITEBRIGHT}"
        c_reset="${C_RESET}"
    fi

    for ((idx = 0; idx < job_count; idx++)); do
        local state_color="${c_green}"
        if [[ "${in_states[idx]}" == "${STATE_STOPPED}" ]]; then
            state_color="${c_yellow}"
        fi

        local prefix=""
        if [[ "${numbering_mode}" == "${NUMBERING_INDEXED}" ]]; then
            printf -v prefix "  %s[%*d]%s " "${c_yellow}" "${index_width}" "$((idx + 1))" "${c_reset}"
        fi

        printf "%s%s%-*s%s  %s%-*s%s  %s%-*s%s  %*s  %s%*s%s  %s%s%s\n" \
            "${prefix}" \
            "${c_white}" "${target_width}" "${in_targets[idx]}" "${c_reset}" \
            "${c_grey}" "${window_width}" "${in_windows[idx]}" "${c_reset}" \
            "${state_color}" "${state_width}" "${in_states[idx]}" "${c_reset}" \
            "${pid_width}" "${in_pids[idx]}" \
            "${c_grey}" "${etime_width}" "${in_etimes[idx]}" "${c_reset}" \
            "${c_blue}" "${in_commands[idx]}" "${c_reset}"
    done
}

# Prompt the user to pick a numbered job and focus its session, window, and pane
# using tmux's unique pane ID so session names containing '.' or ':' work safely.
prompt_and_switch_pane() {
    local -n in_pane_ids="${1}"
    local -n in_targets="${2}"

    if [[ ! -t 0 ]]; then
        echo "${C_REDBRIGHT}Error:${C_RESET} --interactive requires an interactive terminal on stdin." >&2
        exit 1
    fi

    local job_count="${#in_pane_ids[@]}"
    local selected_choice=""

    echo ""
    while true; do
        if ! read -r -p "Select job to switch to (1-${job_count}, or Enter to cancel): " selected_choice; then
            echo ""
            return
        fi

        if [[ -z "${selected_choice}" || "${selected_choice}" == "q" || "${selected_choice}" == "quit" ]]; then
            return
        fi

        if [[ "${selected_choice}" =~ ^[0-9]+$ ]] &&
            ((selected_choice >= 1 && selected_choice <= job_count)); then
            break
        fi

        echo_warn "Please enter a number between 1 and ${job_count}, or press Enter to cancel."
    done

    local chosen_idx=$((selected_choice - 1))
    local chosen_pane_id="${in_pane_ids[chosen_idx]}"
    local chosen_target="${in_targets[chosen_idx]}"

    echo_info "Switching to ${C_WHITEBRIGHT}${chosen_target}${C_RESET} (${chosen_pane_id})..."

    tmux select-window -t "${chosen_pane_id}"
    tmux select-pane -t "${chosen_pane_id}"
    if [[ -n "${TMUX:-}" ]]; then
        tmux switch-client -t "${chosen_pane_id}"
    else
        exec tmux attach-session -t "${chosen_pane_id}"
    fi
}

while [[ $# -gt 0 ]]; do
    case "${1}" in
    -a | --all)
        SESSION_SCOPE="${SCOPE_ALL_SESSIONS}"
        shift
        ;;
    -s | --current-session)
        SESSION_SCOPE="${SCOPE_CURRENT_SESSION}"
        shift
        ;;
    -i | --interactive)
        RUN_MODE="${MODE_INTERACTIVE}"
        shift
        ;;
    -v | --verbose)
        VERBOSE=$((VERBOSE + 1))
        shift
        ;;
    -vv)
        VERBOSE=${LOG_LEVEL_DEBUG}
        shift
        ;;
    -vvv)
        VERBOSE=${LOG_LEVEL_TRACE}
        shift
        ;;
    -h | --help)
        usage
        exit 0
        ;;
    *)
        echo "${C_REDBRIGHT}Unknown option:${C_RESET} ${1}" >&2
        usage >&2
        exit 1
        ;;
    esac
done

declare -a LIVE_PANES=()
collect_live_panes "${SESSION_SCOPE}" LIVE_PANES

if [[ ${#LIVE_PANES[@]} -eq 0 ]]; then
    echo_info "No background jobs found."
    exit 0
fi

declare -a JOB_RECORDS=()
find_background_jobs LIVE_PANES JOB_RECORDS

if [[ ${#JOB_RECORDS[@]} -eq 0 ]]; then
    echo_info "No background jobs found."
    exit 0
fi

# Unpack structured job records for table rendering and optional pane selection.
declare -a JOB_PANE_IDS=()
declare -a JOB_TARGETS=()
declare -a JOB_WINDOWS=()
declare -a JOB_STATES=()
declare -a JOB_PIDS=()
declare -a JOB_ETIMES=()
declare -a JOB_COMMANDS=()

for record in "${JOB_RECORDS[@]}"; do
    IFS="${FIELD_DELIMITER}" read -r \
        pane_id pane_target window_label job_state proc_pid proc_etime proc_cmd <<<"${record}"
    echo_trace "Matched job in ${pane_target} (${pane_id}): pid=${proc_pid} state=${job_state}"
    JOB_PANE_IDS+=("${pane_id}")
    JOB_TARGETS+=("${pane_target}")
    JOB_WINDOWS+=("${window_label}")
    JOB_STATES+=("${job_state}")
    JOB_PIDS+=("${proc_pid}")
    JOB_ETIMES+=("${proc_etime}")
    JOB_COMMANDS+=("${proc_cmd}")
done

if [[ "${RUN_MODE}" == "${MODE_INTERACTIVE}" ]]; then
    render_jobs_table "${NUMBERING_INDEXED}" \
        JOB_TARGETS JOB_WINDOWS JOB_STATES JOB_PIDS JOB_ETIMES JOB_COMMANDS
    prompt_and_switch_pane JOB_PANE_IDS JOB_TARGETS
else
    render_jobs_table "${NUMBERING_NONE}" \
        JOB_TARGETS JOB_WINDOWS JOB_STATES JOB_PIDS JOB_ETIMES JOB_COMMANDS
fi
