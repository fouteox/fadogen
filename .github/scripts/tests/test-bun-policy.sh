#!/usr/bin/env bash

set -Eeuo pipefail

test_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
scripts_dir=$(cd -- "$test_dir/.." && pwd)
fixtures_dir="$test_dir/fixtures"
mocks_dir="$test_dir/mocks"
repository_dir=$(cd -- "$scripts_dir/../.." && pwd)
test_count=0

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

# Compare deux digests Bun sur des rapports Trivy de fixture : le premier
# argument nomme le rapport du digest précédent, le second celui du courant.
run_delta_scenario() {
    PATH="$mocks_dir:$PATH" \
        FIXTURES_DIR="$fixtures_dir" \
        PREVIOUS_IMAGE_REF="oven/bun:1.4-distroless@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" \
        CURRENT_IMAGE_REF="oven/bun:1.4-distroless@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc" \
        PREVIOUS_REPORT="$1" \
        CURRENT_REPORT="$2" \
        TRIVY_IMAGE_REF="ghcr.io/aquasecurity/trivy:fixture@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" \
        "$scripts_dir/compare-base-vulnerabilities.sh" oven/bun
}

# Compare le digest que le Dockerfile du dépôt épingle pour ce dépôt d'image
# à lui-même : l'extraction doit le trouver, et un digest inchangé ne lance
# pas Trivy.
run_unchanged_scenario() {
    local repository=$1
    local reference
    local output

    reference=$(awk -v repository="$repository" '
        $1 == "FROM" && index($2, repository ":") == 1 { print $2 }
    ' "$repository_dir/Dockerfile")
    output=$(
        cd "$repository_dir" &&
            PATH="$mocks_dir:$PATH" \
                PREVIOUS_IMAGE_REF="$reference" \
                "$scripts_dir/compare-base-vulnerabilities.sh" "$repository"
    )
    grep -Fqx "$repository base image is unchanged; vulnerability delta scan skipped." <<< "$output"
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
    "Bun digest change that keeps a fixable vulnerability already present" \
    run_delta_scenario trivy-vulnerable.json trivy-vulnerable.json
expect_success \
    "Bun digest change that fixes a vulnerability" \
    run_delta_scenario trivy-vulnerable.json trivy-clean.json
expect_failure \
    "Bun digest change that introduces a fixable HIGH vulnerability" \
    "CVE-2099-0001" \
    run_delta_scenario trivy-clean.json trivy-vulnerable.json
expect_success \
    "unchanged Bun digest read from the repository Dockerfile" \
    run_unchanged_scenario oven/bun
expect_success \
    "unchanged ServerSideUp digest read from the repository Dockerfile" \
    run_unchanged_scenario serversideup/php

echo "All $test_count Bun policy regression tests passed."
