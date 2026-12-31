#!/bin/bash

# ================= COLOR =================
red='\033[0;31m'
green='\033[0;32m'
yellow='\033[0;33m'
white='\033[0m'

# ================= VARIANT =================
# Vanilla     : tanpa KernelSU
# KSU         : KernelSU saja (SUSFS dimatikan)
# KSU+SUSFS   : KernelSU + SUSFS (sesuai mi8953.config)
VARIANT=${1:-KSU}
case "$VARIANT" in
    NonKSU|vanilla|NONSU) VARIANT="Vanilla" ;;
esac

# Mode CI: workflow memakai satu pesan agregat (job "notify"),
# jadi script ini tidak mengirim laporan Telegram sendiri.
CI_MODE=${CI_MODE:-0}
if [ -n "${CI_STATUS_FILE:-}" ]; then
    CI_MODE=1
fi

# ================= PATH =================
SLUG=$(printf '%s' "$VARIANT" | tr 'A-Z+' 'a-z-' | tr -cd 'a-z0-9-')
DEFCONFIG="vendor/msm8953-perf_defconfig"
FRAGMENT="vendor/mi8953.config"
TEMP_DEFCONFIG="msm8953-perf_temp_defconfig"
ROOTDIR=$(pwd)
OUTDIR="$ROOTDIR/out/arch/arm64/boot"
ANYKERNEL_DIR="$ROOTDIR/AnyKernel"
KIMG_DTB="$OUTDIR/Image.gz-dtb"
KIMG="$OUTDIR/Image.gz"
MAKE_LOG="$ROOTDIR/logs/make.log"
STEPS_FILE="$ROOTDIR/.ci-cache/steps-${VARIANT}"

# ========== TOOLCHAIN (CLANG) ===========
export PATH="$ROOTDIR/clang-zyc/bin:$PATH"

# ================= INFO =================
KERNEL_NAME="Yoru"
DEVICE="mi8953"

# =============== DATE (WIB) ===============
DATE_TITLE=$(TZ=Asia/Jakarta date +"%d%m%Y")
TIME_TITLE=$(TZ=Asia/Jakarta date +"%H%M%S")
BUILD_DATETIME=$(TZ=Asia/Jakarta date +"%d %B %Y")

# ================= API & TELEGRAM =================
export PIXELDRAIN_API_KEY TELE_API_ID TELE_API_HASH TELE_SESSION
RUN_URL=""
if [ -n "$GITHUB_RUN_ID" ]; then
    RUN_URL="${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
fi
COMMIT=$(git log -1 --pretty='%h %s' 2>/dev/null | cut -c1-60)

# ================= GLOBAL =================
BUILD_TIME="unknown"
KERNEL_VERSION="unknown"
ZIP_NAME=""
PD_LINK=""
SL_LINK=""
BUILD_OK=0
CANCELLED=0
MAKE_PID=""

# ================= PROGRESS STATE =================
# Jumlah langkah compile: pakai hasil build sebelumnya kalau ada
TOTAL_STEPS=${TOTAL_STEPS:-5000}
CALIBRATED="perkiraan"
if [ -s "$STEPS_FILE" ]; then
    saved=$(tr -dc '0-9' < "$STEPS_FILE")
    if [ "${saved:-0}" -gt 100 ]; then
        TOTAL_STEPS=$saved
        CALIBRATED="terkalibrasi"
    fi
fi

STAGES=("Persiapan" "Konfigurasi" "Kompilasi" "Packing" "Upload")
STATE=(wait wait wait wait wait)
STAGE_START=(0 0 0 0 0)
STAGE_DUR=(0 0 0 0 0)
CURRENT=-1
PCT=0
DETAIL=""
MSG_ID=""
TG_RESP=""
TG_BLOCK_UNTIL=0
LAST_TEXT=""
SPIN=0
CI_START=$(date +%s)

# ================= HELPER =================
fmt_time() {
    if [ "$1" -ge 3600 ]; then
        printf '%dj %02dm' $(($1 / 3600)) $(($1 % 3600 / 60))
    else
        printf '%02dm %02ds' $(($1 / 60)) $(($1 % 60))
    fi
}

esc() { printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'; }

make_bar() {
    local filled=$(($1 * 16 / 100)) bar="" i
    for ((i = 0; i < 16; i++)); do
        if [ $i -lt $filled ]; then bar+="▰"; else bar+="▱"; fi
    done
    echo "$bar"
}

# ================= TELEGRAM CORE =================
# tg_call <method> <argumen curl...>  (hasil di TG_RESP)
tg_call() {
    local method=$1 retry
    shift
    [ -z "$TG_BOT_TOKEN" ] && return 1
    TG_RESP=$(curl -s -m 60 "https://api.telegram.org/bot${TG_BOT_TOKEN}/${method}" "$@")
    retry=$(jq -r '.parameters.retry_after // empty' <<< "$TG_RESP" 2>/dev/null)
    if [ -n "$retry" ]; then
        TG_BLOCK_UNTIL=$(($(date +%s) + retry + 1))
        return 1
    fi
    [ "$(jq -r '.ok // false' <<< "$TG_RESP" 2>/dev/null)" == "true" ]
}

keyboard() {
    jq -cn --arg run "$RUN_URL" --arg pd "$PD_LINK" --arg sl "$SL_LINK" '
      def btn(t; u): if (u | startswith("http")) then [{text: t, url: u}] else [] end;
      {inline_keyboard: ([
        btn("📥 Pixeldrain"; $pd) + btn("💰 Safelinku"; $sl),
        btn("📜 Lihat Log CI"; $run)
      ] | map(select(length > 0)))}'
}

render() {
    local header=$1 i icon line text now frames=("◐" "◓" "◑" "◒")
    now=$(date +%s)
    text="${header}
<b>${KERNEL_NAME}</b> • ${DEVICE} • <b>${VARIANT}</b>"
    [ -n "$COMMIT" ] && text+="
<code>$(esc "$COMMIT")</code>"
    text+="

<code>$(make_bar $PCT)</code> <b>${PCT}%</b>
"
    for i in "${!STAGES[@]}"; do
        case ${STATE[$i]} in
            done) icon="✅"; line="${STAGES[$i]} <i>$(fmt_time ${STAGE_DUR[$i]})</i>" ;;
            run)  icon=${frames[$((SPIN % 4))]}; line="<b>${STAGES[$i]}</b> <i>$(fmt_time $((now - STAGE_START[i])))</i>" ;;
            fail) icon="❌"; line="<b>${STAGES[$i]}</b>" ;;
            *)    icon="▫️"; line="${STAGES[$i]}" ;;
        esac
        text+="
${icon} ${line}"
    done
    [ -n "$DETAIL" ] && text+="

${DETAIL}"
    text+="

⏱ Total: $(fmt_time $((now - CI_START)))"
    printf '%s' "$text"
}

# update_message [force] [header]
update_message() {
    # CI mode: satu pesan agregat ditangani job "notify".
    [ "$CI_MODE" -eq 1 ] && return 0
    local force=$1 header=${2:-"🚀 <b>Build sedang berjalan</b>"} text now wait_s
    now=$(date +%s)
    if [ $now -lt $TG_BLOCK_UNTIL ]; then
        [ "$force" != "force" ] && return
        wait_s=$((TG_BLOCK_UNTIL - now))
        [ $wait_s -gt 40 ] && wait_s=40
        sleep $wait_s
    fi
    SPIN=$((SPIN + 1))
    text=$(render "$header")
    [ "$text" == "$LAST_TEXT" ] && return

    local args=(--data-urlencode "chat_id=${TG_CHAT_ID}" -d parse_mode=HTML
                -d disable_web_page_preview=true
                --data-urlencode "reply_markup=$(keyboard)"
                --data-urlencode "text=${text}")
    if [ -z "$MSG_ID" ]; then
        tg_call sendMessage "${args[@]}" && MSG_ID=$(jq -r '.result.message_id' <<< "$TG_RESP")
    else
        tg_call editMessageText -d message_id="$MSG_ID" "${args[@]}"
    fi && LAST_TEXT=$text
}

close_stage() {
    [ $CURRENT -lt 0 ] && return
    STATE[$CURRENT]=$1
    STAGE_DUR[$CURRENT]=$(($(date +%s) - STAGE_START[CURRENT]))
}

# set_stage <index> <persen> [detail]
set_stage() {
    close_stage done
    CURRENT=$1
    PCT=$2
    DETAIL=${3:-}
    STATE[$CURRENT]=run
    STAGE_START[$CURRENT]=$(date +%s)
    echo -e "$green[$(make_bar $PCT)] $PCT% | ${STAGES[$CURRENT]}$white"
    update_message force
}

send_document() {
    [ -f "$1" ] || return
    tg_call sendDocument -F chat_id="${TG_CHAT_ID}" -F parse_mode=HTML \
        -F document=@"$1" -F "caption=${2:-}"
}

# ================= CI STATE =================
# Menulis hasil build ke JSON yang dikumpulkan job "notify" sebagai artifact.
# Ditulis atomik supaya tidak pernah terbaca setengah jadi.
json_escape() {
    printf '%s' "${1:-}" | jq -Rs '.'
}

write_state() {
    local status=$1 detail=${2:-} tmp
    [ -z "${CI_STATUS_FILE:-}" ] && return 0
    tmp="${CI_STATUS_FILE}.tmp"
    mkdir -p "$(dirname "$CI_STATUS_FILE")"
    {
        printf '{\n'
        printf '  "variant": %s,\n' "$(json_escape "$VARIANT")"
        printf '  "status": %s,\n' "$(json_escape "$status")"
        printf '  "zip": %s,\n' "$(json_escape "${ZIP_NAME:-}")"
        printf '  "kernel_version": %s,\n' "$(json_escape "${KERNEL_VERSION:-}")"
        printf '  "build_time": %s,\n' "$(json_escape "${BUILD_TIME:-}")"
        printf '  "log": %s,\n' "$(json_escape "$ROOTDIR/logs/build-${SLUG}.txt")"
        printf '  "pixeldrain": %s,\n' "$(json_escape "${PD_LINK:-}")"
        printf '  "safelink": %s,\n' "$(json_escape "${SL_LINK:-}")"
        printf '  "detail": %s,\n' "$(json_escape "$detail")"
        printf '  "run_id": %s,\n' "$(json_escape "${GITHUB_RUN_ID:-}")"
        printf '  "updated_at": %s\n' "$(json_escape "$(date -u '+%Y-%m-%dT%H:%M:%SZ')")"
        printf '}\n'
    } > "$tmp" && mv -f "$tmp" "$CI_STATUS_FILE"
}

# Dipanggil otomatis saat script keluar: pesan tidak akan "nyangkut"
on_exit() {
    local code=$? header errors=""
    trap - EXIT
    [ $BUILD_OK -eq 1 ] && return
    [ -n "$MAKE_PID" ] && kill "$MAKE_PID" 2>/dev/null

    close_stage fail
    DETAIL=""
    if [ $CANCELLED -eq 1 ]; then
        header="🛑 <b>Build dibatalkan</b>"
        write_state cancelled "build dibatalkan"
    else
        header="❌ <b>Build gagal</b> (exit ${code})"
        errors=""
        if [ -f "$MAKE_LOG" ]; then
            errors=$(grep -E 'error:|undefined symbol|Error [0-9]' "$MAKE_LOG" |
                head -n 5 | sed "s|$ROOTDIR/||g" | cut -c1-160)
        fi
        [ -n "$errors" ] && DETAIL="<pre>$(esc "$errors")</pre>"
        write_state failed "$(printf '%s' "$errors" | head -n 2 | tr '\n' ' ')"
    fi

    if [ "$CI_MODE" -eq 0 ] && [ $CANCELLED -eq 0 ]; then
        update_message force "$header"
        send_document "$MAKE_LOG" "❌ Log compile [${VARIANT}]"
        send_document "$ROOTDIR/logs/build-${SLUG}.txt" "📄 Log CI [${VARIANT}]"
    fi
}
trap on_exit EXIT
trap 'CANCELLED=1; exit 130' INT TERM

# ================= COMPILE MONITOR =================
compile_with_progress() {
    local start done_n=0 prev_n=0 prev_t now pct rate=0 inst eta file warns ram load

    : > "$MAKE_LOG"
    start=$(date +%s)
    prev_t=$start
    "$@" > "$MAKE_LOG" 2>&1 &
    MAKE_PID=$!

    while kill -0 $MAKE_PID 2>/dev/null; do
        # sleep di background supaya sinyal cancel langsung diproses
        sleep "${INTERVAL:-15}" &
        wait $!

        now=$(date +%s)
        done_n=$(grep -cE '^  (CC|AS|LD|AR)' "$MAKE_LOG")
        warns=$(grep -c 'warning:' "$MAKE_LOG")
        file=$(grep -E '^  (CC|AS|LD|AR)' "$MAKE_LOG" | tail -n 1 | awk '{print $NF}')
        ram=$(free -m | awk '/^Mem:/ {printf "%.1f/%.1f GB", $3/1024, $2/1024}')
        load=$(cut -d' ' -f1 /proc/loadavg)

        # kecepatan dirata-rata supaya ETA tidak lompat-lompat
        inst=$(((done_n - prev_n) * 60 / (now > prev_t ? now - prev_t : 1)))
        if [ $rate -eq 0 ]; then rate=$inst; else rate=$(((rate * 3 + inst) / 4)); fi
        prev_n=$done_n
        prev_t=$now

        pct=$((done_n * 100 / TOTAL_STEPS))
        [ $pct -gt 99 ] && pct=99
        PCT=$((5 + pct * 85 / 100))

        if [ $done_n -ge $TOTAL_STEPS ]; then
            eta="finishing / linking..."
        elif [ $done_n -gt 100 ] && [ $rate -gt 0 ]; then
            eta="± $(fmt_time $(((TOTAL_STEPS - done_n) * 60 / rate)))"
        else
            eta="menghitung..."
        fi

        DETAIL="📦 File: <b>${done_n}</b> / ~${TOTAL_STEPS} <i>(${CALIBRATED})</i>
⚡ Kecepatan: ${rate} file/menit
⏳ ETA compile: <b>${eta}</b>
⚠️ Warning: ${warns}
🖥 Load: ${load} • RAM: ${ram}
🔨 <code>$(esc "${file:-...}")</code>"

        echo -e "$green[$(make_bar $PCT)] $PCT% | $done_n file | ETA $eta$white"
        update_message
    done

    wait $MAKE_PID
    local status=$?
    MAKE_PID=""
    done_n=$(grep -cE '^  (CC|AS|LD|AR)' "$MAKE_LOG")
    echo "Total langkah compile: $done_n"

    if [ $status -eq 0 ]; then
        mkdir -p "$(dirname "$STEPS_FILE")"
        echo "$done_n" > "$STEPS_FILE"
    else
        grep -nE 'error:|Error [0-9]' "$MAKE_LOG" | head -30
        tail -n 40 "$MAKE_LOG"
    fi
    return $status
}

# ================= FUNCTION =================
clone_anykernel() {
    if [ ! -d "$ANYKERNEL_DIR" ]; then
        echo -e "$yellow[+] Cloning AnyKernel3...$white"
        git clone -b ${DEVICE} https://github.com/rahmatsobrian/AnyKernel3.git "$ANYKERNEL_DIR" || exit 1
    fi
}

get_kernel_version() {
    if [ -f "Makefile" ]; then
        VERSION=$(grep -E '^VERSION =' Makefile | awk '{print $3}')
        PATCHLEVEL=$(grep -E '^PATCHLEVEL =' Makefile | awk '{print $3}')
        SUBLEVEL=$(grep -E '^SUBLEVEL =' Makefile | awk '{print $3}')
        KERNEL_VERSION="${VERSION}.${PATCHLEVEL}.${SUBLEVEL}"
    fi
}

# ================= Build Kernel =================
build_kernel() {
    mkdir -p "$ROOTDIR/logs"
    set_stage 0 0
    rm -rf out
    mkdir -p out

    set_stage 1 2 "⚙️ Menyiapkan defconfig ${VARIANT}"
    cp arch/arm64/configs/${DEFCONFIG} arch/arm64/configs/${TEMP_DEFCONFIG} || exit 1
    make O=out ARCH=arm64 ${TEMP_DEFCONFIG} ${FRAGMENT} || exit 1

    # Sesuaikan isi .config dengan varian yang diminta.
    # Fragment mi8953.config sudah mengaktifkan KSU (+SUSFS), jadi varian yang
    # butuh lebih sedikit fitur harus mematikannya setelah fragment digabung.
    # Catatan: `scripts/config -d` hanya mengubah satu simbol, jadi opsi SUSFS
    # yang `depends on KSU_SUSFS` harus ikut ditulis ulang.
    SUSFS_OPTS="KSU_SUSFS KSU_SUSFS_SUS_PATH KSU_SUSFS_SUS_MOUNT KSU_SUSFS_SUS_KSTAT \
KSU_SUSFS_SPOOF_UNAME KSU_SUSFS_ENABLE_LOG KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS \
KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG KSU_SUSFS_OPEN_REDIRECT KSU_SUSFS_SUS_MAP \
KSU_SUSFS_PRIORITY_UID_FILTER"

    case "$VARIANT" in
        Vanilla)
            echo -e "$yellow[+] Vanilla: mematikan KernelSU & SUSFS...$white"
            OFF="-d KSU"
            for o in $SUSFS_OPTS; do OFF+=" -d $o"; done
            ./scripts/config --file out/.config $OFF
            ;;
        KSU)
            echo -e "$yellow[+] KSU: mematikan SUSFS...$white"
            OFF=""
            for o in $SUSFS_OPTS; do OFF+=" -d $o"; done
            ./scripts/config --file out/.config $OFF
            ;;
        KSU+SUSFS)
            echo -e "$green[+] KSU+SUSFS: memakai konfigurasi fragment apa adanya$white"
            ;;
        *)
            echo -e "$red[✗] Varian tidak dikenal: ${VARIANT}$white"
            echo -e "$red[ ] Gunakan: Vanilla | KSU | KSU+SUSFS$white"
            exit 1
            ;;
    esac

    if [ "$VARIANT" != "KSU+SUSFS" ]; then
        make O=out ARCH=arm64 olddefconfig || exit 1
    fi

    # Verifikasi hasil config sesuai varian
    if [ "$VARIANT" == "Vanilla" ] && grep -qE '^CONFIG_KSU(_SUSFS)?=y' out/.config; then
        echo -e "$red[✗] Vanilla: KSU masih aktif$white"
        exit 1
    fi
    if [ "$VARIANT" == "KSU" ]; then
        if ! grep -qE '^CONFIG_KSU=y' out/.config; then
            echo -e "$red[✗] KSU: CONFIG_KSU tidak aktif$white"
            exit 1
        fi
        if grep -qE '^CONFIG_KSU_SUSFS(_[A-Z_]+)?=y' out/.config; then
            echo -e "$red[✗] KSU: SUSFS masih aktif$white"
            exit 1
        fi
    fi
    if [ "$VARIANT" == "KSU+SUSFS" ] && ! grep -qE '^CONFIG_KSU_SUSFS=y' out/.config; then
        echo -e "$red[✗] KSU+SUSFS: SUSFS tidak aktif$white"
        exit 1
    fi
    if [ "$VARIANT" == "KSU+SUSFS" ] && ! grep -qE '^CONFIG_KSU=y' out/.config; then
        echo -e "$red[✗] KSU+SUSFS: CONFIG_KSU tidak aktif$white"
        exit 1
    fi

    local build_start diff
    build_start=$(date +%s)

    set_stage 2 5 "🔨 Memulai compiler..."
    compile_with_progress make -j$(nproc --all) \
        O=out \
        ARCH=arm64 \
        CC=clang \
        LD=ld.lld \
        AR=llvm-ar \
        NM=llvm-nm \
        OBJCOPY=llvm-objcopy \
        OBJDUMP=llvm-objdump \
        STRIP=llvm-strip \
        LLVM=1 \
        LLVM_IAS=1 \
        CROSS_COMPILE=aarch64-linux-gnu- \
        CROSS_COMPILE_ARM32=arm-linux-gnueabi- || exit 1

    diff=$(($(date +%s) - build_start))
    BUILD_TIME="$((diff / 60)) min $((diff % 60)) sec"

    get_kernel_version
    ZIP_NAME="${KERNEL_NAME}-${VARIANT}-${DEVICE}-${KERNEL_VERSION}-${DATE_TITLE}-${TIME_TITLE}.zip"
}

# =============== Zipping Kernel ===============
pack_kernel() {
    local img
    set_stage 3 92 "📦 Membuat zip AnyKernel3"

    clone_anykernel
    cd "$ANYKERNEL_DIR" || exit 1
    rm -f Image* *.zip

    if [ -f "$KIMG_DTB" ]; then
        img="Image.gz-dtb"
        cp "$KIMG_DTB" "$img"
    elif [ -f "$KIMG" ]; then
        img="Image.gz"
        cp "$KIMG" "$img"
    else
        echo -e "$red[✗] Image kernel tidak ditemukan$white"
        exit 1
    fi

    zip -r9 "$ZIP_NAME" . -x ".git*" "README.md" || exit 1
    echo -e "$green[✓] Zip created: $ZIP_NAME ($img)$white"
    cd "$ROOTDIR" || exit 1
}

# ================= Safelinku =================
make_safelink() {
    python3 << 'EOF'
import asyncio, os, re, logging
from telethon import TelegramClient, events
from telethon.sessions import StringSession

logging.basicConfig(level=logging.ERROR)

api_id = os.environ.get("TELE_API_ID", "")
api_hash = os.environ.get("TELE_API_HASH", "")
session_string = os.environ.get("TELE_SESSION", "")
pd_link = os.environ.get("PD_LINK", "")
bot_username = "@safelinku_com_bot"

async def main():
    if not api_id or not api_hash or not session_string:
        print("Generation Failed (Missing Telegram Secrets)")
        return
    if not pd_link.startswith("http"):
        print("Generation Failed (Pixeldrain failed)")
        return

    client = TelegramClient(StringSession(session_string), int(api_id), api_hash)
    await client.start()
    future = asyncio.get_running_loop().create_future()

    @client.on(events.NewMessage(chats=bot_username, incoming=True))
    async def handler(event):
        urls = re.findall(r'(https?://[^\s]+)', event.message.message)
        if urls and not future.done():
            future.set_result(urls[-1])

    await client.send_message(bot_username, f"/shortlink {pd_link}")
    try:
        res = await asyncio.wait_for(future, timeout=15.0)
    except asyncio.TimeoutError:
        res = "Generation Failed (Bot Timeout)"

    print(res)
    await client.disconnect()

asyncio.run(main())
EOF
}

# ============= Upload To Pixeldrain & Telegram =============
upload_telegram() {
    local zip_path="$ANYKERNEL_DIR/$ZIP_NAME" size response id result links
    [ -f "$zip_path" ] || exit 1
    size=$(du -h "$zip_path" | cut -f1)

    # Di CI, mirror + pengiriman file dilakukan job "notify" dalam satu album.
    if [ "$CI_MODE" -eq 1 ]; then
        echo -e "$green[+] CI mode: skip upload Pixeldrain/Telegram per-varian$white"
        return 0
    fi

    set_stage 4 95 "☁️ Upload ke Pixeldrain (${size})"
    response=$(curl -s -T "$zip_path" -u ":${PIXELDRAIN_API_KEY}" "https://pixeldrain.com/api/file/${ZIP_NAME}")
    id=$(jq -r '.id // empty' <<< "$response")
    if [ -n "$id" ]; then
        PD_LINK="https://pixeldrain.com/u/${id}"
        echo -e "$green[✓] Pixeldrain: $PD_LINK$white"
    else
        echo -e "$red[✗] Upload Pixeldrain gagal: $response$white"
    fi

    DETAIL="🔗 Membuat shortlink Safelinku..."
    PCT=97
    update_message force
    result=$(PD_LINK="$PD_LINK" make_safelink)
    if [[ "$result" == http* ]]; then
        SL_LINK=$result
    else
        echo -e "$red[✗] Safelinku: $result$white"
    fi

    DETAIL="📤 Mengirim zip ke Telegram..."
    PCT=99
    update_message force

    if [ -n "$PD_LINK" ]; then
        links="🔗 <a href=\"${PD_LINK}\">Direct Download (Pixeldrain)</a>"
    else
        links="⚠️ Pixeldrain: upload gagal"
    fi
    if [ -n "$SL_LINK" ]; then
        links+="
💰 <a href=\"$(esc "$SL_LINK")\">Support via Safelinku</a>"
    else
        links+="
⚠️ Safelinku: gagal dibuat"
    fi

    if [ "$CI_MODE" -eq 1 ]; then
        # File zip/log diambil job "notify" lewat artifact; jangan kirim ganda.
        echo -e "$green[✓] CI mode: zip ${ZIP_NAME} disiapkan sebagai artifact$white"
        return 0
    fi

    send_document "$zip_path" "🔥 <b>Kernel CI Build Success</b>

📱 <b>Device</b>: ${DEVICE}
📦 <b>Kernel</b>: ${KERNEL_NAME}
🏷 <b>Variant</b>: ${VARIANT}
🍃 <b>Version</b>: ${KERNEL_VERSION}
⌛ <b>Build Time</b>: ${BUILD_TIME}
🕒 <b>Date</b>: ${BUILD_DATETIME}

${links}" || echo -e "$red[✗] Kirim zip gagal: $TG_RESP$white"
}

# ================= RUN =================
build_kernel
pack_kernel
upload_telegram

close_stage done
BUILD_OK=1
PCT=100
DETAIL="🍃 ${KERNEL_VERSION} • ⌛ ${BUILD_TIME}
📦 <code>$(esc "$ZIP_NAME")</code>"
write_state success ""

if [ "$CI_MODE" -eq 0 ]; then
    update_message force "✅ <b>Build selesai</b>"
    send_document "$ROOTDIR/logs/build-${SLUG}.txt" "📄 Log CI [${VARIANT}]"
fi

echo -e "$green[✓] Done in $(($(date +%s) - CI_START)) seconds$white"
