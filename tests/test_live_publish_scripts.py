"""Live price publishing: the two safety scripts both deploy workflows use
("TCP Live Price Publishing - Plan", 8 Dec 2026, and ChatGPT's review).

These run the real scripts with Node on made-up inputs; no website, browser
or network is needed (one test serves a file from a local server).

  L01-L06  web/scripts/live-guard.mjs: a code deploy goes ahead only when the
           release it was built with is the one the live site serves (or
           live publishing has never been used); otherwise it stops.
  Q01-Q05  web/scripts/turnstile.mjs: a deploy waits for every EARLIER
           publishing run still going, never for later ones or itself.
  S01      ChatGPT's case: a code merge arrives while a price publish is
           waiting and then deploying. The code deploy waits its turn, and
           once the price publish has changed the live release, it stops
           instead of putting the old prices back. The price publish, made
           after a code deploy started, waits for that one in turn.
"""
import json
import subprocess
import threading
from functools import partial
from http.server import HTTPServer, SimpleHTTPRequestHandler
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
GUARD = ROOT / "web" / "scripts" / "live-guard.mjs"
TURNSTILE = ROOT / "web" / "scripts" / "turnstile.mjs"
FP_A, FP_B = "a" * 64, "b" * 64


def release(path, no, fp):
    path.write_text(json.dumps({"release_no": no, "fingerprint": fp}))
    return str(path)


def guard(recorded, served):
    r = subprocess.run(["node", str(GUARD), recorded, served], capture_output=True, text=True, timeout=30)
    return r.returncode, r.stdout + r.stderr


def turnstile(own_id, own_created, runs):
    r = subprocess.run(["node", str(TURNSTILE), str(own_id), own_created], input=json.dumps(runs),
                       capture_output=True, text=True, timeout=30)
    return r.returncode, r.stdout + r.stderr


def run(id_, status, created, name="run"):
    return {"id": id_, "status": status, "created_at": created, "name": name, "html_url": f"https://example/{id_}"}


# ---- live-guard.mjs ---------------------------------------------------------
def test_l01_never_used_goes_ahead(tmp_path):
    code, out = guard("none", str(tmp_path / "missing.json"))
    assert code == 0, out
    assert "has not been used" in out


def test_l02_same_release_goes_ahead(tmp_path):
    code, out = guard(release(tmp_path / "rec.json", 7, FP_A), release(tmp_path / "site.json", 7, FP_A))
    assert code == 0, out


def test_l03_different_release_stops(tmp_path):
    code, out = guard(release(tmp_path / "rec.json", 6, FP_A), release(tmp_path / "site.json", 7, FP_B))
    assert code == 1
    assert "STOP" in out and "release 6" in out and "release 7" in out and "Nothing was deployed" in out


def test_l04_site_without_release_while_one_recorded_stops(tmp_path):
    code, out = guard(release(tmp_path / "rec.json", 6, FP_A), str(tmp_path / "missing.json"))
    assert code == 1 and "no release.json" in out


def test_l05_site_has_a_release_but_nothing_recorded_stops(tmp_path):
    # The recording step failed after a live deploy: the code build used the
    # code's own (old) price file. It must not deploy.
    code, out = guard("none", release(tmp_path / "site.json", 8, FP_B))
    assert code == 1 and "no recorded release" in out


def test_l06_unreadable_site_stops_and_url_is_read_fresh(tmp_path):
    bad = tmp_path / "bad.json"
    bad.write_text("<html>oops</html>")
    code, out = guard(release(tmp_path / "rec.json", 6, FP_A), str(bad))
    assert code == 1 and "could not check" in out
    # Over HTTP: a served release.json is read (with a fresh query added);
    # a 404 means the site has none.
    site = tmp_path / "site"
    site.mkdir()
    release(site / "release.json", 6, FP_A)
    server = HTTPServer(("127.0.0.1", 0), partial(SimpleHTTPRequestHandler, directory=str(site)))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        base = f"http://127.0.0.1:{server.server_port}"
        assert guard(release(tmp_path / "rec2.json", 6, FP_A), f"{base}/release.json")[0] == 0
        assert guard("none", f"{base}/nothing.json")[0] == 0
        assert guard(release(tmp_path / "rec3.json", 5, FP_B), f"{base}/release.json")[0] == 1
    finally:
        server.shutdown()


# ---- turnstile.mjs ----------------------------------------------------------
T0, T1, T2 = "2026-12-08T17:00:00Z", "2026-12-08T17:01:00Z", "2026-12-08T17:02:00Z"


def test_q01_nothing_else_running_goes_now():
    assert turnstile(20, T1, [run(20, "in_progress", T1)])[0] == 0


def test_q02_waits_for_an_earlier_run_still_going():
    for status in ["queued", "in_progress", "waiting", "pending", "requested"]:
        code, out = turnstile(20, T1, [run(10, status, T0, "Live release 7"), run(20, "in_progress", T1)])
        assert code == 3, status
        assert "Live release 7" in out


def test_q03_finished_earlier_runs_do_not_hold_up():
    assert turnstile(20, T1, [run(10, "completed", T0), run(20, "in_progress", T1)])[0] == 0


def test_q04_later_runs_never_hold_up():
    assert turnstile(20, T1, [run(30, "in_progress", T2), run(20, "in_progress", T1)])[0] == 0


def test_q05_same_second_goes_by_run_id():
    assert turnstile(20, T1, [run(19, "queued", T1)])[0] == 3
    assert turnstile(20, T1, [run(21, "queued", T1)])[0] == 0


# ---- S01: a code merge while a price publish is waiting ------------------------
def test_s01_code_merge_while_a_price_publish_is_waiting(tmp_path):
    publish = run(100, "in_progress", T0, "Live release 8 (publish)")   # created first
    code_run = run(200, "in_progress", T1, "Astro publishing")         # the merge, created after
    # 1. The code deploy reaches its publish job while the price publish is
    #    still going: it waits (it lists publish-live runs only).
    code, out = turnstile(200, T1, [publish])
    assert code == 3 and "Live release 8" in out
    # 2. The price publish, created first, is never held up by the later
    #    code run (it lists both workflows).
    assert turnstile(100, T0, [publish, code_run])[0] == 0
    # 3. The price publish deploys release 8 and records it. The code run's
    #    build was made with release 7 (recorded when it started): it now
    #    stops instead of putting release 7's prices back.
    publish["status"] = "completed"
    assert turnstile(200, T1, [publish])[0] == 0
    built_with = release(tmp_path / "rec.json", 7, FP_A)
    site_now = release(tmp_path / "site.json", 8, FP_B)
    code, out = guard(built_with, site_now)
    assert code == 1 and "release 7" in out and "release 8" in out
    # 4. Run again, the code build uses release 8 from live-release and goes.
    assert guard(release(tmp_path / "rec8.json", 8, FP_B), site_now)[0] == 0
    # 5. A price publish made AFTER a code run started waits for that run.
    later_publish = run(300, "in_progress", T2, "Live release 9 (publish)")
    code, out = turnstile(300, T2, [later_publish, run(200, "in_progress", T1, "Astro publishing")])
    assert code == 3 and "Astro publishing" in out
