"""Track active, waiting and completed Codex turns for the desktop pet."""
import fcntl
import json
from pathlib import Path
import re
import sys
import time

from pet_launch import open_pet_for_task


def explicit_task_name(prompt):
    match = re.search(
        r"(?:这次任务|这轮任务|本次任务|当前任务|任务名称|任务名)\s*"
        r"(?:就)?(?:命名为|改名为|叫做|叫|是|[:：])\s*"
        r"(?:[「『“\"]([^」』”\"\n]{1,24})[」』”\"]|([\w-]{1,24}?)(?=\s*(?:就行|就好|即可|吧|[，。！？,.!?]|$)))",
        prompt,
    )
    return (match[1] or match[2]).strip() if match else None


def task_topic(prompt):
    if re.search(r"小雪|桌宠|桌面宠物|计时栏|思考时间|举雪花", prompt):
        if re.search(r"语音|麦克风|听我讲话", prompt):
            return "小雪语音"
        if re.search(r"(?:生成|改|画).{0,8}(?:形象|图片|手指)|手指.{0,8}(?:数量|五根)", prompt):
            return "小雪形象"
        return "小雪配置"

    for terms, topic in (
        (r"(远端|实例|SSH).{0,16}(检查|检测|轮询|提醒|监控)", "远端巡检"),
        (r"(状态栏|菜单栏|顶栏).{0,16}(位置|折叠|图标|名称|计时)", "顶栏配置"),
        (r"去水印|去背景|抠图|背景透明", "图片抠图"),
        (r"训练.{0,12}(模型|参数)|启动训练|跑训练|微调", "模型训练"),
        (r"模型评估|模型评测|跑评估|跑评测", "模型评估"),
        (r"数据清洗|清洗数据|整理数据集", "数据整理"),
        (r"写简历|改简历|优化简历|简历排版", "简历修改"),
        (r"修复.{0,16}(报错|异常|[Bb]ug)|排查.{0,16}(报错|异常|故障)", "故障排查"),
    ):
        if re.search(terms, prompt):
            return topic
    return None


def approval_reviewer(event, transcript):
    reviewer = event.get("approvals_reviewer")
    if isinstance(reviewer, str) and reviewer:
        return reviewer

    path = event.get("transcript_path") or transcript.get("path")
    if not isinstance(path, str) or not path:
        return None

    # Codex fires PermissionRequest before routing it to the configured reviewer.
    # The current turn's context records that reviewer even when the hook does not.
    limit = 512 * 1024
    turn = event["turn_id"].encode()
    try:
        with Path(path).open("rb") as stream:
            end = stream.seek(0, 2)
            tail = max(0, end - limit)
            start = transcript.get("offset", 0)
            offsets = (tail, start) if 0 <= start < tail else (tail,)
            for offset in offsets:
                stream.seek(offset)
                if offset:
                    stream.readline(limit)
                for line in reversed(stream.read(limit).splitlines()):
                    if b'"turn_context"' not in line or turn not in line:
                        continue
                    try:
                        entry = json.loads(line)
                    except ValueError:
                        continue
                    context = entry.get("payload", {})
                    if entry.get("type") == "turn_context" and context.get("turn_id") == event["turn_id"]:
                        return context.get("approvals_reviewer")
    except OSError:
        pass
    return None


def main():
    event = json.load(sys.stdin)
    name = event.get("hook_event_name")
    session = event.get("session_id")
    turn = event.get("turn_id")
    if not session or name not in {
        "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest",
        "Stop", "Interrupt", "SessionEnd"
    }:
        return
    if name != "SessionEnd" and not turn:
        return

    directory = Path(__file__).resolve().parent
    state_path = directory / "activity.json"
    with (directory / "activity.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            state = json.loads(state_path.read_text())
        except (FileNotFoundError, json.JSONDecodeError):
            state = {}

        active = state.get("activeTurns", state)
        now = time.time()
        hook_events = state.get("hookEvents", {})
        hook_events[name] = now
        completed = state.get("completedTurns", 0)
        latest_session = state.get("latestSession")
        transcripts = state.get("transcripts", {})
        completion_receipts = state.get("completionReceipts", {})
        waiting = state.get("waitingTurns", {})
        timers = state.get("timers", {})
        turns = set(active.get(session, []))
        tool = event.get("tool_name")
        tool = tool if isinstance(tool, str) and tool else "Bash"
        pending = set(waiting.get(turn, []))
        request_input = name == "PreToolUse" and (
            tool == "request_user_input" or tool.endswith("__request_user_input")
        )
        needs_review = name == "PermissionRequest" and approval_reviewer(
            event, transcripts.get(turn, {})
        ) not in {"auto_review", "guardian_subagent"}
        if needs_review or request_input:
            pending.add(tool)
        elif name == "PostToolUse":
            pending.discard(tool)

        starting = name in {"UserPromptSubmit", "PreToolUse", "PermissionRequest"}
        already_active = turn in turns
        finished = name == "Stop" and already_active
        if finished:
            completed += 1
            transcript = transcripts.get(turn)
            path = event.get("transcript_path") or (transcript or {}).get("path")
            if isinstance(path, str) and path:
                try:
                    offset = max(0, Path(path).stat().st_size - 256 * 1024)
                except OSError:
                    offset = (transcript or {}).get("offset", 0)
                completion_receipts[turn] = {
                    "sequence": completed, "stoppedAt": now, "session": session,
                    "transcript": {"path": path, "offset": offset},
                }
        elif name == "Interrupt":
            completion_receipts.pop(turn, None)
        if (starting and not already_active) or finished:
            latest_session = session
        if starting:
            turns.add(turn)
            path = event.get("transcript_path")
            if isinstance(path, str) and path and turn not in transcripts:
                try:
                    size = Path(path).stat().st_size
                except OSError:
                    size = 0
                transcripts[turn] = {"path": path, "offset": max(0, size - 65536)}
        elif name == "SessionEnd":
            for active_turn in turns:
                transcripts.pop(active_turn, None)
                waiting.pop(active_turn, None)
            turns.clear()
        elif name in {"Stop", "Interrupt"}:
            turns.discard(turn)
            transcripts.pop(turn, None)
            pending.clear()

        if name == "SessionEnd":
            timers = {key: value for key, value in timers.items() if key not in active.get(session, [])}
        elif name in {"Stop", "Interrupt"}:
            timers.pop(turn, None)
        elif turn in turns:
            if turn not in timers:
                try:
                    encoded = turn.replace("-", "")
                    start = int(encoded[:12], 16) / 1000 if len(encoded) == 32 and encoded[12] == "7" else now
                except ValueError:
                    start = now
                timers[turn] = {"startedAt": min(now, start), "pausedSeconds": 0}
            clock = timers[turn]
            prompt = event.get("prompt")
            if name == "UserPromptSubmit" and isinstance(prompt, str):
                title = explicit_task_name(prompt)
                if title is None and "name" not in clock:
                    title = task_topic(prompt)
                if title:
                    clock["name"] = title
            if pending and "pausedAt" not in clock:
                clock["pausedAt"] = now
            elif not pending and "pausedAt" in clock:
                clock["pausedSeconds"] += max(0, now - clock.pop("pausedAt"))

        if name != "SessionEnd":
            if pending:
                waiting[turn] = sorted(pending)
            else:
                waiting.pop(turn, None)

        if turns:
            active[session] = sorted(turns)
        else:
            active.pop(session, None)

        temporary = state_path.with_suffix(".tmp")
        temporary.write_text(json.dumps({
            "activeTurns": active,
            "completedTurns": completed,
            "completionReceipts": {
                key: value for key, value in completion_receipts.items()
                if value["sequence"] > completed - 32 and value["stoppedAt"] >= now - 120
            },
            "transcripts": transcripts,
            "latestSession": latest_session,
            "waitingTurns": waiting,
            "timers": timers,
            "hookEvents": hook_events,
        }))
        temporary.replace(state_path)

    if (starting and not already_active) or finished:
        open_pet_for_task(directory)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError):
        # Desktop playback must never interfere with a Codex task.
        pass
