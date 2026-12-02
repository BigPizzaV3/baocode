"""A stand-in ACP agent shaped as `ccdt acp` answers: Claude Code's modes
and config options, `session/load` without `session/resume`, tool calls
titled by Claude Code's tool names. Logs what it is asked to argv[1]."""
import json
import sys

log = open(sys.argv[1], "a")
OPTIONS = [
    {"id": "model", "name": "Model", "category": "model", "type": "select",
     "currentValue": "default",
     "options": [{"value": "default", "name": "Default"},
                 {"value": "haiku", "name": "Haiku"},
                 {"value": "opus", "name": "Opus"}]},
    {"id": "effort", "name": "Effort", "category": "thought_level",
     "type": "select", "currentValue": "default",
     "options": [{"value": "default", "name": "Default"},
                 {"value": "low", "name": "Low"},
                 {"value": "high", "name": "High"}]},
]
MODES = {"currentModeId": "auto", "availableModes": [
    {"id": m, "name": m} for m in
    ("auto", "default", "acceptEdits", "plan", "bypassPermissions")]}
next_id = [9000]
pending = {}


def send(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


def say(session, update):
    send({"jsonrpc": "2.0", "method": "session/update",
          "params": {"sessionId": session, "update": update}})


def read():
    line = sys.stdin.readline()
    if not line:
        sys.exit(0)
    message = json.loads(line)
    log.write(json.dumps(message) + "\n")
    log.flush()
    return message


def ask(method, params):
    next_id[0] += 1
    asked = next_id[0]
    send({"jsonrpc": "2.0", "id": asked, "method": method, "params": params})
    while True:
        message = read()
        if message.get("id") == asked and "method" not in message:
            return message.get("result")
        handle(message)


def handle(message):
    method = message.get("method")
    mid = message.get("id")
    params = message.get("params") or {}
    result = {}
    if method == "initialize":
        result = {"protocolVersion": 1, "agentCapabilities": {
            "loadSession": True,
            "mcpCapabilities": {"http": False, "sse": False},
            "sessionCapabilities": {"close": {}}},
            "authMethods": [], "agentInfo": {"name": "fake"}}
    elif method == "session/new":
        result = {"sessionId": "fake-1", "modes": MODES,
                  "configOptions": OPTIONS}
    elif method == "session/load":
        say(params["sessionId"], {"sessionUpdate": "user_message_chunk",
                                  "content": {"type": "text",
                                              "text": "REPLAYED-USER"}})
        say(params["sessionId"], {"sessionUpdate": "agent_message_chunk",
                                  "content": {"type": "text",
                                              "text": "REPLAYED-AGENT"}})
        result = {"modes": MODES, "configOptions": OPTIONS}
    elif method == "session/resume":
        send({"jsonrpc": "2.0", "id": mid, "error": {
            "code": -32601, "message": "session/resume isn't supported"}})
        return
    elif method == "session/set_config_option":
        for option in OPTIONS:
            if option["id"] == params["configId"]:
                option["currentValue"] = params["value"]
        result = {"configOptions": OPTIONS}
    elif method == "session/prompt":
        session = params["sessionId"]
        say(session, {"sessionUpdate": "tool_call", "toolCallId": "toolu_1",
                      "title": "Bash", "kind": "execute", "rawInput": {},
                      "status": "pending"})
        say(session, {"sessionUpdate": "tool_call_update",
                      "toolCallId": "toolu_1", "title": "Bash: Print cwd",
                      "kind": "execute",
                      "rawInput": {"command": "pwd",
                                   "description": "Print cwd"}})
        answer = ask("session/request_permission", {
            "sessionId": session,
            "toolCall": {"toolCallId": "toolu_1"},
            "options": [
                {"optionId": "allow", "kind": "allow_once", "name": "Allow"},
                {"optionId": "deny", "kind": "reject_once", "name": "Deny"}]})
        allowed = answer["outcome"].get("optionId") == "allow"
        say(session, {"sessionUpdate": "tool_call_update",
                      "toolCallId": "toolu_1",
                      "status": "completed" if allowed else "failed",
                      "content": [{"type": "content", "content": {
                          "type": "text", "text": "/srv/project"}}]})
        say(session, {"sessionUpdate": "agent_message_chunk",
                      "content": {"type": "text", "text": "FRESH-ANSWER"}})
        result = {"stopReason": "end_turn"}
    if mid is not None:
        send({"jsonrpc": "2.0", "id": mid, "result": result})


while True:
    handle(read())
