# One-screen app: server routes (appscreen.py)

Auth: same as GET /bracelet/api/day (account token or app read key). Base https://example.com (your server). Times = epoch ms. JSON.

## GET /bracelet/api/screen
```json
{"now_ms": 1900000000000,
 "muse": {"connected": true, "last_access_ms": 1899999000000, "last_tool": "search", "calls_24h": 4},
 "commands": [{"id": "e3", "kind": "erase", "at_ms": 0, "from_ms": 0, "to_ms": 0, "state": "done", "undo_until_ms": 0}],
 "recap": {"day": "2030-01-02", "ready": true, "at": "21:30", "title": "...", "events": [{"time": "09:10", "text": "...", "marked": false}],
           "closing": "", "empty": false, "lang": "en", "text": "..."}}
```
- muse.connected: the account has an agent key. last_access_ms / last_tool: null until the agent has called.
- commands: newest first, 10 max, last 7 days. kind: erase (the button) | delete | future | memo | resume (voice).
  state: done | test (voice in shadow mode: nothing was changed) | needs_confirmation | undone | gone (erased for good).
  from_ms / to_ms are null for memo. undo_until_ms is null when it cannot be undone.
- recap: the evening recap, or null when unavailable.

## POST /bracelet/api/erase   {"minutes": 15}   (1..120, default 15)
200 {"id": "e3", "from_ms", "to_ms", "conversations": 2, "undo_until_ms"}. Effective at once, also for audio not yet
uploaded. 24 h in the bin, then erased for good with the audio (whole files: up to about 1 minute more at each edge).

## POST /bracelet/api/undo   {"id": "e3"}
200 {"undone": true} | 404 {"error": "unknown or too late"}

## Unchanged routes the screen also uses
Day bar: GET /bracelet/api/day. Voice: GET /bracelet/api/voice. Agent key: GET /bracelet/api/agent = state;
POST /bracelet/api/agent CREATES A NEW KEY (cancels the old one): not a "copy" button, only "new key".
