#!/usr/bin/env bash

# Refuse les vulnérabilités HIGH/CRITICAL corrigibles qu'un changement de
# digest apporte à une image de base, par rapport au digest épinglé sur la
# base de la PR. Celles que ce digest portait déjà ne bloquent pas les PR sans
# rapport : elles partent avec la mise à jour du digest que propose Renovate.
# Usage : compare-base-vulnerabilities.sh <dépôt>, par exemple
# serversideup/php ou oven/bun.

set -Eeuo pipefail

repository=${1:?Usage: compare-base-vulnerabilities.sh <repository>, for example serversideup/php.}

extract_image_ref() {
    awk -v repository="$repository" '
        $1 == "FROM" &&
            index($2, repository ":") == 1 &&
            substr($2, length(repository) + 2) ~ /^[^@[:space:]]+@sha256:[0-9a-f]{64}$/ {
            references[++count] = $2
        }
        END {
            if (count != 1) {
                printf "Expected exactly one digest-pinned %s base in %s, found %d.\n", repository, FILENAME, count > "/dev/stderr"
                exit 1
            }

            print references[1]
        }
    ' "$1"
}

current_ref=${CURRENT_IMAGE_REF:-}
previous_ref=${PREVIOUS_IMAGE_REF:-}
work_dir=$(mktemp -d)
cache_dir=${TRIVY_CACHE_DIR:-"$work_dir/trivy-cache"}

run_trivy() {
    if [[ -z "${TRIVY_IMAGE_REF:-}" ]]; then
        trivy "$@"
        return
    fi

    mkdir -p "$cache_dir"
    docker run --rm \
        --read-only \
        --tmpfs /tmp:rw,nosuid,nodev,noexec \
        --cap-drop ALL \
        --security-opt no-new-privileges:true \
        --user "$(id -u):$(id -g)" \
        --volume "$work_dir:$work_dir" \
        --volume "$cache_dir:$cache_dir" \
        "$TRIVY_IMAGE_REF" "$@"
}

cleanup() {
    rm -rf "$work_dir"
}

trap cleanup EXIT

if [[ -z "$current_ref" ]]; then
    current_ref=$(extract_image_ref Dockerfile)
fi

if [[ -z "$previous_ref" ]]; then
    : "${BASE_SHA:?BASE_SHA is required when PREVIOUS_IMAGE_REF is not set.}"
    : "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required when PREVIOUS_IMAGE_REF is not set.}"

    previous_dockerfile="$work_dir/previous.Dockerfile"
    gh api "repos/$GITHUB_REPOSITORY/contents/Dockerfile?ref=$BASE_SHA" \
        --jq .content | base64 --decode > "$previous_dockerfile"
    previous_ref=$(extract_image_ref "$previous_dockerfile")
fi

if [[ -z "$current_ref" || -z "$previous_ref" ]]; then
    echo "Could not resolve both current and previous $repository image references." >&2
    exit 1
fi

if [[ "$current_ref" == "$previous_ref" ]]; then
    echo "$repository base image is unchanged; vulnerability delta scan skipped."
    exit 0
fi

for architecture in amd64 arm64; do
    previous_report="$work_dir/previous-$architecture.json"
    current_report="$work_dir/current-$architecture.json"
    introduced_report="$work_dir/introduced-$architecture.json"

    run_trivy image \
        --cache-dir "$cache_dir" \
        --quiet \
        --scanners vuln \
        --severity HIGH,CRITICAL \
        --ignore-unfixed \
        --format json \
        --output "$previous_report" \
        --platform "linux/$architecture" \
        "$previous_ref"

    run_trivy image \
        --cache-dir "$cache_dir" \
        --quiet \
        --scanners vuln \
        --severity HIGH,CRITICAL \
        --ignore-unfixed \
        --format json \
        --output "$current_report" \
        --platform "linux/$architecture" \
        "$current_ref"

    jq -n \
        --slurpfile previous "$previous_report" \
        --slurpfile current "$current_report" \
        '
        def vulnerabilities($report):
            [
                $report.Results[]?.Vulnerabilities[]?
                | {
                    id: .VulnerabilityID,
                    package: .PkgName,
                    severity: .Severity,
                    installed: .InstalledVersion,
                    fixed: .FixedVersion
                }
            ]
            | unique_by(.id, .package);

        vulnerabilities($previous[0]) as $previous_vulnerabilities
        | vulnerabilities($current[0])
        | map(
            . as $candidate
            | select(
                (
                    $previous_vulnerabilities
                    | any(.id == $candidate.id and .package == $candidate.package)
                )
                | not
            )
        )
        ' > "$introduced_report"

    if ! jq -e 'length == 0' "$introduced_report" >/dev/null; then
        echo "::error title=New fixable HIGH/CRITICAL vulnerabilities in $repository::linux/$architecture introduces vulnerabilities absent from the previous digest."
        jq -r '.[] | "\(.severity) \(.id) \(.package) \(.installed) -> \(.fixed)"' "$introduced_report"
        exit 1
    fi

    echo "No newly introduced fixable HIGH/CRITICAL vulnerability in $repository on linux/$architecture."
done
