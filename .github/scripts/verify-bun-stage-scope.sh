#!/usr/bin/env bash

# L'image oven/bun ne fournit que son binaire. L'étage Bun n'exécute rien, et
# l'image PHP n'en copie que /usr/local/bin/bun : ni les paquets Debian de
# cette base ni le reste de son système de fichiers n'arrivent en production
# ou ne s'exécutent au build. Le binaire tourne sur la libc de l'image PHP,
# dont compare-base-vulnerabilities.sh juge les paquets. Les paquets de la
# base Bun ne sont donc pas scannés, et ce contrôle garde cette condition
# vraie : il refuse toute autre utilisation de la base Bun.

set -Eeuo pipefail

dockerfile=${1:-Dockerfile}

if [[ ! -f "$dockerfile" ]]; then
    echo "verify-bun-stage-scope: $dockerfile not found." >&2
    exit 1
fi

# Une instruction logique par ligne, précédée de son numéro de ligne : les
# continuations sont jointes, les commentaires et lignes vides retirés, comme
# le fait le parseur de Docker. Seule la barre oblique inverse est reconnue
# comme caractère d'échappement : une directive escape qui en choisit un
# autre est refusée, sans quoi des lignes que Docker joint resteraient
# séparées ici.
logical_instructions() {
    awk '
        BEGIN {
            directives = 1
        }

        directives && /^[[:space:]]*#[[:space:]]*[A-Za-z][A-Za-z0-9]*[[:space:]]*=/ {
            name = $0
            sub(/^[[:space:]]*#[[:space:]]*/, "", name)
            sub(/[[:space:]]*=.*$/, "", name)
            value = $0
            sub(/^[^=]*=[[:space:]]*/, "", value)
            sub(/[[:space:]]+$/, "", value)
            if (tolower(name) == "escape" && value != "\\") {
                printf "verify-bun-stage-scope: line %d: the escape directive sets %s; only the default backslash is parsed here.\n", FNR, value > "/dev/stderr"
                exit 1
            }
            next
        }

        {
            directives = 0
        }

        /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
        {
            line = $0
            if (pending == "") {
                start = FNR
            }
            if (sub(/\\[[:space:]]*$/, "", line)) {
                pending = pending line " "
                next
            }
            print start "\t" pending line
            pending = ""
        }
        END {
            if (pending != "") {
                print start "\t" pending
            }
        }
    ' "$1"
}

instructions=$(logical_instructions "$dockerfile")

printf '%s\n' "$instructions" | awk -F '\t' '
    function violation(message) {
        violations[++violation_count] = sprintf("line %d: %s", line_number, message)
    }

    # COPY --from=<étage Bun> /usr/local/bin/bun /usr/local/bin/bun, avec pour
    # seules autres options --link, --chown et --chmod.
    function is_binary_copy(instruction,    words, count, index_, arguments) {
        count = split(instruction, words, /[[:space:]]+/)
        arguments = 0
        for (index_ = 2; index_ <= count; index_++) {
            if (words[index_] ~ /^--/) {
                if (tolower(words[index_]) !~ /^--(from|chown|chmod)=|^--link(=true)?$/) {
                    return 0
                }
                continue
            }
            if (words[index_] != "/usr/local/bin/bun") {
                return 0
            }
            arguments++
        }
        return arguments == 2
    }

    BEGIN {
        stage_index = -1
        bun_index = -1
    }

    {
        line_number = $1
        instruction = substr($0, index($0, "\t") + 1)
        sub(/^[[:space:]]+/, "", instruction)
        word_count = split(instruction, words, /[[:space:]]+/)
        keyword = toupper(words[1])
    }

    keyword == "FROM" {
        stage_index++
        in_bun = 0
        position = 2
        while (position <= word_count && words[position] ~ /^--/) {
            position++
        }
        image = words[position]
        name = ""
        if (position + 2 <= word_count && toupper(words[position + 1]) == "AS") {
            name = tolower(words[position + 2])
        }

        if (image ~ /\$/) {
            violation("FROM names its image through a variable, so the Bun base cannot be told apart.")
        } else if (index(tolower(image), "oven/bun") > 0) {
            bun_count++
            if (image !~ /^oven\/bun:[^@[:space:]]+@sha256:[0-9a-f]{64}$/) {
                violation("the Bun base must be FROM oven/bun:<tag>@sha256:<digest>.")
            }
            if (name == "") {
                violation("the Bun base must be a named stage.")
            }
            bun_name = name
            bun_index = stage_index
            in_bun = 1
        } else if (bun_name != "" && tolower(image) == bun_name) {
            violation("a stage builds FROM the Bun stage " bun_name ".")
        }
        next
    }

    in_bun {
        violation("the Bun stage runs " keyword "; only FROM is allowed there.")
    }

    index(tolower(instruction), "oven/bun") > 0 {
        violation("the Bun image is referenced outside its pinned FROM.")
    }

    {
        # --from= de COPY et from= de RUN --mount désignent un étage par son
        # nom ou par son index.
        rest = " " tolower(instruction)
        while (match(rest, /[[:space:],](--)?from=[^[:space:],]+/)) {
            value = substr(rest, RSTART + 1, RLENGTH - 1)
            rest = substr(rest, RSTART + RLENGTH)
            sub(/^(--)?from=/, "", value)
            gsub(/["\047]/, "", value)

            if (value ~ /\$/) {
                violation(keyword " reads a stage named through a variable, so the Bun stage cannot be told apart.")
            } else if (bun_name != "" && (value == bun_name || value == bun_index "")) {
                if (keyword == "COPY" && is_binary_copy(instruction)) {
                    binary_copies++
                } else {
                    violation("only COPY --from=" bun_name " /usr/local/bin/bun /usr/local/bin/bun may read the Bun stage.")
                }
            }
        }
    }

    END {
        line_number = 0
        if (bun_count != 1) {
            violation(sprintf("expected exactly one Bun base stage, found %d.", bun_count))
        }
        if (bun_count == 1 && binary_copies != 1) {
            violation(sprintf("expected exactly one copy of /usr/local/bin/bun out of the Bun stage, found %d.", binary_copies))
        }

        if (violation_count > 0) {
            for (index_ = 1; index_ <= violation_count; index_++) {
                print "verify-bun-stage-scope: " violations[index_] > "/dev/stderr"
            }
            print "verify-bun-stage-scope: the packages of the Bun base are not scanned; restore a vulnerability gate on them before shipping or running more than its binary." > "/dev/stderr"
            exit 1
        }

        printf "Only /usr/local/bin/bun leaves the Bun base stage %s.\n", bun_name
    }
'
