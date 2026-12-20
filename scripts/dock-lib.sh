# shellcheck shell=bash
# Shared helpers for scripts/apple-dock, scripts/zig-dock and scripts/use-dock.
# Sourced, never executed. Written for macOS /bin/bash 3.2: no associative
# arrays, no empty-array expansion, no bash 4+ parameter transformations.
#
# Every location defaults to the real per-user one. The ZIGDOCK_* variables
# exist so the scripts can be exercised against fakes (see scripts/test/selftest):
#   ZIGDOCK_TOOL_PATH           directories searched before /usr/bin:/bin:/usr/sbin:/sbin
#   ZIGDOCK_LAUNCH_AGENTS_DIR   default ~/Library/LaunchAgents
#   ZIGDOCK_STATE_DIR           default ~/Library/Application Support/local.zigdock.scripts
#   ZIGDOCK_LOG_DIR             default ~/Library/Logs/ZigDock
#   ZIGDOCK_APPLE_PREFS_DOMAIN  default com.apple.dock; an absolute path names a plist file
#   ZIGDOCK_WAIT_SECONDS        default 10; how long to wait for a service to start or stop,
#                               or for Zig Dock to report its Cmd-Tab switcher
#   ZIGDOCK_SETTLE_SECONDS      default 3; how long a verified state must hold
# The Cmd-Tab marker is always $HOME/Library/Application Support/ZigDock/switcher.status:
# the login agent never sets ZIG_DOCK_DATA_DIR, so it writes the default location.

ZD_LABEL=local.zigdock.agent
ZD_FS_LABEL=local.zigdock.fullscreen
ZD_BUNDLE_ID=local.zigdock.bar
ZD_APPLE_LABEL=com.apple.Dock.agent
ZD_APPLE_PLIST=/System/Library/LaunchAgents/com.apple.Dock.plist
# The only Apple Dock preferences zig-hidden mode touches.
ZD_PREF_KEYS='autohide autohide-delay'

zd_say() { printf '%s: %s\n' "$ZD_PROG" "$*"; }
zd_err() { printf '%s: %s\n' "$ZD_PROG" "$*" >&2; }
zd_die() { zd_err "$*"; exit 1; }

# zd_init PROG SCRIPT_DIR: SCRIPT_DIR is the physical directory holding the
# invoked script. Release builds carry the same scripts inside the app, so
# agents can keep working after the disk image is ejected.
zd_init() {
	ZD_PROG=$1
	ZD_SCRIPT_DIR=$2
	case $ZD_SCRIPT_DIR in
	*/ZigDock.app/Contents/Resources/scripts) ZD_BUNDLE=${ZD_SCRIPT_DIR%/Contents/Resources/scripts} ;;
	*) ZD_BUNDLE=$(cd -P -- "$ZD_SCRIPT_DIR/.." && pwd -P)/build/ZigDock.app || exit 1 ;;
	esac
	ZD_EXE=$ZD_BUNDLE/Contents/MacOS/zig-dock

	PATH=${ZIGDOCK_TOOL_PATH:+$ZIGDOCK_TOOL_PATH:}/usr/bin:/bin:/usr/sbin:/sbin
	export PATH

	ZD_UID=$(id -u) || exit 1
	ZD_USER=$(id -un) || exit 1
	[ "$ZD_UID" -ne 0 ] || zd_die "run as the logged-in user, not as root or with sudo"
	: "${HOME:?HOME is not set}"
	ZD_DOMAIN=gui/$ZD_UID
	ZD_AGENTS_DIR=${ZIGDOCK_LAUNCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}
	ZD_PLIST=$ZD_AGENTS_DIR/$ZD_LABEL.plist
	ZD_PLIST_TMP=
	ZD_STATE_DIR=${ZIGDOCK_STATE_DIR:-$HOME/Library/Application Support/local.zigdock.scripts}
	ZD_FS_PLIST=$ZD_STATE_DIR/$ZD_FS_LABEL.plist
	ZD_FS_AGENT=$ZD_AGENTS_DIR/$ZD_FS_LABEL.plist
	ZD_FS_EXE=$ZD_BUNDLE/Contents/Helpers/zig-dock-fullscreen
	ZD_SNAPSHOT=$ZD_STATE_DIR/apple-dock-hidden-prefs
	ZD_LOCK=$ZD_STATE_DIR/lock
	ZD_SWITCHER="$HOME/Library/Application Support/ZigDock/switcher.status"
	ZD_LOG_DIR=${ZIGDOCK_LOG_DIR:-$HOME/Library/Logs/ZigDock}
	ZD_LOG=$ZD_LOG_DIR/agent.log
	ZD_PREFS=${ZIGDOCK_APPLE_PREFS_DOMAIN:-com.apple.dock}
	ZD_WAIT=${ZIGDOCK_WAIT_SECONDS:-10}
	ZD_SETTLE=${ZIGDOCK_SETTLE_SECONDS:-3}
	case $ZD_WAIT$ZD_SETTLE in *[!0-9]*) zd_die "ZIGDOCK_WAIT_SECONDS and ZIGDOCK_SETTLE_SECONDS must be whole seconds" ;; esac

	ZD_TMP=
	ZD_LOCK_HELD=
	ZD_PLIST_TMP_PENDING=
	ZD_CAPTURED=
	trap zd_cleanup EXIT
	trap 'zd_err "interrupted; run the status subcommands to see what changed"; exit 130' INT
	trap 'zd_err "terminated; run the status subcommands to see what changed"; exit 143' TERM
}

zd_cleanup() {
	[ -z "$ZD_PLIST_TMP_PENDING" ] || rm -f -- "$ZD_PLIST_TMP"
	[ -z "$ZD_TMP" ] || rm -rf -- "$ZD_TMP"
	[ -z "$ZD_LOCK_HELD" ] || rm -rf -- "$ZD_LOCK"
}

zd_tmp() {
	if [ -z "$ZD_TMP" ]; then
		ZD_TMP=$(mktemp -d "${TMPDIR:-/tmp}/zigdock.XXXXXX") || zd_die "cannot create a temporary directory"
	fi
}

# Serialises mutating commands. A lock left by a dead process is reclaimed.
zd_lock() {
	local pid
	(umask 077 && mkdir -p -- "$ZD_STATE_DIR") || zd_die "cannot create state directory $ZD_STATE_DIR"
	if ! mkdir -- "$ZD_LOCK" 2>/dev/null; then
		pid=$(cat -- "$ZD_LOCK/pid" 2>/dev/null) || pid=
		case $pid in '' | *[!0-9]*)
			zd_die "another dock script holds $ZD_LOCK; if none is running, remove that directory" ;;
		esac
		kill -0 "$pid" 2>/dev/null && zd_die "another dock script (pid $pid) is running"
		rm -rf -- "$ZD_LOCK"
		mkdir -- "$ZD_LOCK" 2>/dev/null || zd_die "another dock script just took $ZD_LOCK"
	fi
	ZD_LOCK_HELD=1
	printf '%s\n' "$$" >"$ZD_LOCK/pid"
}

# The per-user GUI launchd domain only exists while the user is logged in at the console.
zd_require_gui() {
	launchctl print "$ZD_DOMAIN" >/dev/null 2>&1 ||
		zd_die "no GUI login session ($ZD_DOMAIN); run this from Terminal inside your desktop session"
}

# zd_wait_for SECONDS COMMAND...: polls every 0.2 s; checks at least once.
zd_wait_for() {
	local left=$(($1 * 5))
	shift
	while :; do
		"$@" && return 0
		[ "$left" -gt 0 ] || return 1
		left=$((left - 1))
		sleep 0.2
	done
}

zd_settle() { [ "$ZD_SETTLE" -eq 0 ] || sleep "$ZD_SETTLE"; }

# ---- launchd ----------------------------------------------------------------

zd_loaded() { launchctl print "$ZD_DOMAIN/$1" >/dev/null 2>&1; }
zd_unloaded() { ! zd_loaded "$1"; }

# Prints the pid launchd reports for a service; nothing when it is not running.
zd_svc_pid() {
	local out
	out=$(launchctl print "$ZD_DOMAIN/$1" 2>/dev/null) || return 0
	printf '%s\n' "$out" | awk '/^\tpid = [0-9]+$/ { print $3; exit }'
}
zd_running() { [ -n "$(zd_svc_pid "$1")" ]; }

# Prints disabled, enabled or absent: the persistent launchd override for a label.
zd_override() {
	local out
	out=$(launchctl print-disabled "$ZD_DOMAIN" 2>/dev/null) || {
		echo unknown
		return
	}
	printf '%s\n' "$out" | awk -v want="\"$1\"" '
		$1 == want && $2 == "=>" {
			v = $3
			if (v == "true") v = "disabled"; else if (v == "false") v = "enabled"
			print v; found = 1; exit
		}
		END { if (!found) print "absent" }'
}

# Processes with exactly this name owned by the current user, space-separated.
zd_pids_named() {
	local out
	out=$(pgrep -U "$ZD_UID" -x "$1" 2>/dev/null) || return 0
	printf '%s' "$out" | tr '\n' ' ' | sed 's/ *$//'
}

# ---- Zig Dock login agent ---------------------------------------------------

zd_xml_escape() {
	printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' \
		-e 's/"/\&quot;/g' -e "s/'/\&apos;/g"
}

zd_plist_field() { plutil -extract "$2" raw -o - "$1" 2>/dev/null; }

zd_render_plist() {
	local exe log bundle_id
	exe=$(zd_xml_escape "$ZD_EXE")
	log=$(zd_xml_escape "$ZD_LOG")
	bundle_id=$(zd_xml_escape "$ZD_BUNDLE_ID")
	cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$ZD_LABEL</string>
	<key>AssociatedBundleIdentifiers</key>
	<array>
		<string>$bundle_id</string>
	</array>
	<key>ProgramArguments</key>
	<array>
		<string>$exe</string>
	</array>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
	<key>ProcessType</key>
	<string>Interactive</string>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<dict>
		<key>SuccessfulExit</key>
		<false/>
	</dict>
	<key>ThrottleInterval</key>
	<integer>10</integer>
	<key>StandardOutPath</key>
	<string>$log</string>
	<key>StandardErrorPath</key>
	<string>$log</string>
</dict>
</plist>
EOF
}

# Prints absent, ours (any checkout's ZigDock.app agent) or foreign.
zd_plist_owner() {
	local label prog
	if [ -L "$ZD_PLIST" ]; then
		echo foreign
		return
	fi
	if [ ! -e "$ZD_PLIST" ]; then
		echo absent
		return
	fi
	label=$(zd_plist_field "$ZD_PLIST" Label) || label=
	prog=$(zd_plist_field "$ZD_PLIST" ProgramArguments.0) || prog=
	case $label:$prog in
	"$ZD_LABEL":/*/ZigDock.app/Contents/MacOS/zig-dock) echo ours ;;
	*) echo foreign ;;
	esac
}

zd_plist_program() { zd_plist_field "$ZD_PLIST" ProgramArguments.0 || true; }

# Do not stop a different loaded job just because it claimed the same label.
zd_guard_zig_job() {
	local info path program
	info=$(launchctl print "$ZD_DOMAIN/$ZD_LABEL" 2>/dev/null) || return 0
	path=$(printf '%s\n' "$info" | sed -n $'s/^\tpath = //p')
	program=$(printf '%s\n' "$info" | sed -n $'s/^\tprogram = //p')
	if [ "$path" != "$ZD_PLIST" ] || [ -z "$program" ] || [ "$program" != "$(zd_plist_program)" ]; then
		zd_err "$ZD_LABEL is already loaded from another program or plist; refusing to change it"
		return 1
	fi
}

# Writes the agent plist atomically. Sets ZD_PLIST_CHANGED to 1 when the file changed.
zd_install_plist() {
	case $ZD_EXE$ZD_LOG in *[[:cntrl:]]*)
		zd_err "the project path contains control characters; launchd plists cannot hold it"
		return 1 ;;
	esac
	mkdir -p -- "$ZD_AGENTS_DIR" "$ZD_LOG_DIR" || {
		zd_err "cannot create $ZD_AGENTS_DIR or $ZD_LOG_DIR"
		return 1
	}
	ZD_PLIST_TMP=$(mktemp "$ZD_AGENTS_DIR/.$ZD_LABEL.XXXXXX") || return 1
	ZD_PLIST_TMP_PENDING=1
	if ! (umask 022 && zd_render_plist >"$ZD_PLIST_TMP"); then
		zd_err "cannot write $ZD_PLIST_TMP"
		return 1
	fi
	if ! plutil -lint "$ZD_PLIST_TMP" >/dev/null ||
		[ "$(zd_plist_field "$ZD_PLIST_TMP" ProgramArguments.0)" != "$ZD_EXE" ]; then
		zd_err "generated launch agent does not round-trip the bundle path; nothing installed"
		return 1
	fi
	if [ -f "$ZD_PLIST" ] && cmp -s -- "$ZD_PLIST_TMP" "$ZD_PLIST"; then
		rm -f -- "$ZD_PLIST_TMP"
		ZD_PLIST_CHANGED=0
	elif mv -f -- "$ZD_PLIST_TMP" "$ZD_PLIST"; then
		ZD_PLIST_CHANGED=1
	else
		zd_err "cannot install $ZD_PLIST"
		return 1
	fi
	ZD_PLIST_TMP_PENDING=
	return 0
}

zd_zig_enabled() {
	[ "$(zd_plist_owner)" = ours ] && [ "$(zd_plist_program)" = "$ZD_EXE" ] &&
		[ "$(zd_override "$ZD_LABEL")" != disabled ] && zd_running "$ZD_LABEL"
}

zd_zig_state() {
	local owner
	owner=$(zd_plist_owner)
	if zd_zig_enabled; then
		echo "enabled (running pid $(zd_svc_pid "$ZD_LABEL"), starts at login)"
	elif [ "$owner" = absent ] && zd_unloaded "$ZD_LABEL"; then
		echo "disabled (stopped, does not start at login)"
	else
		echo "partial (login agent: $owner, override: $(zd_override "$ZD_LABEL"), launchd: $(zd_svc_desc "$ZD_LABEL"))"
	fi
}

zd_svc_desc() {
	local pid
	pid=$(zd_svc_pid "$1")
	if [ -n "$pid" ]; then
		echo "running pid $pid"
	elif zd_loaded "$1"; then
		echo "loaded, not running"
	else
		echo "not loaded"
	fi
}

# Records what zd_zig_rollback needs to put back.
zd_zig_capture() {
	zd_tmp
	ZD_PRIOR_OVERRIDE=$(zd_override "$ZD_LABEL")
	ZD_CAPTURED=1
	ZD_PRIOR_LOADED=0
	zd_loaded "$ZD_LABEL" && ZD_PRIOR_LOADED=1
	ZD_PRIOR_PLIST=0
	rm -f -- "$ZD_TMP/prior.plist"
	if [ -f "$ZD_PLIST" ]; then
		cp -p -- "$ZD_PLIST" "$ZD_TMP/prior.plist" || return 1
		ZD_PRIOR_PLIST=1
	fi
}

zd_zig_rollback() {
	local out
	[ -n "$ZD_CAPTURED" ] || return 0
	zd_err "rolling Zig Dock back to its previous state"
	if zd_loaded "$ZD_LABEL"; then
		launchctl bootout "$ZD_DOMAIN/$ZD_LABEL" >/dev/null 2>&1
		zd_wait_for "$ZD_WAIT" zd_unloaded "$ZD_LABEL" || zd_err "launchd still lists $ZD_LABEL"
	fi
	if [ "$ZD_PRIOR_PLIST" = 1 ]; then
		cp -p -- "$ZD_TMP/prior.plist" "$ZD_PLIST" || zd_err "could not restore $ZD_PLIST"
	else
		rm -f -- "$ZD_PLIST"
	fi
	if [ "$ZD_PRIOR_OVERRIDE" = disabled ] && [ "$(zd_override "$ZD_LABEL")" != disabled ]; then
		launchctl disable "$ZD_DOMAIN/$ZD_LABEL" >/dev/null 2>&1 || zd_err "could not restore the disabled override"
	fi
	if [ "$ZD_PRIOR_LOADED" = 1 ] && [ "$ZD_PRIOR_PLIST" = 1 ] && [ "$ZD_PRIOR_OVERRIDE" != disabled ]; then
		out=$(launchctl bootstrap "$ZD_DOMAIN" "$ZD_PLIST" 2>&1) || zd_err "could not reload the previous agent: $out"
	fi
	zd_err "Zig Dock is now: $(zd_zig_state)"
}

zd_other_zig_note() {
	local pids keep=$1 pid others=
	pids=$(zd_pids_named zig-dock)
	for pid in $pids; do
		[ "$pid" = "$keep" ] || others="$others $pid"
	done
	[ -z "$others" ] || zd_say "note: unmanaged zig-dock processes (pids:$others) were not changed; close any foreground preview with Ctrl-C"
}

zd_zig_enable() {
	local owner old out
	if [ ! -f "$ZD_EXE" ] || [ ! -x "$ZD_EXE" ]; then
		zd_err "Zig Dock is not built: $ZD_EXE is missing or not executable; build the project first"
		return 1
	fi
	owner=$(zd_plist_owner)
	if [ "$owner" = foreign ]; then
		zd_err "$ZD_PLIST exists but is not a ZigDock agent; refusing to replace it"
		return 1
	fi
	zd_guard_zig_job || return 1
	if zd_zig_enabled; then
		zd_say "Zig Dock already enabled: running pid $(zd_svc_pid "$ZD_LABEL"), starts at login"
		return 0
	fi
	if [ "$owner" = ours ]; then
		old=$(zd_plist_program)
		[ "$old" = "$ZD_EXE" ] || zd_say "re-pointing the login agent from $old to $ZD_EXE"
	fi
	zd_zig_capture || {
		zd_err "cannot back up $ZD_PLIST; nothing changed"
		return 1
	}
	if ! zd_install_plist; then
		zd_err "nothing changed"
		return 1
	fi
	if [ "$(zd_override "$ZD_LABEL")" = disabled ]; then
		if ! out=$(launchctl enable "$ZD_DOMAIN/$ZD_LABEL" 2>&1); then
			zd_err "launchctl enable failed: $out"
			zd_zig_rollback
			return 1
		fi
	fi
	if zd_loaded "$ZD_LABEL" && [ "$ZD_PLIST_CHANGED" = 1 ]; then
		launchctl bootout "$ZD_DOMAIN/$ZD_LABEL" >/dev/null 2>&1
		if ! zd_wait_for "$ZD_WAIT" zd_unloaded "$ZD_LABEL"; then
			zd_err "could not unload the old agent to apply the new one"
			zd_zig_rollback
			return 1
		fi
	fi
	if zd_unloaded "$ZD_LABEL"; then
		out=$(launchctl bootstrap "$ZD_DOMAIN" "$ZD_PLIST" 2>&1)
		if zd_unloaded "$ZD_LABEL"; then
			zd_err "launchd refused to load $ZD_PLIST: $out"
			zd_err "if System Settings > General > Login Items blocks ZigDock in the background, allow it and retry"
			zd_zig_rollback
			return 1
		fi
	fi
	zd_wait_for 1 zd_running "$ZD_LABEL" || launchctl kickstart "$ZD_DOMAIN/$ZD_LABEL" >/dev/null 2>&1
	if ! zd_wait_for "$ZD_WAIT" zd_running "$ZD_LABEL"; then
		zd_err "Zig Dock did not start; see $ZD_LOG"
		zd_zig_rollback
		return 1
	fi
	old=$(zd_svc_pid "$ZD_LABEL")
	zd_settle
	if [ -z "$old" ] || [ "$(zd_svc_pid "$ZD_LABEL")" != "$old" ]; then
		zd_err "Zig Dock exited or restarted within ${ZD_SETTLE}s of launch; see $ZD_LOG"
		zd_zig_rollback
		return 1
	fi
	zd_say "Zig Dock enabled: running pid $old; starts at login via $ZD_PLIST"
	zd_other_zig_note "$old"
	return 0
}

zd_zig_disable() {
	local owner override out rc=0
	owner=$(zd_plist_owner)
	if [ "$owner" = foreign ]; then
		zd_err "$ZD_PLIST exists but is not a ZigDock agent; refusing to touch it"
		return 1
	fi
	zd_guard_zig_job || return 1
	# Only the companion installed at login follows the launcher's lifecycle.
	if zd_fullscreen_plist_ours "$ZD_FS_AGENT"; then zd_fullscreen_stop || return 1; fi
	override=$(zd_override "$ZD_LABEL")
	if [ "$owner" = absent ] && zd_unloaded "$ZD_LABEL" && [ "$override" = disabled ]; then
		zd_say "Zig Dock already disabled: stopped, does not start at login"
		zd_other_zig_note none
		return 0
	fi
	# The override alone already keeps launchd from starting the agent at login.
	if [ "$override" != disabled ]; then
		out=$(launchctl disable "$ZD_DOMAIN/$ZD_LABEL" 2>&1) || {
			zd_err "launchctl disable failed: $out"
			rc=1
		}
	fi
	if zd_loaded "$ZD_LABEL"; then
		out=$(launchctl bootout "$ZD_DOMAIN/$ZD_LABEL" 2>&1)
		if ! zd_wait_for "$ZD_WAIT" zd_unloaded "$ZD_LABEL"; then
			zd_err "launchd did not stop $ZD_LABEL: $out"
			rc=1
		fi
	fi
	if [ "$owner" = ours ] && zd_unloaded "$ZD_LABEL"; then
		rm -f -- "$ZD_PLIST" || rc=1
	fi
	if [ "$rc" -ne 0 ]; then
		zd_err "Zig Dock is now: $(zd_zig_state)"
		zd_err "retry scripts/zig-dock disable; manual equivalent: launchctl disable $ZD_DOMAIN/$ZD_LABEL; launchctl bootout $ZD_DOMAIN/$ZD_LABEL; rm \"$ZD_PLIST\""
		return 1
	fi
	zd_say "Zig Dock disabled: stopped, does not start at login"
	zd_other_zig_note none
	return 0
}

# ---- Zig Dock Cmd-Tab switcher ----------------------------------------------
# After installing (or failing to install) its Cmd-Tab hook, Zig Dock atomically
# writes one line, "<pid> ready" or "<pid> unavailable", to $ZD_SWITCHER. Only a
# marker naming the running agent's pid counts: a missing, malformed or other-pid
# marker means a launch in progress, an earlier process or a build without the switcher.

# zd_switcher_read PID: sets ZD_SW to ready, unavailable, stopped (no PID), missing,
# stale (marker for pid ZD_SW_PID) or invalid.
zd_switcher_read() {
	local line word modified started born
	ZD_SW_PID=
	if [ -z "$1" ]; then
		ZD_SW=stopped
		return 0
	fi
	if ! modified=$(stat -f '%m' "$ZD_SWITCHER" 2>/dev/null) || ! line=$(cat -- "$ZD_SWITCHER" 2>/dev/null); then
		ZD_SW=missing
		return 0
	fi
	ZD_SW_PID=${line%% *}
	word=${line#* }
	case $ZD_SW_PID:$word in
	*[!0-9]*:* | :* | *:*[!a-z]*) ZD_SW=invalid ;;
	"$1":ready)
		# A crash can leave a marker across logins, where a PID can be reused
		# even by an older executable that never writes this file.
		if started=$(LC_ALL=C TZ=UTC0 ps -p "$1" -o lstart= 2>/dev/null) &&
			born=$(LC_ALL=C TZ=UTC0 date -j -f '%a %b %e %T %Y ' "$started" '+%s' 2>/dev/null) &&
			[ "$modified" -ge "$born" ]; then ZD_SW=ready; else ZD_SW=expired; fi
		;;
	"$1":unavailable) ZD_SW=unavailable ;;
	*:ready | *:unavailable) ZD_SW=stale ;;
	*) ZD_SW=invalid ;;
	esac
	return 0
}

# True once the running agent has reported its hook either way; for zd_wait_for.
zd_switcher_reported() {
	zd_switcher_read "$(zd_svc_pid "$ZD_LABEL")"
	[ "$ZD_SW" = ready ] || [ "$ZD_SW" = unavailable ]
}

# zd_switcher_desc PID: one line for status output and errors.
zd_switcher_desc() {
	zd_switcher_read "$1"
	case $ZD_SW in
	ready) echo "ready (pid $1)" ;;
	unavailable) echo "unavailable: pid $1 could not claim Cmd-Tab; see $ZD_LOG" ;;
	stopped) echo "not running" ;;
	missing) echo "not reported: pid $1 has not written $ZD_SWITCHER (still starting, or a build without the switcher)" ;;
	stale) echo "not reported: $ZD_SWITCHER names pid $ZD_SW_PID, not the running pid $1 (left by an earlier process)" ;;
	expired) echo "not reported: cannot verify that pid $1 wrote a ready marker during its current lifetime" ;;
	*) echo "not reported: $ZD_SWITCHER is not \"<pid> ready\" or \"<pid> unavailable\"" ;;
	esac
}

# zd_switcher_fix PID: how to get from the current state to a ready switcher.
zd_switcher_fix() {
	zd_switcher_read "$1"
	case $ZD_SW in missing | stale | expired | invalid)
		zd_err "if this build predates the Cmd-Tab switcher, rebuild it with make first" ;;
	esac
	zd_err "check $ZD_LOG and close other apps or previews that own Cmd-Tab / Cmd-Shift-Tab."
	zd_err "If you need to override Apple's running switcher, you can allow $ZD_BUNDLE in System Settings > Privacy & Security > Accessibility."
	zd_err "Restart with launchctl kickstart -k $ZD_DOMAIN/$ZD_LABEL (scripts/zig-dock enable if stopped), then check scripts/zig-dock status."
}

# ---- Fullscreen companion (use-dock zig) or session preview (fullscreen start)

zd_fullscreen_plist_ours() {
	[ -f "$1" ] && [ ! -L "$1" ] &&
		[ "$(zd_plist_field "$1" Label)" = "$ZD_FS_LABEL" ] || return 1
	case $(zd_plist_field "$1" ProgramArguments.0) in
	/*/ZigDock.app/Contents/Helpers/zig-dock-fullscreen) return 0 ;;
	*) return 1 ;;
	esac
}

zd_guard_fullscreen() {
	local info path program
	info=$(launchctl print "$ZD_DOMAIN/$ZD_FS_LABEL" 2>/dev/null) || return 1
	path=$(printf '%s\n' "$info" | sed -n $'s/^\tpath = //p')
	program=$(printf '%s\n' "$info" | sed -n $'s/^\tprogram = //p')
	if { [ "$path" != "$ZD_FS_PLIST" ] && [ "$path" != "$ZD_FS_AGENT" ]; } ||
		! zd_fullscreen_plist_ours "$path" || [ "$program" != "$(zd_plist_field "$path" ProgramArguments.0)" ]; then
		zd_err "$ZD_FS_LABEL is not our fullscreen service; refusing to change it"
		return 1
	fi
	ZD_FS_LOADED=$path
	ZD_FS_PROGRAM=$program
}

zd_fullscreen_status() {
	local pid
	if zd_unloaded "$ZD_FS_LABEL"; then
		zd_say "Fullscreen: stopped"
		return 0
	fi
	zd_guard_fullscreen || return 1
	pid=$(zd_svc_pid "$ZD_FS_LABEL")
	if [ -n "$pid" ] && [ -x "$ZD_FS_EXE" ] && "$ZD_FS_EXE" status "$pid"; then
		if [ "$ZD_FS_LOADED" = "$ZD_FS_AGENT" ]; then
			zd_say "Fullscreen starts at login: $ZD_FS_PROGRAM"
		else
			zd_say "Fullscreen enabled for this session only"
		fi
		return 0
	fi
	zd_err "Fullscreen: unavailable ($(zd_svc_desc "$ZD_FS_LABEL"))"
	return 1
}

# The shared script lock covers handoff of the endpoint and both plists.
zd_fullscreen_start() {
	local plist=$ZD_FS_PLIST tmp exe out
	if [ "$(zd_override "$ZD_APPLE_LABEL")" != disabled ] || ! zd_apple_stopped; then
		zd_err "Apple's Dock must be disabled and unloaded first; no services changed"
		return 1
	fi
	[ -x "$ZD_FS_EXE" ] || { zd_err "build ZigDock with make first"; return 1; }
	if [ "$1" = login ] || zd_fullscreen_plist_ours "$ZD_FS_AGENT"; then plist=$ZD_FS_AGENT; fi
	if [ -e "$plist" ] || [ -L "$plist" ]; then
		zd_fullscreen_plist_ours "$plist" || { zd_err "refusing to replace $plist"; return 1; }
	fi
	if zd_loaded "$ZD_FS_LABEL"; then
		zd_guard_fullscreen || return 1
		if [ "$1" = session ] || { [ "$ZD_FS_LOADED" = "$plist" ] && [ "$ZD_FS_PROGRAM" = "$ZD_FS_EXE" ]; }; then
			zd_fullscreen_status
			return
		fi
		# Promoting a preview or switching checkouts must never strand a window.
		zd_fullscreen_stop || return 1
	fi
	out=$(launchctl print "$ZD_DOMAIN" 2>/dev/null) || { zd_err "cannot inspect the GUI session"; return 1; }
	case $out in *com.apple.dock.fullscreen*) zd_err "fullscreen endpoint is already registered"; return 1 ;; esac
	case $ZD_FS_EXE in *[[:cntrl:]]*) zd_err "invalid bundle path"; return 1 ;; esac
	zd_tmp
	tmp=$ZD_TMP/$ZD_FS_LABEL.plist
	exe=$(zd_xml_escape "$ZD_FS_EXE") || return 1
	cat >"$tmp" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>Label</key><string>$ZD_FS_LABEL</string>
	<key>AssociatedBundleIdentifiers</key><array><string>$ZD_BUNDLE_ID</string></array>
	<key>ProgramArguments</key><array><string>$exe</string></array>
	<key>LimitLoadToSessionType</key><string>Aqua</string>
	<key>ProcessType</key><string>Interactive</string>
	<key>MachServices</key><dict><key>com.apple.dock.fullscreen</key><true/></dict>
	<key>RunAtLoad</key><true/>
</dict></plist>
EOF
	[ "$(zd_plist_field "$tmp" ProgramArguments.0)" = "$ZD_FS_EXE" ] || { zd_err "invalid service plist"; return 1; }
	mv -f -- "$tmp" "$plist" || return 1
	if ! out=$(launchctl bootstrap "$ZD_DOMAIN" "$plist" 2>&1); then
		zd_unloaded "$ZD_FS_LABEL" && rm -f -- "$plist"
		zd_err "macOS refused fullscreen registration: $out"
		return 1
	fi
	if ! zd_wait_for "$ZD_WAIT" zd_running "$ZD_FS_LABEL" || ! zd_apple_stopped || ! zd_fullscreen_status; then
		zd_fullscreen_stop rollback || zd_err "could not unload $ZD_FS_LABEL; retry scripts/fullscreen stop"
		zd_err "fullscreen startup failed; this service requires macOS 14 and a free endpoint"
		return 1
	fi
}

zd_fullscreen_stop() {
	local pid out rc plist
	if zd_loaded "$ZD_FS_LABEL"; then
		zd_guard_fullscreen || return 1
		pid=$(zd_svc_pid "$ZD_FS_LABEL")
		if [ -n "$pid" ]; then
			rc=1
			if [ -x "$ZD_FS_EXE" ]; then
				"$ZD_FS_EXE" drain "$pid"
				rc=$?
			fi
			if [ "$rc" = 75 ]; then
				zd_err "exit fullscreen windows and allow the exit animation to finish before stopping"
				return 1
			elif [ "$rc" != 0 ] && [ "${1:-}" != rollback ]; then
				zd_err "cannot verify that fullscreen is idle; rebuild the helper or see README recovery"
				return 1
			fi
		fi
		out=$(launchctl bootout "$ZD_DOMAIN/$ZD_FS_LABEL" 2>&1)
		if ! zd_wait_for "$ZD_WAIT" zd_unloaded "$ZD_FS_LABEL"; then
			zd_err "could not stop $ZD_FS_LABEL: $out"
			return 1
		fi
	fi
	for plist in "$ZD_FS_AGENT" "$ZD_FS_PLIST"; do
		if zd_fullscreen_plist_ours "$plist"; then rm -f -- "$plist" || return 1; fi
	done
	return 0
}

# ---- Apple Dock service -----------------------------------------------------

zd_apple_stopped() { zd_unloaded "$ZD_APPLE_LABEL" && [ -z "$(zd_pids_named Dock)" ]; }

zd_apple_state() {
	local override
	override=$(zd_override "$ZD_APPLE_LABEL")
	if [ "$override" = disabled ] && zd_apple_stopped; then
		echo "disabled (booted out, does not start at login)"
	elif [ "$override" != disabled ] && zd_running "$ZD_APPLE_LABEL"; then
		echo "enabled (running pid $(zd_svc_pid "$ZD_APPLE_LABEL"))"
	else
		echo "partial (override: $override, launchd: $(zd_svc_desc "$ZD_APPLE_LABEL"), Dock processes: $(zd_pids_named Dock))"
	fi
}

# Loads (if needed) and starts the Apple Dock service; launchd may refuse either step.
zd_apple_start() {
	local out
	if zd_unloaded "$ZD_APPLE_LABEL"; then
		out=$(launchctl bootstrap "$ZD_DOMAIN" "$ZD_APPLE_PLIST" 2>&1)
		if zd_unloaded "$ZD_APPLE_LABEL"; then
			zd_err "launchd refused to load $ZD_APPLE_PLIST: $out"
			return 1
		fi
	fi
	# The Dock normally starts on demand within a moment; kickstart once if it does not.
	if ! zd_wait_for 2 zd_running "$ZD_APPLE_LABEL"; then
		out=$(launchctl kickstart "$ZD_DOMAIN/$ZD_APPLE_LABEL" 2>&1) || zd_err "launchctl kickstart: $out"
	fi
	zd_wait_for "$ZD_WAIT" zd_running "$ZD_APPLE_LABEL"
}

zd_apple_recovery_hint() {
	zd_err "recovery: run scripts/apple-dock enable, or log out and back in once its override shows enabled"
	zd_err "manual equivalent: launchctl enable $ZD_DOMAIN/$ZD_APPLE_LABEL; launchctl bootstrap $ZD_DOMAIN $ZD_APPLE_PLIST"
}

# Puts the override back and makes sure the Dock runs again.
zd_apple_rollback() {
	local prior=$1 out
	zd_err "rolling the Apple Dock back"
	if [ "$prior" != disabled ] && [ "$(zd_override "$ZD_APPLE_LABEL")" = disabled ]; then
		out=$(launchctl enable "$ZD_DOMAIN/$ZD_APPLE_LABEL" 2>&1) || zd_err "launchctl enable failed: $out"
	fi
	if [ "$prior" != disabled ]; then
		zd_apple_start || zd_apple_recovery_hint
	fi
	zd_err "Apple Dock is now: $(zd_apple_state)"
}

zd_apple_disable() {
	local prior out rc
	prior=$(zd_override "$ZD_APPLE_LABEL")
	if [ "$prior" = disabled ] && zd_apple_stopped; then
		zd_say "Apple Dock already disabled: booted out, does not start at login"
		return 0
	fi
	if [ "$prior" = unknown ]; then
		zd_err "cannot read launchd overrides for $ZD_DOMAIN; nothing changed"
		return 1
	fi
	# Persist the override first so neither demand nor KeepAlive can bring it back.
	if [ "$prior" != disabled ]; then
		if ! out=$(launchctl disable "$ZD_DOMAIN/$ZD_APPLE_LABEL" 2>&1); then
			zd_err "macOS refused to disable $ZD_APPLE_LABEL: $out"
			zd_err "nothing changed; the Apple Dock is still: $(zd_apple_state)"
			return 1
		fi
		if [ "$(zd_override "$ZD_APPLE_LABEL")" != disabled ]; then
			zd_err "launchctl disable reported success but the override is not recorded"
			zd_apple_rollback "$prior"
			return 1
		fi
	fi
	if zd_loaded "$ZD_APPLE_LABEL"; then
		out=$(launchctl bootout "$ZD_DOMAIN/$ZD_APPLE_LABEL" 2>&1)
		rc=$?
		if ! zd_wait_for "$ZD_WAIT" zd_apple_stopped; then
			if zd_loaded "$ZD_APPLE_LABEL" && [ "$rc" -ne 0 ]; then
				zd_err "macOS refused to boot out $ZD_APPLE_LABEL (launchctl exit $rc): $out"
			elif zd_loaded "$ZD_APPLE_LABEL"; then
				zd_err "launchctl bootout reported success, but $ZD_APPLE_LABEL is still loaded"
			else
				zd_err "the Apple Dock service unloaded but a Dock process is still running: $(zd_pids_named Dock)"
			fi
			zd_apple_rollback "$prior"
			return 1
		fi
	fi
	zd_settle
	if ! zd_apple_stopped; then
		zd_err "the Apple Dock came back within ${ZD_SETTLE}s; macOS restarts it automatically"
		zd_apple_rollback "$prior"
		return 1
	fi
	zd_say "Apple Dock disabled: booted out and verified stopped for ${ZD_SETTLE}s; the launchd override keeps it off at login"
	zd_say "the Dock-hosted Mission Control, Spaces switching, Launchpad, hot corners and Apple's Cmd-Tab switcher stay off until scripts/apple-dock enable; apps and their windows keep running"
	return 0
}

zd_apple_enable() {
	local override out
	override=$(zd_override "$ZD_APPLE_LABEL")
	if [ "$override" = unknown ]; then
		zd_err "cannot verify the Apple Dock's login override; leaving both services alone"
		return 1
	fi
	# Release the shared fullscreen endpoint before Apple tries to register it.
	zd_fullscreen_stop || return 1
	if [ "$override" != disabled ] && zd_running "$ZD_APPLE_LABEL"; then
		zd_say "Apple Dock already enabled: running pid $(zd_svc_pid "$ZD_APPLE_LABEL")"
		return 0
	fi
	if [ "$override" = disabled ]; then
		if ! out=$(launchctl enable "$ZD_DOMAIN/$ZD_APPLE_LABEL" 2>&1) ||
			[ "$(zd_override "$ZD_APPLE_LABEL")" = disabled ]; then
			zd_err "could not clear the disabled override for $ZD_APPLE_LABEL: $out"
			zd_apple_recovery_hint
			return 1
		fi
	fi
	if ! zd_apple_start; then
		zd_err "the override is cleared, so the Apple Dock starts at the next login, but it is not running now"
		zd_apple_recovery_hint
		return 1
	fi
	zd_say "Apple Dock enabled: running pid $(zd_svc_pid "$ZD_APPLE_LABEL")"
	return 0
}

# Also used during an installer upgrade: never take away the current
# launcher before Apple has reclaimed its job and the fullscreen endpoint.
zd_restore_apple() {
	zd_apple_enable || { zd_err "the Apple Dock is not usable yet; leaving Zig Dock in place"; return 1; }
	if zd_hidden_active; then
		zd_snapshot_restore reload || { zd_err "could not restore the saved Apple Dock preferences"; return 1; }
	fi
	zd_zig_disable || { zd_err "the Apple Dock is back, but Zig Dock could not be fully disabled"; return 1; }
	zd_say "the Apple Dock is the dock; Zig Dock is disabled"
}

# Restarts a running Apple Dock once so it rereads its preferences.
zd_apple_reload_prefs() {
	local old out
	old=$(zd_svc_pid "$ZD_APPLE_LABEL")
	[ -n "$old" ] || return 0
	out=$(killall -u "$ZD_USER" Dock 2>&1) || {
		zd_err "could not restart the Apple Dock to apply its preferences: $out"
		return 1
	}
	zd_wait_for "$ZD_WAIT" zd_pid_changed "$ZD_APPLE_LABEL" "$old" && return 0
	out=$(launchctl kickstart "$ZD_DOMAIN/$ZD_APPLE_LABEL" 2>&1) || zd_err "launchctl kickstart: $out"
	zd_wait_for "$ZD_WAIT" zd_pid_changed "$ZD_APPLE_LABEL" "$old" && return 0
	zd_err "the Apple Dock did not come back after the restart"
	zd_apple_recovery_hint
	return 1
}

zd_pid_changed() {
	local pid
	pid=$(zd_svc_pid "$1")
	[ -n "$pid" ] && [ "$pid" != "$2" ]
}

# ---- Apple Dock preferences (zig-hidden mode) ------------------------------

# zd_pref_read KEY: sets ZD_PT (absent|boolean|float|integer|string) and ZD_PV.
zd_pref_read() {
	local out
	ZD_PT=
	ZD_PV=
	if ! out=$(defaults read-type "$ZD_PREFS" "$1" 2>&1); then
		case $out in *"does not exist"*)
			ZD_PT=absent
			return 0 ;;
		esac
		zd_err "cannot read $ZD_PREFS $1: $out"
		return 1
	fi
	case $out in
	*"Type is boolean") ZD_PT=boolean ;;
	*"Type is float") ZD_PT=float ;;
	*"Type is integer") ZD_PT=integer ;;
	*"Type is string") ZD_PT=string ;;
	*)
		zd_err "$ZD_PREFS $1 has an unsupported type ($out); not touching it"
		return 1
		;;
	esac
	# The suffix prevents shell command substitution from stripping newlines
	# that belong to a string preference; remove only defaults' record terminator.
	ZD_PV=$(defaults read "$ZD_PREFS" "$1" && printf '.') || return 1
	ZD_PV=${ZD_PV%.}
	ZD_PV=${ZD_PV%$'\n'}
}

zd_pref_write() {
	local key=$1 ptype=$2 value=$3 flag out
	case $ptype in
	absent)
		out=$(defaults delete "$ZD_PREFS" "$key" 2>&1) && return 0
		case $out in *"does not exist"*) return 0 ;; esac
		zd_err "cannot delete $ZD_PREFS $key: $out"
		return 1
		;;
	boolean)
		flag=-bool
		case $value in 1 | true | TRUE | YES | yes) value=true ;; *) value=false ;; esac
		;;
	float) flag=-float ;;
	integer) flag=-int ;;
	string) flag=-string ;;
	*)
		zd_err "unknown preference type $ptype for $key"
		return 1
		;;
	esac
	out=$(defaults write "$ZD_PREFS" "$key" "$flag" "$value" 2>&1) && return 0
	zd_err "cannot write $ZD_PREFS $key: $out"
	return 1
}

# zd_pref_is KEY TYPE VALUE: true when the current value matches (numbers compared numerically).
zd_pref_is() {
	zd_pref_read "$1" || return 1
	[ "$ZD_PT" = "$2" ] || return 1
	case $2 in
	absent) return 0 ;;
	boolean | float | integer) awk -v a="$ZD_PV" -v b="$3" 'BEGIN { exit !(a + 0 == b + 0) }' ;;
	*) [ "$ZD_PV" = "$3" ] ;;
	esac
}

zd_hidden_active() { [ -d "$ZD_SNAPSHOT" ]; }

# Saves the original type/value (or absence) of each touched key once; later calls
# keep the first snapshot so repeated zig-hidden runs never lose the originals.
zd_snapshot_take() {
	local tmp key
	ZD_SNAP_NEW=0
	zd_hidden_active && return 0
	(umask 077 && mkdir -p -- "$ZD_STATE_DIR") || {
		zd_err "cannot create $ZD_STATE_DIR"
		return 1
	}
	tmp=$(mktemp -d "$ZD_STATE_DIR/.apple-prefs.XXXXXX") || return 1
	printf '%s' "$ZD_PREFS" >"$tmp/domain" || { rm -rf -- "$tmp"; return 1; }
	for key in $ZD_PREF_KEYS; do
		if ! zd_pref_read "$key"; then
			rm -rf -- "$tmp"
			return 1
		fi
		if ! { printf '%s' "$ZD_PT" >"$tmp/$key.type" && printf '%s' "$ZD_PV" >"$tmp/$key.value"; }; then
			rm -rf -- "$tmp"
			return 1
		fi
	done
	mv -- "$tmp" "$ZD_SNAPSHOT" || {
		rm -rf -- "$tmp"
		return 1
	}
	ZD_SNAP_NEW=1
}

# Writes the snapshot back and deletes it once every key reads back as saved.
zd_snapshot_restore() {
	local key ptype value domain rc=0
	zd_hidden_active || return 0
	domain=$(cat -- "$ZD_SNAPSHOT/domain" 2>/dev/null) || domain=
	if [ "$domain" != "$ZD_PREFS" ]; then
		zd_err "$ZD_SNAPSHOT was saved for preference domain '$domain', not '$ZD_PREFS'; leaving it"
		return 1
	fi
	for key in $ZD_PREF_KEYS; do
		if ! ptype=$(cat -- "$ZD_SNAPSHOT/$key.type" 2>/dev/null) ||
			! value=$(cat -- "$ZD_SNAPSHOT/$key.value" && printf '.'); then
			zd_err "$ZD_SNAPSHOT is incomplete ($key); leaving it"
			rc=1
			continue
		fi
		value=${value%.}
		if ! zd_pref_write "$key" "$ptype" "$value" || ! zd_pref_is "$key" "$ptype" "$value"; then
			zd_err "could not restore $ZD_PREFS $key to its saved $ptype value"
			rc=1
		fi
	done
	if [ "$rc" -ne 0 ]; then
		zd_err "original values stay in $ZD_SNAPSHOT; rerun scripts/use-dock apple to retry"
		return 1
	fi
	if [ "${1:-}" = reload ] && ! zd_apple_reload_prefs; then
		zd_err "original values remain in $ZD_SNAPSHOT; rerun scripts/use-dock apple"
		return 1
	fi
	rm -rf -- "$ZD_SNAPSHOT"
	zd_say "restored the Apple Dock's original $ZD_PREF_KEYS preferences"
}

# Autohides the Apple Dock with a reveal delay. Sets ZD_PREFS_CHANGED.
zd_hidden_apply() {
	local delay=$1
	ZD_PREFS_CHANGED=0
	zd_snapshot_take || {
		zd_err "could not save the current Apple Dock preferences; nothing changed"
		return 1
	}
	if ! zd_pref_is autohide boolean 1; then
		zd_pref_write autohide boolean 1 && zd_pref_is autohide boolean 1 || {
			zd_hidden_undo
			return 1
		}
		ZD_PREFS_CHANGED=1
	fi
	if ! zd_pref_is autohide-delay float "$delay"; then
		zd_pref_write autohide-delay float "$delay" && zd_pref_is autohide-delay float "$delay" || {
			zd_hidden_undo
			return 1
		}
		ZD_PREFS_CHANGED=1
	fi
	return 0
}

zd_hidden_undo() {
	zd_err "could not set the Apple Dock's autohide preferences"
	if [ "$ZD_SNAP_NEW" = 1 ]; then
		zd_snapshot_restore || true
	else
		zd_err "earlier zig-hidden originals remain in $ZD_SNAPSHOT"
	fi
}
