"""Read approval state for active local Codex sessions without acting on requests."""

import json
from pathlib import Path
import select
import socket
import struct
import sys
import time
import uuid


HOME = Path(__file__).resolve().parent
SOCKET = Path.home() / ".codex" / "ipc" / "ipc.sock"
MAX_FRAME = 256 * 1024 * 1024
APPROVAL_METHODS = {
    "mcpServer/elicitation/request", "item/tool/requestUserInput",
    "item/tool/requestOptionPicker", "execCommandApproval", "applyPatchApproval",
}


def active_sessions():
    try:
        state = json.loads((HOME / "activity.json").read_text())
        return {session for session, turns in state.get("activeTurns", {}).items() if turns}
    except (OSError, ValueError):
        return set()


def request_summary(item):
    return {"method": item.get("method")} if isinstance(item, dict) else {}


def approval_state(conversation):
    return {
        "requests": [request_summary(item) for item in conversation.get("requests", [])],
        "threadRuntimeStatus": conversation.get("threadRuntimeStatus"),
    }


def attention_methods(state):
    methods = []
    for item in state["requests"]:
        method = item.get("method")
        if isinstance(method, str) and (method.endswith("/requestApproval") or method in APPROVAL_METHODS):
            methods.append(method)
    if methods:
        return methods
    flags = (state["threadRuntimeStatus"] or {}).get("activeFlags", [])
    if "waitingOnApproval" in flags:
        return ["approval"]
    if "waitingOnUserInput" in flags:
        return ["item/tool/requestUserInput"]
    return []


def update_approval_state(state, patches):
    for patch in patches:
        path = patch["path"]
        if not path:
            state = approval_state(patch.get("value", {}))
            continue
        key, *fields = path
        if key not in state or (key == "requests" and len(fields) > 1 and fields[1] != "method"):
            continue
        value = patch.get("value")
        action = patch["op"]
        if key == "requests":
            if not fields:
                value = [request_summary(item) for item in (value or [])]
            elif len(fields) == 1:
                value = request_summary(value)
        target = state
        for part in path[:-1]:
            target = target[part]
        part = path[-1]
        if action == "remove":
            del target[part]
        elif action == "add" and isinstance(target, list):
            target.insert(part, value)
        else:
            target[part] = value
    return state


class ApprovalStream:
    def __init__(self, connection):
        self.connection = connection
        self.client_id = None
        self.following = {}
        self.states = {}
        self.buffer = bytearray()
        self.last_status = None

    def send(self, message):
        data = json.dumps(message, separators=(",", ":")).encode()
        self.connection.sendall(struct.pack("<I", len(data)) + data)

    def follow(self, thread, following):
        self.send({
            "type": "broadcast", "method": "thread-stream-following-changed",
            "sourceClientId": self.client_id, "version": 1,
            "params": {"conversationId": thread, "hostId": "local", "following": following},
        })

    def sync_sessions(self):
        if not self.client_id:
            return
        active = active_sessions()
        for thread in self.following.keys() - active:
            self.follow(thread, False)
            self.following.pop(thread)
            self.states.pop(thread, None)
        now = time.monotonic()
        for thread in active:
            if thread not in self.states and self.following.get(thread, 0) <= now:
                if thread in self.following:
                    self.follow(thread, False)
                self.follow(thread, True)
                self.following[thread] = now + 5

    def read(self):
        chunk = self.connection.recv(256 * 1024)
        if not chunk:
            raise EOFError()
        self.buffer.extend(chunk)
        while len(self.buffer) >= 4:
            size = struct.unpack_from("<I", self.buffer)[0]
            if not 0 < size <= MAX_FRAME:
                raise ValueError("Invalid Codex IPC frame")
            if len(self.buffer) < size + 4:
                return
            message = json.loads(self.buffer[4:size + 4])
            del self.buffer[:size + 4]
            self.handle(message)

    def handle(self, message):
        message_type = message.get("type")
        method = message.get("method")
        if message_type == "response" and method == "initialize":
            self.client_id = message["result"]["clientId"]
        elif message_type == "client-discovery-request":
            self.send({"type": "client-discovery-response", "requestId": message["requestId"],
                       "response": {"canHandle": False}})
        elif message_type == "broadcast" and method == "client-status-changed":
            params = message.get("params", {})
            if params.get("status") == "disconnected":
                for thread, (owner, _, _) in list(self.states.items()):
                    if owner == params.get("clientId"):
                        self.states.pop(thread)
        elif message_type == "broadcast" and method == "thread-stream-state-changed":
            params = message["params"]
            thread = params.get("conversationId")
            if thread not in self.following or params.get("hostId") != "local":
                return
            owner = message.get("sourceClientId")
            change = params["change"]
            revision = change.get("revision")
            if change["type"] == "snapshot":
                self.states[thread] = (owner, revision, approval_state(change["conversationState"]))
            elif change["type"] == "patches" and thread in self.states:
                old_owner, old_revision, state = self.states[thread]
                if owner != old_owner:
                    return
                if change.get("baseRevision") != old_revision:
                    self.states.pop(thread)
                    return
                try:
                    state = update_approval_state(state, change["patches"])
                except (KeyError, IndexError, TypeError):
                    self.states.pop(thread)
                else:
                    self.states[thread] = (owner, revision, state)

    def publish(self):
        requests = {thread: methods for thread, (_, _, state) in self.states.items()
                    if (methods := attention_methods(state))}
        status = {
            "monitored": sorted(self.states),
            "waiting": sorted(requests),
            "requests": requests,
        }
        if status != self.last_status:
            print(json.dumps(status, separators=(",", ":")), flush=True)
            self.last_status = status

    def run(self):
        self.send({"type": "request", "method": "initialize", "requestId": str(uuid.uuid4()),
                   "params": {"clientType": "xiaoxue"}})
        next_sync = 0
        while True:
            ready, _, _ = select.select([self.connection, sys.stdin], [], [], 0.5)
            if sys.stdin in ready:
                return
            if self.connection in ready:
                self.read()
            now = time.monotonic()
            if now >= next_sync:
                self.sync_sessions()
                next_sync = now + 0.5
            self.publish()


if __name__ == "__main__":
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
            connection.settimeout(2)
            connection.connect(str(SOCKET))
            ApprovalStream(connection).run()
    except (OSError, EOFError, ValueError, KeyError, TypeError):
        pass
