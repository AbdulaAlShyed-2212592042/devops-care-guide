#!/usr/bin/env bash
set -Eeuo pipefail

readonly DEFAULT_CPU_THRESHOLD=90
readonly DEFAULT_MEMORY_THRESHOLD=85
readonly DEFAULT_DISK_THRESHOLD=80
readonly CRITICAL_CPU_THRESHOLD=95
readonly CRITICAL_MEMORY_THRESHOLD=95
readonly CRITICAL_DISK_THRESHOLD=95
readonly DEFAULT_LOG_FILE="health_log.txt"
readonly DEFAULT_MAX_LOG_SIZE=5242880
readonly MAX_LOG_SIZE=2147483647

cpu_threshold=$DEFAULT_CPU_THRESHOLD
memory_threshold=$DEFAULT_MEMORY_THRESHOLD
disk_threshold=$DEFAULT_DISK_THRESHOLD
log_file=$DEFAULT_LOG_FILE
max_log_size=$DEFAULT_MAX_LOG_SIZE
json_output=false

declare -a filesystem_mounts=()
declare -a filesystem_usage=()
declare -a process_pids=()
declare -a process_commands=()
declare -a process_memory=()
declare -a warnings=()
declare -a critical_conditions=()

usage() {
  cat <<EOF
Usage: ${0##*/} [OPTIONS]

Collect a system health report, print it, and append it to the selected log.
CPU usage is sampled over one second. Memory usage is total memory minus the
kernel-reported available memory.
Critical status is triggered when CPU, memory, or any mounted filesystem
exceeds ${CRITICAL_CPU_THRESHOLD}%, ${CRITICAL_MEMORY_THRESHOLD}%, or
${CRITICAL_DISK_THRESHOLD}% usage, respectively. Critical status takes
precedence over warnings.

Options:
  --cpu PERCENT          CPU warning threshold (default: ${DEFAULT_CPU_THRESHOLD})
  --mem PERCENT          Memory warning threshold (default: ${DEFAULT_MEMORY_THRESHOLD})
  --disk PERCENT         Per-filesystem disk warning threshold (default: ${DEFAULT_DISK_THRESHOLD})
  --log-file PATH        Report log path (default: ${DEFAULT_LOG_FILE})
  --max-log-size BYTES   Rotate the log above this size (default: ${DEFAULT_MAX_LOG_SIZE})
                         The prior log is kept as PATH.1; maximum: ${MAX_LOG_SIZE}
  --json                 Output and log the report as a single valid JSON object
  -h, --help             Show this help

Examples:
  ${0##*/}
  ${0##*/} --cpu 90 --mem 85 --disk 80
  ${0##*/} --json --log-file /var/log/system-health.jsonl
  ${0##*/} --max-log-size 1048576 --log-file /var/log/system-health.log

Exit codes:
  0  Healthy: no warning or critical threshold was exceeded
  1  Warning: one or more configured warning thresholds were exceeded
  2  Critical: a documented critical threshold was exceeded
  3  Invalid arguments or a script/runtime error
EOF
}

usage_error() {
  printf 'ERROR: %s\n\n' "$*" >&2
  usage >&2
  exit 3
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 3
}

# ShellCheck cannot resolve a function call made from a trap string.
# shellcheck disable=SC2329
handle_unexpected_error() {
  trap - ERR
  printf "ERROR: command failed at line %s with exit status %s.\n" \
    "$1" "$2" >&2
  exit 3
}

trap 'handle_unexpected_error "$LINENO" "$?"' ERR

is_unsigned_integer() {
  [[ "$1" =~ ^(0|[1-9][0-9]*)$ ]]
}

is_percentage() {
  is_unsigned_integer "$1" && (( $1 <= 100 ))
}

while (($# > 0)); do
  case "$1" in
    --cpu|--mem|--disk|--log-file|--max-log-size)
      (($# >= 2)) || usage_error "$1 requires a value."
      option=$1
      value=$2
      shift 2

      case "$option" in
        --cpu)
          is_percentage "$value" || usage_error "--cpu must be an integer from 0 to 100."
          cpu_threshold=$value
          ;;
        --mem)
          is_percentage "$value" || usage_error "--mem must be an integer from 0 to 100."
          memory_threshold=$value
          ;;
        --disk)
          is_percentage "$value" || usage_error "--disk must be an integer from 0 to 100."
          disk_threshold=$value
          ;;
        --log-file)
          [[ -n "$value" ]] || usage_error "--log-file must not be empty."
          log_file=$value
          ;;
        --max-log-size)
          if [[ ! "$value" =~ ^[1-9][0-9]{0,9}$ ]] ||
            (( value > MAX_LOG_SIZE )); then
            usage_error "--max-log-size must be between 1 and ${MAX_LOG_SIZE} bytes."
          fi
          max_log_size=$value
          ;;
      esac
      ;;
    --json)
      json_output=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      (($# == 0)) || usage_error "Positional arguments are not supported."
      ;;
    -*)
      usage_error "Unknown option: $1"
      ;;
    *)
      usage_error "Unexpected argument: $1"
      ;;
  esac
done

required_commands=(awk date df free mkdir mv ps sleep uptime wc)
for required_command in "${required_commands[@]}"; do
  command -v "$required_command" >/dev/null 2>&1 ||
    die "Required command not found: $required_command"
done

export LC_ALL=C

read_cpu_times() {
  awk '
    $1 == "cpu" {
      total = 0
      for (field = 2; field <= 9; field++) {
        total += $field
      }
      idle = $5 + $6
      printf "%.0f %.0f\n", total, idle
      found = 1
      exit
    }
    END {
      if (!found) {
        exit 1
      }
    }
  ' /proc/stat
}

if [[ ! -r /proc/stat ]]; then
  die "/proc/stat is not readable; CPU usage cannot be sampled."
fi

if ! cpu_before=$(read_cpu_times); then
  die "Could not read the initial CPU counters from /proc/stat."
fi
sleep 1 || die "Could not wait to sample CPU usage."
if ! cpu_after=$(read_cpu_times); then
  die "Could not read the final CPU counters from /proc/stat."
fi

read -r total_before idle_before <<< "$cpu_before"
read -r total_after idle_after <<< "$cpu_after"
total_delta=$((total_after - total_before))
idle_delta=$((idle_after - idle_before))
if ((total_delta <= 0 || idle_delta < 0 || idle_delta > total_delta)); then
  die "CPU counters changed unexpectedly; usage could not be calculated."
fi
if ! cpu_usage=$(awk -v total="$total_delta" -v idle="$idle_delta" '
  BEGIN {
    if (total <= 0 || idle < 0 || idle > total) {
      exit 1
    }
    printf "%.2f", (total - idle) * 100 / total
  }
'); then
  die "Could not calculate CPU usage."
fi

if ! memory_data=$(free -b | awk '
  $1 == "Mem:" {
    if (NF < 7 || $2 <= 0 || $7 > $2) {
      exit 1
    }
    used = $2 - $7
    printf "%.0f %.0f %.2f\n", used, $2, used * 100 / $2
    found = 1
    exit
  }
  END {
    if (!found) {
      exit 1
    }
  }
'); then
  die "Could not read memory totals from free."
fi
read -r memory_used_bytes memory_total_bytes memory_percent <<< "$memory_data"
if ! memory_used_mib=$(awk -v bytes="$memory_used_bytes" 'BEGIN { printf "%.2f", bytes / 1048576 }') ||
  ! memory_total_mib=$(awk -v bytes="$memory_total_bytes" 'BEGIN { printf "%.2f", bytes / 1048576 }'); then
  die "Could not format memory usage."
fi

if ! filesystem_rows=$(df --output=pcent,target | awk '
  NR > 1 {
    percent = $1
    sub(/%$/, "", percent)
    mount = $0
    sub(/^[[:space:]]*[^[:space:]]+[[:space:]]*/, "", mount)
    if (mount != "") {
      printf "%s\t%s\n", percent, mount
    }
  }
'); then
  die "Could not read mounted filesystem usage from df."
fi
[[ -n "$filesystem_rows" ]] || die "df did not report any mounted filesystems."

while IFS=$'\t' read -r filesystem_percent filesystem_mount; do
  [[ -n "$filesystem_mount" ]] || continue
  if [[ ! "$filesystem_percent" =~ ^[0-9]+$ ]]; then
    filesystem_percent=""
  fi
  filesystem_mounts+=("$filesystem_mount")
  filesystem_usage+=("$filesystem_percent")

  if [[ -n "$filesystem_percent" ]] &&
    awk -v actual="$filesystem_percent" -v threshold="$disk_threshold" \
      'BEGIN { exit !(actual > threshold) }'; then
    warnings+=("Filesystem ${filesystem_mount} usage ${filesystem_percent}% exceeds the ${disk_threshold}% warning threshold.")
  fi
  if [[ -n "$filesystem_percent" ]] &&
    awk -v actual="$filesystem_percent" -v threshold="$CRITICAL_DISK_THRESHOLD" \
      'BEGIN { exit !(actual > threshold) }'; then
    critical_conditions+=("Filesystem ${filesystem_mount} usage ${filesystem_percent}% exceeds the ${CRITICAL_DISK_THRESHOLD}% critical threshold.")
  fi
done <<< "$filesystem_rows"

if ! load_averages=$(uptime | awk '
  {
    for (field = 1; field <= NF; field++) {
      if ($field == "average:" || $field == "averages:") {
        for (next_field = field + 1; next_field <= NF && count < 3; next_field++) {
          value = $next_field
          gsub(/,/, "", value)
          if (value ~ /^[0-9]+([.][0-9]+)?$/) {
            values[++count] = value
          }
        }
      }
    }
  }
  END {
    if (count != 3) {
      exit 1
    }
    printf "%s %s %s\n", values[1], values[2], values[3]
  }
'); then
  die "Could not parse load averages from uptime."
fi
read -r load_one load_five load_fifteen <<< "$load_averages"

if ! process_rows=$(ps -eo pid=,pmem=,comm= --sort=-pmem | awk '
  NF >= 3 && count < 5 {
    pid = $1
    memory = $2
    if (pid !~ /^[0-9]+$/ || memory !~ /^[0-9]+([.][0-9]+)?$/) {
      next
    }
    command_start = index($0, $3)
    command = substr($0, command_start)
    printf "%s\t%s\t%s\n", pid, memory, command
    count++
  }
  END {
    if (count == 0) {
      exit 1
    }
  }
'); then
  die "Could not read the top processes by memory usage from ps."
fi

while IFS=$'\t' read -r process_pid process_memory_percent process_command; do
  process_pids+=("$process_pid")
  process_memory+=("$process_memory_percent")
  process_commands+=("$process_command")
done <<< "$process_rows"

if awk -v actual="$cpu_usage" -v threshold="$cpu_threshold" \
  'BEGIN { exit !(actual > threshold) }'; then
  warnings+=("CPU usage ${cpu_usage}% exceeds the ${cpu_threshold}% warning threshold.")
fi
if awk -v actual="$cpu_usage" -v threshold="$CRITICAL_CPU_THRESHOLD" \
  'BEGIN { exit !(actual > threshold) }'; then
  critical_conditions+=("CPU usage ${cpu_usage}% exceeds the ${CRITICAL_CPU_THRESHOLD}% critical threshold.")
fi
if awk -v actual="$memory_percent" -v threshold="$memory_threshold" \
  'BEGIN { exit !(actual > threshold) }'; then
  warnings+=("Memory usage ${memory_percent}% exceeds the ${memory_threshold}% warning threshold.")
fi
if awk -v actual="$memory_percent" -v threshold="$CRITICAL_MEMORY_THRESHOLD" \
  'BEGIN { exit !(actual > threshold) }'; then
  critical_conditions+=("Memory usage ${memory_percent}% exceeds the ${CRITICAL_MEMORY_THRESHOLD}% critical threshold.")
fi

timestamp=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || die "Could not read the current timestamp."
status=healthy
if ((${#critical_conditions[@]} > 0)); then
  status=critical
elif ((${#warnings[@]} > 0)); then
  status=warning
fi

json_escape() {
  local input=$1
  local escaped=""
  local character
  local codepoint
  local index
  local LC_ALL=C

  for ((index = 0; index < ${#input}; index++)); do
    character=${input:index:1}
    case "$character" in
      '"') escaped+='\"' ;;
      \\) escaped+=$'\\\\' ;;
      $'\b') escaped+='\b' ;;
      $'\f') escaped+='\f' ;;
      $'\n') escaped+='\n' ;;
      $'\r') escaped+='\r' ;;
      $'\t') escaped+='\t' ;;
      *)
        if [[ "$character" == [[:cntrl:]] ]]; then
          printf -v codepoint '%04x' "'$character"
          escaped+="\\u${codepoint}"
        else
          escaped+=$character
        fi
        ;;
    esac
  done
  printf '%s' "$escaped"
}

build_json_report() {
  local index
  printf '{"timestamp":"%s","status":"%s",' "$(json_escape "$timestamp")" "$status"
  printf '"cpu_usage_percent":%s,' "$cpu_usage"
  printf '"memory":{"used_mib":%s,"total_mib":%s,"usage_percent":%s},' \
    "$memory_used_mib" "$memory_total_mib" "$memory_percent"
  printf '"thresholds":{"cpu_percent":%s,"memory_percent":%s,"disk_percent":%s},' \
    "$cpu_threshold" "$memory_threshold" "$disk_threshold"
  printf '"critical_thresholds":{"cpu_percent":%s,"memory_percent":%s,"disk_percent":%s},' \
    "$CRITICAL_CPU_THRESHOLD" "$CRITICAL_MEMORY_THRESHOLD" "$CRITICAL_DISK_THRESHOLD"

  printf '"filesystems":['
  for ((index = 0; index < ${#filesystem_mounts[@]}; index++)); do
    ((index == 0)) || printf ','
    printf '{"mount":"%s","usage_percent":' "$(json_escape "${filesystem_mounts[index]}")"
    if [[ -n "${filesystem_usage[index]}" ]]; then
      printf '%s}' "${filesystem_usage[index]}"
    else
      printf 'null}'
    fi
  done

  printf '],"load_averages":[%s,%s,%s],"top_processes_by_memory":[' \
    "$load_one" "$load_five" "$load_fifteen"
  for ((index = 0; index < ${#process_pids[@]}; index++)); do
    ((index == 0)) || printf ','
    printf '{"pid":%s,"command":"%s","memory_percent":%s}' \
      "${process_pids[index]}" \
      "$(json_escape "${process_commands[index]}")" \
      "${process_memory[index]}"
  done

  printf '],"warnings":['
  for ((index = 0; index < ${#warnings[@]}; index++)); do
    ((index == 0)) || printf ','
    printf '"%s"' "$(json_escape "${warnings[index]}")"
  done
  printf '],"critical_conditions":['
  for ((index = 0; index < ${#critical_conditions[@]}; index++)); do
    ((index == 0)) || printf ','
    printf '"%s"' "$(json_escape "${critical_conditions[index]}")"
  done
  printf ']}\n'
}

build_text_report() {
  local index
  printf 'System health report\n'
  printf 'Timestamp (UTC): %s\n' "$timestamp"
  printf 'Status: %s\n' "$status"
  printf 'CPU usage: %s%% (warning threshold: %s%%; critical threshold: %s%%)\n' \
    "$cpu_usage" "$cpu_threshold" "$CRITICAL_CPU_THRESHOLD"
  printf 'Memory usage: %s/%s MiB (%s%%; warning threshold: %s%%)\n' \
    "$memory_used_mib" "$memory_total_mib" "$memory_percent" "$memory_threshold"
  printf 'Memory critical threshold: %s%%\n' "$CRITICAL_MEMORY_THRESHOLD"

  printf 'Mounted filesystems (warning threshold: %s%%; critical threshold: %s%%):\n' \
    "$disk_threshold" "$CRITICAL_DISK_THRESHOLD"
  for ((index = 0; index < ${#filesystem_mounts[@]}; index++)); do
    if [[ -n "${filesystem_usage[index]}" ]]; then
      printf '  %s: %s%%\n' "${filesystem_mounts[index]}" "${filesystem_usage[index]}"
    else
      printf '  %s: usage unavailable\n' "${filesystem_mounts[index]}"
    fi
  done

  printf 'Load averages (1, 5, 15 minutes): %s %s %s\n' \
    "$load_one" "$load_five" "$load_fifteen"
  printf 'Top 5 processes by memory usage:\n'
  for ((index = 0; index < ${#process_pids[@]}; index++)); do
    printf '  PID %s  %s%% memory  %s\n' \
      "${process_pids[index]}" "${process_memory[index]}" "${process_commands[index]}"
  done

  if ((${#critical_conditions[@]} > 0)); then
    printf 'Critical conditions:\n'
    for condition in "${critical_conditions[@]}"; do
      printf '  [CRITICAL] %s\n' "$condition"
    done
  else
    printf 'Critical conditions: none\n'
  fi

  if ((${#warnings[@]} > 0)); then
    printf 'Warnings:\n'
    for warning in "${warnings[@]}"; do
      printf '  [WARNING] %s\n' "$warning"
    done
  else
    printf 'Warnings: none\n'
  fi
}

write_report() {
  local report=$1
  local log_directory
  local current_size=0
  local report_size

  if [[ "$log_file" == */* ]]; then
    log_directory=${log_file%/*}
    [[ -n "$log_directory" ]] || log_directory=/
  else
    log_directory=.
  fi

  mkdir -p -- "$log_directory" || die "Could not create log directory: $log_directory"
  [[ ! -d "$log_file" ]] || die "Log path is a directory: $log_file"
  [[ ! -e "$log_file" || -f "$log_file" ]] || die "Log path is not a regular file: $log_file"

  if [[ -f "$log_file" ]]; then
    current_size=$(wc -c < "$log_file") || die "Could not read the current log size."
    current_size=${current_size//[[:space:]]/}
  fi
  report_size=$(printf '%s\n' "$report" | wc -c) || die "Could not calculate report size."
  report_size=${report_size//[[:space:]]/}

  [[ "$current_size" =~ ^[0-9]+$ ]] || die "Could not parse the current log size."
  [[ "$report_size" =~ ^[0-9]+$ ]] || die "Could not parse the report size."

  if ((current_size > 0 && current_size + report_size > max_log_size)); then
    mv -f -- "$log_file" "${log_file}.1" || die "Could not rotate log file: $log_file"
  fi
  printf '%s\n' "$report" >> "$log_file" || die "Could not append to log file: $log_file"
}

if [[ "$json_output" == true ]]; then
  report=$(build_json_report) || die "Could not format the JSON report."
else
  report=$(build_text_report) || die "Could not format the text report."
fi

write_report "$report"
printf '%s\n' "$report"

if ((${#critical_conditions[@]} > 0)); then
  exit 2
fi
if ((${#warnings[@]} > 0)); then
  exit 1
fi
exit 0
