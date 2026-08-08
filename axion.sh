#!/bin/bash

#
# Script For Building Android Custom ROM
#
# Live-monitor (refresh button + stats) method adapted from
# pure-soul-kk <krishnakripa34567@gmail.com>
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
set -o pipefail
source .env
# ================= TIMEZONE =================
echo "🕒 Switching system timezone to Asia/Kolkata (IST)"
sudo rm -f /etc/localtime
sudo ln -s /usr/share/zoneinfo/Asia/Kolkata /etc/localtime
echo "🕒 Current system time: $(date)"

# ================= JQ =================
if ! command -v jq &> /dev/null; then
    mkdir -p ~/bin
    curl -L -o ~/bin/jq https://github.com/jqlang/jq/releases/download/jq-1.7/jq-linux64
    chmod +x ~/bin/jq
    export PATH=$HOME/bin:$PATH
fi

# ================= CONFIGS =================
OUT_DIR="out/target/product/${DEVICE}"
START_TIME=$(date +%s)
BUILD_LOG="build.log"
ERROR_LOG="out/error.log"

# ================= TELEGRAM =================
tg_send() {
    curl -s -X POST "https://api.telegram.org/bot${BOT_TOKEN}/sendMessage" \
        -d chat_id="${CHAT_ID}" \
        -d parse_mode="Markdown" \
        -d disable_web_page_preview="true" \
        -d text="$1" >/dev/null
}

tg_send_id() {
    curl -s -X POST "https://api.telegram.org/bot${BOT_TOKEN}/sendMessage" \
        -d chat_id="${CHAT_ID}" \
        -d parse_mode="Markdown" \
        -d disable_web_page_preview="true" \
        -d text="$1" | jq -r '.result.message_id'
}

tg_edit() {
    local MSG_ID="$1"
    local TEXT="$2"

    curl -s -X POST "https://api.telegram.org/bot${BOT_TOKEN}/editMessageText" \
        -d chat_id="${CHAT_ID}" \
        -d message_id="${MSG_ID}" \
        -d parse_mode="Markdown" \
        -d disable_web_page_preview="true" \
        -d text="$TEXT" >/dev/null
}

tg_upload() {
    curl -s -X POST "https://api.telegram.org/bot${BOT_TOKEN}/sendMessage" \
        -d chat_id="${UPLOAD_CHAT_ID}" \
        -d parse_mode="Markdown" \
        -d disable_web_page_preview="true" \
        -d text="$1" >/dev/null
}

tg_log() {
    local FILE="$1"
    local CAPTION="$2"

    curl -s -F "chat_id=${UPLOAD_CHAT_ID}" \
         -F "document=@${FILE}" \
         -F "caption=${CAPTION}" \
         "https://api.telegram.org/bot${BOT_TOKEN}/sendDocument" >/dev/null
}

# ================= LIVE MONITOR (button + stats) =================
format_time() {
    local SECS=$1
    local h=$(( SECS / 3600 ))
    local m=$(( (SECS % 3600) / 60 ))
    local s=$(( SECS % 60 ))

    if [ "$h" -gt 0 ]; then
        echo "${h}hr ${m}min ${s}s"
    else
        echo "${m}min ${s}s"
    fi
}

get_stats() {
    read -r _ u1 n1 s1 i1 w1 irq1 sirq1 st1 _ < /proc/stat
    sleep 1
    read -r _ u2 n2 s2 i2 w2 irq2 sirq2 st2 _ < /proc/stat

    idle1=$((i1 + w1))
    idle2=$((i2 + w2))
    total1=$((u1 + n1 + s1 + i1 + w1 + irq1 + sirq1 + st1))
    total2=$((u2 + n2 + s2 + i2 + w2 + irq2 + sirq2 + st2))

    diff_idle=$((idle2 - idle1))
    diff_total=$((total2 - total1))

    local CPU=0
    if [ "$diff_total" -gt 0 ]; then
        CPU=$(( 100 * (diff_total - diff_idle) / diff_total ))
    fi

    MEM_USED=$(free -m | awk '/Mem:/ {printf "%.1f", $3/1024}')
    MEM_TOTAL=$(free -m | awk '/Mem:/ {printf "%.1f", $2/1024}')
    LOAD=$(cut -d' ' -f1 /proc/loadavg)
    echo "$CPU|$MEM_USED|$MEM_TOTAL|$LOAD"
}

tg_send_with_button() {
    local TEXT="$1"

    curl -s -X POST "https://api.telegram.org/bot${BOT_TOKEN}/sendMessage" \
        -d chat_id="${CHAT_ID}" \
        -d parse_mode="Markdown" \
        -d disable_web_page_preview="true" \
        -d text="$TEXT" \
        -d reply_markup='{
          "inline_keyboard": [[
            {"text": "🔄 Refresh Info", "callback_data": "refresh"}
          ]]
        }' | jq -r '.result.message_id'
}

tg_edit_with_button() {
    local MSG_ID="$1"
    local TEXT="$2"

    curl -s -X POST "https://api.telegram.org/bot${BOT_TOKEN}/editMessageText" \
        -d chat_id="${CHAT_ID}" \
        -d message_id="${MSG_ID}" \
        -d parse_mode="Markdown" \
        -d disable_web_page_preview="true" \
        -d text="$TEXT" \
        -d reply_markup='{
          "inline_keyboard": [[
            {"text": "🔄 Refresh Info", "callback_data": "refresh"}
          ]]
        }' > /dev/null
}

# Reusable live-monitor listener. Pass a label, the message id to edit,
# and the phase start time (epoch seconds) so it works for both the
# main build and the vanilla build without clobbering shared state.
listen_refresh() {
    local LABEL="$1"
    local MSG_ID="$2"
    local PHASE_START="$3"
    local OFFSET=0

    while true; do
        UPDATES=$(curl -s "https://api.telegram.org/bot${BOT_TOKEN}/getUpdates?offset=${OFFSET}")
        COUNT=$(echo "$UPDATES" | jq '.result | length')

        if [ "$COUNT" -gt 0 ]; then
            for ((i=0; i<COUNT; i++)); do
                UPDATE=$(echo "$UPDATES" | jq -c ".result[$i]")
                UPDATE_ID=$(echo "$UPDATE" | jq '.update_id')
                OFFSET=$((UPDATE_ID + 1))

                CALLBACK=$(echo "$UPDATE" | jq -r '.callback_query.data // empty')
                MSG_ID=$(echo "$UPDATE" | jq -r '.callback_query.message.message_id // empty')

                if [ "$CALLBACK" = "refresh" ]; then
                    CALLBACK_ID=$(echo "$UPDATE" | jq -r '.callback_query.id // empty')

                    curl -s -X POST "https://api.telegram.org/bot${BOT_TOKEN}/answerCallbackQuery" \
                         -d callback_query_id="$CALLBACK_ID" > /dev/null

                    STATS=$(get_stats)
                    CPU=$(echo "$STATS" | cut -d'|' -f1)
                    MEM_USED=$(echo "$STATS" | cut -d'|' -f2)
                    MEM_TOTAL=$(echo "$STATS" | cut -d'|' -f3)
                    LOAD=$(echo "$STATS" | cut -d'|' -f4)

                    ELAPSED=$(( $(date +%s) - PHASE_START ))
                    CONSOLE=$(grep -v '^\s*$' "$BUILD_LOG" 2>/dev/null | tail -n1 | cut -c1-110)
                    NOW_LOCAL=$(date +"%I:%M %p")

                    tg_edit_with_button "$MSG_ID" "📢 Building for *${DEVICE}*
🧪 Build Type: *${BUILD_TYPE}*

*Server Stats*
📊 CPU: ${CPU}%
🌡️ Load: ${LOAD}
📈 RAM: ${MEM_USED} GB / ${MEM_TOTAL} GB

⏳ Elapsed: $(format_time "$ELAPSED")
⚡ Status: Compiling...
📟 Console: \`${CONSOLE}\`

🔄 Last Refreshed: ${NOW_LOCAL}"
                fi
            done
        fi

        sleep 2
    done
}

# ================= PIXELDRAIN =================
pixeldrain_upload() {
    local FILE="$1"

    if [ -f "$FILE" ]; then
        RESPONSE=$(curl -s -u ":$PIXELDRAIN" -F "file=@$FILE" https://pixeldrain.com/api/file)
        FILE_ID=$(echo "$RESPONSE" | jq -r '.id')

        if [[ "$FILE_ID" != "null" && -n "$FILE_ID" ]]; then
            echo "https://pixeldrain.com/u/$FILE_ID"
            return
        fi
    fi

    return 1
}

# ================= GOFILE =================
gofile_upload() {
    local FILE="$1"

    RESP=$(curl -s -F "file=@${FILE}" "https://upload.gofile.io/uploadfile")

    LINK=$(echo "$RESP" | jq -r '.data.downloadPage // empty')

    if [ -n "$LINK" ]; then
        echo "$LINK"
        return 0
    fi

    return 1
}

# ================= FAIL =================
on_fail() {
    tg_edit "$STATUS_MSG_ID" "💥 *Bacon burned*
📜 Check build logs"

    [ -f "$ERROR_LOG" ] && tg_log "$ERROR_LOG" "${DEVICE} ⋄ Error Log"

    exit 1
}

# ================= MAIN =================
tg_send "┌───────────────────┐
🤖 *Buildbot* initialized for
🛸 *${ROM_NAME}*
└───────────────────┘
🧩 *${ANDROID_VERSION}* | *${PROJECT_VERSION}*
🧪 Type: *${BUILD_TYPE}*
🍦 Flavour: *${BUILD_FLAVOUR}*
🌏 _$(date +"%d %b %Y %I:%M %p IST")_"

echo ">>>> [STEP] Clean"
rm -rf \
  .repo/local_manifests \
  patches \
  packages/apps/DolbyAtmos \
  packages/apps/LunarisDolby \
  vendor/bcr \
  vendor/*-priv/keys \
  vendor/sony/dolby \
  {hardware,vendor}/oplus \
  {device,vendor,kernel}/oneplus
echo ">>>> [STEP] Repo Init"
repo init -u https://github.com/AxionAOSP/android.git -b lineage-23.2 --git-lfs --depth=1
echo ">>>> [STEP] Local Manifests"
git clone -b axion https://${GITHUB}@github.com/oplus-avalon/manifest.git .repo/local_manifests
echo ">>>> [STEP] Repo Sync"
SYNC_START=$(date +%s)

if [ -f /opt/crave/resync.sh ]; then
    /opt/crave/resync.sh
else
    repo sync -c --force-sync --no-tags --no-clone-bundle -j$(nproc --all)
fi

SYNC_END=$(date +%s)
SYNC_DIFF=$((SYNC_END - SYNC_START))

if [ $SYNC_DIFF -ge 3600 ]; then
    SYNC_TIME="$((SYNC_DIFF/3600))hr $(((SYNC_DIFF%3600)/60))min"
else
    SYNC_TIME="$((SYNC_DIFF/60)) min"
fi

echo ">>>> [STEP] BCR"
wget -O vendor/addons/prebuilt/product/priv-app/BCR/bcr.apk \
https://github.com/JustMysticFalls/vendor_bcr/raw/refs/heads/main/prebuilts/product/priv-app/bcr/bcr.apk

echo ">>>> [STEP] Cherry-pick"
cd build/soong
git fetch https://github.com/niklaus-labs/android_build_soong.git lineage-23.2
git cherry-pick 1c1e1b3113e564f48773265a5d131ed77f57f2f5 21aa0ddaec8ec497758ab8bd348fffbc64b24e3f 42c05e52586351f05d1c6efc64610ab72384b868
cd ../../

echo ">>>> [STEP] Setup Build"
. build/envsetup.sh
axion ${DEVICE} ${BUILD_TYPE} ${BUILD_FLAVOUR}
export BUILD_USERNAME=mysticfalls
export BUILD_HOSTNAME=klaus
mka installclean

touch "$BUILD_LOG"

STATUS_MSG_ID=$(tg_send_with_button "⌛️ RepoSync took ${SYNC_TIME}
🔄 Tap Refresh Info for live stats!")

listen_refresh "Baconing ${DEVICE}" "$STATUS_MSG_ID" "$START_TIME" &
LISTENER_PID=$!

# ================= BUILD RUN =================
ax -b 2>&1 | tee "$BUILD_LOG"
BUILD_STATUS=${PIPESTATUS[0]}

kill "$LISTENER_PID" 2>/dev/null
wait "$LISTENER_PID" 2>/dev/null

if [ "$BUILD_STATUS" -ne 0 ]; then
    on_fail
fi

if grep -q -E "ninja failed|failed to build some targets" "$BUILD_LOG"; then
    on_fail
fi

# ================= SUCCESS =================
END_TIME=$(date +%s)
DUR=$((END_TIME - START_TIME))

if [ $DUR -ge 3600 ]; then
    BUILD_TIME="$((DUR/3600))h $(((DUR%3600)/60))min"
else
    BUILD_TIME="$((DUR/60)) min"
fi

ROM_ZIP=$(ls -t "${OUT_DIR}"/*.zip 2>/dev/null | head -n 1)

if [ -z "$ROM_ZIP" ]; then
    on_fail
fi

BUILD_ID=$(basename "$ROM_ZIP" .zip)
ROM_SIZE=$(du -h "$ROM_ZIP" | awk '{print $1}')

tg_edit "$STATUS_MSG_ID" "┌───────────────────┐
     🎉 Buildbot finished its job
└───────────────────┘
🆔 \`${BUILD_ID}\`
🧩 Build size: *${ROM_SIZE}*
⏳ Compilation took *${BUILD_TIME}*

📤 Uploading artifacts..."

echo ">>>> [STEP] Uploading Artifacts"

UPLOAD_MSG=""
IMG_MSG=""
JSON_MSG=""

# ROM
GO_URL=$(gofile_upload "$ROM_ZIP")
PD_URL=$(pixeldrain_upload "$ROM_ZIP")

[ -n "$GO_URL" ] && UPLOAD_MSG="${UPLOAD_MSG}[GoFile](${GO_URL})\n"
[ -n "$PD_URL" ] && UPLOAD_MSG="${UPLOAD_MSG}[PixelDrain](${PD_URL})\n"

# IMAGES
for IMG in boot.img vendor_boot.img init_boot.img super_empty.img recovery.img; do
    FILEPATH="${OUT_DIR}/${IMG}"
    LINK=$(gofile_upload "$FILEPATH")

    if [ -n "$LINK" ]; then
        IMG_MSG="${IMG_MSG}[${IMG}](${LINK})\n"
    fi
done

# JSON
declare -A UPLOADED
JSON_CANDIDATES=(
    "${OUT_DIR}/${DEVICE}.json"
    "${OUT_DIR}/GMS/${DEVICE}.json"
    "${ROM_ZIP}.json"
)

shopt -s nullglob
for CAND in "${JSON_CANDIDATES[@]}"; do
    if [ -f "$CAND" ]; then
        if [ -z "${UPLOADED[$CAND]:-}" ]; then
            GO_URL=$(gofile_upload "$CAND")
            if [ -n "$GO_URL" ]; then
                JSON_MSG="${JSON_MSG}[${CAND##*/}](${GO_URL})\n"
                UPLOADED["$CAND"]=1
            fi
        fi
    fi
done
shopt -u nullglob

# FINAL
FINAL_MESSAGE="
✦ *${ROM_NAME} Artifacts*
────────────────
🆔 \`${BUILD_ID}\`

📦 *ROM*
$(echo -e "$UPLOAD_MSG")"

if [ -n "$IMG_MSG" ]; then
    FINAL_MESSAGE="${FINAL_MESSAGE}

🧩 *Images*
$(echo -e "$IMG_MSG")"
fi

if [ -n "$JSON_MSG" ]; then
    FINAL_MESSAGE="${FINAL_MESSAGE}

📜 *JSON*
$(echo -e "$JSON_MSG")"
fi

tg_upload "$FINAL_MESSAGE"

tg_edit "$STATUS_MSG_ID" "┌───────────────────┐
     🎉 Buildbot finished its job
└───────────────────┘
🆔 \`${BUILD_ID}\`
🧩 Build size: *${ROM_SIZE}*
⏳ Compilation took *${BUILD_TIME}*

✅ Artifacts uploaded"

exit 0
