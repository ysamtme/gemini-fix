#!/usr/bin/env bash
# Run with GEMINI_FIX_TEST_DSN set to an empty, dedicated local PostgreSQL database.
set -euo pipefail

: "${GEMINI_FIX_TEST_DSN:?Set GEMINI_FIX_TEST_DSN to an empty PostgreSQL test database}"
local_dsn='^postgres(ql)?://[^/@:?]+:[^@]*@(127\.0\.0\.1|\[::1\]):[0-9]+/[^/?#]+(\?sslmode=[a-z-]+)?$'
[[ "$GEMINI_FIX_TEST_DSN" =~ $local_dsn ]] || { printf 'The test requires a PostgreSQL URI on loopback.\n' >&2; exit 1; }
export GEMINI_FIX_TEST_DSN
script="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/gemini-fix.sh"
for tool in jq psql python3 ss; do
  command -v "$tool" >/dev/null || { printf 'Missing test dependency: %s\n' "$tool" >&2; exit 1; }
done

psql_test() {
  psql -X -w -v ON_ERROR_STOP=1 --dbname="$GEMINI_FIX_TEST_DSN" "$@"
}

query() {
  psql_test -Atqc "$1"
}

work="$(mktemp -d)"
panel_pid=
fixture_created=0
cleanup() {
  if [ -n "$panel_pid" ]; then
    kill -TERM "$panel_pid" 2>/dev/null || true
    wait "$panel_pid" 2>/dev/null || true
  fi
  if [ "$fixture_created" = 1 ]; then
    psql_test -q -c 'DROP TABLE public.inbounds, public.settings' || true
  fi
  rm -rf -- "$work"
}
trap cleanup EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  for log in "$work/cli.log" "$work/panel.log"; do
    [ ! -s "$log" ] || tail -n 25 "$log" >&2
  done
  exit 1
}

[ "$(query "SELECT count(*) FROM pg_catalog.pg_class WHERE relnamespace = 'public'::regnamespace")" = 0 ] ||
  fail 'The test requires an empty database. No fixture was created.'
[ -z "$(ss -H -ltn 'sport = :10899')" ] || fail 'The Xray test port 10899 is already in use.'

psql_test -q <<'SQL'
BEGIN;
CREATE TABLE public.settings (id bigserial PRIMARY KEY, key text, value text);
CREATE INDEX idx_settings_key ON public.settings (key);
CREATE TABLE public.inbounds (
  id bigserial PRIMARY KEY, tag text UNIQUE, protocol text, sniffing text,
  settings text, enable boolean, node_id bigint
);
INSERT INTO public.settings (key, value) VALUES
  ('webBasePath', '/fixture/'),
  ('xrayTemplateConfig', $json$
    {"log":{"loglevel":"warning"},"inbounds":[],
     "outbounds":[{"tag":"direct","protocol":"freedom"}],
     "routing":{"rules":[{"type":"field","outboundTag":"direct","domain":["domain:example.net"]}]}}
  $json$);
INSERT INTO public.inbounds (tag, protocol, sniffing, settings, enable) VALUES
  ('in-443-tcp', 'vless',
   '{"enabled":false,"routeOnly":true,"destOverride":["tls"],"metadataOnly":true}',
   '{"clients":[{"id":"fixture-client"}]}', true),
  ('management', 'tunnel', '{"enabled":false}', '{}', true);
INSERT INTO public.inbounds (tag, protocol, sniffing, settings, enable, node_id) VALUES
  ('remote-inbound', 'vless', '{"enabled":false}', '{}', true, 1);
COMMIT;
SQL
fixture_created=1

export GEMINI_FIX_TEST_WORK="$work"
xui_dir="$work/x-ui"
mkdir -p "$xui_dir/bin"
config="$xui_dir/bin/config.json"
export GEMINI_FIX_TEST_CONFIG="$config"

cat > "$work/panel.py" <<'PY'
import json
import os
import signal
import socket
import subprocess
import sys
from pathlib import Path


def run_xray(args):
    config = json.loads(Path(args[args.index("-c") + 1]).read_text())
    tags = [inbound["tag"] for inbound in config["inbounds"]]
    if len(tags) != len(set(tags)):
        raise ValueError("duplicate Xray inbound tags")
    if "-test" in args:
        return

    for inbound in config["inbounds"]:
        if inbound["tag"] == "gemini-test":
            listener = socket.create_server((inbound["listen"], inbound["port"]))
            with listener:
                while True:
                    connection, _ = listener.accept()
                    connection.close()
    while True:
        signal.pause()


def run_panel():
    config_path = Path(os.environ["GEMINI_FIX_TEST_CONFIG"])
    child = None

    def stop_xray():
        if child is not None and child.poll() is None:
            child.terminate()
            child.wait(timeout=5)

    def reload_xray(*_):
        result = subprocess.run(
            ["psql", "-XwAtq", "-v", "ON_ERROR_STOP=1", os.environ["XUI_DB_DSN"], "-c", """
            SELECT s.value::jsonb || jsonb_build_object('inbounds',
              (s.value::jsonb->'inbounds') || coalesce((
                SELECT jsonb_agg(jsonb_build_object(
                  'tag', i.tag, 'protocol', i.protocol, 'sniffing', i.sniffing::jsonb)
                  ORDER BY i.id) FROM public.inbounds i WHERE i.enable AND i.node_id IS NULL
              ), '[]'::jsonb))
            FROM public.settings s WHERE s.key = 'xrayTemplateConfig';
            """], text=True, stdout=subprocess.PIPE,
        )
        if result.returncode:
            raise RuntimeError("could not read the Xray config from the test database")
        new_config = config_path.with_suffix(".tmp")
        new_config.write_text(json.dumps(json.loads(result.stdout)))
        new_config.replace(config_path)
        stop_xray()
        return subprocess.Popen([config_path.parent / "xray-linux-amd64", "-c", config_path])

    def reload_handler(*args):
        nonlocal child
        child = reload_xray(*args)

    def stop_handler(*_):
        stop_xray()
        raise SystemExit(0)

    signal.signal(signal.SIGUSR1, reload_handler)
    signal.signal(signal.SIGTERM, stop_handler)
    reload_handler()
    (config_path.parent / "ready").touch()
    while True:
        signal.pause()


if sys.argv[1] == "xray":
    run_xray(sys.argv[2:])
else:
    run_panel()
PY

cat > "$xui_dir/x-ui" <<'SH'
#!/usr/bin/env bash
exec -a "$0" python3 "$GEMINI_FIX_TEST_WORK/panel.py" panel
SH
cat > "$xui_dir/bin/xray-linux-amd64" <<'SH'
#!/usr/bin/env bash
exec -a "$0" python3 "$GEMINI_FIX_TEST_WORK/panel.py" xray "$@"
SH
chmod +x "$xui_dir/x-ui" "$xui_dir/bin/xray-linux-amd64"

XUI_DB_TYPE=postgres XUI_DB_DSN="$GEMINI_FIX_TEST_DSN" XUI_BIN_FOLDER="$xui_dir/bin" \
  "$xui_dir/x-ui" > "$work/panel.log" 2>&1 &
panel_pid=$!
for (( attempt = 0; attempt < 50; attempt++ )); do
  [ ! -f "$xui_dir/bin/ready" ] || break
  kill -0 "$panel_pid" 2>/dev/null || fail 'The test panel stopped while starting.'
  sleep 0.1
done
[ -f "$xui_dir/bin/ready" ] || fail 'The test panel did not start.'

run_cli() {
  (
    set +e
    # shellcheck disable=SC1090
    source "$script"
    XUI_DIR="$xui_dir"
    STATE_DIR="$work/state"
    STATE="$STATE_DIR/state"
    need_root() { :; }
    apt_install() { :; }
    judge() { JUDGE=ok; }
    install_self() { :; }
    curl() { printf 'Unexpected external HTTP request in test\n' >&2; return 99; }
    systemctl() {
      case "$*" in
        'show --property=MainPID --value x-ui') printf '%s\n' "$panel_pid" ;;
        'is-active --quiet x-ui') kill -0 "$panel_pid" ;;
        'reload x-ui')
          if [ -f "$work/fail-reload" ]; then
            rm "$work/fail-reload"
            touch "$work/reload-failed"
            query "UPDATE public.settings SET value = '/concurrent/' WHERE key = 'webBasePath'" || return
            printf 'Simulated failure to reload x-ui\n' >&2
            return 1
          fi
          kill -USR1 "$panel_pid" ;;
        *) printf 'Unexpected systemctl arguments: %s\n' "$*" >&2; return 99 ;;
      esac
    }
    main "$@"
  ) > "$work/cli.log" 2>&1
}

template() { query "SELECT value::jsonb FROM public.settings WHERE key='xrayTemplateConfig'"; }
sniffing() { query "SELECT sniffing::jsonb FROM public.inbounds WHERE tag='in-443-tcp'"; }

assert_installed() {
  template | jq -e '
    ([.outbounds[] | select(.tag == "gemini-out" and .protocol == "freedom")] | length == 1) and
    ([.inbounds[] | select(.tag == "gemini-test" and .listen == "127.0.0.1" and .port == 10899)] | length == 1) and
    (.routing.rules[:2] | map(.outboundTag) == ["gemini-block", "gemini-out"]) and
    (.routing.rules[2].domain == ["domain:example.net"])
  ' >/dev/null || fail 'The PostgreSQL Xray template did not receive exactly one set of Gemini rules.'
  sniffing | jq -e '
    .enabled and (.routeOnly == false) and .metadataOnly and
    (.destOverride | sort == ["http", "quic", "tls"])
  ' >/dev/null || fail 'The PostgreSQL inbound did not receive sniffing with its existing settings preserved.'
  [ "$(query "SELECT settings::jsonb->'clients'->0->>'id' FROM public.inbounds WHERE tag='in-443-tcp'")" = fixture-client ] ||
    fail 'The inbound client changed.'
  [ "$(query "SELECT sniffing::jsonb->>'enabled' FROM public.inbounds WHERE tag='management'")" = false ] ||
    fail 'An unrelated inbound changed.'
  [ "$(query "SELECT sniffing::jsonb->>'enabled' FROM public.inbounds WHERE tag='remote-inbound'")" = false ] ||
    fail 'A remote inbound changed.'
  jq -e 'any(.inbounds[]; .tag == "gemini-test") and
    any(.inbounds[]; .tag == "in-443-tcp" and .sniffing.enabled)' "$config" >/dev/null ||
    fail 'The reloaded Xray config does not include both updated inbounds.'
  [ -n "$(ss -H -ltn 'sport = :10899')" ] || fail 'The reloaded Xray did not open its test port.'
  [ -f "$work/state/state" ] || fail 'The successful install did not save its state.'
}

run_cli direct || fail 'The first install command failed.'
assert_installed
installed_template="$(template)"
installed_sniffing="$(sniffing)"
run_cli direct || fail 'The repeat install command failed.'
assert_installed
[ "$(template)" = "$installed_template" ] && [ "$(sniffing)" = "$installed_sniffing" ] ||
  fail 'A repeat install changed the PostgreSQL configuration.'

run_cli remove || fail 'The remove command failed.'
template | jq -e '
  (.inbounds == []) and ([.outbounds[].tag] == ["direct"]) and
  (.routing.rules | map(.domain) == [["domain:example.net"]])
' >/dev/null || fail 'Remove did not preserve the unrelated configuration.'
[ "$(sniffing)" = "$installed_sniffing" ] || fail 'Remove did not keep sniffing enabled.'
[ -z "$(ss -H -ltn 'sport = :10899')" ] || fail 'Remove left the Xray test port open.'
[ ! -e "$work/state/state" ] || fail 'Remove did not clear the state.'

psql_test -q -c "UPDATE public.inbounds SET sniffing = NULL WHERE tag = 'in-443-tcp'"
template_before_failure="$(template)"
touch "$work/fail-reload"
if run_cli direct; then fail 'Install reported success after a reload failure.'; fi
[ -f "$work/reload-failed" ] || fail 'Install did not reach the simulated reload failure.'
[ "$(template)" = "$template_before_failure" ] || fail 'Rollback did not restore the Xray template.'
[ "$(query "SELECT sniffing IS NULL FROM public.inbounds WHERE tag='in-443-tcp'")" = t ] ||
  fail 'Rollback did not restore SQL NULL sniffing.'
[ "$(query "SELECT value FROM public.settings WHERE key='webBasePath'")" = '/concurrent/' ] ||
  fail 'Rollback overwrote an unrelated database change.'
for (( attempt = 0; attempt < 50; attempt++ )); do
  if jq -e 'any(.inbounds[]; .tag == "in-443-tcp" and .sniffing == null)' "$config" >/dev/null; then break; fi
  sleep 0.1
done
[ "$attempt" -lt 50 ] || fail 'Rollback did not apply the restored configuration to Xray.'
[ ! -e "$work/state/state" ] || fail 'The failed install wrote success state.'

psql_test -q <<'SQL'
ALTER TABLE public.inbounds ADD CONSTRAINT fixture_reject_sniffing
  CHECK (tag <> 'in-443-tcp' OR sniffing::jsonb->>'enabled' IS DISTINCT FROM 'true');
SQL
if run_cli direct; then fail 'Install reported success after PostgreSQL rejected an inbound update.'; fi
grep -q 'fixture_reject_sniffing' "$work/cli.log" || fail 'Install did not reach the simulated PostgreSQL error.'
[ "$(template)" = "$template_before_failure" ] || fail 'PostgreSQL committed the template after rejecting sniffing.'
[ "$(query "SELECT sniffing IS NULL FROM public.inbounds WHERE tag='in-443-tcp'")" = t ] ||
  fail 'PostgreSQL committed a rejected sniffing value.'
[ ! -e "$work/state/state" ] || fail 'The failed transaction wrote success state.'

printf 'PASS: PostgreSQL install, repeat install, remove, transaction failure, and reload rollback\n'
