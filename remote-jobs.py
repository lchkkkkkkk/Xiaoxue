"""Run detached SSH jobs and check their exit receipts for 小雪."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import time
import uuid

from pet_launch import open_pet_for_task


ROOT = Path(__file__).resolve().parent
STATE = ROOT / "remote-jobs.json"
INTERVAL = 3 * 60
HOST_PATTERN = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,126}")
JOB_ID_PATTERN = re.compile(r"[0-9a-f]{32}")
IN_PROGRESS = {"starting", "running"}
STALL_DEFAULTS = {"train": 30, "eval": 15, "generic": 30}

REMOTE_COMMON = """
import json, os, pathlib, sys, time
os.umask(0o077)
root = pathlib.Path.home() / '.local' / 'state' / 'xiaoxue' / 'jobs'

def status_path(job):
    return root / job / 'status.json'

def write_status(job, **status):
    path = status_path(job)
    temp = path.with_suffix('.tmp')
    temp.write_text(json.dumps(status))
    temp.replace(path)

def process_identity(pid):
    try:
        stat = pathlib.Path('/proc') / str(pid) / 'stat'
        fields = stat.read_text().rsplit(')', 1)[1].split()
        return None if fields[0] in ('Z', 'X') else fields[19]
    except OSError:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return None
        except PermissionError:
            pass
        return 'alive'
"""

REMOTE_WORKER = REMOTE_COMMON + """
import subprocess
job = sys.argv[1]
try:
    spec_path = root / job / 'launch.json'
    spec = json.loads(spec_path.read_text())
    spec_path.unlink()
    directory = os.path.expanduser(spec['cwd'])
    process = subprocess.run(['/bin/bash', '-lc', spec['command']], cwd=directory, stdin=subprocess.DEVNULL)
    code = process.returncode
    write_status(job, status='succeeded' if code == 0 else 'failed',
                 exitCode=code, completedAt=time.time())
except Exception as exc:
    print(f'Failed to start job: {exc}', file=sys.stderr, flush=True)
    write_status(job, status='failed', exitCode=126, completedAt=time.time())
"""

REMOTE_START = REMOTE_COMMON + """
import subprocess
spec = json.loads(sys.stdin.readline())
worker = sys.stdin.read()
job = spec['id']
directory = root / job
directory.mkdir(parents=True, exist_ok=False)
(directory / 'launch.json').write_text(json.dumps(spec))
with (directory / 'job.log').open('ab') as output:
    process = subprocess.Popen(
        [sys.executable, '-c', worker, job],
        stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT,
        start_new_session=True, close_fds=True
    )
state = dict(pid=process.pid, identity=process_identity(process.pid))
(directory / 'process.json').write_text(json.dumps(state))
print(json.dumps({'id': job}), flush=True)
"""

REMOTE_CHECK = REMOTE_COMMON + r"""
import re

ANSI = re.compile(r'\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07]*(?:\x07|\x1b\\))')
STEP = re.compile(
    r"(?i)(?<!total )(?<!max )(?<!num )\b(global[_ ]?steps?|steps?|iterations?|iters?|epochs?)\b"
    r"[\x22\x27]?\s*[:=]?\s*\[?(\d+)(?:\s*(?:/|of)\s*(\d+))?(?![\d.%])"
)
TQDM = re.compile(r'\b(\d+)\s*/\s*(\d+)\s*\[\s*\d+:\d+')

def progress_from(lines):
    for line in reversed(lines):
        match = TQDM.search(line)
        if match:
            current, total = match.groups()
            kind = 'step'
        else:
            match = STEP.search(line)
            if not match:
                continue
            unit, current, total = match.groups()
            kind = 'epoch' if unit.lower().startswith('epoch') else 'step'
        current, total = int(current), int(total) if total else None
        if 0 <= current <= 10**12 and (total is None or 0 < total <= 10**12 and current <= total):
            return {'kind': kind, 'current': current, 'total': total}
    return None

def add_log(job, result):
    try:
        path = root / job / 'job.log'
        with path.open('rb') as stream:
            info = os.fstat(stream.fileno())
            offset = max(0, info.st_size - 8192)
            stream.seek(offset)
            lines = stream.read(8192).decode('utf-8', 'replace').splitlines()
        if offset:
            lines = lines[1:]
        lines = [''.join(c for c in ANSI.sub('', line) if c.isprintable()).strip() for line in lines]
        result.update(logStamp=f'{info.st_mtime_ns}:{info.st_size}',
                      logAge=max(0, time.time() - info.st_mtime),
                      logTail=[line[-180:] for line in lines if line][-5:])
        progress = progress_from(lines)
        if progress:
            result['progress'] = progress
    except (ValueError, OSError):
        pass

jobs = json.load(sys.stdin)
results = {}
for job in jobs:
    try:
        results[job] = json.loads(status_path(job).read_text())
        continue
    except (OSError, ValueError):
        pass
    try:
        info = json.loads((root / job / 'process.json').read_text())
    except (OSError, ValueError):
        results[job] = {'status': 'missing'}
        continue
    identity = process_identity(info['pid'])
    if identity is not None and (identity == info['identity'] or info['identity'] is None):
        results[job] = {'status': 'running'}
    else:
        try:
            results[job] = json.loads(status_path(job).read_text())
        except (OSError, ValueError):
            results[job] = {'status': 'interrupted', 'completedAt': time.time()}
for job in jobs:
    add_log(job, results[job])
print(json.dumps({'jobs': results}), flush=True)
"""


def last_successful_job_check(job):
    return job.get("lastSuccessfulCheck") or (
        job.get("lastChecked") if job.get("lastCheckStatus") in
        {"running", "missing", "succeeded", "failed", "interrupted"} else None
    )


def instance_from_jobs(jobs):
    instances = {}
    for job in sorted(jobs.values(), key=lambda job: job["createdAt"]):
        host = job["host"]
        if not HOST_PATTERN.fullmatch(host):
            continue
        instance = instances.setdefault(host, {"host": host, "trackedAt": job["createdAt"], "nextCheck": 0})
        success = last_successful_job_check(job)
        if success and success > instance.get("lastSuccessfulCheck", 0):
            instance["lastSuccessfulCheck"] = success
        if "offlineSince" in job and job["status"] in IN_PROGRESS:
            instance.setdefault("offlineSince", job["offlineSince"])
            instance["lastCheckError"] = job.get("lastCheckError", "network")
        if "disconnectNoticeAt" in job:
            instance.setdefault("disconnectNoticeAt", job.pop("disconnectNoticeAt"))
    return instances


def restore_connection_times(jobs, instances):
    earliest = {}
    for job in jobs.values():
        host = job["host"]
        instance = instances.get(host)
        if instance is None or "connectedSince" in instance:
            continue
        checked = last_successful_job_check(job)
        previous_disconnect = instance.get("disconnectNoticeAt", 0) if "offlineSince" not in instance else 0
        if checked and checked >= instance["trackedAt"] and checked > previous_disconnect:
            earliest[host] = min(earliest.get(host, checked), checked)
    for host, instance in instances.items():
        instance.pop("bootedAt", None)
        locally_confirmed = earliest.get(host) or instance.get("lastSuccessfulCheck")
        if locally_confirmed:
            instance.setdefault("connectedSince", locally_confirmed)


def record_connection(instance, checked):
    if instance.pop("offlineSince", None) is not None:
        instance["connectedSince"] = checked
    else:
        instance.setdefault("connectedSince", checked)
    instance.update(lastChecked=checked, lastSuccessfulCheck=checked)
    instance.pop("lastCheckError", None)


@contextmanager
def registry():
    with (ROOT / "remote-jobs.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            saved = json.loads(STATE.read_text())
        except FileNotFoundError:
            saved = {}
        original = json.dumps(saved, sort_keys=True)
        if "instances" in saved:
            jobs, instances = saved["jobs"], saved["instances"]
        else:
            jobs, instances = saved, instance_from_jobs(saved)
        restore_connection_times(jobs, instances)
        yield jobs, instances
        updated = {"jobs": jobs, "instances": instances}
        if (jobs or instances or "instances" in saved) and json.dumps(updated, sort_keys=True) != original:
            temporary = STATE.with_suffix(".tmp")
            with os.fdopen(os.open(temporary, os.O_CREAT | os.O_TRUNC | os.O_WRONLY, 0o600), "w") as file:
                json.dump(updated, file, ensure_ascii=False)
            temporary.replace(STATE)


def ssh(host, script, payload, timeout):
    if not HOST_PATTERN.fullmatch(host):
        raise ValueError("使用 ~/.ssh/config 中的 SSH 别名。")
    command = "python3 -c " + shlex.quote(script)
    output = subprocess.run(
        ["/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8",
         "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2", "--", host, command],
        input=payload, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        timeout=timeout, check=True,
    )
    # Ignore login banners and require a structured reply on the last line.
    return json.loads(output.stdout.strip().splitlines()[-1])


def job_kind(name):
    if re.search(r"评测|评估|验证|eval|benchmark", name, re.I):
        return "eval"
    if re.search(r"训练|微调|train|finetun", name, re.I):
        return "train"
    return "generic"


def launch(args):
    if not HOST_PATTERN.fullmatch(args.host):
        raise ValueError("使用 ~/.ssh/config 中的 SSH 别名。")
    job = uuid.uuid4().hex
    name = args.name.strip()[:80]
    if not name or not args.command.strip():
        raise ValueError("任务名称和远端命令都不能为空。")
    session = args.session if args.session and re.fullmatch(r"[0-9a-fA-F-]{36}", args.session) else None
    now = time.time()
    kind = args.kind or job_kind(name)
    threshold = STALL_DEFAULTS[kind] if args.stall_minutes is None else args.stall_minutes
    with registry() as (jobs, instances):
        instances.setdefault(args.host, {"host": args.host, "trackedAt": now, "nextCheck": now})
        jobs[job] = dict(id=job, name=name, host=args.host, session=session, status="starting",
                         createdAt=now, nextCheck=now + INTERVAL, unread=False,
                         kind=kind, stallMinutes=threshold)
    spec = json.dumps(dict(id=job, cwd=args.cwd, command=args.command))
    try:
        reply = ssh(args.host, REMOTE_START, spec + "\n" + REMOTE_WORKER, 24)
        if reply.get("id") != job:
            raise ValueError("未收到正确的任务回执。")
    except subprocess.CalledProcessError as error:
        # SSH exit 255 can mean the connection dropped after the launch was accepted.
        if error.returncode != 255:
            with registry() as (jobs, _):
                jobs.pop(job, None)
            detail = (error.stderr or "").strip().splitlines()
            raise ValueError(detail[-1] if detail else "远端拒绝启动任务。") from error
        print(f"启动回执未确认，将在下次检查核对任务 {job}。", file=sys.stderr)
    except (subprocess.TimeoutExpired, ValueError, IndexError):
        print(f"启动回执未确认，将在下次检查核对任务 {job}。", file=sys.stderr)
    else:
        checked = time.time()
        with registry() as (jobs, instances):
            instance = instances.get(args.host)
            if instance is not None and instance.get("lastChecked", 0) <= checked:
                record_connection(instance, checked)
            current = jobs.get(job)
            if current is not None and current["status"] == "starting":
                current["status"] = "running"
    open_pet_for_task(ROOT)
    print(json.dumps({"id": job, "host": args.host, "log": f"~/.local/state/xiaoxue/jobs/{job}/job.log",
                      "pollMinutes": INTERVAL // 60}, ensure_ascii=False))


def check_host(batch):
    host, ids = batch
    try:
        reply = ssh(host, REMOTE_CHECK, json.dumps(ids), 24)
        results = reply.get("jobs") if isinstance(reply, dict) else None
        known_states = {"running", "missing", "succeeded", "failed", "interrupted"}
        if isinstance(results, dict) and all(
            isinstance(results.get(job), dict) and results[job].get("status") in known_states for job in ids
        ):
            return results, None, time.time()
        reason = "invalidReply"
    except subprocess.TimeoutExpired:
        reason = "timeout"
    except subprocess.CalledProcessError as error:
        detail = (error.stderr or "").lower()
        reason = next((code for phrase, code in (
            ("permission denied", "authentication"), ("host key verification failed", "hostKey"),
            ("could not resolve hostname", "hostName"), ("connection refused", "refused"),
            ("timed out", "timeout"), ("no route to host", "network"), ("connection reset", "network"),
        ) if phrase in detail), "network")
    except OSError:
        reason = "sshUnavailable"
    except (ValueError, IndexError):
        reason = "invalidReply"
    return {}, reason, time.time()


def record_activity(info, status, now):
    if "logStamp" in status and info.get("logStamp") != status["logStamp"]:
        info["logStamp"] = status["logStamp"]
        info["lastLogAt"] = max(info["createdAt"], now - min(now, status["logAge"]))
        info["logTail"] = status["logTail"]

    progress = status.get("progress")
    old = info.get("progress")
    if progress and progress != old:
        if old and old["kind"] == progress["kind"] and old["total"] == progress["total"]:
            delta = progress["current"] - old["current"]
            elapsed = now - info.get("progressAt", now)
            if delta > 0 and elapsed > 0:
                rate = delta / elapsed
                info["progressRate"] = (info.get("progressRate", rate) + rate) / 2
            else:
                info.pop("progressRate", None)
        else:
            info.pop("progressRate", None)
        info.update(progress=progress, progressAt=now)

    if status["status"] != "running":
        info.pop("stalledSince", None)
        return
    threshold = info.get("stallMinutes", STALL_DEFAULTS[job_kind(info.get("name", ""))])
    last_change = info.get("progressAt", info.get("lastLogAt", info["createdAt"]))
    if threshold > 0 and now - last_change >= threshold * 60:
        if "stalledSince" not in info:
            info["stalledSince"] = now
            info.setdefault("stallNoticeAt", now)
    else:
        info.pop("stalledSince", None)


def poll(force=False):
    now = time.time()
    batches = {}
    with registry() as (jobs, instances):
        for host, instance in instances.items():
            deadline = instance["nextCheck"]
            if not force and now < deadline <= now + INTERVAL:
                continue
            batches[host] = []
            instance.update(nextCheck=now + INTERVAL, checkStartedAt=now)
        for job, info in jobs.items():
            if (info["host"] in batches and info["status"] in IN_PROGRESS
                    and JOB_ID_PATTERN.fullmatch(job)):
                batches[info["host"]].append(job)
    if not batches:
        return
    with ThreadPoolExecutor(max_workers=min(4, len(batches))) as executor:
        results = list(executor.map(check_host, batches.items()))
    with registry() as (jobs, instances):
        for (host, ids), (host_results, error, checked) in zip(batches.items(), results):
            instance = instances.get(host)
            if (instance is None or instance.get("checkStartedAt") != now
                    or instance.get("lastChecked", 0) > checked):
                continue
            instance["lastChecked"] = checked
            if error is not None:
                if "offlineSince" not in instance:
                    instance["offlineSince"] = checked
                    instance.setdefault("disconnectNoticeAt", checked)
                instance["lastCheckError"] = error
            else:
                record_connection(instance, checked)
            for job in ids:
                info = jobs.get(job)
                if info is None or info["status"] not in IN_PROGRESS:
                    continue
                info.update(lastChecked=checked, nextCheck=instance["nextCheck"])
                if error is not None:
                    info.update(offlineSince=instance["offlineSince"],
                                lastCheckError=error, lastCheckStatus="unreachable")
                    continue
                status = host_results[job]
                state = status["status"]
                info["lastCheckStatus"] = state
                info["lastSuccessfulCheck"] = checked
                info.pop("offlineSince", None)
                info.pop("lastCheckError", None)
                record_activity(info, status, checked)
                if state == "running":
                    info["status"] = state
                elif state == "missing":
                    info["lastCheckError"] = "missingReceipt"
                    info.update(status="unconfirmed", completedAt=checked, unread=True)
                elif state in ("succeeded", "failed", "interrupted"):
                    if state == "interrupted":
                        info["lastCheckError"] = "missingReceipt"
                    info.update(status=state, exitCode=status.get("exitCode"),
                                completedAt=status.get("completedAt", checked), unread=True)


def acknowledge(target, disconnect=False, stall=False):
    with registry() as (jobs, instances):
        if disconnect:
            host = jobs[target]["host"] if target not in instances and target in jobs else target
            if host in instances:
                instances[host].pop("disconnectNoticeAt", None)
        elif target in jobs:
            if stall:
                jobs[target].pop("stallNoticeAt", None)
            else:
                jobs[target]["unread"] = False


def stop_monitoring(host):
    with registry() as (jobs, instances):
        if any(job["host"] == host and job["status"] in IN_PROGRESS for job in jobs.values()):
            raise ValueError("该实例仍有运行中的任务。")
        instances.pop(host, None)


def set_stall(job, minutes):
    with registry() as (jobs, _):
        if job not in jobs:
            raise ValueError("找不到该远程任务。")
        jobs[job]["stallMinutes"] = minutes
        if minutes == 0:
            jobs[job].pop("stalledSince", None)


def stall_minutes(value):
    minutes = int(value)
    if not 0 <= minutes <= 1440:
        raise argparse.ArgumentTypeError("停滞阈值应为 0 到 1440 分钟，0 关闭。")
    return minutes


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    action = parser.add_subparsers(dest="action", required=True)
    run = action.add_parser("run", help="Run a foreground command in a detached remote worker")
    run.add_argument("host")
    run.add_argument("--name", required=True)
    run.add_argument("--cwd", default="~")
    run.add_argument("--session", default=os.environ.get("CODEX_THREAD_ID"))
    run.add_argument("--command", required=True)
    run.add_argument("--kind", choices=STALL_DEFAULTS)
    run.add_argument("--stall-minutes", type=stall_minutes)
    check = action.add_parser("poll")
    check.add_argument("--now", action="store_true")
    action.add_parser("list")
    stop = action.add_parser("stop-monitoring")
    stop.add_argument("host")
    ack = action.add_parser("ack")
    ack.add_argument("job")
    notice = ack.add_mutually_exclusive_group()
    notice.add_argument("--disconnect", action="store_true")
    notice.add_argument("--stall", action="store_true")
    stall = action.add_parser("stall")
    stall.add_argument("job")
    stall.add_argument("minutes", type=stall_minutes)
    args = parser.parse_args()
    if args.action == "run":
        launch(args)
    elif args.action == "poll":
        poll(args.now)
    elif args.action == "ack":
        acknowledge(args.job, args.disconnect, args.stall)
    elif args.action == "stall":
        set_stall(args.job, args.minutes)
    elif args.action == "stop-monitoring":
        stop_monitoring(args.host)
    else:
        with registry() as (jobs, _):
            print(json.dumps(jobs, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
