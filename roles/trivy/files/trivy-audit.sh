#!/bin/bash
# Simple trivy audit: runs the trivy jobs from the config one after another.
#
#   - a job with "when" runs only if that shell condition succeeds, e.g. docker is installed;
#     a list of conditions must all succeed. A job without "when" always runs.
#   - a job with "foreach" runs once per line that shell command prints, {} in args becomes the line
#   - each job writes /var/log/trivy/<time>_<job>.ndjson: one line per finding (vulnerability,
#     misconfiguration, secret, package) and one "scan" line per trivy run with its exit code
#   - secrets are redacted, only the rule, file and line are kept
#   - trivy runs as a client of the trivy server in the config, which holds the vulnerability DB
#   - the job files are POSTed (gzip) to report_url, from where they reach VictoriaLogs; a sent file
#     is renamed to .ndjson.sent, one that failed is sent again at the next run
#   - trivy's own output goes to the journal
#   - the full trivy report of each job's latest run stays in /var/log/trivy/latest (root only),
#     read it with: trivy convert --format table FILE
#   - a job with "split_mb" (fs jobs) scans the text files bigger than that in line-aligned parts,
#     one part at a time in RAM, so trivy never loads a whole large file; the findings point to
#     the line in the original file
#
# Usage: trivy-audit [CONFIG]    (default /etc/trivy-audit/jobs.json)
# Needs jq, findmnt, gzip, curl and GNU split.

CONFIG=${1:-/etc/trivy-audit/jobs.json}
LOG_DIR=$(jq -r '.log_dir // empty' "$CONFIG")
[ -d "$LOG_DIR" ] || { echo "cannot read log_dir from $CONFIG"; exit 1; }
REPORT_URL=$(jq -r '.report_url // empty' "$CONFIG")
# trivy reads its server and token from the environment, they stay out of the process list
TRIVY_SERVER=$(jq -r '.server // empty' "$CONFIG")
TRIVY_TOKEN=$(jq -r '.token // empty' "$CONFIG")
export TRIVY_SERVER TRIVY_TOKEN
[ -n "$TRIVY_SERVER" ] || unset TRIVY_SERVER
HOST=$(hostname)
RETENTION_DAYS=$(jq -r '.retention_days' "$CONFIG")
mapfile -t COMMON_ARGS < <(jq -r '.common_args[]' "$CONFIG")
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
SCAN_ID=$(cat /proc/sys/kernel/random/uuid)
TRIVY_VERSION=$(trivy version --format json 2>/dev/null | jq -r '.Version // empty')
FAILED=0
export TRIVY_DISABLE_TELEMETRY=true TRIVY_SKIP_VERSION_CHECK=true TRIVY_NO_PROGRESS=true
# The full trivy reports of the latest run. They keep the secret and config lines the job files
# leave out, so root only.
LATEST_DIR=$LOG_DIR/latest
# The parts of large files (split_mb), in RAM: systemd's RuntimeDirectory, removed after the run
export SPLIT=${RUNTIME_DIRECTORY:-/run/trivy-audit}/split

# One run at a time
exec 9>/run/trivy-audit.lock
flock -n 9 || { echo "another run is in progress"; exit 1; }

# Remove the reports older than the retention, sent or not
find "$LOG_DIR" -maxdepth 1 \( -name '*.ndjson' -o -name '*.ndjson.sent' \) -mtime +"$RETENTION_DAYS" -delete
mkdir -p -m 0700 "$LATEST_DIR"
find "$LATEST_DIR" -maxdepth 1 -name '*.json' -mtime +"$RETENTION_DAYS" -delete
# and the partial files of a run that was killed (timeout, OOM)
find "$LOG_DIR" -maxdepth 1 \( -name '.*.tmp' -o -name '.*.report' \) -delete
rm -rf "$SPLIT"

# Network and pseudo filesystems (NFS, FUSE, ...) are never scanned by rootfs and fs jobs. The root
# filesystem is scanned whatever it is (tmpfs or overlay on live systems). The types are shell
# patterns (fuse.* matches fuse.sshfs), findmnt -t would take them literally.
mapfile -t SKIP_FSTYPES < <(jq -r '.skip_fstypes[]' "$CONFIG")
SKIP_MOUNTS=()
while read -r mount fstype; do
    [ "$mount" = / ] && continue
    for pattern in "${SKIP_FSTYPES[@]}"; do
        # shellcheck disable=SC2053 # the pattern is a glob on purpose
        if [[ $fstype == $pattern ]]; then
            SKIP_MOUNTS+=(--skip-dirs "$(printf '%b' "$mount")")
            break
        fi
    done
done < <(findmnt -rn -o TARGET,FSTYPE)

# A trivy JSON report -> one line per finding. Secrets lose Match and Code, the (masked) secret and
# the lines around it; misconfigurations lose CauseMetadata.Code, the config lines, which may hold
# a password.
TO_NDJSON='
  {"_time": $time, "log_source": "trivy", "host": $host, "scan.id": $scan_id, "scan.job": $job, "scan.target": $target,
   "artifact": .ArtifactName, "os.family": .Metadata.OS.Family, "os.name": .Metadata.OS.Name} as $scan
  | .Results[]? as $r
  | $scan + {"result.target": $r.Target, "result.class": $r.Class}
  | (. + ($r.Vulnerabilities[]?   | del(.References, .Layer, .DataSource) | {"event.type": "vulnerability"} + .)),
    (. + ($r.Misconfigurations[]? | select(.Status == "FAIL") | del(.References, .Layer, .CauseMetadata.Code) | {"event.type": "misconfiguration"} + .)),
    (. + ($r.Secrets[]?           | del(.Match, .Code, .Layer) | {"event.type": "secret"} + .)),
    (. + ($r.Packages[]?          | del(.Layer) | {"event.type": "package"} + .))
  | ._msg = ([."event.type", .Severity, (.VulnerabilityID // .ID // .RuleID // .Name), (.PkgName // .Title),
              (.InstalledVersion // .Version), (.FixedVersion | select(. != null and . != "") | "fixed in " + .)]
             | map(select(. != null and . != "")) | join(" "))
'

# scan_part: split's --filter, scans one part of a large file (stdin) with PART_ARGS and adds its
# findings to $SPLIT/results, moved to PART_TARGET and the line there. $SPLIT/offset holds the
# lines of the parts before. Runs in a child shell of split, so it shares only files and exports.
scan_part() {
    local offset rc
    cat >"$SPLIT/part"
    offset=$(<"$SPLIT/offset")
    echo $((offset + $(wc -l <"$SPLIT/part"))) >"$SPLIT/offset"
    eval "local args=($PART_ARGS)"
    trivy fs "${args[@]}" --format json --output "$SPLIT/part.json" "$SPLIT/part" </dev/null
    rc=$?
    [ $rc -eq 0 ] || echo $rc >"$SPLIT/rc"
    [ -s "$SPLIT/part.json" ] && jq -c --arg target "$PART_TARGET" --argjson offset "$offset" '
        .Results[]? | .Target = $target
        | .Secrets[]? |= ((.StartLine, .EndLine) += $offset | .Code.Lines[]?.Number += $offset)' \
        "$SPLIT/part.json" >>"$SPLIT/results"
    # split stops at a failing filter, a failed part is in $SPLIT/rc
    rm -f "$SPLIT/part" "$SPLIT/part.json"
}
export -f scan_part

# scan JOB TARGET TRIVY_ARGS...: runs trivy once and appends its findings and a "scan" line to the job file
scan() {
    local job=$1 target=$2
    shift 2
    local report="$LOG_DIR/.${STAMP}_${job}.report" out="$LOG_DIR/.${STAMP}_${job}.tmp" rc file big=()
    local latest="$LATEST_DIR/$job.json" label=${target#/}
    [ -n "$foreach" ] && latest="$LATEST_DIR/${job}_${label//[^A-Za-z0-9._-]/_}.json"
    # no report from an earlier run in its place if this one fails
    rm -f "$latest"

    # split_mb: the large text files are scanned in parts below, trivy skips them here
    [ -n "$split_mb" ] &&
        mapfile -t big < <(find "$target" -type f -size +"${split_mb}"M -exec grep -Iq . {} \; -print)

    # the common flags go right after the trivy command (rootfs, image, ...)
    echo "=== $job $target: trivy $1 ${COMMON_ARGS[*]} ${*:2}"
    trivy "$1" "${COMMON_ARGS[@]}" --format json --output "$report" "${big[@]/#/--skip-files=}" "${@:2}" </dev/null
    rc=$?

    if [ ${#big[@]} -gt 0 ]; then
        mkdir -p -m 0700 "$SPLIT"
        for file in "${big[@]}"; do
            echo "=== $job $target: $file in ${split_mb}M parts"
            echo 0 >"$SPLIT/offset"
            PART_TARGET=${file#"$target"/} SHELL=/bin/bash split -C "${split_mb}M" --filter=scan_part "$file"
        done
        [ $rc -eq 0 ] && [ -f "$SPLIT/rc" ] && rc=$(<"$SPLIT/rc")
        if [ -s "$SPLIT/results" ]; then
            [ -s "$report" ] || echo '{}' >"$report"
            jq --slurpfile parts "$SPLIT/results" '.Results = (.Results // []) + $parts' "$report" >"$SPLIT/report" &&
                mv "$SPLIT/report" "$report"
        fi
        rm -rf "$SPLIT"
    fi

    echo "=== $job $target: exit code $rc"
    [ $rc -eq 0 ] || FAILED=1

    [ -s "$report" ] && jq -c --arg time "$(date -u +%FT%TZ)" --arg host "$HOST" --arg scan_id "$SCAN_ID" \
        --arg job "$job" --arg target "$target" "$TO_NDJSON" "$report" >>"$out"
    jq -nc --arg time "$(date -u +%FT%TZ)" --arg host "$HOST" --arg scan_id "$SCAN_ID" --arg job "$job" \
        --arg target "$target" --arg version "$TRIVY_VERSION" --argjson rc $rc '{"_time": $time,
        "log_source": "trivy", "host": $host, "scan.id": $scan_id,
        "scan.job": $job, "scan.target": $target, "event.type": "scan", "scan.exit_code": $rc, "scanner.version": $version,
        "_msg": "scan \($job) \($target) \(if $rc == 0 then "ok" else "failed with exit code \($rc)" end)"}' >>"$out"
    [ -s "$report" ] && mv "$report" "$latest"
    rm -f "$report"
}

# send FILE: POSTs a job file gzipped to REPORT_URL and renames it to FILE.sent
send() {
    local gz="$LOG_DIR/.send.tmp" auth
    auth=$(printf 'trivy:%s' "$TRIVY_TOKEN" | base64 -w0)
    gzip -c "$1" >"$gz"
    # the token goes in a header file, not on the command line
    if curl -sS --fail --retry 5 --retry-delay 30 --max-time 600 -o /dev/null \
            -H @<(printf 'Authorization: Basic %s\n' "$auth") \
            -H 'Content-Encoding: gzip' -H 'Content-Type: application/x-ndjson' \
            --data-binary @"$gz" "$REPORT_URL"; then
        mv "$1" "$1.sent"
        echo "=== sent $1"
    else
        echo "=== sending $1 to $REPORT_URL failed, it is sent again at the next run"
        FAILED=1
    fi
    rm -f "$gz"
}

while read -r job <&3; do
    name=$(jq -r '.name' <<<"$job")
    when=$(jq -r '.when // "" | if type == "array" then join(" && ") else . end' <<<"$job")
    foreach=$(jq -r '.foreach // ""' <<<"$job")
    split_mb=$(jq -r '.split_mb // ""' <<<"$job")
    mapfile -t args < <(jq -r '.args[]' <<<"$job")

    if [ -n "$when" ] && ! bash -c "$when" >/dev/null 2>&1; then
        echo "=== $name: skipped, not true: $when"
        continue
    fi

    if [ -n "$split_mb" ] && [ "${args[0]}" != fs ]; then
        echo "=== $name: split_mb works with fs jobs only, ignored"
        split_mb=
    fi
    # The parts of large files are scanned with the job's flags, without its target and the
    # skipped mounts added below
    export PART_ARGS
    PART_ARGS=$(printf '%q ' "${COMMON_ARGS[@]}" "${args[@]:1:${#args[@]}-2}")

    case ${args[0]} in
        rootfs|fs) args=("${args[0]}" "${SKIP_MOUNTS[@]}" "${args[@]:1}") ;;
    esac

    if [ -n "$foreach" ]; then
        while read -r item; do
            [ -n "$item" ] && scan "$name" "$item" "${args[@]//'{}'/"$item"}"
        done < <(bash -c "$foreach")
    else
        # the target is the last argument
        scan "$name" "${args[-1]}" "${args[@]}"
    fi

    # renamed into place once complete, only *.ndjson is sent
    if [ -f "$LOG_DIR/.${STAMP}_${name}.tmp" ]; then
        chmod 640 "$LOG_DIR/.${STAMP}_${name}.tmp"
        mv "$LOG_DIR/.${STAMP}_${name}.tmp" "$LOG_DIR/${STAMP}_${name}.ndjson"
    fi
done 3< <(jq -c '.jobs[] | select(.enabled != false)' "$CONFIG")

# The new job files and the ones an earlier run could not send
if [ -n "$REPORT_URL" ]; then
    for file in "$LOG_DIR"/*.ndjson; do
        [ -f "$file" ] && send "$file"
    done
fi

exit $FAILED
