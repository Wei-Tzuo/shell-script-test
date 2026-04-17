#!/bin/bash

# --- 0. 定義變數 ---
LOG_FILE="log/cx7_update.log"
FW_DIR="firmware/NIC-CX7"
FORCE_VER=$1            # 例如 28.48.1000
# MFT 安裝相關變數
MFT_TAR_FILE="tools/mft-4.35.0-159-x86_64-deb.tgz"
MFT_DIR="tools/mft-4.35.0-159-x86_64-deb"
mkdir -p "log"
mkdir -p "$FW_DIR"

log() {
    local message="$1"
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    echo "${timestamp} - ${message}" | tee -a "$LOG_FILE"
}

# --- 1. 檢查與安裝 MFT 工具函數 ---
check_mft_installed() {
    if ! command -v mlxfwmanager &> /dev/null; then
        log "[WARN] mlxfwmanager not found. Starting MFT installation..."

        # 0. 確認 root 權限
        if [ "$EUID" -ne 0 ]; then 
            log "[ERROR] Please run as root to install MFT."
            exit 1
        fi

        # 1. 安裝 dkms
        log "[INFO] Step 1: Installing dkms..."
        apt update && apt install -y dkms
        if [ $? -ne 0 ]; then log "[ERROR] Failed to install dkms"; exit 1; fi

        # 2. 解壓縮
        if [ ! -f "$MFT_TAR_FILE" ]; then
            log "[ERROR] $MFT_TAR_FILE not found in tools directory!"
            exit 1
        fi
        log "[INFO] Step 2: Extracting $MFT_TAR_FILE..."
        tar zxvf "$MFT_TAR_FILE" -C ./tools
        
        # 3 & 4. 進入目錄並執行安裝
        log "[INFO] Step 3 & 4: Running install.sh..."
        if [ -d "$MFT_DIR" ]; then
            cd "$MFT_DIR" || exit
            ./install.sh
            cd - > /dev/null
        else
            log "[ERROR] Directory $MFT_DIR not found after extraction."; exit 1
        fi

        # 啟動 MST 服務 (MFT 安裝後通常需要啟動才能抓到硬體)
        mst start

        # 再次檢查是否成功
        if command -v mlxfwmanager &> /dev/null; then
            log "[SUCCESS] MFT installed successfully."
        else
            log "[ERROR] MFT installation failed."; exit 1
        fi
    else
        log "[INFO] mlxfwmanager already exists. Skipping installation."
    fi
}

# 執行檢查
check_mft_installed
log "[INFO] --- CX7 Multi-Card Update Process Started ---"

# --- 2. 獲取所有 CX-7 實體網卡 ---
PCI_IDS=$(lspci | grep -E "MT2910" | awk '{print $1}' | cut -d'.' -f1 | sort -u | awk '{print $1".0"}')

if [ -z "$PCI_IDS" ]; then
    log "[ERROR] No ConnectX-7 hardware detected."
    exit 1
fi

# --- 3. 迴圈執行每張網卡的匹配與更新 ---
for PCI_ID in $PCI_IDS; do
    log "[INFO] ==================================================="
    log "[INFO] Scanning device: $PCI_ID"

    # 取得網卡的 Part Number 與當前 FW 版本
    MLX_QUERY_OUTPUT=$(mlxfwmanager -d "$PCI_ID" --query 2>/dev/null)
    # 使用 sed 清除可能存在的隱藏字元或空白
    PART_NUMBER=$(echo "$MLX_QUERY_OUTPUT" | grep -i "Part Number:" | awk '{print $NF}' | sed 's/\r//g')
    CURRENT_VER=$(echo "$MLX_QUERY_OUTPUT" | grep -i "FW " | awk '{print $2}' | head -n 1 | sed 's/\r//g')

    if [ -z "$PART_NUMBER" ]; then
        log "[ERROR] Could not determine Part Number for $PCI_ID. Skipping..."
        continue
    fi

    log "[INFO] Device $PCI_ID -> PN: $PART_NUMBER, Current FW: $CURRENT_VER"

    # --- 4. 尋找匹配的 ZIP 或 BIN 檔案 ---
    # 同時匹配 PN 和版本 (如果 FORCE_VER 有指定)
    SEARCH_PATTERN="*${PART_NUMBER}*"
    if [ -n "$FORCE_VER" ]; then
        VER_PATTERN=$(echo "$FORCE_VER" | sed 's/\./_/g')
        SEARCH_PATTERN="*${VER_PATTERN}*${PART_NUMBER}*"
    fi

    # 4-1. 先找尋最合適的 BIN (照版本排序取最新的一個)
    MATCHING_FILE=$(ls ${FW_DIR}/${SEARCH_PATTERN}.bin 2>/dev/null | sort -V | tail -n 1)

    # 4-2. 如果找不到 BIN，改找 ZIP 檔案
    if [ -z "$MATCHING_FILE" ]; then
        MATCHING_FILE=$(ls ${FW_DIR}/${SEARCH_PATTERN}.zip 2>/dev/null | sort -V | tail -n 1)
    fi

    # 4-3. 如果兩者都找不到，才發出警告並跳過
    if [ -z "$MATCHING_FILE" ]; then
        log "[WARN] No matching ZIP or BIN found for PN: $PART_NUMBER (Version: ${FORCE_VER:-Latest}). Skipping..."
        continue
    fi

    FILE_NAME=$(basename "$MATCHING_FILE")      # basename "/a/b/123.txt" => "123.txt"
    FILE_EXT="${FILE_NAME##*.}" # 取得副檔名 (zip 或 bin)
    log "[INFO] Found matching firmware file: $FILE_NAME"
    # example of FILE_NAME: fw-ConnectX7-rel-28_48_1000-MCX753436MS-HEA_Ax-UEFI-14.41.14-FlexBoot-3.9.101.signed.bin.zip

    # 從檔名提取版本號 (相容 zip 與 bin，抓取 rel- 後面的數字)
    FILE_VER=$(echo "$FILE_NAME" | grep -oP 'rel-\K\d+_\d+_\d+' | sed 's/_/./g' | head -n 1)    # ex: 28.48.1000

    # 4-4. 版本比對：決定是否需要更新 ---
    if [ "$CURRENT_VER" == "$FILE_VER" ]; then
        log "[INFO] Device $PCI_ID is already at $CURRENT_VER. No update needed."
        continue
    fi

    # 4-5. 執行解壓與燒錄
    log "[INFO] Preparing update for $PCI_ID to $FILE_VER..."
    if [ "$FILE_EXT" == "zip" ]; then        
        log "[INFO] Extracting ${FILE_NAME} to ${FW_DIR}"
        unzip -q -o "$MATCHING_FILE" *.bin -d "$FW_DIR"
        BIN_FILE=${FW_DIR}/$(basename "$MATCHING_FILE" .zip)
    else
        # 如果是 BIN，直接將檔案路徑指定給 BIN_FILE，不需要解壓縮
        BIN_FILE="$MATCHING_FILE"
    fi
    
    if [ -f "$BIN_FILE" ]; then
        UPDATE_CMD="mlxburn -d ${PCI_ID} -i ${BIN_FILE} -y"
        log "[INFO] Executing: $UPDATE_CMD"
        
        # --- 5. 執行燒錄 ---
        $UPDATE_CMD 2>&1 | tee -a "$LOG_FILE"
        
        if [ ${PIPESTATUS[0]} -eq 0 ]; then
            log "[SUCCESS] $PCI_ID update command sent successfully."
            # 5-1. 執行網卡重置 (Reset) ---
            log "[INFO] Burning successful. Resetting device ${PCI_ID} to apply firmware..."
            mlxfwreset -d ${PCI_ID} reset -y 2>&1 | tee -a "$LOG_FILE"
            
            if [ $? -ne 0 ]; then
                log "[WARN] mlxfwreset failed or not supported. A cold boot may be required."
            else
                log "[INFO] Device ${PCI_ID} reset successfully."
            fi

            # 5-2.等待硬體重新初始化
            log "[INFO] Waiting 5 seconds for device re-enumeration..."
            sleep 5

            # --- 最終版本檢查 ---
            # 重新 query 確保獲取的是重置後的新版本
            FINAL_VER=$(mlxfwmanager -d "$PCI_ID" --query 2>/dev/null | grep -i "FW " | awk '{print $2}' | head -n 1 | sed 's/\r//g')

            if [ "$FINAL_VER" == "$FILE_VER" ]; then
                log "[SUCCESS] Device $PCI_ID is now running version $FINAL_VER. Update Complete!"
            else
                log "[ERROR] Version mismatch on $PCI_ID! Expected: $FILE_VER, but got: $FINAL_VER."
                log "[TIP] If the version didn't change, please try a full Power Cycle (Cold Boot) of the server."
            fi
        else
            log "[ERROR] $PCI_ID update failed."
        fi
    else
        log "[ERROR] No .bin file found in $FW_DIR"
    fi
done

MINUTES=$((SECONDS / 60))
REMAINING_SECONDS=$((SECONDS % 60))
log "[INFO] Total time elapsed: ${MINUTES} min ${REMAINING_SECONDS} sec"
log "[INFO] --- Update Process Completed Successfully ---"