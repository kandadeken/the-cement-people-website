#!/usr/bin/env bash
# =============================================================================
# Helpers for a throwaway LOCAL Supabase, used by the backup check (the
# restore target) and by the acceptance test. Sourced, not run.
#
#   make_project DIR PROJECT_ID WITH_TCP PORT_PREFIX
#     A Supabase project folder: a sign-in email that carries the 6-digit
#     code (as TCP's Back Office uses), a generous local email limit, and
#     ports moved from 543xx to PORT_PREFIX + xx (so two can run at once).
#     WITH_TCP=yes copies TCP's migrations and starting price list in.
#   start_project DIR PREFIX
#     Starts it with only what the checks need (database, sign-in, API,
#     test mailbox) and sets PREFIX_API, PREFIX_ANON, PREFIX_SERVICE,
#     PREFIX_DB and PREFIX_MAIL.
#   stop_project DIR
# Needs the supabase CLI and docker.
# =============================================================================
TCP_REPO="${TCP_REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"

# A Supabase project folder: TCP's code-email template, a generous local
# email rate limit, and (for the target) ports moved from 543xx to 553xx.
make_project() {  # dir project-id with-tcp(yes/no) port-prefix
  mkdir -p "$1/supabase/templates"
  (cd "$1" && supabase init --force >/dev/null 2>&1 || supabase init >/dev/null)
  printf '<p>Your TCP sign-in code: {{ .Token }}</p>\n' > "$1/supabase/templates/code.html"
  python3 - "$1/supabase/config.toml" "$2" "$4" <<'PY'
import re, sys
p, pid, prefix = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p).read()
s = re.sub(r'(?m)^project_id = ".*"$', f'project_id = "{pid}"', s)
s = re.sub(r'(?m)^email_sent = \d+', 'email_sent = 1000', s)
if prefix != "543":
    s = re.sub(r'(?m)^((?:[a-z_]*port|port) = )543(\d\d)$', rf'\g<1>{prefix}\2', s)
for t in ("magic_link", "confirmation"):
    s += f'\n[auth.email.template.{t}]\nsubject = "Your TCP sign-in code"\ncontent_path = "./supabase/templates/code.html"\n'
open(p, "w").write(s)
PY
  mkdir -p "$1/supabase/migrations"
  mkdir -p "$1/supabase/migrations"
  if [ "$3" = yes ]; then
    cp "$TCP_REPO"/supabase/migrations/*.sql "$1/supabase/migrations/"
    cp "$TCP_REPO/supabase/seed.sql" "$1/supabase/seed.sql"
  fi
}
start_project() {  # dir prefix
  (cd "$1" && supabase start -x studio,imgproxy,realtime,storage-api,edge-runtime,logflare,vector,supavisor,postgres-meta >/dev/null)
  (cd "$1" && supabase status -o env) > "$1/status.env"
  python3 - "$1/status.env" "$2" <<'PY' > "$1/vars.sh"
import shlex, sys
env = {}
for line in open(sys.argv[1]):
    if "=" in line:
        k, v = line.strip().split("=", 1); env[k] = v.strip('"')
p = sys.argv[2]
print(f'{p}_API={shlex.quote(env["API_URL"])}')
print(f'{p}_ANON={shlex.quote(env.get("ANON_KEY") or env["PUBLISHABLE_KEY"])}')
print(f'{p}_SERVICE={shlex.quote(env.get("SERVICE_ROLE_KEY") or env["SECRET_KEY"])}')
print(f'{p}_DB={shlex.quote(env["DB_URL"])}')
print(f'{p}_MAIL={shlex.quote(env.get("MAILPIT_URL") or env.get("INBUCKET_URL"))}')
PY
  # shellcheck disable=SC1090
  source "$1/vars.sh"
}

stop_project() { (cd "$1" 2>/dev/null && supabase stop --no-backup >/dev/null 2>&1) || true; }
