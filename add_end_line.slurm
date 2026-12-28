#!/usr/bin/env bash
set -euo pipefail

LINE="SCMMatrix Type=ScaLapack"
updated_files=()

while IFS= read -r -d '' file; do
    # Check if the line already exists in the file
    if grep -Fxq "$LINE" "$file"; then
        continue
    fi

    # If the file is not empty and does not end with a newline character,
    # first add the missing newline
    if [[ -s "$file" ]] && [[ "$(tail -c 1 "$file" | wc -l)" -eq 0 ]]; then
        printf '\n' >> "$file"
    fi

    # Add the required line at the end of the file
    printf '%s\n' "$LINE" >> "$file"

    updated_files+=("$file")
done < <(
    find . \
        -type d -name 'result*' -prune -o \
        -type f -name '*.input' -print0 \
    | sort -z
)

echo
echo "Updated files:"

if [[ ${#updated_files[@]} -eq 0 ]]; then
    echo "No files requiring an update."
else
    printf '%s\n' "${updated_files[@]}"