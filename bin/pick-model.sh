#!/usr/bin/env bash
# pick-model.sh — 依 Claude 7d 額度選主控模型，輸出 opus 或 sonnet（`--explain` 附判斷依據到 stderr）。
# 2026-10-15 起「主控一律 Opus」（有加購用量當安全網）：只有 Claude 7d 吃緊才 sonnet——
#   吃緊 = 週盈餘（週期已過% − 週已用%）≤ −DEFICIT，或週剩 < LEFT_MIN。5h 不影響主控（交給 quota-mode.sh 覆寫層）。
# 吃緊但還有未用、未過期的 Claude 重置卷（~/.claude/state/quota-reserves.json，`QUOTA_RESERVES` 可改）→ 仍 opus（該用卷，不該降級；提示由 quota-mode.sh card 欄給）。
# 視窗已過 reset → 該視窗用量視為 0。資料過期（>6h 且 7d 未 reset；只有 5h reset 仍算過期）／缺檔 → opus（無法判斷吃緊時用預設）。
# `--current opus`：已在 Opus 時 DEFICIT 加 HYST（遲滯），避免在門檻附近來回建議切換。
# `--detail`：stdout 在模型後附 `<盈餘> <5h剩%> <週剩%> <5h_reset> <週reset> <週盈餘達 rich 門檻 1|0> <讀數秒齡>`（給 quota-mode.sh 的矩陣等級用；
#   rich 門檻 = SURPLUS_MIN × min(1, 週期已過% / RAMP)，週初較低）。讀不到資料時只印模型。
# 測試用：`--state FILE`、`--now EPOCH`。測試：tests/policy-test.sh。門檻同步：orchestrator mods/quota-monitor/hooks/lib.ts（orchestrator tests/quota-policy-test.sh 檢查）。
# `--effort`：中間檔（opus 且週盈餘未達 rich 門檻）在模型後附 ` low`，給包裝帶 `--effort low`（2026-10-22，bench 6 題 low 無失分、省 16–40%）。
# `--e1 --session <id>`（2026-11-30，experiments/e1-effort-prereg-20261130/DESIGN.md；只給 ~/.zshrc 的 claude 包裝新 session 用）：
#   同 --effort；另當 `$E1_DIR/ACTIVE` 存在且模型為 opus（含 fallback 的 opus）時改輸出 `opus low|medium`：
#   登記序號 n 每兩件一組（g=(n+1)/2），sha256("e1-effort-v1:<g>") 首位 hex 偶 → low,medium、奇 → medium,low；
#   寫 `$E1_DIR/assign.tsv`（flock）；同 session 已登記 → 沿用原臂。缺 --session → exit 2；登記失敗 → exit 3、stdout 空。
#   --effort／--detail 一律唯讀（snapshot.sh 也呼叫 --effort）。
# 用法：claude --model "$(bin/pick-model.sh)"
DEFICIT="${PICK_DEFICIT:-15}"
LEFT_MIN="${PICK_LEFT_MIN:-15}"
HYST="${PICK_HYST:-10}"
SURPLUS_MIN="${PICK_SURPLUS_MIN:-15}"
RAMP="${PICK_RAMP:-50}"
E1_DIR="${E1_DIR:-$(cd "$(dirname "$0")/.." && pwd)/experiments/e1-effort-prereg-20261130}"
RES="${QUOTA_RESERVES:-$HOME/.claude/state/quota-reserves.json}"
f="$HOME/.claude/state/rate_limits.json"; now=""; cur=""; explain=0; detail=0; effort=0; e1=0; sess=""
while [ $# -gt 0 ]; do
  case "$1" in
    --explain) explain=1 ;;
    --detail) detail=1 ;;
    --effort) effort=1 ;;
    --e1) e1=1; effort=1 ;;
    --session) case "${2:-}" in ""|-*) echo "e1: --session requires a value" >&2; exit 2 ;; esac; sess="$2"; shift ;;
    --state) f="$2"; shift ;;
    --now) now="$2"; shift ;;
    --current) cur="$2"; shift ;;
  esac; shift
done
[ $e1 = 1 ] && [ -z "$sess" ] && { echo "e1: --session required" >&2; exit 2; }
[ -f "$f" ] || [ $e1 = 1 ] || { [ $explain = 1 ] && echo "no state file → default opus" >&2; echo opus; exit 0; }
python3 -I - "$f" "$DEFICIT" "$LEFT_MIN" "$HYST" "$SURPLUS_MIN" "$RAMP" "$explain" "$now" "$cur" "$detail" "$RES" "$effort" "$E1_DIR" "$e1" "$sess" <<'PY'
import json, os, sys, time
f, deficit, left_min, hyst, smin, ramp, explain, now, cur, detail, res, effort, e1dir, e1, sess = sys.argv[1:16]
deficit, left_min, hyst, smin, ramp = map(float, (deficit, left_min, hyst, smin, ramp))
explain = explain == "1"
now = float(now) if now else time.time()
WEEK = 7 * 86400
def e1_assign(new_ok):
    import fcntl, hashlib
    reg = os.path.join(e1dir, "assign.tsv")
    with open(os.path.join(e1dir, ".assign.flock"), "a") as lk:
        fcntl.flock(lk, fcntl.LOCK_EX)  # process 結束 OS 自動釋放，不會殘留
        rows = [l.rstrip("\n").split("\t") for l in open(reg)][1:] if os.path.exists(reg) else []
        rows = [r for r in rows if len(r) >= 5]
        for r in rows:
            if len(r) >= 6 and r[5] == sess: return r[4]  # 已登記：沿用原臂（即使現在額度會選 sonnet）
        if not new_ok: return None
        n = len(rows) + 1
        g, first = (n + 1) // 2, n % 2 == 1
        even = int(hashlib.sha256(f"e1-effort-v1:{g}".encode()).hexdigest()[0], 16) % 2 == 0
        arm = ("low" if first else "medium") if even else ("medium" if first else "low")
        old = open(reg).read() if os.path.exists(reg) else "recorded_at\tseq\tpair\tmodel\tarm\tsession\n"
        if not old.endswith("\n"): old += "\n"
        tmp = reg + f".tmp{os.getpid()}"
        try:  # 寫暫存檔＋os.replace：失敗不留半列
            with open(tmp, "w") as fh:
                fh.write(old + f"{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())}\t{n}\t{g}\topus\t{arm}\t{sess}\n")
                fh.flush(); os.fsync(fh.fileno())
            if not os.access(reg, os.W_OK) and os.path.exists(reg): raise PermissionError("assign.tsv not writable")
            os.replace(tmp, reg)
        finally:
            if os.path.exists(tmp): os.remove(tmp)
        return arm
def out(m, why, extra=""):
    if e1 == "1" and os.path.exists(os.path.join(e1dir, "ACTIVE")):
        try:
            arm = e1_assign(m.startswith("opus"))
            if arm: m = "opus " + arm; why += "; e1 assigned"
        except Exception as e:
            print(f"e1: assignment failed ({e}); abort launch", file=sys.stderr); sys.exit(3)
    if explain: print(why, file=sys.stderr)
    print(m + (" " + extra if detail == "1" and extra else "")); sys.exit(0)
try:
    d = json.load(open(f))
    week_reset, five_reset = float(d["seven_day_resets_at"]), float(d.get("five_hour_resets_at") or 0)
    week_used, five_used = float(d["seven_day_used_pct"]), float(d["five_hour_used_pct"])
except (OSError, KeyError, ValueError, TypeError, json.JSONDecodeError): out("opus", "unreadable/missing state → default opus")
notes = []
if week_reset <= now:  # 週期已重置：用量歸零，reset 往後推到下一個週期
    while week_reset <= now: week_reset += WEEK
    week_used = 0; notes.append("7d reset since reading")
if five_reset and five_reset <= now:
    five_used = 0; notes.append("5h reset since reading")
age = now - d["updated_epoch"]
if age > 6 * 3600 and week_reset == float(d["seven_day_resets_at"]):  # 只有 5h reset 不代表 7d 讀數可信（2026-10-20）
    out("opus", f"stale {age/3600:.1f}h → default opus")
elapsed = 100 * (1 - (week_reset - now) / WEEK)
surplus = elapsed - week_used
week_left = 100 - week_used
dmax = deficit + (hyst if cur == "opus" else 0)
tight = surplus <= -dmax or week_left < left_min
rich_min = smin * min(1.0, elapsed / ramp)
why = f"week elapsed {elapsed:.0f}% used {week_used:.0f}% surplus {surplus:.0f} (tight ≤ -{dmax:.0f} or week left < {left_min:.0f}; rich ≥ {rich_min:.0f}); 5h left {100 - five_used:.0f}%"
if tight:
    try:
        from datetime import datetime
        if any(k.get("provider") == "claude" and not k.get("used_at") and datetime.fromisoformat(k["expires"]).timestamp() > now
               for k in json.load(open(res)).get("cards", [])):
            tight = False; notes.append("tight but Claude reset card available → opus")
    except Exception: pass
if notes: why += "; " + ", ".join(notes)
model = "sonnet" if tight else "opus"
if effort == "1" and model == "opus" and surplus < rich_min: model += " low"
out(model, why,
    f"{surplus:.1f} {100 - five_used:.1f} {week_left:.1f} {five_reset:.0f} {week_reset:.0f} {int(surplus >= rich_min)} {age:.0f}")
PY
