#!/usr/bin/env python3
"""Add the Boring Notch hooks to ~/.claude/settings.json (idempotent, keeps a backup)."""
import json, os, shutil, sys, stat

here = os.path.dirname(os.path.abspath(__file__))
dest_dir = os.path.expanduser("~/.claude/hooks")
script = os.path.join(dest_dir, "boring-notch-hook.sh")
settings_path = os.path.expanduser("~/.claude/settings.json")

os.makedirs(dest_dir, exist_ok=True)
shutil.copy(os.path.join(here, "boring-notch-hook.sh"), script)
os.chmod(script, os.stat(script).st_mode | stat.S_IXUSR)

settings = {}
if os.path.exists(settings_path):
    shutil.copy(settings_path, settings_path + ".bak-boring-notch")
    with open(settings_path) as f:
        settings = json.load(f)

hooks = settings.setdefault("hooks", {})
wanted = {
    "PermissionRequest": (f"{script} permission", 300),
    "Notification": (f"{script} event", 5),
    "Stop": (f"{script} event", 5),
    # Close the notch card when the request is answered in Claude itself.
    "PostToolUse": (f"{script} event", 5),
    "PostToolUseFailure": (f"{script} event", 5),
    "UserPromptSubmit": (f"{script} event", 5),
}
for event, (command, timeout) in wanted.items():
    groups = hooks.setdefault(event, [])
    if any(h.get("command") == command for g in groups for h in g.get("hooks", [])):
        continue
    groups.append({"hooks": [{"type": "command", "command": command, "timeout": timeout}]})

with open(settings_path, "w") as f:
    json.dump(settings, f, indent=2)
print(f"Installed. Script: {script}\nSettings: {settings_path} (backup: .bak-boring-notch)")
