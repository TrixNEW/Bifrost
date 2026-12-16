#!/bin/sh
set -eu

# Namespace every Mbed TLS symbol supplied by RTC, including its Zig accelerators.
header=$1
shift
symbols=$(nm -P -g --defined-only "$@")
printf '%s\n' "$symbols" | awk '
    /^(mbedtls|psa)_[a-zA-Z0-9_]+ / { print "#define", $1, "iris_" $1 }
    $1 == "mbedtls_ssl_init" { found = 1 }
    END {
        if (!found) exit 1
        print "#include \"iris_mbedtls_config.h\""
    }
' > "$header"
