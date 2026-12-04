#!/bin/sh
# CI: rehearse ha-deploy's release mode against this repo, with the real deployer, in a
# throwaway Alpine container of the deploy host's release.
#
#   docker run --rm -v "$PWD":/src:ro alpine:3.24 sh /src/deploy/rehearse.sh
#
# It installs ha-deploy (pinned below), then:
#   0. builds the one-file installer and runs it (the plain install), and puts a marker in the
#      settings and in the data; /healthz reports the commit under test (A)
#   1. adopts the running install into release mode at A: the build runs unprivileged, the
#      service restarts from /opt/lunch/current, and both markers survive
#   2. deploys a second commit (B) and sees /healthz report B
#   3. deploys a commit that cannot start (C) and sees the deployer put B back by itself
#   4. removes what the plain install left in /opt/lunch and checks a restart still serves B,
#      then runs the installer again and checks it left the releases and the service alone
# Prints "ALL OK" last. It tests the commit that is checked out (HEAD), not uncommitted changes.
# What it cannot show: OpenRC as PID 1, the real network, and the real settings and data.
set -eu

# The ha-deploy commit this was written against (0.7.2: the first that removes only the cron
# files it generated, and leaves a hand-installed job such as the nightly backup alone). The
# same pin as the sibling apps' rehearsals. Bump it with the contract.
HA_DEPLOY_REPO=https://github.com/SDNick484/ha-deploy
HA_DEPLOY_SHA=97eff1b2e54ae70849af477508f13718a7f8090d

ID=where-to-eat
SERVICE=lunch
SVC_USER=lunch
DEST=/opt/lunch
CONF=/etc/conf.d/lunch
DATA=/var/lib/lunch
HEALTH=http://127.0.0.1:8769/healthz
CHECKOUT=/srv/apps/where-to-eat
ORIGIN=/srv/origin/where-to-eat.git
WORK=/srv/origin/work
STATE=/var/lib/ha-deploy-status/$ID.json
BACKUP=/etc/periodic/daily/lunch-backup

step() { printf '\n==== %s\n' "$*"; }
dump() {
	for f in $(ls -t /var/log/ha-deploy/$ID/*.log 2>/dev/null | head -n 2); do
		printf '\n---- %s\n' "$f"; tail -n 60 "$f"
	done
	[ -f /var/log/lunch.log ] && { printf '\n---- service log\n'; tail -n 30 /var/log/lunch.log; }
	[ -f "$STATE" ] && { printf '\n---- %s\n' "$STATE"; cat "$STATE"; }
	return 0
}
fail() {
	printf '\nFAIL: %s\n' "$*" >&2
	echo "::error title=Release rehearsal failed::$*"
	dump
	exit 1
}
ok() { printf 'ok: %s\n' "$*"; }
as_deploy() { su -s /bin/sh deploy -c "cd / && $*"; }
git_deploy() { as_deploy "git -c user.name=Rehearsal -c user.email=rehearsal@example.com $*"; }
health_commit() {
	curl -s -m 5 "$HEALTH" 2>/dev/null |
		python3 -c 'import json, sys; print(json.load(sys.stdin).get("commit") or "")' 2>/dev/null || true
}
wait_commit() {
	for _ in $(seq 100); do [ "$(health_commit)" = "$1" ] && return 0; sleep 0.2; done
	return 1
}
state() { python3 -c 'import json, sys; print(eval(sys.argv[2], {"s": json.load(open(sys.argv[1]))}))' "$STATE" "$1"; }
# The app runs on the system gunicorn and Python, with no venv, so the interpreter path is the
# same for the plain install and for every release. What tells them apart is where gunicorn
# runs: its --chdir argument, and the directory that resolved to when it started.
# The pid of gunicorn's master, from /proc: busybox ps cuts long command lines short. The
# supervisor's own command line also holds gunicorn's arguments, so match the interpreter.
server_pid() {
	for d in /proc/[0-9]*; do
		if tr '\0' ' ' <"$d/cmdline" 2>/dev/null | grep -q '^[^ ]*python[^ ]* .*gunicorn.* app:app'; then
			echo "${d#/proc/}"
			return 0
		fi
	done
	return 0
}
# The value of gunicorn's --chdir argument.
server_chdir() {
	pid=$(server_pid)
	[ -n "$pid" ] || return 0
	tr '\0' '\n' <"/proc/$pid/cmdline" | sed -n '/^--chdir$/{n;p;q;}'
}
# The directory gunicorn really runs in (current resolved to a release when it started). Read
# as the service user: without CAP_SYS_PTRACE, root may not read another user's /proc/<pid>/cwd.
server_cwd() {
	pid=$(server_pid)
	[ -n "$pid" ] || return 0
	su-exec $SVC_USER readlink "/proc/$pid/cwd" 2>/dev/null || true
}
runs_from() {   # runs_from CHDIR CWD
	[ "$(server_chdir)" = "$1" ] && [ "$(server_cwd)" = "$2" ]
}
where() { echo "--chdir '$(server_chdir)' in '$(server_cwd)'"; }
markers() {
	grep -q '^# rehearsal marker$' $CONF || fail "$1 lost the marker in $CONF"
	[ "$(cat $DATA/marker)" = marker ] || fail "$1 lost the marker in $DATA"
}
# The nightly backup runs as root, so it is not in the manifest: it is the installer's copy,
# and nothing the deployer does may remove or change it.
backup_job() {
	cmp -s $BACKUP /src/ops/lunch-backup || fail "$1 removed or changed $BACKUP"
}
# Everything about the releases that the installer must not change.
releases_print() {
	readlink $DEST/current
	find $DEST/releases -exec stat -c '%n %F %s %Y %a %U:%G' {} + | sort
}

step "What the host already has: OpenRC, git, curl"
apk add --no-cache openrc git curl su-exec python3 >/dev/null
# OpenRC in a container: it needs to believe it has booted, and that the network (which the
# service `need`s) is provided by the host
printf 'rc_sys="docker"\nrc_provide="loopback net"\n' >>/etc/rc.conf
mkdir -p /run/openrc /etc/logrotate.d && touch /run/openrc/softlevel

step "ha-deploy at ${HA_DEPLOY_SHA%"${HA_DEPLOY_SHA#???????}"}"
git clone -q "$HA_DEPLOY_REPO" /tmp/ha-deploy
git -C /tmp/ha-deploy -c advice.detachedHead=false checkout -q "$HA_DEPLOY_SHA"
sh /tmp/ha-deploy/install.sh >/tmp/ha-deploy-install.log 2>&1 || { cat /tmp/ha-deploy-install.log; fail "ha-deploy's install.sh failed"; }

step "The repo: A is the commit under test, B is a good change, C cannot start"
A=$(git -c safe.directory=/src -C /src rev-parse HEAD)
install -d -o deploy -g deploy /srv/origin /srv/apps
git -c safe.directory='*' clone -q --bare file:///src "$ORIGIN"
chown -R deploy:deploy "$ORIGIN"
git_deploy "clone -q $ORIGIN $WORK"
git_deploy "-C $WORK checkout -q -B main $A"
as_deploy "echo '# rehearsal: release B' >>$WORK/app.py"
git_deploy "-C $WORK commit -q -am B"
B=$(as_deploy "git -C $WORK rev-parse HEAD")
as_deploy "echo 'raise SystemExit(\"rehearsal: release C cannot start\")' >$WORK/app.py"
git_deploy "-C $WORK commit -q -am C"
C=$(as_deploy "git -C $WORK rev-parse HEAD")
git_deploy "-C $WORK push -q -f $ORIGIN $A:refs/heads/main"
git_deploy "clone -q -b main $ORIGIN $CHECKOUT"
echo "A=$A B=$B C=$C"

step "0. the plain install (dist/setup-lunch.sh), running, with a marker in the settings and in the data"
cp -R /src /tmp/app   # the installer is built into dist/, and /src is read-only
sh /tmp/app/installer/build.sh >/dev/null
sed -n '/^__PAYLOAD_BELOW__$/q;p' /tmp/app/dist/setup-lunch.sh | grep -q 'deploy/lunch.initd' ||
	fail "the installer does not install the tracked init script"
sh /tmp/app/dist/setup-lunch.sh >/tmp/setup-0.log 2>&1 || { cat /tmp/setup-0.log; fail "the installer failed"; }
echo '# rehearsal marker' >>$CONF
su-exec $SVC_USER sh -c "echo marker >$DATA/marker"
wait_commit "$A" || fail "the plain install does not report A on $HEALTH ('$(health_commit)')"
runs_from $DEST $DEST || fail "the plain install runs gunicorn with $(where)"
cmp -s /etc/init.d/$SERVICE /src/deploy/lunch.initd || fail "/etc/init.d/$SERVICE is not deploy/lunch.initd"
# A host that was installed before this change has the installer's older init script, which
# differs from the tracked one: adoption has to replace it.
echo '# rehearsal: an older init script' >>/etc/init.d/$SERVICE
backup_job "the installer"
ok "the installer's service runs from $DEST and reports A"

step "1. adopt at A, over the running plain install"
cat >/etc/ha-deploy/projects.conf <<REG
$ID name="Where to Eat" mode=release repo=SDNick484/where-to-eat src=$CHECKOUT dest=$DEST service=$SERVICE user=$SVC_USER health=$HEALTH
REG
/opt/ha-deploy/bin/ha-deploy-root sync-doas
as_deploy "ha-deploy manifest-check $CHECKOUT/deploy/app.toml --project $ID" || fail "deploy/app.toml is outside the registry pins"
as_deploy "ha-deploy adopt $ID --sha $A" || fail "adopt failed"
wait_commit "$A" || fail "health reports '$(health_commit)' after adopt, expected A"
[ "$(readlink -f $DEST/current)" = "$DEST/releases/$A" ] || fail "current points at $(readlink -f $DEST/current)"
runs_from $DEST/current $DEST/releases/$A || fail "after adopt gunicorn runs with $(where)"
[ "$(state 's["result"]')" = adopted ] || fail "state file result is $(state 's["result"]')"
markers adopt
backup_job adopt
[ "$(sed -n 1p $DEST/current/COMMIT)" = "$A" ] || fail "COMMIT in the release is not A"
[ ! -e $DEST/current/venv ] || fail "the release has a venv"
cmp -s /etc/init.d/$SERVICE $DEST/current/deploy/lunch.initd || fail "adopt did not install the release's init script"
ok "adopted: the service runs releases/A, health reports A, and both markers survive"

step "2. deploy B"
git_deploy "-C $WORK push -q $ORIGIN $B:refs/heads/main"
as_deploy "ha-deploy run $ID deploy" >/dev/null || fail "deploy of B failed"
wait_commit "$B" || fail "health reports '$(health_commit)', expected B"
runs_from $DEST/current $DEST/releases/$B || fail "after B gunicorn runs with $(where)"
[ "$(state '(s["result"], s["running"], s["previous"])')" = "('deployed', '$B', '$A')" ] || fail "state file after B: $(state 's')"
loose=$(find $DEST/releases $DEST/current ! -type l \( ! -user root -o -perm -0020 -o -perm -0002 \) | head -n 5)
[ -z "$loose" ] || fail "not root-owned, or writable by others, in a release: $loose"
markers "the deploy of B"
backup_job "the deploy of B"
ok "deployed B: health reports B from releases/B"

step "3. deploy C, which cannot start: the deployer must put B back"
git_deploy "-C $WORK push -q $ORIGIN $C:refs/heads/main"
if as_deploy "ha-deploy run $ID deploy" >/dev/null; then fail "deploy of C reported success"; fi
wait_commit "$B" || fail "health reports '$(health_commit)' after the rollback, expected B"
runs_from $DEST/current $DEST/releases/$B || fail "after the rollback gunicorn runs with $(where)"
[ "$(state 's["result"]')" = rolled_back ] || fail "state file result is $(state 's["result"]')"
[ "$(state '"'"$C"'" in s["bad"]')" = True ] || fail "C is not on the state file's bad list"
markers "the rollback"
backup_job "the rollback"
ok "C was rolled back: health reports B, C is marked bad, and both markers survive"

step "4. without what the plain install left in $DEST: a restart, and then the installer again"
find $DEST -mindepth 1 -maxdepth 1 ! -name releases ! -name current -exec rm -rf {} +
[ "$(ls -A $DEST | sort | tr '\n' ' ')" = "current releases " ] || fail "$DEST holds: $(ls -A $DEST | tr '\n' ' ')"
rc-service $SERVICE restart >/dev/null
wait_commit "$B" || fail "after a restart health reports '$(health_commit)', expected B"
runs_from $DEST/current $DEST/releases/$B || fail "after a restart gunicorn runs with $(where)"
ok "the service needs only $DEST/current"

before=$(releases_print)
pid=$(server_pid)
sh /tmp/app/dist/setup-lunch.sh >/tmp/setup-4.log 2>&1 || { cat /tmp/setup-4.log; fail "the installer failed on an adopted host"; }
grep -q 'deployed by ha-deploy' /tmp/setup-4.log || { cat /tmp/setup-4.log; fail "the installer did not say the app is deployed by ha-deploy"; }
[ "$(releases_print)" = "$before" ] || fail "the installer changed $DEST/releases or $DEST/current"
[ "$(ls -A $DEST | sort | tr '\n' ' ')" = "current releases " ] || fail "the installer unpacked into $DEST: $(ls -A $DEST | tr '\n' ' ')"
cmp -s /etc/init.d/$SERVICE $DEST/current/deploy/lunch.initd || fail "the installer replaced the init script"
[ "$(server_pid)" = "$pid" ] || fail "the installer restarted the service"
[ -x $BACKUP ] || fail "the installer did not install the backup job"
backup_job "the installer, on an adopted host,"
wait_commit "$B" || fail "after the installer health reports '$(health_commit)', expected B"
markers "the installer"
ok "the installer left the releases, the init script, and the running service alone"

rc-service $SERVICE stop >/dev/null
printf '\nALL OK\n'
