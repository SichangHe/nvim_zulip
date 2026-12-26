#!/usr/bin/env python3
"""A fake Zulip server for the end-to-end playtests: `fake_zulip.py PORT_FILE [PARENT_PID]`. Standard library only, no secrets, no network but loopback.

Serves the calls of the plugin (`/users/me`, `/users/me/subscriptions`, `/get_stream_id`, `/messages`, `/messages/flags[/narrow]`, `/register`, `/events`) as the real server answers them,
and the test's control calls under `/_ctl/` (`post`, `delete`, `edit`, `state`). Everything that changes the world is appended as a JSON line to the file `$E2E_LOG`.
The human is user 1 (email `human@test`), the agent user 2; the channels are `AMH` (id 10) and `urgent` (id 11).
"""
import socket
import json, os, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

HUMAN, AGENT = 1, 2
RELAY = 12
STREAMS = {10: "AMH", 11: "urgent", RELAY: "voice-relay"}   # the relay is muted, as the human has it
LOG = os.environ.get("E2E_LOG")
LONGPOLL_S = float(os.environ.get("E2E_LONGPOLL_S", "25"))
lock = threading.Condition()
messages, events, next_id, next_event = [], [], [100], [0]
reject = threading.Event()
reject.set()
queues = {"q1": 0}
net_up = [True]   # `/_ctl/net`: down, every call of the plugin is dropped, the open event polls too
relay_mode = ["up"]   # `/_ctl/relay`: `refuse` drops the connection of every call that concerns the voice relay, `hang` never answers it (the voice service or the machine behind it is down)


def log(**fields):
    if LOG:
        with open(LOG, "a") as f:
            f.write(json.dumps({"t": time.time() * 1000, "src": "zulip", **fields}) + "\n")


def push(event):
    next_event[0] += 1
    events.append({"id": next_event[0], **event})
    lock.notify_all()


def make(sender, stream, topic, content, unread=True, days_ago=0):
    next_id[0] += 1
    flags = [] if unread and sender != HUMAN else ["read"]
    m = {"id": next_id[0], "sender_id": sender, "sender_full_name": "Human" if sender == HUMAN else "Agent", "sender_email": "human@test" if sender == HUMAN else "agent@test",
         "content": content, "timestamp": int(time.time() - days_ago * 86400), "flags": flags, "type": "stream", "stream_id": stream, "display_recipient": STREAMS[stream], "subject": topic}
    messages.append(m)
    push({"type": "message", "message": dict(m), "flags": list(flags)})
    return m


def matches(m, narrow):
    for term in narrow:
        op, arg = term["operator"], term["operand"]
        hit = {"channel": m["stream_id"] == arg, "stream": m["stream_id"] == arg, "topic": m["subject"] == arg}.get(op, True)
        if hit == term.get("negated", False):
            return False
    return True


def wanted(e, types, narrow):
    if types and e["type"] not in types:
        return False
    return e["type"] != "message" or all(o != "stream" and o != "channel" or v in (STREAMS.get(e["message"]["stream_id"]), e["message"]["stream_id"]) for o, v in narrow)


def handle(method, path, q, body):
    """Returns the JSON reply of an API call."""
    with lock:
        if path == "/users/me":
            return {"result": "success", "user_id": HUMAN, "email": "human@test", "full_name": "Human"}
        if path == "/users/me/subscriptions":
            return {"result": "success", "subscriptions": [{"stream_id": i, "name": n, "is_muted": i == RELAY} for i, n in STREAMS.items()]}
        if path == "/get_stream_id":
            name = q.get("stream", [""])[0]
            return {"result": "success", "stream_id": next((i for i, n in STREAMS.items() if n == name), RELAY)}
        if path == "/messages" and method == "GET":
            narrow = json.loads(q.get("narrow", ["[]"])[0])
            hits = [dict(m) for m in messages if matches(m, narrow)]
            at = q.get("anchor", ["newest"])[0]
            if at.isdigit() and q.get("num_before") == ["0"]:   # when was message `at` sent: it and the ones after it
                return {"result": "success", "messages": [m for m in hits if m["id"] >= int(at)][:int(q["num_after"][0]) + 1]}
            return {"result": "success", "messages": hits[-int(q.get("num_before", ["100"])[0]):]}
        if path == "/messages" and method == "POST":
            stream = int(q["to"][0])
            m = make(HUMAN, stream, q.get("topic", [""])[0], q["content"][0])
            if stream == RELAY:
                if m["subject"] == "ping":   # the voice service answers at once
                    make(AGENT, RELAY, "result", json.dumps({"voice": 1, "op": "result", "id": json.loads(m["content"])["id"], "stt": "up", "tts": "up"}))
                log(ev="relay_post", op=m["subject"], audio=(lambda c: c.get("audio") if isinstance(c, dict) else None)(json.loads(m["content"]) if m["content"].startswith("{") else None))   # a request to the voice service (`ping`, `log`, ...)
            else:
                log(ev="post", id=m["id"], stream=STREAMS[stream], topic=m["subject"], content=m["content"])
            return {"result": "success", "id": m["id"]}
        if path in ("/messages/flags", "/messages/flags/narrow"):
            ids = json.loads(q["messages"][0]) if path == "/messages/flags" else [m["id"] for m in messages if matches(m, json.loads(q["narrow"][0]))]
            for m in messages:
                if m["id"] in ids and q["flag"][0] in ("read",):
                    m["flags"] = sorted(set(m["flags"]) | {"read"}) if q["op"][0] == "add" else [f for f in m["flags"] if f != "read"]
            log(ev="flags", op=q["op"][0], flag=q["flag"][0], ids=ids)
            push({"type": "update_message_flags", "op": q["op"][0], "flag": q["flag"][0], "messages": ids})
            return {"result": "success"}
        if path == "/register":
            qid = f"q{len(queues) + 1}"
            queues[qid] = (json.loads(q.get("event_types", ["null"])[0]), json.loads(q.get("narrow", ["[]"])[0]))   # as Zulip: a queue gets only what it asked for
            return {"result": "success", "queue_id": qid, "last_event_id": next_event[0], "event_queue_longpoll_timeout_seconds": 90}
        if path == "/events" and method == "GET":
            after = int(q["last_event_id"][0])
            deadline = time.time() + (0 if q.get("dont_block", ["false"])[0] == "true" else LONGPOLL_S)
            mine = lambda: [e for e in events if e["id"] > after and wanted(e, *queues.get(q.get("queue_id", [""])[0], (None, [])))]
            while net_up[0] and not mine() and time.time() < deadline:
                lock.wait(deadline - time.time())
            fresh = mine()
            return {"result": "success", "events": fresh or [{"id": after, "type": "heartbeat"}]}
        if path == "/events" and method == "DELETE":
            return {"result": "success"}
        if path.startswith("/_ctl/"):
            return control(path[6:], json.loads(body or "{}"))
        log(ev="unhandled", method=method, path=path)
        return {"result": "success"}


def concerns_relay(method, path, q):
    """Whether the call is addressed to the voice relay channel (looking it up, requesting, reading it, or an event queue narrowed to it)."""
    probe = " ".join(v for vals in q.values() for v in vals)
    if path == "/get_stream_id":
        return q.get("stream", [""])[0] == STREAMS[RELAY]
    if path == "/messages" and method == "POST":
        return q.get("to", [""])[0] == str(RELAY)
    return path in ("/messages", "/register") and (STREAMS[RELAY] in probe or f'"operand": {RELAY}' in probe)


def control(op, a):
    if op == "reject":
        if a["hold"]:
            reject.clear()
        else:
            reject.set()
        return {"result": "success"}
    if op == "net":
        net_up[0] = a["up"]
        lock.notify_all()
        return {"result": "success"}
    if op == "relay":
        relay_mode[0] = a["mode"]
        return {"result": "success"}
    if op == "post":
        m = make(AGENT if a.get("sender", "agent") == "agent" else HUMAN, a.get("stream", 10), a.get("topic", "alpha"), a["content"], a.get("unread", True), a.get("days_ago", 0))
        log(ev="agent_post" if m["sender_id"] == AGENT else "ctl_human_post", id=m["id"], topic=m["subject"], content=m["content"])
        return {"result": "success", "id": m["id"]}
    if op == "delete":
        messages[:] = [m for m in messages if m["id"] != a["id"]]
        push({"type": "delete_message", "message_id": a["id"], "message_ids": [a["id"]]})
        log(ev="delete", id=a["id"])
    elif op == "edit":
        for m in messages:
            if m["id"] == a["id"]:
                m["content"] = a["content"]
        push({"type": "update_message", "message_id": a["id"], "message_ids": [a["id"]], "content": a["content"], "flags": []})
        log(ev="edit", id=a["id"], content=a["content"])
    elif op == "state":
        return {"result": "success", "messages": [dict(m) for m in messages]}
    return {"result": "success"}


class Handler(BaseHTTPRequestHandler):
    def reply(self):
        url = urlparse(self.path)
        q = parse_qs(url.query)
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if url.path.endswith("/user_uploads"):   # multipart: the recent voice's tar (binary); the test sees its size and member names
            log(ev="upload", bytes=len(raw), names=[n.decode() for n in __import__("re").findall(rb"(\d{6}\.\d{3}Z\.m4a|timeline\.txt)\0", raw)])
            out = json.dumps({"result": "success", "uri": "/user_uploads/1/ab/recent.tar"}).encode()
            self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
            return
        body = raw.decode(errors="replace")
        if self.headers.get("Content-Type", "").startswith("application/x-www-form-urlencoded"):
            q.update(parse_qs(body))
        if relay_mode[0] != "up" and concerns_relay(self.command, url.path.removeprefix("/api/v1"), q):
            log(ev="relay_" + relay_mode[0], path=url.path)
            if relay_mode[0] == "hang":
                time.sleep(300)
            self.close_connection = True
            return
        control_call = "/_ctl/" in url.path
        if url.path == "/api/v1/messages" and self.command == "POST" and "read_by_sender" in q and not reject.is_set():   # a reply, not a request to the voice relay
            log(ev="refusing")
            reject.wait(10)
            self.send_response(400)
            self.end_headers()
            self.wfile.write(b'{"result":"error","code":"BAD_REQUEST","msg":"refused"}')
            return
        out = json.dumps(handle(self.command, url.path.removeprefix("/api/v1"), q, body)).encode() if net_up[0] or control_call else b""
        if not net_up[0] and not control_call:
            self.close_connection = True
            return
        if url.path == "/api/v1/messages" and self.command == "POST" and q.get("topic") == [os.getenv("E2E_DELAY_ACK_TOPIC")]:
            time.sleep(2)
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    do_GET = do_POST = do_DELETE = reply

    def log_message(self, *args):
        pass


def end_with(parent):
    """A test that was killed cannot stop its server: end once `parent` is no longer this process's parent (Linux and macOS)."""
    while os.getppid() == parent:
        time.sleep(1)
    os._exit(0)


if len(sys.argv) > 2:
    threading.Thread(target=end_with, args=(int(sys.argv[2]),), daemon=True).start()
socket.getfqdn = lambda *_: "localhost"   # the server looks its own name up at the start: over 5 s on a macOS without a name for 127.0.0.1
server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
with open(sys.argv[1], "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
