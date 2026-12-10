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


# ---- wait-turn.sh: GitHub failing while a deploy waits (ChatGPT, 10 Dec) ------
WAIT = ROOT / "web" / "scripts" / "wait-turn.sh"
RECORD = ROOT / "web" / "scripts" / "record-live.sh"

# A stand-in for the GitHub CLI: answers each call from a script of answers
# ("fail", "junk", or a list of runs), one per call, the last one repeating.
FAKE_GH = r'''#!/usr/bin/env python3
import json, os, sys
d = os.environ["FAKE_DIR"]
n = int(open(d + "/calls").read()) if os.path.exists(d + "/calls") else 0
open(d + "/calls", "w").write(str(n + 1))
answers = json.load(open(d + "/answers.json"))
a = answers[min(n, len(answers) - 1)]
if a == "fail":
    sys.stderr.write("HTTP 502: Bad Gateway"); sys.exit(1)
if a == "junk":
    print("<html>busy</html>"); sys.exit(0)
print(json.dumps({"workflow_runs": a}))
'''


def wait_turn(tmp_path, answers, workflows=("publish-live.yml",), rounds=3):
    (tmp_path / "gh").write_text(FAKE_GH)
    (tmp_path / "gh").chmod(0o755)
    (tmp_path / "answers.json").write_text(json.dumps(answers))
    env = {"PATH": "/usr/bin:/bin:/usr/local/bin", "GH": str(tmp_path / "gh"), "FAKE_DIR": str(tmp_path),
           "GITHUB_REPOSITORY": "kandadeken/the-cement-people-website", "TURN_ROUNDS": str(rounds), "TURN_SLEEP": "0"}
    r = subprocess.run(["bash", str(WAIT), "200", T1, *workflows], capture_output=True, text=True, timeout=60, env=env)
    return r.returncode, r.stdout + r.stderr


def test_w01_github_failing_is_never_taken_as_clear(tmp_path):
    code, out = wait_turn(tmp_path, ["fail"])
    assert code == 1
    assert "could not read the runs" in out and "not taking that as clear" in out and "Nothing was deployed" in out


def test_w02_an_unreadable_answer_is_not_clear_either(tmp_path):
    code, out = wait_turn(tmp_path, ["junk"])
    assert code == 1 and "could not read the runs" in out


def test_w03_github_recovers_and_the_queue_is_clear(tmp_path):
    code, out = wait_turn(tmp_path, ["fail", []])
    assert code == 0, out


def test_w04_a_real_earlier_publish_is_waited_for(tmp_path):
    earlier = [run(100, "in_progress", T0, "Live release 8")]
    code, out = wait_turn(tmp_path, [earlier])
    assert code == 1 and "Live release 8" in out
    (tmp_path / "calls").unlink()
    done = [dict(earlier[0], status="completed")]
    assert wait_turn(tmp_path, [earlier, done])[0] == 0


def test_w05_both_workflows_must_be_read(tmp_path):
    # publish-live.yml reads its own runs and Astro publishing's: if the
    # second list fails, the round is not clear.
    code, out = wait_turn(tmp_path, [[], "fail"], workflows=("publish-live.yml", "astro-publish.yml"), rounds=1)
    assert code == 1 and "astro-publish.yml" in out


# ---- record-live.sh: two publishes in sequence (ChatGPT, 10 Dec) --------------
def git(cwd, *args):
    return subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True, check=True).stdout


def record(clone, folder, message):
    r = subprocess.run(["bash", str(RECORD), str(folder), message], cwd=clone, capture_output=True, text=True, timeout=60)
    return r.returncode, r.stdout + r.stderr


def make_record(folder, no, price):
    (folder / "web" / "src" / "data").mkdir(parents=True)
    (folder / "tests" / "baseline").mkdir(parents=True)
    (folder / "web" / "src" / "data" / "products.json").write_text(json.dumps([{"id": "c3", "price": price}]))
    (folder / "web" / "src" / "data" / "categories.json").write_text("{}")
    (folder / "tests" / "baseline" / "products.json").write_text(json.dumps([{"id": "c3", "price": price}]))
    release(folder / "release.json", no, (FP_A if no % 2 else FP_B))
    return folder


def test_r01_two_publishes_in_sequence_from_stale_copies(tmp_path):
    origin = tmp_path / "origin.git"
    git(tmp_path, "init", "-q", "--bare", "-b", "main", str(origin))
    seed = tmp_path / "seed"
    git(tmp_path, "clone", "-q", str(origin), str(seed))
    (seed / "README.md").write_text("site\n")
    git(seed, "add", "-A")
    git(seed, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "main")
    git(seed, "push", "-q", "origin", "HEAD:main")
    # Both publish runs check the repository out BEFORE either records:
    # neither copy knows live-release.
    a, b = tmp_path / "a", tmp_path / "b"
    git(tmp_path, "clone", "-q", str(origin), str(a))
    git(tmp_path, "clone", "-q", str(origin), str(b))
    code, out = record(a, make_record(tmp_path / "rec8", 8, 111), "Live: release 8")
    assert code == 0, out
    # The second publish waited its turn on its stale copy; it must still record.
    code, out = record(b, make_record(tmp_path / "rec9", 9, 112), "Live: release 9")
    assert code == 0, out
    log = git(origin, "log", "--format=%s", "live-release").split("\n")
    assert log[:2] == ["Live: release 9", "Live: release 8"]
    assert json.loads(git(origin, "show", "live-release:release.json"))["release_no"] == 9
    assert sorted(git(origin, "ls-tree", "-r", "--name-only", "live-release").split()) == [
        "release.json", "tests/baseline/products.json", "web/src/data/categories.json", "web/src/data/products.json"]
    # Main is untouched by recording.
    assert git(origin, "log", "--format=%s", "main").split("\n")[0] == "main"
    # The same release recorded again changes nothing.
    c = tmp_path / "c"
    git(tmp_path, "clone", "-q", str(origin), str(c))
    code, out = record(c, make_record(tmp_path / "rec9b", 9, 112), "Live: release 9 again")
    assert code == 0 and "already holds exactly this release" in out
