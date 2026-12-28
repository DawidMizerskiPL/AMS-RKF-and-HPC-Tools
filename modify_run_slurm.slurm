#!/bin/bash

# ==========================
# SETTINGS FOR EASY CHANGES
# ==========================

NODES=2
NTASKS_PER_NODE=192
MEM_PER_CPU=4000M # 2000
TIME_LIMIT="48:00:00"
ACCOUNT="plgal2o2pc-cpu-bigmem" # plgal2o2pc-cpu
PARTITION="plgrid-bigmem" # plgrid

# Template files for modification
FILE_PATTERN="run.slurm"

# ==========================
# END OF SETTINGS
# ==========================

update_or_add_sbatch_line() {
    local file="$1"
    local pattern="$2"
    local new_line="$3"

    local tmp_file
    tmp_file=$(mktemp)

    local changed=0

    if grep -qE "$pattern" "$file"; then
        # Replace the existing line
        sed -E "s|$pattern.*|$new_line|" "$file" > "$tmp_file"

        if ! cmp -s "$file" "$tmp_file"; then
            mv "$tmp_file" "$file"
            changed=1
        else
            rm "$tmp_file"
        fi
    else
        # Add a new line after the last #SBATCH
        awk -v newline="$new_line" '
            BEGIN { last_sbatch = 0 }
            /^#SBATCH/ { last_sbatch = NR }
            { lines[NR] = $0 }
            END {
                if (last_sbatch == 0) {
                    print newline
                    for (i = 1; i <= NR; i++) print lines[i]
                } else {
                    for (i = 1; i <= NR; i++) {
                        print lines[i]
                        if (i == last_sbatch) print newline
                    }
                }
            }
        ' "$file" > "$tmp_file"

        mv "$tmp_file" "$file"
        changed=1
    fi

    return "$changed"
}

find . -type f -name "$FILE_PATTERN" | while read -r file; do

    file_changed=0

    update_or_add_sbatch_line "$file" "^#SBATCH[[:space:]]+-N[[:space:]]+" \
        "#SBATCH -N $NODES"
    [ $? -eq 1 ] && file_changed=1

    update_or_add_sbatch_line "$file" "^#SBATCH[[:space:]]+--ntasks-per-node=" \
        "#SBATCH --ntasks-per-node=$NTASKS_PER_NODE"
    [ $? -eq 1 ] && file_changed=1

    update_or_add_sbatch_line "$file" "^#SBATCH[[:space:]]+--time=" \
        "#SBATCH --time=$TIME_LIMIT"
    [ $? -eq 1 ] && file_changed=1

    update_or_add_sbatch_line "$file" "^#SBATCH[[:space:]]+--mem-per-cpu=" \
        "#SBATCH --mem-per-cpu=$MEM_PER_CPU"
    [ $? -eq 1 ] && file_changed=1

    update_or_add_sbatch_line "$file" "^#SBATCH[[:space:]]+-A[[:space:]]+" \
        "#SBATCH -A $ACCOUNT"
    [ $? -eq 1 ] && file_changed=1

    update_or_add_sbatch_line "$file" "^#SBATCH[[:space:]]+-p[[:space:]]+" \
        "#SBATCH -p $PARTITION"
    [ $? -eq 1 ] && file_changed=1

    if [ "$file_changed" -eq 1 ]; then
        echo "$file" >> /tmp/modified_slurm_files_$$.txt
    fi

done

echo
echo "===================================="
echo "MODIFICATION COMPLETED"
echo "===================================="

if [ -f /tmp/modified_slurm_files_$$.txt ]; then
    echo "The settings in the following files have been changed:"
    echo

    cat /tmp/modified_slurm_files_$$.txt

    rm /tmp/modified_slurm_files_$$.txt
else
    echo "No files were changed."
    echo "It's possible that all the files already had the correct settings."
fi
