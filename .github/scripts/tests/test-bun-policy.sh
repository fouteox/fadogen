#!/usr/bin/env bash

set -Eeuo pipefail

test_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
scripts_dir=$(cd -- "$test_dir/.." && pwd)
fixtures_dir="$test_dir/fixtures"
mocks_dir="$test_dir/mocks"
repository_dir=$(cd -- "$scripts_dir/../.." && pwd)
scratch_dir=$(mktemp -d)
test_count=0

trap 'rm -rf "$scratch_dir"' EXIT

fixture_digest() {
    sha256sum "$1" | awk '{ print "sha256:" $1 }'
}

index_fixture() {
    case "$1" in
        valid | rerun-release)
            printf '%s\n' "$fixtures_dir/index-valid.json"
            ;;
        malformed-index)
            printf '%s\n' "$fixtures_dir/index-malformed.json"
            ;;
        mismatched-attestation)
            printf '%s\n' "$fixtures_dir/index-mismatched-attestation.json"
            ;;
        inconsistent-architectures)
            printf '%s\n' "$fixtures_dir/index-inconsistent.json"
            ;;
        *)
            echo "Unknown test scenario: $1" >&2
            exit 1
            ;;
    esac
}

run_provenance_scenario() {
    local scenario=$1
    local index_digest

    index_digest=$(fixture_digest "$(index_fixture "$scenario")")

    PATH="$mocks_dir:$PATH" \
        FIXTURES_DIR="$fixtures_dir" \
        SCENARIO="$scenario" \
        IMAGE_REF="oven/bun:1.4-distroless@$index_digest" \
        "$scripts_dir/verify-bun-base.sh"
}

bun_from="FROM oven/bun:1.4-distroless@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa AS bun"
binary_copy="COPY --from=bun /usr/local/bin/bun /usr/local/bin/bun"

# Écrit un Dockerfile de test, une instruction par argument, et lance le
# contrôle de portée de l'étage Bun dessus.
run_scope_scenario() {
    local dockerfile

    dockerfile=$(mktemp "$scratch_dir/Dockerfile.XXXXXX")
    printf '%s\n' "$@" > "$dockerfile"
    "$scripts_dir/verify-bun-stage-scope.sh" "$dockerfile"
}

expect_success() {
    local name=$1
    shift
    local output

    if ! output=$("$@" 2>&1); then
        echo "FAIL: $name" >&2
        printf '%s\n' "$output" >&2
        exit 1
    fi

    test_count=$((test_count + 1))
    echo "PASS: $name"
}

expect_failure() {
    local name=$1
    local expected_message=$2
    shift 2
    local output

    if output=$("$@" 2>&1); then
        echo "FAIL: $name unexpectedly succeeded" >&2
        printf '%s\n' "$output" >&2
        exit 1
    fi

    if [[ -n "$expected_message" ]] && ! grep -Fq "$expected_message" <<< "$output"; then
        echo "FAIL: $name did not emit the expected diagnostic" >&2
        printf '%s\n' "$output" >&2
        exit 1
    fi

    test_count=$((test_count + 1))
    echo "PASS: $name"
}

expect_success \
    "valid multi-architecture Bun provenance" \
    run_provenance_scenario valid
expect_success \
    "provenance from an attempt of a release run relaunched later" \
    run_provenance_scenario rerun-release
expect_failure \
    "malformed OCI index" \
    "" \
    run_provenance_scenario malformed-index
expect_failure \
    "attestation subject mismatch" \
    "" \
    run_provenance_scenario mismatched-attestation
expect_failure \
    "cross-architecture provenance inconsistency" \
    "Bun provenance is inconsistent across architectures." \
    run_provenance_scenario inconsistent-architectures
expect_success \
    "the repository Dockerfile takes only the Bun binary" \
    "$scripts_dir/verify-bun-stage-scope.sh" "$repository_dir/Dockerfile"
expect_success \
    "binary copy with --link, --chown and --chmod" \
    run_scope_scenario \
        "$bun_from" \
        "FROM debian:trixie-slim AS app" \
        "COPY --link --chown=33:33 --chmod=0755 --from=bun /usr/local/bin/bun /usr/local/bin/bun"
expect_success \
    "explicit default escape directive" \
    run_scope_scenario \
        "# syntax=docker/dockerfile:1" \
        "# escape=\\" \
        "$bun_from" \
        "FROM debian:trixie-slim AS app" \
        "COPY --from=bun \\" \
        "    /usr/local/bin/bun /usr/local/bin/bun"
expect_failure \
    "backtick escape directive hiding a second copy" \
    "the escape directive sets \`; only the default backslash is parsed here." \
    run_scope_scenario \
        "# escape=\`" \
        "$bun_from" \
        "FROM debian:trixie-slim AS app" \
        "$binary_copy" \
        "COPY --fr\`" \
        "om=bun /etc/passwd /etc/passwd"
expect_failure \
    "instruction run inside the Bun stage" \
    "the Bun stage runs RUN" \
    run_scope_scenario \
        "$bun_from" \
        "RUN [\"/usr/local/bin/bun\", \"--version\"]" \
        "FROM debian:trixie-slim AS app" \
        "$binary_copy"
expect_failure \
    "stage built from the Bun stage" \
    "a stage builds FROM the Bun stage bun" \
    run_scope_scenario \
        "$bun_from" \
        "FROM debian:trixie-slim AS app" \
        "$binary_copy" \
        "FROM bun AS ssr"
expect_failure \
    "copy of more than the Bun binary" \
    "only COPY --from=bun /usr/local/bin/bun /usr/local/bin/bun may read the Bun stage" \
    run_scope_scenario \
        "$bun_from" \
        "FROM debian:trixie-slim AS app" \
        "COPY --from=bun /usr/local/bin/ /usr/local/bin/"
expect_failure \
    "Bun stage mounted into a RUN" \
    "only COPY --from=bun /usr/local/bin/bun /usr/local/bin/bun may read the Bun stage" \
    run_scope_scenario \
        "$bun_from" \
        "FROM debian:trixie-slim AS app" \
        "$binary_copy" \
        "RUN --mount=type=bind,from=bun,source=/lib,target=/bun-lib ls /bun-lib"
expect_failure \
    "Bun stage read by its index" \
    "only COPY --from=bun /usr/local/bin/bun /usr/local/bin/bun may read the Bun stage" \
    run_scope_scenario \
        "$bun_from" \
        "FROM debian:trixie-slim AS app" \
        "$binary_copy" \
        "COPY --from=0 /etc/ssl/certs /etc/ssl/certs"
expect_failure \
    "Bun stage named between quotes" \
    "only COPY --from=bun /usr/local/bin/bun /usr/local/bin/bun may read the Bun stage" \
    run_scope_scenario \
        "$bun_from" \
        "FROM debian:trixie-slim AS app" \
        "$binary_copy" \
        "COPY --from=\"bun\" /etc/ssl/certs /etc/ssl/certs"
expect_failure \
    "Bun image copied without its pinned stage" \
    "the Bun image is referenced outside its pinned FROM" \
    run_scope_scenario \
        "$bun_from" \
        "FROM debian:trixie-slim AS app" \
        "$binary_copy" \
        "COPY --from=oven/bun:1.4-distroless /usr/local/bin/bunx /usr/local/bin/bunx"
expect_failure \
    "Bun base without a digest" \
    "the Bun base must be FROM oven/bun:<tag>@sha256:<digest>" \
    run_scope_scenario \
        "FROM oven/bun:1.4-distroless AS bun" \
        "FROM debian:trixie-slim AS app" \
        "$binary_copy"
expect_failure \
    "stage named through a variable" \
    "reads a stage named through a variable" \
    run_scope_scenario \
        "ARG BUN_STAGE=bun" \
        "$bun_from" \
        "FROM debian:trixie-slim AS app" \
        "$binary_copy" \
        "COPY --from=\${BUN_STAGE} /lib /bun-lib"
expect_failure \
    "Bun binary never copied" \
    "expected exactly one copy of /usr/local/bin/bun out of the Bun stage, found 0" \
    run_scope_scenario \
        "$bun_from" \
        "FROM debian:trixie-slim AS app"

echo "All $test_count Bun policy regression tests passed."
