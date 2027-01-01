#!/bin/bash
set -uo pipefail
# Pakai: tg_report.sh monitor   (selama build berjalan)
#        tg_report.sh final     (setelah artifact diunduh)
MODE=${1:-final}
TG_BOT_TOKEN=${TG_BOT_TOKEN:-}
TG_CHAT_ID=${TG_CHAT_ID:-}
TG_UPLOAD=${TG_UPLOAD:-1}
KERNEL_NAME=${KERNEL_NAME:-Yoru}
DEVICE=${DEVICE:-mi8953}
VARIANTS=${VARIANTS:-Vanilla,KSU,KSU+SUSFS,KSU+NoMount,KSU+SUSFS+NoMount}
RUN_URL=${RUN_URL:--}
DIR=.ci-report
mkdir -p "$DIR"
IFS=',' read -ra LIST <<< "$VARIANTS"
TOTAL=${#LIST[@]}
COMMIT=$(git log -1 --pretty='%h %s' 2>/dev/null | cut -c1-60)
ZIPS=0
ROWS="[]"
LOGS=0

esc() { printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'; }
fmt() { printf '%02dm %02ds' $(($1 / 60)) $(($1 % 60)); }
label() {
    case $1 in
        Vanilla|vanilla|NONKSU|NonKSU) echo "Vanilla" ;;
        KSU) echo "KernelSU" ;;
        KSU+NoMount) echo "KernelSU + NoMount" ;;
        KSU+SUSFS+NoMount) echo "KernelSU + SUSFS + NoMount" ;;
        *SUSFS*|*susfs*) echo "KernelSU + SUSFS" ;;
        *) esc "$1" ;;
    esac
}

# tg <method> <argumen curl...> ; ulang bila kena rate limit
tg() {
    local method=$1 resp retry i
    shift
    for i in 1 2 3; do
        resp=$(curl -s -m 180 "https://api.telegram.org/bot${TG_BOT_TOKEN}/${method}" "$@")
        retry=$(jq -r '.parameters.retry_after // empty' <<< "$resp" 2>/dev/null)
        [ -z "$retry" ] && break
        sleep $((retry + 1))
    done
    if [ "$(jq -r '.ok // false' <<< "$resp" 2>/dev/null)" != "true" ]; then
        echo "Telegram $method gagal: $(jq -r '.description // "tanpa respons"' <<< "$resp" 2>/dev/null)" >&2
        return 1
    fi
    printf '%s' "$resp"
}

# Kirim sekali, selanjutnya edit pesan yang sama
publish() {
    local text=$1 kb id resp
    printf '%s\n' "$text" > "$DIR/telegram-message.html"
    kb=$(jq -cn --arg u "$RUN_URL" --argjson rows "$ROWS" \
        '{inline_keyboard: ($rows + [[{text:"📜 Workflow Run",url:$u}]])}')
    local args=(--data-urlencode "chat_id=${TG_CHAT_ID}" -d parse_mode=HTML
                -d disable_web_page_preview=true
                --data-urlencode "reply_markup=${kb}"
                --data-urlencode "text=${text}")
    id=$(cat "$DIR/msg_id" 2>/dev/null)
    if [ -n "$id" ]; then
        tg editMessageText -d message_id="$id" "${args[@]}" > /dev/null && return 0
        [ "$MODE" = monitor ] && return 1
    fi
    {
        resp=$(tg sendMessage "${args[@]}") &&
            jq -r '.result.message_id' <<< "$resp" > "$DIR/msg_id"
    }
}

header() {
    printf '%s\n\n📦 <b>%s</b> • %s\n<code>%s</code>\n' \
        "$1" "$KERNEL_NAME" "$DEVICE" "$(esc "$COMMIT")"
}

bar() { # selesai total
    local n=$(($1 * 12 / $2)) s="" i
    for ((i = 0; i < 12; i++)); do
        if ((i < n)); then s+="▰"; else s+="▱"; fi
    done
    echo "$s"
}

# Indikator bergerak: persen compile tidak tersedia lintas runner
spinner() {
    local s="" i pos=$(($1 % 12))
    for ((i = 0; i < 12; i++)); do
        if (((i - pos + 12) % 12 < 3)); then s+="▰"; else s+="▱"; fi
    done
    echo "$s"
}

monitor() {
    local tick=0 began=$SECONDS jobs v job status concl step start el body done_n ok
    while ((SECONDS - began < 11400)); do
        jobs=$(curl -sf -m 30 \
            -H "Authorization: Bearer ${GH_TOKEN}" \
            -H "Accept: application/vnd.github+json" \
            "${GITHUB_API_URL}/repos/${REPO}/actions/runs/${RUN_ID}/jobs?per_page=100") || {
            echo "GitHub API gagal (cek permissions actions: read)" >&2
            sleep 20
            continue
        }
        body=""
        done_n=0
        ok=0
        for v in "${LIST[@]}"; do
            job=$(jq -c --arg n "build ($v)" 'first(.jobs[] | select(.name == $n)) // {}' <<< "$jobs")
            status=$(jq -r '.status // "queued"' <<< "$job")
            concl=$(jq -r '.conclusion // ""' <<< "$job")
            step=$(jq -r 'first(.steps[]? | select(.status == "in_progress") | .name) // "Persiapan"' <<< "$job")
            start=$(jq -r '.started_at // empty' <<< "$job")
            el=0
            [ -n "$start" ] && el=$(($(date +%s) - $(date -d "$start" +%s)))
            ((el < 0)) && el=0
            case "$status:$concl" in
                completed:success)
                    body+=$'\n'"✅ <b>$(label "$v")</b>"
                    ((done_n++, ok++)) ;;
                completed:*)
                    body+=$'\n'"❌ <b>$(label "$v")</b> (${concl})"
                    ((done_n++)) ;;
                in_progress:*)
                    body+=$'\n'"⏳ <b>$(label "$v")</b>"$'\n'"   <code>$(spinner $tick)</code> $(fmt $el)"$'\n'"   <i>$(esc "$step")</i>" ;;
                *)
                    body+=$'\n'"▫️ <b>$(label "$v")</b> <i>antre</i>" ;;
            esac
        done
        publish "$(header '🚀 <b>Build sedang berjalan</b>')
<code>$(bar $done_n $TOTAL)</code> ${done_n}/${TOTAL} selesai
${body}"
        ((done_n == TOTAL)) && break
        ((tick += 2))
        sleep 20
    done
}

# Dijalankan berurutan di satu job: satu sesi Telethon, balasan bot tidak tertukar
safelink() {
    PD_LINK="$1" timeout 90 python3 - <<'PY'
import asyncio, os, re
from telethon import TelegramClient
from telethon.sessions import StringSession

async def main():
    client = TelegramClient(StringSession(os.environ["TELE_SESSION"]),
                            int(os.environ["TELE_API_ID"]), os.environ["TELE_API_HASH"])
    await client.connect()
    try:
        if not await client.is_user_authorized():
            raise SystemExit("TELE_SESSION tidak valid, buat ulang")
        async with client.conversation("@safelinku_com_bot", timeout=30) as conv:
            await conv.send_message("/shortlink " + os.environ["PD_LINK"])
            for _ in range(3):
                reply = await conv.get_response()
                urls = [u for u in re.findall(r"https?://\S+", reply.raw_text)
                        if "pixeldrain.com" not in u]
                if urls:
                    print(urls[-1])
                    return
    finally:
        await client.disconnect()

asyncio.run(main())
PY
}

# send_album <judul> <file...> : album dokumen, fallback satu per satu
send_album() {
    local title=$1 f i=0 media="[]" sent=0
    shift
    local -a args=(-F "chat_id=${TG_CHAT_ID}")
    if (($# > 1 && $# <= 10)); then
        for f in "$@"; do
            args+=(-F "file$i=@$f")
            media=$(jq -c --arg m "attach://file$i" --arg c "$title $(basename "$f")" \
                '. + [{type:"document",media:$m,caption:$c}]' <<< "$media")
            ((i++))
        done
        if tg sendMediaGroup "${args[@]}" --form-string "media=$media" > /dev/null; then
            SENT=$#
            return
        fi
    fi
    for f in "$@"; do
        tg sendDocument -F chat_id="${TG_CHAT_ID}" -F "document=@$f" \
            --form-string "caption=$title $(basename "$f")" > /dev/null && ((sent++))
    done
    SENT=$sent
}

final() {
    local v state status zip ver btime pd sl detail zipfile log body="" ok=0 head icon
    local -a files=() logs=()
    for v in "${LIST[@]}"; do
        state=$(find artifacts -type f -name "${v}.json" 2>/dev/null | head -n 1)
        get() { [ -n "$state" ] && jq -r --arg k "$1" '.[$k] // ""' "$state"; }
        status=$(get status)
        zip=$(get zip)
        ver=$(get kernel_version)
        btime=$(get build_time)
        pd=$(get pixeldrain)
        sl=$(get safelink)
        detail=$(get detail)
        zipfile=$(find "artifacts/anykernel-zip-${v}" -name '*.zip' 2>/dev/null | head -n 1)
        log=$(find "artifacts/build-log-${v}" -type f 2>/dev/null | head -n 1)

        # fallback dari artifact bila state tidak ada
        if [ -z "$status" ]; then
            if [ -n "$zipfile" ]; then status=success; else status=failed; fi
            detail="state tidak ada, cek log workflow"
        fi
        if [ "$status" = success ] && [ -z "$zipfile" ]; then
            status=failed
            detail="zip AnyKernel tidak ditemukan"
        fi
        [ -z "$zip" ] && [ -n "$zipfile" ] && zip=$(basename "$zipfile")

        if [ -z "$sl" ] && [ -n "$pd" ] && [ -n "${TELE_SESSION:-}" ]; then
            sl=$(safelink "$pd") || sl=""
        fi

        case $status in
            success) icon="✅"; ((ok++)) ;;
            cancelled) icon="🛑" ;;
            *) icon="❌" ;;
        esac
        body+=$'\n\n'"${icon} <b>$(label "$v")</b>"
        [ -n "$zip" ] && body+=$'\n'"   📦 <code>$(esc "$zip")</code>"
        [ -n "$ver" ] && body+=$'\n'"   🍃 ${ver} • ⌛ ${btime}"
        [ -n "$detail" ] && body+=$'\n'"   <code>$(esc "${detail:0:300}")</code>"
        if [ "$status" = success ]; then
            if [ -n "$pd" ]; then
                body+=$'\n'"   🔗 <a href=\"$(esc "$pd")\">Pixeldrain</a>"
            else
                body+=$'\n'"   ⚠️ Pixeldrain gagal"
            fi
            if [ -n "$sl" ]; then
                body+=" • 💰 <a href=\"$(esc "$sl")\">Safelinku</a>"
            else
                body+=" • ⚠️ Safelinku gagal"
            fi
        fi

        ROWS=$(jq -c --arg p "$pd" --arg s "$sl" --arg l "$(label "$v")" \
            '. + ([([{text:("📥 "+$l),url:$p},{text:("💰 "+$l),url:$s}] | map(select(.url|startswith("http"))))] | map(select(length>0)))' <<< "$ROWS")
        [ -n "$zipfile" ] && files+=("$zipfile")
        [ -n "$log" ] && logs+=("$log")
    done

    if ((ok == TOTAL)); then head="✅ <b>Build selesai</b> — semua varian sukses"
    elif ((ok == 0)); then head="❌ <b>Build gagal</b>"
    else head="⚠️ <b>Build selesai sebagian</b>"
    fi
    head="$(header "$head")
<code>$(bar $ok $TOTAL)</code> ${ok}/${TOTAL} sukses"

    body+=$'\n\n'"<i>$(date -u '+%d %b %Y %H:%M UTC') • ref $(esc "${REF_NAME:-head}") • run ${RUN_ID:--}</i>"
    publish "${head}${body}"

    if [ "$TG_UPLOAD" != "0" ] && [ "$TG_UPLOAD" != "false" ]; then
        if ((${#files[@]})); then
            send_album "🔥" "${files[@]}"
            ZIPS=$SENT
        fi
    fi
    # log dikirim untuk semua varian, termasuk yang sukses
    if ((${#logs[@]})); then
        send_album "📄" "${logs[@]}"
        LOGS=$SENT
    fi

    publish "${head}${body}

📤 Terkirim: <b>${ZIPS}</b> zip kernel, <b>${LOGS}</b> log build"
}

if [ -z "$TG_BOT_TOKEN" ] || [ -z "$TG_CHAT_ID" ]; then
    echo "TG_BOT_TOKEN / TG_CHAT_ID kosong, notifikasi dilewati" >&2
    exit 0
fi
case $MODE in
    monitor) monitor ;;
    final) final ;;
esac
