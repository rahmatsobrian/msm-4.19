#!/bin/bash
#
# tg_report.sh - laporan build Yoru untuk banyak varian dalam SATU pesan Telegram.
#
# Dipanggil oleh job "notify" di .github/workflows/yoru.yml setelah semua job
# build selesai. Satu pesan dikirim (atau diedit), lalu diedit lagi setelah file
# diunggah. Zip tiap varian dikirim sebagai satu album; log varian yang gagal
# dikirim sebagai dokumen terpisah.
#
# Env yang dipakai:
#   TG_BOT_TOKEN, TG_CHAT_ID          wajib untuk laporan Telegram
#   VARIANTS                          daftar varian, dipisah koma
#   PIXELDRAIN_API_KEY, TELE_*        opsional (shortlink Safelinku)
#   TG_UPLOAD                         1/true untuk kirim file, 0/false untuk skip
#   KERNEL_NAME, DEVICE, RUN_URL, COMMIT_MSG, RUN_ID, REPO, REF_NAME

set -uo pipefail

ROOT=$(pwd)
ART="$ROOT/artifacts"
STATE="$ROOT/.ci-report/state"
OUT="$ROOT/.ci-report/telegram-message.html"
mkdir -p "$STATE" "$(dirname "$OUT")"

VARIANTS=${VARIANTS:-"Vanilla,KSU,KSU+SUSFS"}
IFS=',' read -r -a VARIANT_LIST <<< "$VARIANTS"
KERNEL_NAME=${KERNEL_NAME:-Yoru}
DEVICE=${DEVICE:-mi8953}
TG_UPLOAD=${TG_UPLOAD:-1}

RUN_URL=${RUN_URL:-"-"}
COMMIT=${COMMIT_MSG:-"-"}
COMMIT=${COMMIT%%$'\n'*}
COMMIT=$(printf '%s' "$COMMIT" | cut -c1-64)

FOOTER=""

# ---------------------------------------------------------------------------
# helper umum
# ---------------------------------------------------------------------------
esc() { printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'; }

label_of() {
    case "$1" in
        Vanilla|vanilla|NONKSU|NonKSU) echo "Vanilla" ;;
        KSU) echo "KernelSU" ;;
        *SUSFS*|*susfs*) echo "KernelSU + SUSFS" ;;
        *) echo "$1" ;;
    esac
}

icon_of() {
    case "$1" in
        success) echo "✅" ;;
        failed)  echo "❌" ;;
        cancelled) echo "🛑" ;;
        *) echo "⏳" ;;
    esac
}

tg_call() {
    local method=$1; shift
    [ -z "${TG_BOT_TOKEN:-}" ] && return 1
    RESP=$(curl -s -m 60 "https://api.telegram.org/bot${TG_BOT_TOKEN}/${method}" "$@")
    jq -e '.ok == true' <<< "$RESP" >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# kumpulkan data per varian
# ---------------------------------------------------------------------------
declare -A ST ZIP PD SL LOG DETAIL VERSION BUILDTIME
UPLOAD_FILES=()
FAILED_LOGS=()

for v in "${VARIANT_LIST[@]}"; do
    [ -z "$v" ] && continue
    sf=$(ls "$ART/ci-status-$v"/*.json 2>/dev/null | head -n1)
    if [ -n "$sf" ] && jq -e . "$sf" >/dev/null 2>&1; then
        ST[$v]=$(jq -r '.status // "unknown"' "$sf")
        ZIP[$v]=$(jq -r '.zip // empty' "$sf")
        PD[$v]=$(jq -r '.pixeldrain // empty' "$sf")
        SL[$v]=$(jq -r '.safelink // empty' "$sf")
        LOG[$v]=$(jq -r '.log // empty' "$sf")
        DETAIL[$v]=$(jq -r '.detail // empty' "$sf")
        VERSION[$v]=$(jq -r '.kernel_version // empty' "$sf")
        BUILDTIME[$v]=$(jq -r '.build_time // empty' "$sf")
    else
        if compgen -G "$ART/anykernel-zip-$v/*.zip" >/dev/null; then
            ST[$v]=success
            ZIP[$v]=$(basename "$(ls "$ART/anykernel-zip-$v"/*.zip | head -n1)")
        else
            ST[$v]=failed
        fi
        DETAIL[$v]="status tidak tersedia (job tidak menulis state)"
    fi

    zp=$(ls "$ART/anykernel-zip-$v"/*.zip 2>/dev/null | head -n1)
    [ -n "$zp" ] && UPLOAD_FILES+=("$zp")
    [ -n "${ZIP[$v]:-}" ] || ZIP[$v]=$(basename "${zp:-}")

    lf=$(ls "$ART/build-log-$v"/*.txt 2>/dev/null | head -n1)
    [ -n "$lf" ] && LOG[$v]=$lf
    if [ "${ST[$v]}" != "success" ] && [ -n "${LOG[$v]:-}" ] && [ -f "${LOG[$v]}" ]; then
        FAILED_LOGS+=("$v:${LOG[$v]}")
    fi

    # status "success" tapi zip tidak ada -> anggap gagal
    if [ "${ST[$v]}" == "success" ] && [ -z "${zp:-}" ]; then
        ST[$v]=failed
        DETAIL[$v]="zip AnyKernel tidak ditemukan"
    fi
done

# ---------------------------------------------------------------------------
# render pesan
# ---------------------------------------------------------------------------
bar() {
    local filled=$(( $1 * 12 / 100 )) i out=""
    for ((i = 0; i < 12; i++)); do
        if [ $i -lt $filled ]; then out+="▰"; else out+="▱"; fi
    done
    printf '%s' "$out"
}

ok=0; total=0
for v in "${VARIANT_LIST[@]}"; do
    [ -z "$v" ] && continue
    total=$((total + 1))
    [ "${ST[$v]}" == "success" ] && ok=$((ok + 1))
done
pct=0
[ $total -gt 0 ] && pct=$((ok * 100 / total))

if [ $ok -eq $total ] && [ $total -gt 0 ]; then
    HEADER="✅ <b>Build selesai — semua varian sukses</b>"
elif [ $ok -eq 0 ]; then
    HEADER="❌ <b>Build gagal — tidak ada varian yang sukses</b>"
else
    HEADER="⚠️ <b>Build parsial — ${ok}/${total} varian sukses</b>"
fi

render_message() {
    {
        printf '%s\n\n' "$HEADER"
        printf '📦 <b>%s</b> • %s\n' "$(esc "$KERNEL_NAME")" "$(esc "$DEVICE")"
        printf '<code>%s</code>\n' "$(esc "$COMMIT")"
        printf '<code>%s</code> <b>%d%%</b>  <i>%d/%d sukses</i>\n\n' "$(bar $pct)" "$pct" "$ok" "$total"

        for v in "${VARIANT_LIST[@]}"; do
            [ -z "$v" ] && continue
            printf '%s <b>%s</b>\n' "$(icon_of "${ST[$v]}")" "$(esc "$(label_of "$v")")"
            [ -n "${VERSION[$v]:-}" ] && printf '   🍃 %s' "$(esc "${VERSION[$v]}")"
            [ -n "${BUILDTIME[$v]:-}" ] && printf ' • ⌛ %s' "$(esc "${BUILDTIME[$v]}")"
            [ -n "${VERSION[$v]:-}${BUILDTIME[$v]:-}" ] && printf '\n'
            printf '   📦 <code>%s</code>\n' "$(esc "${ZIP[$v]:-tidak ada}")"
            [ -n "${DETAIL[$v]:-}" ] && printf '   <i>%s</i>\n' "$(esc "$(printf '%s' "${DETAIL[$v]}" | head -c 300)")"
            [ -n "${PD[$v]:-}" ] && printf '   🔗 <a href="%s">Pixeldrain</a>\n' "$(esc "${PD[$v]}")"
            [ -n "${SL[$v]:-}" ] && printf '   💰 <a href="%s">Safelinku</a>\n' "$(esc "${SL[$v]}")"
            printf '\n'
        done

        printf '🔗 <a href="%s">Lihat workflow run</a>\n' "$(esc "$RUN_URL")"
        printf '<i>%s • ref %s • run %s</i>\n' "$(date -u '+%d %b %Y %H:%M UTC')" "$(esc "${REF_NAME:-head}")" "$(esc "${RUN_ID:--}")"
        [ -n "$FOOTER" ] && printf '\n%s\n' "$FOOTER"
    } > "$OUT"
}

# ---------------------------------------------------------------------------
# inline keyboard: satu baris per varian + tombol run
# ---------------------------------------------------------------------------
build_keyboard() {
    local rows="" v lbl row
    for v in "${VARIANT_LIST[@]}"; do
        [ -z "$v" ] && continue
        lbl=$(label_of "$v")
        row=""
        [ -n "${PD[$v]:-}" ] && row+="{\"text\":\"📥 ${lbl}\",\"url\":\"${PD[$v]}\"},"
        [ -n "${SL[$v]:-}" ] && row+="{\"text\":\"💰 ${lbl}\",\"url\":\"${SL[$v]}\"},"
        [ -n "$row" ] && rows+="[${row%,}],"
    done
    rows+="[{\"text\":\"📜 Workflow Run\",\"url\":\"${RUN_URL}\"}]"
    REPLY_MARKUP="{\"inline_keyboard\":[${rows}]}"
}

# ---------------------------------------------------------------------------
# kirim / edit pesan
# ---------------------------------------------------------------------------
MSG_ID_FILE="$STATE/message_id"
MSG_ID=""
[ -s "$MSG_ID_FILE" ] && MSG_ID=$(tr -dc '0-9' < "$MSG_ID_FILE")

send_or_edit() {
    if [ -n "$MSG_ID" ]; then
        tg_call editMessageText \
            -d chat_id="$TG_CHAT_ID" \
            -d message_id="$MSG_ID" \
            -d parse_mode=HTML \
            -d disable_web_page_preview=true \
            --data-urlencode "text=$(cat "$OUT")" \
            --data-urlencode "reply_markup=$REPLY_MARKUP" && return 0
        echo "edit gagal, mengirim pesan baru"
    fi
    tg_call sendMessage \
        -d chat_id="$TG_CHAT_ID" \
        -d parse_mode=HTML \
        -d disable_web_page_preview=true \
        --data-urlencode "text=$(cat "$OUT")" \
        --data-urlencode "reply_markup=$REPLY_MARKUP" \
        && echo "$(jq -r '.result.message_id' <<< "$RESP")" > "$MSG_ID_FILE" \
        && MSG_ID=$(jq -r '.result.message_id' <<< "$RESP")
}

# ---------------------------------------------------------------------------
# kirim file
# ---------------------------------------------------------------------------
send_log_files() {
    local item v f
    for item in "${FAILED_LOGS[@]}"; do
        v=${item%%:*}
        f=${item#*:}
        [ -f "$f" ] || continue
        tg_call sendDocument \
            -F chat_id="$TG_CHAT_ID" \
            -F parse_mode=HTML \
            -F "document=@$f" \
            -F "caption=❌ <b>Log build ${v}</b>" \
            || echo "kirim log ${v} gagal: $RESP"
    done
}

send_zips() {
    local media args i=0 f
    [ ${#UPLOAD_FILES[@]} -eq 0 ] && return 0

    if [ ${#UPLOAD_FILES[@]} -eq 1 ]; then
        tg_call sendDocument \
            -F chat_id="$TG_CHAT_ID" \
            -F parse_mode=HTML \
            -F "document=@${UPLOAD_FILES[0]}" \
            -F "caption=🔥 <b>${KERNEL_NAME} - ${DEVICE}</b>" \
            || echo "sendDocument gagal: $RESP"
        return 0
    fi

    media="["
    args=(-F "chat_id=$TG_CHAT_ID")
    for f in "${UPLOAD_FILES[@]}"; do
        args+=(-F "file$i=@$f")
        media+="{\"type\":\"document\",\"media\":\"attach://file${i}\"},"
        i=$((i + 1))
    done
    media="${media%,}]"
    args+=(-F "media=$media")

    tg_call sendMediaGroup "${args[@]}" || {
        echo "sendMediaGroup gagal: $RESP"
        # fallback: kirim satu per satu
        for f in "${UPLOAD_FILES[@]}"; do
            tg_call sendDocument -F chat_id="$TG_CHAT_ID" -F "document=@$f" \
                || echo "sendDocument gagal: $RESP"
        done
    }
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------
render_message
build_keyboard

if [ -z "${TG_BOT_TOKEN:-}" ] || [ -z "${TG_CHAT_ID:-}" ]; then
    echo "TG_BOT_TOKEN/TG_CHAT_ID kosong: laporan hanya ditulis ke $OUT"
    cat "$OUT"
    exit 0
fi

if ! send_or_edit; then
    echo "Gagal mengirim laporan Telegram: $RESP"
fi
echo "pesan laporan: ${MSG_ID:-?}"

if [ "$TG_UPLOAD" != "0" ] && [ "$TG_UPLOAD" != "false" ]; then
    sent_zips=${#UPLOAD_FILES[@]}
    sent_logs=${#FAILED_LOGS[@]}

    send_log_files
    send_zips

    if [ "$sent_zips" -gt 0 ] || [ "$sent_logs" -gt 0 ]; then
        FOOTER="📤 Terkirim: <b>${sent_zips}</b> zip kernel, <b>${sent_logs}</b> log build"
        render_message
        send_or_edit || true
    fi
fi

exit 0
