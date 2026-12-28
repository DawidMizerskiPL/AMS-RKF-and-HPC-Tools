#!/bin/bash -l

###############################
# SLURM JOB PARAMETERS
###############################
#SBATCH -J ams_job
#SBATCH -N 2
#SBATCH --ntasks-per-node=192
#SBATCH --time=48:00:00
#SBATCH --mem-per-cpu=2000M ###4000M
#SBATCH -A plgal2o2pc-cpu ###plgal2o2pc-cpu-bigmem
#SBATCH -p plgrid ###plgrid-bigmem
#SBATCH --output="%x_%j.out"
#SBATCH --error="%x_%j.err"
#SBATCH --signal=B:USR1@120


###############################
# ENVIRONMENT SETUP
###############################

cd "$SCRATCHDIR" || {
    echo "ERROR: Cannot change directory to SCRATCHDIR: $SCRATCHDIR"
    exit 1
}


###############################
# INPUT FILE DETECTION
###############################

# Without nullglob, the pattern "*.input" would be treated as a filename
# if no .input file exists.
shopt -s nullglob
INPUT_FILES=("$SLURM_SUBMIT_DIR"/*.input)
shopt -u nullglob

if [ "${#INPUT_FILES[@]}" -eq 0 ]; then
    echo "ERROR: No .input file found in directory:"
    echo "$SLURM_SUBMIT_DIR"
    exit 1

elif [ "${#INPUT_FILES[@]}" -gt 1 ]; then
    echo "ERROR: More than one .input file found:"
    printf '%s\n' "${INPUT_FILES[@]}"
    exit 1
fi

INPUT_FILE="${INPUT_FILES[0]}"
BASENAME=$(basename "$INPUT_FILE" .input)

echo "Input: $INPUT_FILE"
echo "Base name: $BASENAME"


###############################
# CALCULATION SETTINGS
###############################

np=${SLURM_NTASKS:-1}

echo "Number of processes: $np"

ml AMS/2025.101
#ml #AMS/.2025.101-impi-dynamicmkl

# In case of problems, a less efficient
# but potentially more stable AMS version can be used.


###############################
# RESULTS DIRECTORY
###############################

n=1

while [ -d "$SLURM_SUBMIT_DIR/result_${n}_${BASENAME}" ]; do
    n=$((n + 1))
done

RESULT_DIR="$SLURM_SUBMIT_DIR/result_${n}_${BASENAME}"

mkdir -p "$RESULT_DIR" || {
    echo "ERROR: Cannot create results directory:"
    echo "$RESULT_DIR"
    exit 1
}

echo "Results directory: $RESULT_DIR"


###############################
# AMS WORKING DIRECTORY
###############################

# AMS stores its working files here.
AMS_TMPDIR="$SCRATCHDIR"

mkdir -p "$AMS_TMPDIR" || {
    echo "ERROR: Cannot create temporary directory:"
    echo "$AMS_TMPDIR"
    exit 1
}

export AMS_RESULTSDIR="$AMS_TMPDIR"

echo "AMS temporary directory: $AMS_TMPDIR"


# Path to the additional job directory in SCRATCH.
SCRATCH_JOBDIR="$SCRATCH/slurm_jobdir/$SLURM_JOB_ID"

echo "Job SCRATCH directory: $SCRATCH_JOBDIR"


###############################
# FILE PATHS
###############################

OUT_FILE="$SLURM_SUBMIT_DIR/${SLURM_JOB_NAME}_${SLURM_JOB_ID}.out"
ERR_FILE="$SLURM_SUBMIT_DIR/${SLURM_JOB_NAME}_${SLURM_JOB_ID}.err"

LOG_FILE="$AMS_TMPDIR/ams.log"
RKF_FILE="$AMS_TMPDIR/ams.rkf"
LAST_XYZ_FILE="$AMS_TMPDIR/last.xyz"

STALL_MARKER="$AMS_TMPDIR/.ams_stall_detected"
TIMEOUT_MARKER="$AMS_TMPDIR/.ams_timeout_detected"


###############################
# MONITOR PARAMETERS
###############################

# How often to check ams.log:
# 900 seconds = 15 minutes.
MONITOR_INTERVAL=900

# How long ams.log can remain unchanged before considering AMS stalled:
# 900 seconds = 15 minutes.
MAX_LOG_IDLE=900

# Time allowed for AMS to terminate gracefully after SIGTERM.
AMS_TERMINATION_TIMEOUT=120


###############################
# GLOBAL VARIABLES
###############################

AMS_PID=""
ERROR_WATCHER_PID=""
PROGRESS_WATCHER_PID=""

TIMEOUT_TRIGGERED=0
CLEANUP_EXECUTED=0


###############################
# LAST.XYZ GENERATION
###############################

generate_last_xyz() {
    # The input file is located in SCRATCH.
    local rkf_file="$AMS_TMPDIR/ams.rkf"

    # The output file is created directly in the results directory.
    local xyz_file="$RESULT_DIR/last.xyz"
    local xyz_tmp="$RESULT_DIR/last.xyz.tmp"

    if [ ! -s "$rkf_file" ]; then
        echo ">>> [GEOMETRY] Missing or empty file: $rkf_file"
        return 1
    fi

    mkdir -p "$RESULT_DIR" || {
        echo ">>> [GEOMETRY] Cannot create directory: $RESULT_DIR"
        return 1
    }

    # Remove any incomplete file from a previous attempt.
    rm -f "$xyz_tmp"

    echo ">>> [GEOMETRY] Reading the last geometry from:"
    echo "$rkf_file"
    echo ">>> [GEOMETRY] Saving last.xyz to:"
    echo "$xyz_file"

    RKF_FILE="$rkf_file" \
    XYZ_TMP="$xyz_tmp" \
    amspython - <<'PY'
import os
import numpy as np
from scm.plams import RKFTrajectoryFile

rkf_file = os.environ["RKF_FILE"]
xyz_tmp = os.environ["XYZ_TMP"]

rkf = RKFTrajectoryFile(rkf_file)
mol = rkf.get_plamsmol()

# Read the last trajectory frame.
crd, cell = rkf.read_last_frame(molecule=mol)

symbols = [atom.symbol for atom in mol.atoms]

# Do not transpose using .T.
# Do not convert coordinates from bohr.
coords = np.asarray(crd, dtype=float)

if coords.ndim != 2 or coords.shape[1] != 3:
    raise RuntimeError(
        f"Invalid coordinate shape: {coords.shape}"
    )

if len(symbols) != len(coords):
    raise RuntimeError(
        f"Mismatch between the number of atoms and coordinates: "
        f"{len(symbols)} != {len(coords)}"
    )

# Write in a format suitable for direct insertion into a .input file.
with open(xyz_tmp, "w") as f:
    for sym, (x, y, z) in zip(symbols, coords):
        f.write(
            f"\t{sym} "
            f"{x:.14f} "
            f"{y:.14f} "
            f"{z:.14f}\n"
        )
PY

    local python_status=$?

    if [ "$python_status" -ne 0 ]; then
        echo ">>> [GEOMETRY] amspython exited with error code: $python_status"
        rm -f "$xyz_tmp"
        return "$python_status"
    fi

    if [ ! -s "$xyz_tmp" ]; then
        echo ">>> [GEOMETRY] The generated temporary file is empty:"
        echo "$xyz_tmp"
        rm -f "$xyz_tmp"
        return 1
    fi

    # Only a complete file is given the final name last.xyz.
    mv -f "$xyz_tmp" "$xyz_file" || {
        echo ">>> [GEOMETRY] Cannot create: $xyz_file"
        rm -f "$xyz_tmp"
        return 1
    }

    echo ">>> [GEOMETRY] Created: $xyz_file"
    return 0
}


###############################
# STOP AMS PROCESS
###############################

stop_ams() {
    local reason="$1"

    if [ -z "${AMS_PID:-}" ]; then
        echo ">>> [STOP] AMS process PID is not available."
        return 1
    fi

    if ! kill -0 "$AMS_PID" 2>/dev/null; then
        echo ">>> [STOP] AMS process is no longer running."
        return 0
    fi

    echo ">>> [STOP] Reason for stopping: $reason"
    echo ">>> [STOP] Sending SIGTERM to AMS, PID=$AMS_PID."

    kill -TERM "$AMS_PID" 2>/dev/null || true

    local waited=0

    while kill -0 "$AMS_PID" 2>/dev/null; do
        if [ "$waited" -ge "$AMS_TERMINATION_TIMEOUT" ]; then
            echo ">>> [STOP] AMS did not terminate within ${AMS_TERMINATION_TIMEOUT} s."
            echo ">>> [STOP] Sending SIGKILL to AMS, PID=$AMS_PID."

            kill -KILL "$AMS_PID" 2>/dev/null || true
            break
        fi

        sleep 5
        waited=$((waited + 5))
    done

    echo ">>> [STOP] AMS process has been stopped."
}


###############################
# CLEANUP
###############################

cleanup_and_copy() {
    local original_exit_code=$?

    # Prevent multiple executions of this function
    # if EXIT and TERM occur simultaneously.
    if [ "$CLEANUP_EXECUTED" -eq 1 ]; then
        return
    fi

    CLEANUP_EXECUTED=1

    # Disable traps to prevent cleanup from calling itself again.
    trap - EXIT INT TERM

    echo ">>> [CLEANUP] Starting final cleanup."
    echo ">>> [CLEANUP] Waiting 10 s for buffers to flush..."

    sleep 10
    sync 2>/dev/null || true

    echo ">>> [CLEANUP] Copying results to:"
    echo "$RESULT_DIR"

    if [ -f "$INPUT_FILE" ]; then
        if cp -f "$INPUT_FILE" "$RESULT_DIR/"; then
            echo "Copied: $(basename "$INPUT_FILE")"
        else
            echo "COPY ERROR: $INPUT_FILE"
        fi
    else
        echo "Input skipped because the file does not exist: $INPUT_FILE"
    fi

    for f in ams.log ams.rkf band.rkf output.xyz; do
        source_file="$AMS_TMPDIR/$f"
        destination_file="$RESULT_DIR/$f"

        if [ -f "$source_file" ]; then
            if cp -f "$source_file" "$destination_file"; then
                echo "Copied: $f"
            else
                echo "COPY ERROR: $source_file"
            fi
        else
            echo "Skipped (missing): $f"
        fi
    done

    # Copy diagnostic markers if they exist.
    for marker in .ams_stall_detected .ams_timeout_detected; do
        if [ -f "$AMS_TMPDIR/$marker" ]; then
            cp -f "$AMS_TMPDIR/$marker" "$RESULT_DIR/$marker" \
                2>/dev/null || true
        fi
    done

    sync 2>/dev/null || true

    echo ">>> [CLEANUP] Checking copied files..."

    for f in ams.log ams.rkf band.rkf output.xyz last.xyz; do
        if [ -f "$RESULT_DIR/$f" ]; then
            echo "File found in results directory: $f"
        fi
    done

    echo ">>> [CLEANUP] Removing AMS temporary directory..."

    # Prevent rm -rf from being executed with an empty or invalid path.
    if [ -n "${AMS_TMPDIR:-}" ] &&
       [ "$AMS_TMPDIR" != "/" ] &&
       [ "$AMS_TMPDIR" = "$SCRATCHDIR" ]; then

        rm -rf "$AMS_TMPDIR" 2>/dev/null || true

        if [ -d "$AMS_TMPDIR" ]; then
            echo "Directory still exists. Retrying in 5 s..."

            sleep 5
            rm -rf "$AMS_TMPDIR" 2>/dev/null || true
        fi

        if [ -d "$AMS_TMPDIR" ]; then
            echo "WARNING: Failed to remove: $AMS_TMPDIR"
        else
            echo "Removed: $AMS_TMPDIR"
        fi
    else
        echo "WARNING: Refusing to remove unsafe AMS_TMPDIR path:"
        echo "${AMS_TMPDIR:-<empty>}"
    fi

    # Remove the additional job directory in SCRATCH.
    case "$SCRATCH_JOBDIR" in
        "$SCRATCH"/slurm_jobdir/"$SLURM_JOB_ID")
            echo ">>> [CLEANUP] Removing job directory:"
            echo "$SCRATCH_JOBDIR"

            if [ -d "$SCRATCH_JOBDIR" ]; then
                rm -rf "$SCRATCH_JOBDIR" 2>/dev/null || true
            fi

            if [ -d "$SCRATCH_JOBDIR" ]; then
                echo "Failed to remove: $SCRATCH_JOBDIR"
            else
                echo "Removed or directory did not exist: $SCRATCH_JOBDIR"
            fi
            ;;

        *)
            echo "WARNING: Refusing to remove unsafe path:"
            echo "$SCRATCH_JOBDIR"
            ;;
    esac

    # stdout and stderr files may still be open by SLURM.
    # Attempt to move them only after copying the results.
    if [ -f "$OUT_FILE" ]; then
        if mv -f "$OUT_FILE" "$RESULT_DIR/"; then
            echo "Moved: $(basename "$OUT_FILE")"
        else
            echo "Failed to move: $(basename "$OUT_FILE")"
        fi
    else
        echo "Skipped (missing): $(basename "$OUT_FILE")"
    fi

    if [ -f "$ERR_FILE" ]; then
        if mv -f "$ERR_FILE" "$RESULT_DIR/"; then
            echo "Moved: $(basename "$ERR_FILE")"
        else
            echo "Failed to move: $(basename "$ERR_FILE")"
        fi
    else
        echo "Skipped (missing): $(basename "$ERR_FILE")"
    fi

    echo ">>> [CLEANUP] Completed."

    return "$original_exit_code"
}

trap cleanup_and_copy EXIT INT TERM


###############################
# TIME LIMIT HANDLING
###############################

timeout_handler() {
    echo ">>> [ALARM] SLURM reported that the time limit is approaching."
    echo ">>> [ALARM] Stopping AMS to preserve the last geometry."

    TIMEOUT_TRIGGERED=1
    touch "$TIMEOUT_MARKER"

    stop_ams "approaching job time limit"
}

trap timeout_handler USR1


###############################
# ERROR MONITOR
###############################

watch_errors() {
    while kill -0 "$AMS_PID" 2>/dev/null; do
        if [ -f "$ERR_FILE" ]; then
            if grep -Eqi \
                "Out Of Memory|OOM Killed|oom-kill|Killed process" \
                "$ERR_FILE"; then

                echo ">>> [ERROR MONITOR] OOM memory error detected."
                touch "$AMS_TMPDIR/.ams_oom_detected"

                stop_ams "OOM error detected"
                break
            fi
        fi

        sleep 60
    done
}


###############################
# AMS.LOG PROGRESS MONITOR
###############################

watch_progress() {
    echo ">>> [PROGRESS MONITOR] ams.log monitor started."
    echo ">>> [PROGRESS MONITOR] Check interval: ${MONITOR_INTERVAL} s."
    echo ">>> [PROGRESS MONITOR] Maximum idle time: ${MAX_LOG_IDLE} s."

    while kill -0 "$AMS_PID" 2>/dev/null; do
        sleep "$MONITOR_INTERVAL"

        # AMS may have terminated during sleep.
        if ! kill -0 "$AMS_PID" 2>/dev/null; then
            break
        fi

        if [ ! -f "$LOG_FILE" ]; then
            echo ">>> [PROGRESS MONITOR] ams.log does not exist yet."
            continue
        fi

        last_modification=$(stat -c %Y "$LOG_FILE" 2>/dev/null)

        if [ -z "$last_modification" ]; then
            echo ">>> [PROGRESS MONITOR] Cannot read ams.log modification time."
            continue
        fi

        current_time=$(date +%s)
        idle_time=$((current_time - last_modification))

        echo ">>> [PROGRESS MONITOR] ams.log unchanged for ${idle_time} s."

        if [ "$idle_time" -ge "$MAX_LOG_IDLE" ]; then
            echo ">>> [PROGRESS MONITOR] No changes detected in ams.log."
            echo ">>> [PROGRESS MONITOR] Calculation is considered stalled."

            touch "$STALL_MARKER"

            stop_ams \
                "ams.log unchanged for ${idle_time} s"

            break
        fi
    done

    echo ">>> [PROGRESS MONITOR] Monitor finished."
}


###############################
# START AMS
###############################

echo "Start AMS..."

"$AMSBIN/ams" -n "$np" < "$INPUT_FILE" &
AMS_PID=$!

echo "AMS process PID: $AMS_PID"


###############################
# START MONITORS
###############################

watch_errors &
ERROR_WATCHER_PID=$!

watch_progress &
PROGRESS_WATCHER_PID=$!

echo "Error monitor PID: $ERROR_WATCHER_PID"
echo "Progress monitor PID: $PROGRESS_WATCHER_PID"


###############################
# WAIT FOR AMS
###############################

# Temporarily disable script termination on a nonzero exit code
# in case the user adds set -e in the future.
set +e
wait "$AMS_PID"
ams_exit_code=$?
set -e

echo "AMS finished with exit code: $ams_exit_code"


###############################
# STOP MONITORS
###############################

if [ -n "${ERROR_WATCHER_PID:-}" ]; then
    kill "$ERROR_WATCHER_PID" 2>/dev/null || true
fi

if [ -n "${PROGRESS_WATCHER_PID:-}" ]; then
    kill "$PROGRESS_WATCHER_PID" 2>/dev/null || true
fi

wait "$ERROR_WATCHER_PID" 2>/dev/null || true
wait "$PROGRESS_WATCHER_PID" 2>/dev/null || true


###############################
# GENERATE LAST GEOMETRY
###############################

# Allow the file system some time to finish writing ams.rkf.
sleep 10
sync 2>/dev/null || true

if [ -f "$STALL_MARKER" ]; then
    echo ">>> AMS was stopped because no changes were detected in ams.log."

elif [ -f "$TIMEOUT_MARKER" ]; then
    echo ">>> AMS was stopped because the job time limit was approaching."

elif [ -f "$AMS_TMPDIR/.ams_oom_detected" ]; then
    echo ">>> AMS was stopped due to an OOM error."

else
    echo ">>> AMS finished without monitor intervention."
fi

if [ -s "$LAST_XYZ_FILE" ]; then
    echo "last.xyz already exists: $LAST_XYZ_FILE"
else
    generate_last_xyz || true
fi

###############################
# DETERMINE FINAL EXIT CODE
###############################

if [ -f "$STALL_MARKER" ]; then
    echo ">>> Job terminated by the progress monitor."
    final_exit_code=20

elif [ -f "$TIMEOUT_MARKER" ]; then
    echo ">>> Job terminated due to the time limit."
    final_exit_code=21

elif [ -f "$AMS_TMPDIR/.ams_oom_detected" ]; then
    echo ">>> Job terminated due to OOM."
    final_exit_code=22

else
    final_exit_code="$ams_exit_code"
fi

echo "Final exit code: $final_exit_code"

exit "$final_exit_code"