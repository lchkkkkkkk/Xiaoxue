"""Install the video pet's default user-level Codex hooks."""
import json
from pathlib import Path
import shlex


directory = Path(__file__).resolve().parent
target = Path.home() / ".codex" / "hooks.json"
command = "/usr/bin/python3 " + shlex.quote(str(directory / "activity.py"))
handler = {"hooks": [{"type": "command", "command": command, "timeout": 3}]}
config = {
    "description": "Show and hide the local MP4 desktop pet around Codex turns.",
    "hooks": {
        event: [handler]
        for event in ("UserPromptSubmit", "PreToolUse", "Stop", "Interrupt", "SessionEnd")
    },
}
with target.open("x") as file:
    json.dump(config, file, indent=2)
    file.write("\n")
print(target)
