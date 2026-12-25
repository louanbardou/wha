#!/usr/bin/env python3
"""POST /ask {"question": "...", "web": true (optional)} on 127.0.0.1:3018. Read key distinct from the upload key.
One question at a time, daily cap to protect the subscription quota.
Optional in /ask: "id" (uuid), "history": [{"q", "a"}] of the same thread; {"cancel": id} stops that question.
A message handed to the agent answers with "task_id"; {"task": id} tells whether it has left, and with what.
POST /task {"client_id": "<uuid>", "request": "..."}: hand a message to the owner's external agent (tasks.py).
A question that names that agent ("send this to my agent ...") is handed over the same way instead of being answered.
POST /delete {"conversation_ids": [..]} or {"date": "yyyy-MM-dd", "block_start_ms": N}: forget them (deletion.py).
GET /today, GET+PUT /today/profile, POST /today/feedback: the day's tasks and questions (daily.py); POST /today/morning
is the 10:00 timer's. Also runs the worker that turns bracelet double taps (markers.db, written by server.py) into tasks (markers.py)."""
import datetime as dt, hmac, json, os, re, sqlite3, threading, time
from urllib.parse import parse_qs, urlparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import agent, appscreen, daily, daynote, deletion, health, ia, journal, markers, recap, songfilter, tasks, transcribe, views

DAILY = int(os.environ.get("DAILY_LIMIT", 60))
busy, asked = threading.Lock(), []
preparing = threading.Lock()      # messages for the agent and double taps: they never make a question wait
running, gave_up = {}, []         # question id -> its stop signal; stops that arrived before their question
guard = threading.Lock()
ID = re.compile(r"[0-9a-fA-F-]{36}")


def stop(ident):
    with guard:
        if ident in running:
            running[ident].set()
        else:
            gave_up.append(ident)
            del gave_up[:-20]


def answer(question, web=False, history=None, cancel=None):
    result = agent.ask(question, history=history, web=web, cancel=cancel)
    return {**result, "sources": [{k: v for k, v in s.items() if k != "audio_path"} for s in result["sources"]]}


HELP_SYSTEM = """You are Wha, the assistant in the Help section of the wha. app. Introduce yourself as Wha; if asked which AI model you are, say you run on Claude. Answer about wha only, in the language of the question, in a few short plain sentences. No markdown headings, no links.
Facts: wha is a wrist band that records sound and sends it through the iPhone app to the wha server, where it is transcribed. Keep the phone close; the band keeps sound while the phone is away and sends it later. Very important: keep the wha. app open in the background and never swipe it closed, or recordings stop arriving. It does not record on the charger or when it is off; the phone then says why in a notification (allow notifications). The home screen shows battery, state, today's facts, and a box to ask a question about your days. A recap of the day is made in the evening. One charge lasts about 3 days. Say Memo at the start of a sentence to mark it for your agent. Deleting recordings by voice does not work yet. Voice setup is a short text read aloud once, so your sentences can be told apart from other people's. To connect your own agent: tap Connect on the home screen, pick the agent, the key is copied, paste it into the agent; the screen waits until the agent answers. To pair again, use the button shown on the home screen when the band is not connected. Tell people around you that you are recording.
You cannot see the user's journal, account or band. If you do not know, or for privacy, security, deletion, payment or a broken band, say to write to " + os.environ.get("WHA_SUPPORT_EMAIL", "support@example.com") + ". Never promise encryption or privacy guarantees."""


class Handler(BaseHTTPRequestHandler):
    server_version, sys_version, timeout = "bracelet", "", 30

    def reply(self, code, payload):
        data = json.dumps(payload, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store, private")
        self.end_headers()
        self.wfile.write(data)

    def allowed(self):
        key = (journal.DATA / "read_token").read_text().strip()
        given = self.headers.get("Authorization", "").encode("latin-1", "replace")
        if hmac.compare_digest(given, b"Bearer " + key.encode()):
            return True
        self.reply(401, {"error": "unauthorized"})
        return False

    def do_GET(self):
        if self.path == "/ia" or self.path.startswith(("/ia/", "/ia?")):
            # external AI access: its own password, never the app keys
            code, kind, body, extra = ia.respond(self.path[3:], self.headers.get("Authorization", ""),
                                                 self.headers.get("X-Client", "unknown"))
            self.send_response(code)
            for name, value in [("Content-Type", kind), ("Content-Length", str(len(body))),
                                ("Cache-Control", "no-store, private"), ("X-Robots-Tag", "noindex, nofollow"), *extra]:
                self.send_header(name, value)
            self.end_headers()
            return self.wfile.write(body)
        if not self.allowed():
            return
        if self.path.split("?")[0] == "/health":
            return self.reply(200, health.report())
        if self.path.split("?")[0] == "/screen":
            try:
                return self.reply(200, appscreen.screen())
            except (sqlite3.Error, OSError):
                return self.reply(503, {"error": "unavailable"})
        if self.path.split("?")[0] == "/music":
            try:
                asked_range = parse_qs(urlparse(self.path).query)
                return self.reply(200, songfilter.music(int(asked_range["from"][0]), int(asked_range["to"][0])))
            except (KeyError, ValueError):
                return self.reply(400, {"error": "bad request"})
            except sqlite3.Error:
                return self.reply(503, {"error": "unavailable"})
        if self.path.split("?")[0] in ("/today", "/today/profile"):
            return self.today()
        url = urlparse(self.path)
        q = {k: v[0] for k, v in parse_qs(url.query).items()}
        if url.path == "/recap":   # daynote.py: the evening recap (?date=YYYY-MM-DD, default the last one)
            try:
                return self.reply(200, daynote.note(q.get("date")))
            except ValueError:
                return self.reply(400, {"error": "bad request"})
            except (sqlite3.Error, OSError):
                return self.reply(503, {"error": "unavailable"})
        try:
            db = journal.connect(readonly=True)
            if url.path == "/day":
                day = dt.date.fromisoformat(q.get("date") or dt.datetime.now(journal.PARIS).date().isoformat())
                return self.reply(200, views.day(db, day.isoformat(), show_all=q.get("all") == "1"))
            if url.path == "/history":
                return self.reply(200, views.history(db, int(q.get("days", 90))))
            if url.path == "/conversation":
                result = views.conversation(db, int(q["id"]))
                return self.reply(200 if result else 404, result or {"error": "not found"})
        except (KeyError, ValueError):
            return self.reply(400, {"error": "bad request"})
        self.reply(404, {"error": "not found"})

    def task(self):
        try:
            length = int(self.headers.get("Content-Length", ""))
            if not 2 <= length <= 32768:  # 2000 characters, even fully \u-escaped
                return self.reply(413, {"error": "bad size"})
            body = json.loads(self.rfile.read(length))
        except (ValueError, RecursionError):
            return self.reply(400, {"error": "bad request"})
        try:
            self.reply(*tasks.accept(body))
        except (sqlite3.Error, OSError) as e:
            print("task: not stored:", type(e).__name__, flush=True)
            self.reply(503, {"error": "not stored"})

    def delete(self):
        try:
            length = int(self.headers.get("Content-Length", ""))
            if not 2 <= length <= 8192:
                return self.reply(413, {"error": "bad size"})
            request = deletion.parse(json.loads(self.rfile.read(length)))
        except (ValueError, RecursionError):
            return self.reply(400, {"error": "bad request"})
        try:
            count = deletion.delete(request)
        except Exception as e:  # the app shows a failure; asking again is safe
            print("delete: failed:", type(e).__name__, flush=True)
            return self.reply(503, {"error": "not deleted"})
        print(f"delete: {count} conversation(s)", flush=True)  # counts only
        self.reply(200, {"deleted": count})

    def screen_action(self):
        """appscreen.py: POST /erase {"minutes"} and POST /undo {"id"}."""
        try:
            length = int(self.headers.get("Content-Length", ""))
            assert 2 <= length <= 1024
            body = json.loads(self.rfile.read(length))
            if self.path == "/erase":
                minutes = appscreen.parse_erase(body)
            else:
                ident = body["id"]
                assert re.fullmatch(r"[ev][0-9]{1,12}", ident)
        except Exception:
            return self.reply(400, {"error": "bad request"})
        try:
            if self.path == "/erase":
                return self.reply(200, appscreen.erase(minutes))
            done = appscreen.undo(ident)
            return self.reply(200 if done else 404, {"undone": True} if done else {"error": "unknown or too late"})
        except Exception as e:  # asking again is safe
            print("screen:", self.path, "failed:", type(e).__name__, flush=True)
            return self.reply(503, {"error": "failed"})

    def today(self, body=None):
        """daily.py: the list and the profile of THIS journal. body: the decoded JSON of a POST or PUT."""
        route = self.path.split("?")[0]
        try:
            if self.command == "GET":
                return self.reply(200, daily.profile() if route == "/today/profile" else daily.today())
            if route == "/today/evening":
                return self.reply(200, {"result": daynote.start()})   # written behind the reply
            if route == "/today/morning":
                result = daily.morning()
                recap.start()          # recap.py: the past days' recap, behind the reply
                return self.reply(200, {"result": result})
            return self.reply(*(daily.feedback if route == "/today/feedback" else daily.set_profile)(body))
        except (sqlite3.Error, OSError) as e:
            print("daily: unavailable:", type(e).__name__, flush=True)
            self.reply(503, {"error": "unavailable"})

    def today_body(self):
        try:
            length = int(self.headers.get("Content-Length", ""))
            if not 2 <= length <= 16384:
                return self.reply(413, {"error": "bad size"})
            body = json.loads(self.rfile.read(length))
        except (ValueError, RecursionError):
            return self.reply(400, {"error": "bad request"})
        self.today(body)

    def do_PUT(self):
        if not self.allowed():
            return
        if self.path != "/today/profile":
            return self.reply(404, {"error": "not found"})
        self.today_body()

    def register(self, ident):
        cancel = threading.Event()
        if ident:
            with guard:
                running[ident] = cancel
                if ident in gave_up:
                    cancel.set()
        return cancel

    def forget(self, ident):
        with guard:
            running.pop(ident, None)

    def mcp(self):
        """The account's own agent (mcp_http.py): its own key, never the app keys."""
        import mcp_http
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            length = -1
        if not 2 <= length <= 65536:
            self.close_connection = True
            return self.reply(413, {"error": "bad size"})
        code, data = mcp_http.respond(self.rfile.read(length), self.headers.get("Authorization", ""),
                                      self.headers.get("X-Client", "unknown"))
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store, private")
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        if self.path == "/ia/mcp":
            return self.mcp()
        if not self.allowed():
            return
        if self.path == "/delete":
            return self.delete()
        if self.path in ("/erase", "/undo"):
            return self.screen_action()
        if self.path == "/task":
            return self.task()
        if self.path in ("/today/feedback", "/today/morning", "/today/evening"):
            return self.today_body()
        try:
            length = int(self.headers.get("Content-Length", "0"))
            body = json.loads(self.rfile.read(min(length, 8192)))
            if self.path == "/ask" and "cancel" in body:
                assert ID.fullmatch(body["cancel"])
                stop(body["cancel"])
                return self.reply(200, {"cancelled": True})
            if self.path == "/ask" and "task" in body:
                assert re.fullmatch(r"t_[0-9a-f]{32}", body["task"])
                return self.reply(200, tasks.status_of(body["task"]))
            ident, history = body.get("id"), body.get("history")
            assert ident is None or ID.fullmatch(ident)
            question = str(body["question"]).strip()
            web = body.get("web") is True  # only the JSON value true turns web search on
            assert 0 < len(question) <= 2000
        except Exception:
            return self.reply(400, {"error": "bad request"})
        if self.path != "/ask":
            return self.reply(404, {"error": "not found"})
        if body.get("help") is True:  # about wha itself: no journal, no tool, no task
            return self.help(question, history)
        if body.get("ask_only") is not True and tasks.addressed(question):  # it names the agent: handed over, not answered here
            cancel, before = self.register(ident), agent.earlier(history)
            try:  # said back first: stopping during that moment sends nothing
                restated = tasks.restate(question, before, cancel)
                if cancel.is_set():
                    return self.reply(499, {"error": "cancelled"})
                return self.reply(*tasks.from_question(question, history=before, restated=restated))
            except agent.AgentError:
                return self.reply(499, {"error": "cancelled"})
            except (sqlite3.Error, OSError) as e:
                print("task: not stored:", type(e).__name__, flush=True)
                return self.reply(503, {"error": "not stored"})
            finally:
                self.forget(ident)
        if not web and journal.connect(readonly=True).execute("SELECT COUNT(*) FROM utterances").fetchone()[0] == 0:
            return self.reply(200, {"answer": "The journal is empty: nothing has been transcribed yet.", "found": False, "sources": []})
        if not busy.acquire(timeout=4):  # a stopped question takes a moment to let go
            return self.reply(429, {"error": "a question is already running"})
        try:
            now = time.time()
            asked[:] = [t for t in asked if now - t < 86400]
            if len(asked) >= DAILY:
                return self.reply(429, {"error": "daily limit reached"})
            asked.append(now)
            cancel = self.register(ident)
            self.reply(200, answer(question, web, history, cancel))
        except agent.AgentError as e:
            code = str(e).split(":")[0]
            if code == "cancelled":
                return self.reply(499, {"error": code})
            print("agent:", str(e)[:300], flush=True)  # never the question or the transcripts
            self.reply(503, {"error": code})
        finally:
            self.forget(ident)
            busy.release()

    def help(self, question, history):
        if not busy.acquire(timeout=4):
            return self.reply(429, {"error": "a question is already running"})
        try:
            now = time.time()
            asked[:] = [t for t in asked if now - t < 86400]
            if len(asked) >= DAILY:
                return self.reply(429, {"error": "daily limit reached"})
            asked.append(now)
            before = "".join(f"(Earlier question: {str(h.get('q', ''))[:300]})\n(Your answer: {str(h.get('a', ''))[:500]})\n"
                             for h in list(history or [])[-3:] if isinstance(h, dict))
            text, _ = agent.run_claude(HELP_SYSTEM, before + question, limit=4000, timeout=60)
            self.reply(200, {"answer": agent.strip_links(text.strip(), set())[:1500], "help": True})
        except agent.AgentError as e:
            print("help:", str(e)[:200], flush=True)
            self.reply(503, {"error": str(e).split(":")[0]})
        finally:
            busy.release()

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    os.umask(0o077)
    transcribe.database().close()  # creates the schema
    import worker_schema
    worker_schema.create()
    server = ThreadingHTTPServer(("127.0.0.1", int(os.environ.get("PORT", 3018))), Handler)
    tasks.start(preparing)  # after the port is ours: never two workers
    markers.start(preparing)
    appscreen.start()
    server.serve_forever()
