#!/bin/bash
# Run the production check and modal branches using in-memory stand-ins only.
set -euo pipefail
cd "$(dirname "$0")/.."
{
    sed -e '/^import AppKit$/d' \
        -e 's/URLSession\.shared/TestSession.shared/g' \
        -e 's/UserDefaults\.standard/TestDefaults.shared/g' \
        -e 's/Bundle\.main/TestBundle.main/g' \
        SuperDimmer/Services/UpdateChecker.swift
    cat scripts/UpdateRecoveryTests.swift
} | xcrun swift -
