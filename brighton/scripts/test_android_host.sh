#!/usr/bin/env bash
set -euo pipefail

java_home=${BRIGHTON_JAVA_HOME:-${JAVA_HOME:-}}
: "${java_home:?set BRIGHTON_JAVA_HOME to a jdk root}"
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT

source=android/src/main/java:app/flutter/android/app/src/main/java
tests=(tests/java/dev/brighton/*Test.java tests/java/dev/brighton/app/*Test.java)
"$java_home/bin/javac" --release 17 -sourcepath "$source" -d "$stage" "${tests[@]}"
for test in "${tests[@]}"; do
    name=${test#tests/java/}
    name=${name%.java}
    "$java_home/bin/java" -cp "$stage" "${name//\//.}"
done
