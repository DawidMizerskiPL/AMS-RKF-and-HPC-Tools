#!/bin/bash

set -u
shopt -s nullglob

###############################
# CONFIGURATION
###############################

# Directory from which the automation script was launched.
ROOT_DIR=$(realpath ".")

echo "Automation root directory:"
echo " $ROOT_DIR"

# Safety check: the automation script must not be run from HOME.
HOME_REAL=$(realpath -m "$HOME")

case "$ROOT_DIR/" in
    "$HOME_REAL/"*)
        echo "ERROR: The automation script was launched from the HOME directory."
        echo
        echo "Run it from a Storage directory, for example:"
        echo " cd /net/storage/pr3/plgrid/plggalopc/dawid_backup/tmp"
        echo " bash $(basename "$0")"
        exit 1
        ;;
esac


###############################
# REPORT ARRAYS
###############################

REPORT_SKIPPED_QUEUED=()
REPORT_SKIPPED_FINISHED=()
REPORT_SKIPPED_ERROR=()
REPORT_PROCESSED=()

# Separate array containing only the IDs of jobs
# submitted during the current execution of the script.
SUBMITTED_JOB_IDS=()

# Mapping:
# job working directory -> active SLURM job IDs.
declare -A ACTIVE_JOBS_BY_DIR


###############################
# MOVE TO ERROR DIRECTORY
###############################

move_to_error_folder() {
    local SOURCE="$1"
    local JOB_DIR="$2"
    local ERR_ROOT="$JOB_DIR/error"

    mkdir -p "$ERR_ROOT"

    local BASENAME_SRC
    BASENAME_SRC=$(basename "$SOURCE")

    local DEST="$ERR_ROOT/$BASENAME_SRC"
    local SUFFIX=0

    if [ -e "$DEST" ]; then
        SUFFIX=1

        while [ -e "${DEST}_${SUFFIX}" ]; do
            SUFFIX=$((SUFFIX + 1))
        done

        DEST="${DEST}_${SUFFIX}"
    fi

    mv "$SOURCE" "$DEST"

    # The failure series number is one greater than the directory suffix:
    # no suffix -> series 1
    # _1 -> series 2
    # _5 -> series 6
    local FAILED_SERIES
    FAILED_SERIES=$((SUFFIX + 1))

    # Return:
    # destination_name|failed_simulation_series
    printf '%s|%s\n' "$(basename "$DEST")" "$FAILED_SERIES"
}


###############################
# SUBMIT JOB TO SLURM
###############################

# After successful job submission:
# SUBMITTED_JOB_ID contains the job ID.
#
# On failure:
# SUBMIT_ERROR contains the message returned by sbatch.

submit_slurm_job() {
    local JOB_DIR="$1"
    local SLURM_BASENAME="$2"

    local SBATCH_OUTPUT

    SUBMITTED_JOB_ID=""
    SUBMIT_ERROR=""

    if ! SBATCH_OUTPUT=$(
        cd "$JOB_DIR" &&
        sbatch --parsable "$SLURM_BASENAME" 2>&1
    ); then
        SUBMIT_ERROR="$SBATCH_OUTPUT"
        return 1
    fi

    # With --parsable, SLURM may return:
    # 123456
    # or:
    # 123456;cluster_name
    #
    # Keep only the job ID.
    SUBMITTED_JOB_ID="${SBATCH_OUTPUT%%;*}"

    # Remove any whitespace characters.
    SUBMITTED_JOB_ID=$(
        printf '%s' "$SUBMITTED_JOB_ID" |
        tr -d '[:space:]'
    )

    if [ -z "$SUBMITTED_JOB_ID" ]; then
        SUBMIT_ERROR="sbatch did not return a job ID"
        return 1
    fi

    SUBMITTED_JOB_IDS+=("$SUBMITTED_JOB_ID")

    return 0
}


###############################
# RETRIEVE ACTIVE JOBS
###############################

echo "Retrieving the list of active SLURM jobs..."

# %i = job ID
# %Z = job working directory
#
# The "|" separator allows safe separation of the ID and path.
while IFS='|' read -r ACTIVE_JOB_ID ACTIVE_JOB_DIR; do
    [ -n "$ACTIVE_JOB_ID" ] || continue
    [ -n "$ACTIVE_JOB_DIR" ] || continue

    # Skip cases where SLURM does not know the working directory.
    if [ "$ACTIVE_JOB_DIR" = "(null)" ] ||
       [ "$ACTIVE_JOB_DIR" = "N/A" ]; then
        continue
    fi

    ACTIVE_JOB_DIR=$(realpath -m "$ACTIVE_JOB_DIR")

    if [ -n "${ACTIVE_JOBS_BY_DIR[$ACTIVE_JOB_DIR]-}" ]; then
        ACTIVE_JOBS_BY_DIR["$ACTIVE_JOB_DIR"]+=" $ACTIVE_JOB_ID"
    else
        ACTIVE_JOBS_BY_DIR["$ACTIVE_JOB_DIR"]="$ACTIVE_JOB_ID"
    fi

done < <(
    squeue -u "$USER" -h -o "%i|%Z" 2>/dev/null || true
)

echo "Starting directory scan..."


###############################
# SCANNING
###############################

for DIR_WITH_SLASH in */; do
    [ -d "$DIR_WITH_SLASH" ] || continue

    DIR=${DIR_WITH_SLASH%/}

    # Do not scan the shared error directory.
    if [ "$DIR" = "error" ]; then
        continue
    fi

    ABS_DIR=$(realpath "$DIR")


    ###############################
    # 1. CHECK SQUEUE
    ###############################

    if [ -n "${ACTIVE_JOBS_BY_DIR[$ABS_DIR]-}" ]; then
        ACTIVE_IDS="${ACTIVE_JOBS_BY_DIR[$ABS_DIR]}"

        REPORT_SKIPPED_QUEUED+=(
            "$DIR (job is already queued or running; ID: $ACTIVE_IDS)"
        )

        continue
    fi


    ###############################
    # 2. VERIFY INPUT/SLURM FILES
    ###############################

    INPUT_FILES=("$DIR"/*.input)
    SLURM_FILES=("$DIR"/*.slurm)

    # The directory is not a calculation directory.
    if [ "${#INPUT_FILES[@]}" -eq 0 ] &&
       [ "${#SLURM_FILES[@]}" -eq 0 ]; then
        continue
    fi

    if [ "${#INPUT_FILES[@]}" -eq 0 ]; then
        REPORT_SKIPPED_ERROR+=(
            "$DIR (error: missing .input file)"
        )
        continue
    fi

    if [ "${#SLURM_FILES[@]}" -eq 0 ]; then
        REPORT_SKIPPED_ERROR+=(
            "$DIR (error: missing .slurm file)"
        )
        continue
    fi

    if [ "${#INPUT_FILES[@]}" -gt 1 ]; then
        REPORT_SKIPPED_ERROR+=(
            "$DIR (error: more than one .input file)"
        )
        continue
    fi

    if [ "${#SLURM_FILES[@]}" -gt 1 ]; then
        REPORT_SKIPPED_ERROR+=(
            "$DIR (error: more than one .slurm file)"
        )
        continue
    fi

    INPUT_FILE="${INPUT_FILES[0]}"
    SLURM_FILE="${SLURM_FILES[0]}"
    SLURM_BASENAME=$(basename "$SLURM_FILE")


    ###############################
    # 3. ORPHANED FILES
    ###############################

    FOUND_TRASH=0

    TRASH_FILES=(
        "$DIR"/ams_job_*.err
        "$DIR"/ams_job_*.out
        "$DIR"/tmp_*
    )

    for trash in "${TRASH_FILES[@]}"; do
        [ -e "$trash" ] || continue

        MOVE_RESULT=$(move_to_error_folder "$trash" "$DIR")
        IFS='|' read -r NEW_NAME FAILED_SIMULATION_SERIES <<< "$MOVE_RESULT"

        echo "Moved to error/: $NEW_NAME; failed simulation series: $FAILED_SIMULATION_SERIES"
        FOUND_TRASH=1
    done

    if [ "$FOUND_TRASH" -eq 1 ]; then
        REPORT_SKIPPED_ERROR+=(
        "$DIR (orphaned files found; last moved as $NEW_NAME; failed simulation series: $FAILED_SIMULATION_SERIES)"
        )
        continue
    fi


    ###############################
    # 4. HIGHEST RESULT_N
    ###############################

    HIGHEST_RESULT_DIR=""
    MAX_N=0

    RESULT_DIRS=("$DIR"/result_*)

    for R_DIR in "${RESULT_DIRS[@]}"; do
        [ -d "$R_DIR" ] || continue

        R_BASENAME=$(basename "$R_DIR")

        if [[ "$R_BASENAME" =~ ^result_([0-9]+)_ ]]; then
            CURRENT_N="${BASH_REMATCH[1]}"

            if (( CURRENT_N > MAX_N )); then
                MAX_N=$CURRENT_N
                HIGHEST_RESULT_DIR="$R_DIR"
            fi
        fi
    done


    ###############################
    # 5. FIRST EXECUTION
    ###############################

    if [ -z "$HIGHEST_RESULT_DIR" ]; then
        if submit_slurm_job "$DIR" "$SLURM_BASENAME"; then
            REPORT_PROCESSED+=(
                "$DIR (first submission: $SLURM_BASENAME; ID: $SUBMITTED_JOB_ID)"
            )

            echo "Job submitted:"
            echo " directory: $DIR"
            echo " ID: $SUBMITTED_JOB_ID"
        else
            SUBMIT_ERROR_ONE_LINE=$(
                printf '%s' "$SUBMIT_ERROR" |
                tr '\n' ' '
            )

            REPORT_SKIPPED_ERROR+=(
                "$DIR (error: sbatch rejected the job; message: $SUBMIT_ERROR_ONE_LINE)"
            )
        fi

        continue
    fi


    ###############################
    # 6. CHECK SUCCESS
    ###############################

    if [ -s "$HIGHEST_RESULT_DIR/output.xyz" ] ||
       [ -s "$HIGHEST_RESULT_DIR/band.rkf" ]; then

        REPORT_SKIPPED_FINISHED+=(
            "$DIR (job completed successfully in $(basename "$HIGHEST_RESULT_DIR"))"
        )

        continue
    fi


    ###############################
    # 7. HANDLE MISSING LAST.XYZ
    ###############################

    LAST_XYZ="$HIGHEST_RESULT_DIR/last.xyz"

    if [ ! -s "$LAST_XYZ" ]; then
        MOVE_RESULT=$(move_to_error_folder "$HIGHEST_RESULT_DIR" "$DIR")
        IFS='|' read -r MOVED_RESULT_NAME FAILED_SIMULATION_SERIES <<< "$MOVE_RESULT"

        echo "Result moved to error/:"
        echo " name: $MOVED_RESULT_NAME"
        echo " failed simulation series: $FAILED_SIMULATION_SERIES"

        if submit_slurm_job "$DIR" "$SLURM_BASENAME"; then
            REPORT_PROCESSED+=(
                "$DIR (job restarted: missing valid last.xyz; moved as error/$MOVED_RESULT_NAME; failed simulation series: $FAILED_SIMULATION_SERIES; ID: $SUBMITTED_JOB_ID)"
            )

            echo "Job resubmitted:"
            echo " directory: $DIR"
            echo " ID: $SUBMITTED_JOB_ID"
        else
            SUBMIT_ERROR_ONE_LINE=$(
                printf '%s' "$SUBMIT_ERROR" |
                tr '\n' ' '
            )

            REPORT_SKIPPED_ERROR+=(
                "$DIR (result moved as error/$MOVED_RESULT_NAME; failed simulation series: $FAILED_SIMULATION_SERIES; sbatch rejected the job; message: $SUBMIT_ERROR_ONE_LINE)"
            )
        fi

        continue
    fi


    ###############################
    # 8. MODIFY INPUT FILE
    ###############################

    # Find the first End marker occurring after the third line.
    END_LINE=$(
        grep -n -i '^[[:space:]]*End[[:space:]]*$' "$INPUT_FILE" |
        awk -F: '$1 > 3 {print $1; exit}'
    )

    if [ -z "$END_LINE" ]; then
        REPORT_SKIPPED_ERROR+=(
            "$DIR (error: End marker not found after the third line of the input file)"
        )
        continue
    fi

    TEMP_INPUT="$DIR/.tmp_input_replace_${$}.input"

    # Preserve the first three lines of the input file,
    # then insert the new geometry,
    # followed by the file content starting from the End marker.
    if ! {
        head -n 3 "$INPUT_FILE"
        cat "$LAST_XYZ"
        tail -n +"$END_LINE" "$INPUT_FILE"
    } > "$TEMP_INPUT"; then

        rm -f "$TEMP_INPUT"

        REPORT_SKIPPED_ERROR+=(
            "$DIR (error while creating the modified input file)"
        )
        continue
    fi

    # Preserve a copy of the input file before replacement.
    if ! cp -p \
        "$INPUT_FILE" \
        "$HIGHEST_RESULT_DIR/input_before_restart.input"; then

        rm -f "$TEMP_INPUT"

        REPORT_SKIPPED_ERROR+=(
            "$DIR (error: failed to create input_before_restart.input backup)"
        )
        continue
    fi

    if ! mv "$TEMP_INPUT" "$INPUT_FILE"; then
        rm -f "$TEMP_INPUT"

        REPORT_SKIPPED_ERROR+=(
            "$DIR (error: failed to replace the input file)"
        )
        continue
    fi

    if submit_slurm_job "$DIR" "$SLURM_BASENAME"; then
        REPORT_PROCESSED+=(
            "$DIR (job resumed; coordinates taken from $(basename "$HIGHEST_RESULT_DIR"); ID: $SUBMITTED_JOB_ID)"
        )

        echo "Job resumed:"
        echo " directory: $DIR"
        echo " ID: $SUBMITTED_JOB_ID"
    else
        SUBMIT_ERROR_ONE_LINE=$(
            printf '%s' "$SUBMIT_ERROR" |
            tr '\n' ' '
        )

        REPORT_SKIPPED_ERROR+=(
            "$DIR (input modified, but sbatch rejected the job; message: $SUBMIT_ERROR_ONE_LINE)"
        )
    fi

done


###############################
# REPORT
###############################

echo
echo "==================== FINAL REPORT ===================="

echo "SUBMITTED / RESUMED:"
if [ "${#REPORT_PROCESSED[@]}" -eq 0 ]; then
    echo " None"
else
    printf ' %s\n' "${REPORT_PROCESSED[@]}"
fi

echo "--------------------------------------------------------"
echo "ERRORS:"

if [ "${#REPORT_SKIPPED_ERROR[@]}" -eq 0 ]; then
    echo " None"
else
    printf ' %s\n' "${REPORT_SKIPPED_ERROR[@]}"
fi

echo "--------------------------------------------------------"
echo "ACTIVE IN SLURM:"

if [ "${#REPORT_SKIPPED_QUEUED[@]}" -eq 0 ]; then
    echo " None"
else
    printf ' %s\n' "${REPORT_SKIPPED_QUEUED[@]}"
fi

echo "--------------------------------------------------------"
echo "COMPLETED:"

if [ "${#REPORT_SKIPPED_FINISHED[@]}" -eq 0 ]; then
    echo " None"
else
    printf ' %s\n' "${REPORT_SKIPPED_FINISHED[@]}"
fi

echo "========================================================"
echo
echo "JOB IDS SUBMITTED BY THIS SCRIPT:"
echo

if [ "${#SUBMITTED_JOB_IDS[@]}" -eq 0 ]; then
    echo "None"
else
    # Job IDs in a single line, separated by single spaces.
    printf '%s\n' "${SUBMITTED_JOB_IDS[*]}"
fi

echo
echo "========================================================"