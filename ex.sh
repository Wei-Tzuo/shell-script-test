
#!DDDDD

LOG_FILE="log/cx7_update.log"

log() {
    local message="$1"
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    echo "${timestamp} - ${message}" | tee -a "$LOG_FILE"
}

log

log "[INFO] Step 1: Installing dkms..."

