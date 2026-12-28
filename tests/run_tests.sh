#!/usr/bin/env bash
# Functional test runner for https-dns-proxy init script.
#
# Tests helper functions, validation logic, dnsmasq integration,
# and UCI migration by mocking OpenWrt's rc.common framework.
#
# Usage: cd source.mossdef.org/https-dns-proxy && bash tests/run_tests.sh

set -o pipefail

line='........................................'
n_tests=0
n_fails=0

pass() {
	printf "  PASS: %s\n" "$1"
}
fail() {
	printf "  FAIL: %s (expected: '%s', got: '%s')\n" "$1" "$2" "$3"
	n_fails=$((n_fails + 1))
}
assert_rc() {
	local desc="$1" expect="$2" actual="$3"
	n_tests=$((n_tests + 1))
	if [ "$expect" -eq "$actual" ]; then
		pass "$desc"
	else
		fail "$desc" "$expect" "$actual"
	fi
}
assert_eq() {
	local desc="$1" expect="$2" actual="$3"
	n_tests=$((n_tests + 1))
	if [ "$expect" = "$actual" ]; then
		pass "$desc"
	else
		fail "$desc" "$expect" "$actual"
	fi
}

# ── Mock OpenWrt rc.common framework ─────────────────────────────────

TESTDIR="/tmp/hdp_test.$$"
mkdir -p "$TESTDIR/config" "$TESTDIR/proc"
trap "rm -rf '$TESTDIR'" EXIT

# Provide empty stubs for procd/rc.common functions that the script
# calls at source time or that we don't need during unit tests
extra_command() { :; }
rc_procd() { :; }
service_started() { :; }
service_stopped() { :; }
procd_open_instance() { :; }
procd_set_param() { :; }
procd_close_instance() { :; }
procd_open_data() { :; }
procd_close_data() { :; }
procd_add_mdns_service() { :; }
procd_add_interface_trigger() { :; }
procd_add_raw_trigger() { :; }
procd_add_config_trigger() { :; }
procd_set_config_changed() { :; }
json_add_object() { :; }
json_add_string() { :; }
json_add_int() { :; }
json_add_boolean() { :; }
json_add_array() { :; }
json_close_object() { :; }
json_close_array() { :; }

# ── Mock UCI backend ────────────────────────────────────────────────
# Stores config in flat files under $TESTDIR/config/

__uci_store="$TESTDIR/config"

_uci_file() { echo "$__uci_store/${1}__${2}__${3}"; }

# Resolve uci's "@type[index]" section reference to a section name.
_uci_resolve_section() {
	local pkg="$1" sec="$2" type index n name f
	case "$sec" in
		@*\[*\])
			type="${sec#@}"
			index="${type##*\[}"
			type="${type%\[*}"
			index="${index%\]}"
			n=0
			for f in $(find "$__uci_store" -maxdepth 1 -name "${pkg}__*__.type" 2>/dev/null | sort); do
				[ -f "$f" ] || continue
				[ "$(cat "$f")" = "$type" ] || continue
				if [ "$n" = "$index" ]; then
					name="${f#$__uci_store/${pkg}__}"
					echo "${name%%__*}"
					return 0
				fi
				n=$((n + 1))
			done
			return 1
		;;
	esac
	echo "$sec"
}

uci_get() {
	local pkg="$1" sec="$2" opt="$3" def="$4"
	local f
	sec="$(_uci_resolve_section "$pkg" "$sec")" || return 1
	if [ -z "$opt" ]; then
		# No option → return section type (OpenWrt convention)
		f="$(_uci_file "$pkg" "$sec" ".type")"
	else
		f="$(_uci_file "$pkg" "$sec" "$opt")"
	fi
	if [ -f "$f" ]; then
		cat "$f"
	else
		[ -n "$def" ] && echo "$def"
	fi
}

uci_set() {
	local pkg="$1" sec="$2" opt="$3" val="$4"
	local f
	if [ -n "$opt" ]; then
		f="$(_uci_file "$pkg" "$sec" "$opt")"
	else
		f="$(_uci_file "$pkg" "$sec" ".type")"
		val="$opt"
	fi
	printf '%s' "$val" > "$f"
}

uci_add_list() {
	local pkg="$1" sec="$2" opt="$3" val="$4"
	local f
	sec="$(_uci_resolve_section "$pkg" "$sec")" || return 1
	f="$(_uci_file "$pkg" "$sec" "$opt")"
	if [ -s "$f" ]; then
		printf '%s' "$(cat "$f") $val" > "$f"
	else
		printf '%s' "$val" > "$f"
	fi
}

uci_remove_list() {
	local pkg="$1" sec="$2" opt="$3" val="$4"
	local f
	sec="$(_uci_resolve_section "$pkg" "$sec")" || return 1
	f="$(_uci_file "$pkg" "$sec" "$opt")"
	[ -f "$f" ] || return 0
	local cur new="" i
	cur="$(cat "$f")"
	for i in $cur; do
		[ "$i" = "$val" ] && continue
		new="${new:+$new }$i"
	done
	printf '%s' "$new" > "$f"
}

uci_remove() {
	local pkg="$1" sec="$2" opt="$3"
	sec="$(_uci_resolve_section "$pkg" "$sec")" || return 1
	if [ -n "$opt" ]; then
		rm -f "$(_uci_file "$pkg" "$sec" "$opt")"
	else
		rm -f "$__uci_store/${pkg}__${sec}__"*
	fi
}

__uci_commit_log="$TESTDIR/uci_commit.log"
: > "$__uci_commit_log"
uci_commit() { printf '%s\n' "$*" >> "$__uci_commit_log"; return 0; }

# config_load / config_get / config_get_bool / config_foreach
# Simplified mocks that delegate to uci_get

config_load() { __cfg_package="$1"; }

config_get() {
	local var="$1" sec="$2" opt="$3" def="$4"
	local val
	val="$(uci_get "$__cfg_package" "$sec" "$opt" "$def")"
	eval "$var=\"\$val\""
}

config_get_bool() {
	local var="$1" sec="$2" opt="$3" def="$4"
	local val
	val="$(uci_get "$__cfg_package" "$sec" "$opt" "$def")"
	eval "$var=\"\$val\""
}

# config_foreach: iterate named sections of a given type
# We track sections via .type marker files
__cfg_sections=""
config_foreach() {
	local callback="$1" type="$2"
	shift 2
	local sec
	for f in "$__uci_store/${__cfg_package}__"*__".type"; do
		[ -f "$f" ] || continue
		if [ "$(cat "$f")" = "$type" ]; then
			sec="${f#$__uci_store/${__cfg_package}__}"
			sec="${sec%%__*}"
			"$callback" "$sec" "$@"
		fi
	done
}

# ── Mock network/system commands ─────────────────────────────────────

logger() { :; }

# Override ubus to return nothing (init script defines its own wrapper)
__UBUS_BIN="true"

# Mock `nft`: track invocations and return success by default. Tests can
# override __nft_rc to simulate failure.
__nft_calls_file="$TESTDIR/nft_calls"
__nft_rc=0
: > "$__nft_calls_file"
nft() {
	printf '%s\n' "$*" >> "$__nft_calls_file"
	return "$__nft_rc"
}

# ── Source the init script (skip the shebang line) ──────────────────
#
# Patch the readonly NOTRACK_NFT_FILE path so tests can write under
# $TESTDIR instead of /usr/share/nftables.d/ruleset-post/.

INIT_SCRIPT="./files/etc/init.d/https-dns-proxy"
if [ ! -f "$INIT_SCRIPT" ]; then
	echo "ERROR: Cannot find $INIT_SCRIPT. Run from the https-dns-proxy package root."
	exit 1
fi

PATCHED_INIT="$TESTDIR/https-dns-proxy.patched"
NOTRACK_TEST_FILE="$TESTDIR/usr/share/nftables.d/ruleset-post/20-https-dns-proxy-notrack.nft"
sed "s|^readonly NOTRACK_NFT_FILE=.*|readonly NOTRACK_NFT_FILE='$NOTRACK_TEST_FILE'|" \
	"$INIT_SCRIPT" > "$PATCHED_INIT"

# Source all functions. The #!/bin/sh /etc/rc.common line is harmless
# when we've already defined the framework stubs above.
# shellcheck disable=SC1090
. "$PATCHED_INIT"

###############################################################################
#                            TEST CATEGORIES                                  #
###############################################################################

printf "\n##\n## 01: Validation helper functions\n##\n\n"

# ── is_ipv4 ──

is_ipv4 "1.2.3.4"; assert_rc "is_ipv4 '1.2.3.4' → 0" 0 $?
is_ipv4 "192.168.1.1"; assert_rc "is_ipv4 '192.168.1.1' → 0" 0 $?
is_ipv4 "255.255.255.255"; assert_rc "is_ipv4 '255.255.255.255' → 0" 0 $?
is_ipv4 "0.0.0.0"; assert_rc "is_ipv4 '0.0.0.0' → 0" 0 $?
is_ipv4 "1.2.3"; assert_rc "is_ipv4 '1.2.3' (incomplete) → 1" 1 $?
is_ipv4 "abc.def.ghi.jkl"; assert_rc "is_ipv4 'abc.def.ghi.jkl' → 1" 1 $?
is_ipv4 "::1"; assert_rc "is_ipv4 '::1' (IPv6) → 1" 1 $?
is_ipv4 ""; assert_rc "is_ipv4 '' (empty) → 1" 1 $?
is_ipv4 "1.2.3.4.5"; assert_rc "is_ipv4 '1.2.3.4.5' (too many octets) → 1" 1 $?

# ── is_ipv6 ──

is_ipv6 "2606:4700:4700::1111"; assert_rc "is_ipv6 '2606:4700:4700::1111' → 0" 0 $?
is_ipv6 "::1"; assert_rc "is_ipv6 '::1' → 0" 0 $?
is_ipv6 "fe80::1"; assert_rc "is_ipv6 'fe80::1' → 0" 0 $?
is_ipv6 "1.2.3.4"; assert_rc "is_ipv6 '1.2.3.4' (IPv4) → 1" 1 $?
is_ipv6 "hello"; assert_rc "is_ipv6 'hello' (no colon) → 1" 1 $?
is_ipv6 ""; assert_rc "is_ipv6 '' (empty) → 1" 1 $?
# MAC addresses also contain colons — is_ipv6 must reject them
is_ipv6 "AA:BB:CC:DD:EE:FF"; assert_rc "is_ipv6 'AA:BB:CC:DD:EE:FF' (MAC) → 1" 1 $?

# ── is_mac_address ──

is_mac_address "AA:BB:CC:DD:EE:FF"; assert_rc "is_mac_address 'AA:BB:CC:DD:EE:FF' → 0" 0 $?
is_mac_address "00:11:22:33:44:55"; assert_rc "is_mac_address '00:11:22:33:44:55' → 0" 0 $?
is_mac_address "aa:bb:cc:dd:ee:ff"; assert_rc "is_mac_address lowercase → 1" 1 $?
is_mac_address "1.2.3.4"; assert_rc "is_mac_address '1.2.3.4' (IPv4) → 1" 1 $?
is_mac_address "AABBCCDDEEFF"; assert_rc "is_mac_address no separators → 1" 1 $?
is_mac_address ""; assert_rc "is_mac_address '' (empty) → 1" 1 $?

# ── is_integer ──

is_integer "1"; assert_rc "is_integer '1' → 0" 0 $?
is_integer "53"; assert_rc "is_integer '53' → 0" 0 $?
is_integer "5053"; assert_rc "is_integer '5053' → 0" 0 $?
is_integer "65535"; assert_rc "is_integer '65535' → 0" 0 $?
is_integer "0"; assert_rc "is_integer '0' (below range) → 1" 1 $?
is_integer "65536"; assert_rc "is_integer '65536' (above range) → 1" 1 $?
is_integer "abc"; assert_rc "is_integer 'abc' → 1" 1 $?
is_integer ""; assert_rc "is_integer '' (empty) → 1" 1 $?
is_integer "12abc"; assert_rc "is_integer '12abc' (mixed) → 1" 1 $?
is_integer "-1"; assert_rc "is_integer '-1' (negative) → 1" 1 $?

# ── is_alnum ──

is_alnum "hello"; assert_rc "is_alnum 'hello' → 0" 0 $?
is_alnum "test_123"; assert_rc "is_alnum 'test_123' → 0" 0 $?
is_alnum "with space"; assert_rc "is_alnum 'with space' → 0" 0 $?
is_alnum "with@at"; assert_rc "is_alnum 'with@at' → 0" 0 $?
is_alnum ""; assert_rc "is_alnum '' (empty) → 1" 1 $?
is_alnum "no/slash"; assert_rc "is_alnum 'no/slash' → 1" 1 $?
is_alnum "no;semi"; assert_rc "is_alnum 'no;semi' → 1" 1 $?

# ── str_contains ──

str_contains "hello world" "world"; assert_rc "str_contains 'hello world' 'world' → 0" 0 $?
str_contains "hello world" "xyz"; assert_rc "str_contains 'hello world' 'xyz' → 1" 1 $?
str_contains "abc:def" ":"; assert_rc "str_contains 'abc:def' ':' → 0" 0 $?

# ── str_contains_word ──

str_contains_word "53 853 5353" "53"; assert_rc "str_contains_word finds exact word '53' → 0" 0 $?
str_contains_word "53 853 5353" "853"; assert_rc "str_contains_word finds exact word '853' → 0" 0 $?
str_contains_word "53 853 5353" "35"; assert_rc "str_contains_word rejects non-word '35' → 1" 1 $?

# ── version ──

actual_ver="$(version)"
assert_eq "version returns PKG_VERSION" "dev-test" "$actual_ver"

printf "\n##\n## 02: UCI helper functions\n##\n\n"

# ── uci_add_list_if_new ──

# Reset state
rm -f "$__uci_store"/*

uci_add_list_if_new "dhcp" "cfg01" "server" "127.0.0.1#5053"
val="$(uci_get "dhcp" "cfg01" "server")"
assert_eq "uci_add_list_if_new adds first value" "127.0.0.1#5053" "$val"

uci_add_list_if_new "dhcp" "cfg01" "server" "127.0.0.1#5054"
val="$(uci_get "dhcp" "cfg01" "server")"
assert_eq "uci_add_list_if_new adds second value" "127.0.0.1#5053 127.0.0.1#5054" "$val"

uci_add_list_if_new "dhcp" "cfg01" "server" "127.0.0.1#5053"
val="$(uci_get "dhcp" "cfg01" "server")"
assert_eq "uci_add_list_if_new skips duplicate" "127.0.0.1#5053 127.0.0.1#5054" "$val"

# ── uci_add_list_if_new with missing params ──

uci_add_list_if_new "" "cfg01" "server" "val"
assert_rc "uci_add_list_if_new rejects empty PACKAGE" 1 $?

uci_add_list_if_new "pkg" "" "server" "val"
assert_rc "uci_add_list_if_new rejects empty CONFIG" 1 $?

uci_add_list_if_new "pkg" "cfg" "" "val"
assert_rc "uci_add_list_if_new rejects empty OPTION" 1 $?

uci_add_list_if_new "pkg" "cfg" "opt" ""
assert_rc "uci_add_list_if_new rejects empty VALUE" 1 $?

printf "\n##\n## 03: dnsmasq_doh_server function\n##\n\n"

# Reset state
rm -f "$__uci_store"/*
__cfg_package="dhcp"

# Set up a dnsmasq section
uci_set "dhcp" "cfg01" ".type" "dnsmasq"

# ── add mode: basic DoH server entry ──

canaryDomains=""
force_dns=""
dnsmasq_doh_server "cfg01" "add" "127.0.0.1" "5053"

val="$(uci_get "dhcp" "cfg01" "server")"
assert_eq "doh_server add: server list contains 127.0.0.1#5053" "127.0.0.1#5053" "$val"

val="$(uci_get "dhcp" "cfg01" "doh_server")"
assert_eq "doh_server add: doh_server list contains 127.0.0.1#5053" "127.0.0.1#5053" "$val"

# ── add mode: second instance ──

dnsmasq_doh_server "cfg01" "add" "127.0.0.1" "5054"

val="$(uci_get "dhcp" "cfg01" "server")"
assert_eq "doh_server add: server list has both" "127.0.0.1#5053 127.0.0.1#5054" "$val"

# ── add mode: with canary domains ──

rm -f "$__uci_store"/*
uci_set "dhcp" "cfg02" ".type" "dnsmasq"
force_dns="1"
canaryDomains="mask.icloud.com mask-h2.icloud.com use-application-dns.net"
dnsmasq_doh_server "cfg02" "add" "127.0.0.1" "5053"

val="$(uci_get "dhcp" "cfg02" "server")"
echo "$val" | grep -q "/mask.icloud.com/"
assert_rc "doh_server add with canary: iCloud canary in server list" 0 $?
echo "$val" | grep -q "/use-application-dns.net/"
assert_rc "doh_server add with canary: Mozilla canary in server list" 0 $?
echo "$val" | grep -q "127.0.0.1#5053"
assert_rc "doh_server add with canary: DoH server in server list" 0 $?
val="$(uci_get "dhcp" "cfg02" "doh_server")"
echo "$val" | grep -q "/mask.icloud.com/"
assert_rc "doh_server add with canary: iCloud canary tracked in doh_server" 0 $?

# ── add mode: address normalization ──

rm -f "$__uci_store"/*
uci_set "dhcp" "cfg03" ".type" "dnsmasq"
force_dns=""
canaryDomains=""
dnsmasq_doh_server "cfg03" "add" "0.0.0.0" "5053"

val="$(uci_get "dhcp" "cfg03" "server")"
assert_eq "doh_server add: 0.0.0.0 normalized to 127.0.0.1" "127.0.0.1#5053" "$val"

rm -f "$__uci_store"/*
uci_set "dhcp" "cfg04" ".type" "dnsmasq"
dnsmasq_doh_server "cfg04" "add" "::" "5053"

val="$(uci_get "dhcp" "cfg04" "server")"
assert_eq "doh_server add: :: normalized to ::1" "::1#5053" "$val"

rm -f "$__uci_store"/*
uci_set "dhcp" "cfg05" ".type" "dnsmasq"
dnsmasq_doh_server "cfg05" "add" "::ffff:0.0.0.0" "5053"

val="$(uci_get "dhcp" "cfg05" "server")"
assert_eq "doh_server add: ::ffff:0.0.0.0 normalized to 127.0.0.1" "127.0.0.1#5053" "$val"

# ── remove mode ──

rm -f "$__uci_store"/*
uci_set "dhcp" "cfg06" ".type" "dnsmasq"
canaryDomains="mask.icloud.com use-application-dns.net"
force_dns="1"
dnsmasq_doh_server "cfg06" "add" "127.0.0.1" "5053"
dnsmasq_doh_server "cfg06" "add" "127.0.0.1" "5054"

# Now remove
dnsmasq_doh_server "cfg06" "remove"

val="$(uci_get "dhcp" "cfg06" "server")"
echo "$val" | grep -q "127.0.0.1#5053"
assert_rc "doh_server remove: 127.0.0.1#5053 removed from server" 1 $?
echo "$val" | grep -q "127.0.0.1#5054"
assert_rc "doh_server remove: 127.0.0.1#5054 removed from server" 1 $?

# ── non-dnsmasq section rejected ──

rm -f "$__uci_store"/*
uci_set "dhcp" "badcfg" ".type" "other"
dnsmasq_doh_server "badcfg" "add" "127.0.0.1" "5053"
assert_rc "doh_server rejects non-dnsmasq section" 1 $?

printf "\n##\n## 03b: stale DoH server pruning\n##\n\n"

rm -f "$__uci_store"/*
__cfg_package="dhcp"
uci_set "dhcp" "cfg01" ".type" "dnsmasq"
uci_set "dhcp" "cfg01" "server" "8.8.8.8 /mask.icloud.com/ 127.0.0.1#5053 127.0.0.1#5054 127.0.0.1#5055"
uci_set "dhcp" "cfg01" "doh_server" "/mask.icloud.com/ 127.0.0.1#5053 127.0.0.1#5055"
dnsmasq_config_update="*"
active_doh_servers=" /mask.icloud.com/ 127.0.0.1#5053"

dhcp_backup 'prune'

val="$(uci_get "dhcp" "cfg01" "server")"
assert_eq "prune: stale tracked listener removed from server" "8.8.8.8 /mask.icloud.com/ 127.0.0.1#5053 127.0.0.1#5054" "$val"
val="$(uci_get "dhcp" "cfg01" "doh_server")"
assert_eq "prune: stale tracked listener removed from doh_server" "/mask.icloud.com/ 127.0.0.1#5053" "$val"

active_doh_servers=" 127.0.0.1#5053"
dhcp_backup 'prune'
val="$(uci_get "dhcp" "cfg01" "server")"
assert_eq "prune: canary no longer added is removed from server" "8.8.8.8 127.0.0.1#5053 127.0.0.1#5054" "$val"
val="$(uci_get "dhcp" "cfg01" "doh_server")"
assert_eq "prune: canary no longer added is removed from doh_server" "127.0.0.1#5053" "$val"

rm -f "$__uci_store"/*
uci_set "dhcp" "cfg01" ".type" "dnsmasq"
uci_set "dhcp" "cfg01" "server" "127.0.0.1#5053 127.0.0.1#5054"
uci_set "dhcp" "cfg01" "doh_server" "127.0.0.1#5053 127.0.0.1#5054"
uci_set "dhcp" "cfg02" ".type" "dnsmasq"
uci_set "dhcp" "cfg02" "server" "127.0.0.1#5055"
uci_set "dhcp" "cfg02" "doh_server" "127.0.0.1#5055"
dnsmasq_config_update="cfg01"
active_doh_servers="127.0.0.1#5053"

dhcp_backup 'prune'

val="$(uci_get "dhcp" "cfg01" "server")"
assert_eq "prune: selected named dnsmasq instance is reconciled" "127.0.0.1#5053" "$val"
val="$(uci_get "dhcp" "cfg02" "server")"
assert_eq "prune: unselected dnsmasq instance is untouched" "127.0.0.1#5055" "$val"

uci_set "dhcp" "cfg01" "server" "127.0.0.1#5053 127.0.0.1#5054"
uci_set "dhcp" "cfg01" "doh_server" "127.0.0.1#5053 127.0.0.1#5054"
dnsmasq_config_update="-"
dhcp_backup 'prune'
val="$(uci_get "dhcp" "cfg01" "server")"
assert_eq "prune: opt-out leaves dnsmasq untouched" "127.0.0.1#5053 127.0.0.1#5054" "$val"

rm -f "$__uci_store"/*
uci_set "dhcp" "cfg01" ".type" "dnsmasq"
uci_set "dhcp" "cfg01" "server" "8.8.8.8 127.0.0.1#5053"
uci_set "dhcp" "cfg01" "doh_server" "127.0.0.1#5053"
dnsmasq_config_update="*"
active_doh_servers=""
dhcp_backup 'prune'
val="$(uci_get "dhcp" "cfg01" "server")"
assert_eq "prune: no active instances removes only tracked listeners" "8.8.8.8" "$val"

# The user's own entry that matches a canary domain is tracked on start;
# turning the canary off must not drop it from the server list on reload.
rm -f "$__uci_store"/*
uci_set "dhcp" "cfg01" ".type" "dnsmasq"
uci_set "dhcp" "cfg01" "server" "/use-application-dns.net/"
dnsmasq_config_update="*"
force_dns="1"
canaryDomains="use-application-dns.net"
dhcp_backup 'create'
active_doh_servers=
dnsmasq_doh_server "cfg01" 'add' '127.0.0.1' '5053'
canaryDomains=""
active_doh_servers=
dnsmasq_doh_server "cfg01" 'add' '127.0.0.1' '5053'
dhcp_backup 'prune'
val="$(uci_get "dhcp" "cfg01" "server")"
assert_eq "prune: user's own canary entry kept in server" "/use-application-dns.net/ 127.0.0.1#5053" "$val"
val="$(uci_get "dhcp" "cfg01" "doh_server")"
assert_eq "prune: user's own canary entry no longer tracked" "127.0.0.1#5053" "$val"
dhcp_backup 'restore'
val="$(uci_get "dhcp" "cfg01" "server")"
assert_eq "prune: user's own canary entry restored once on stop" "/use-application-dns.net/" "$val"
force_dns=""

# Canaries left untracked in the server list (by versions that did not track
# them in doh_server) are pruned when no longer added, unless the user's.
rm -f "$__uci_store"/*
uci_set "dhcp" "cfg01" ".type" "dnsmasq"
uci_set "dhcp" "cfg01" "server" "/mask.icloud.com/ /mask-h2.icloud.com/ /use-application-dns.net/ 127.0.0.1#5053"
uci_set "dhcp" "cfg01" "doh_server" "127.0.0.1#5053"
uci_set "dhcp" "cfg01" "doh_backup_server" "/mask-h2.icloud.com/"
dnsmasq_config_update="*"
active_doh_servers=" /use-application-dns.net/ 127.0.0.1#5053"
dhcp_backup 'prune'
val="$(uci_get "dhcp" "cfg01" "server")"
assert_eq "prune: untracked canary removed, active and user's canaries kept" "/mask-h2.icloud.com/ /use-application-dns.net/ 127.0.0.1#5053" "$val"

# remove clears every known canary, including ones turned off since added.
rm -f "$__uci_store"/*
uci_set "dhcp" "cfg01" ".type" "dnsmasq"
uci_set "dhcp" "cfg01" "server" "8.8.8.8 /mask.icloud.com/ /use-application-dns.net/ 127.0.0.1#5053"
uci_set "dhcp" "cfg01" "doh_server" "127.0.0.1#5053"
canaryDomains=""
dnsmasq_doh_server "cfg01" 'remove'
val="$(uci_get "dhcp" "cfg01" "server")"
assert_eq "remove: canaries turned off since added are removed" "8.8.8.8" "$val"

printf "\n##\n## 04: dhcp_backup create/restore\n##\n\n"

# Reset state
rm -f "$__uci_store"/*
__cfg_package="dhcp"

# Set up initial dnsmasq state with existing servers
uci_set "dhcp" "cfg01" ".type" "dnsmasq"
uci_set "dhcp" "cfg01" "server" "8.8.8.8 8.8.4.4"
uci_set "dhcp" "cfg01" "port" "53"

# Set package config
dnsmasq_config_update="*"
canaryDomains=""
force_dns=""

# Create backup
dhcp_backup 'create'

# Verify backup was created
val="$(uci_get "dhcp" "cfg01" "doh_backup_server")"
assert_eq "dhcp_backup create: backup contains original servers" "8.8.8.8 8.8.4.4" "$val"

val="$(uci_get "dhcp" "cfg01" "noresolv")"
assert_eq "dhcp_backup create: noresolv set to 1" "1" "$val"

# Original plain servers should be removed (only canary/DoH servers remain)
val="$(uci_get "dhcp" "cfg01" "server")"
echo "$val" | grep -q "8.8.8.8"
assert_rc "dhcp_backup create: original plain server 8.8.8.8 removed" 1 $?

# Restore backup
dhcp_backup 'restore'

val="$(uci_get "dhcp" "cfg01" "server")"
echo "$val" | grep -q "8.8.8.8"
assert_rc "dhcp_backup restore: server 8.8.8.8 restored" 0 $?

# Backup markers should be cleaned up
val="$(uci_get "dhcp" "cfg01" "doh_backup_server")"
assert_eq "dhcp_backup restore: backup marker removed" "" "$val"

# Test: no servers originally, then a second create without a restore
# (reload or restart runs start_service again)
rm -f "$__uci_store"/*
uci_set "dhcp" "cfg01" ".type" "dnsmasq"
uci_set "dhcp" "cfg01" "port" "53"

dhcp_backup 'create'
dnsmasq_doh_server "cfg01" 'add' '127.0.0.1' '5053'
dhcp_backup 'create'
dhcp_backup 'restore'

val="$(uci_get "dhcp" "cfg01" "server")"
assert_eq "dhcp_backup restore: no DoH server left after a second create" "" "$val"

# Test: canary domains turned off between create and restore, with the
# user's own canary entry in the original server list
rm -f "$__uci_store"/*
uci_set "dhcp" "cfg01" ".type" "dnsmasq"
uci_set "dhcp" "cfg01" "server" "/use-application-dns.net/"
force_dns="1"
canaryDomains="mask.icloud.com use-application-dns.net"

dhcp_backup 'create'
dnsmasq_doh_server "cfg01" 'add' '127.0.0.1' '5053'
canaryDomains=""
dhcp_backup 'restore'
force_dns=""

val="$(uci_get "dhcp" "cfg01" "server")"
assert_eq "dhcp_backup restore: canary entries removed after canary domains were turned off, user's entry kept" "/use-application-dns.net/" "$val"

printf "\n##\n## 04b: no instances configured\n##\n\n"

rm -f "$__uci_store"/*
uci_set "https-dns-proxy" "config" ".type" "main"
config_load "https-dns-proxy"
has_instances
assert_rc "has_instances: false with only the main section" 1 $?
uci_set "https-dns-proxy" "cfg01" ".type" "https-dns-proxy"
config_load "https-dns-proxy"
has_instances
assert_rc "has_instances: true with one instance" 0 $?

# All instances removed on a reload: the restore start_service runs instead
# of a create puts dnsmasq back to its original servers.
rm -f "$__uci_store"/*
uci_set "dhcp" "cfg01" ".type" "dnsmasq"
uci_set "dhcp" "cfg01" "server" "8.8.8.8"
dnsmasq_config_update="*"
force_dns="1"
canaryDomains="mask.icloud.com"
dhcp_backup 'create'
dnsmasq_doh_server "cfg01" 'add' '127.0.0.1' '5053'
dnsmasq_doh_server "cfg01" 'add' '127.0.0.1' '5054'
dhcp_backup 'restore'
force_dns=""
canaryDomains=""
val="$(uci_get "dhcp" "cfg01" "server")"
assert_eq "no instances: dnsmasq servers restored" "8.8.8.8" "$val"
val="$(uci_get "dhcp" "cfg01" "noresolv")"
assert_eq "no instances: noresolv restored" "" "$val"

# A fresh start with no instances and no backup changes nothing.
rm -f "$__uci_store"/*
uci_set "dhcp" "cfg01" ".type" "dnsmasq"
uci_set "dhcp" "cfg01" "server" "8.8.8.8"
dhcp_backup 'restore'
val="$(uci_get "dhcp" "cfg01" "server")"
assert_eq "no instances, no backup: dnsmasq servers untouched" "8.8.8.8" "$val"

printf "\n##\n## 05: dhcp_backup with noresolv states\n##\n\n"

# Test: noresolv was not set originally → backup stores -1
rm -f "$__uci_store"/*
uci_set "dhcp" "cfg01" ".type" "dnsmasq"
uci_set "dhcp" "cfg01" "port" "53"
dnsmasq_config_update="*"

dhcp_backup 'create'

val="$(uci_get "dhcp" "cfg01" "doh_backup_noresolv")"
assert_eq "dhcp_backup: noresolv not set → backup is -1" "-1" "$val"

dhcp_backup 'restore'

# noresolv should be removed (was not originally set)
val="$(uci_get "dhcp" "cfg01" "noresolv")"
assert_eq "dhcp_backup restore: noresolv removed when backup was -1" "" "$val"

# Test: noresolv was already set to 1
rm -f "$__uci_store"/*
uci_set "dhcp" "cfg01" ".type" "dnsmasq"
uci_set "dhcp" "cfg01" "noresolv" "1"
uci_set "dhcp" "cfg01" "port" "53"

dhcp_backup 'create'

val="$(uci_get "dhcp" "cfg01" "doh_backup_noresolv")"
assert_eq "dhcp_backup: noresolv=1 → backup is 1" "1" "$val"

dhcp_backup 'restore'

val="$(uci_get "dhcp" "cfg01" "noresolv")"
assert_eq "dhcp_backup restore: noresolv=1 preserved" "1" "$val"

# Test: a reboot of an enabled service keeps the DoH servers of dnsmasq (no stop, so no restore);
# a disabled service is stopped as before
assert_eq "shutdown() is defined by the init script" "function" "$(type -t shutdown)"
if [ "$(type -t shutdown)" = "function" ]; then
	stop() { stop_called=1; }
	enabled() { return 0; }
	stop_called=0
	shutdown
	assert_eq "shutdown of an enabled service: no stop" "0" "$stop_called"
	enabled() { return 1; }
	stop_called=0
	shutdown
	assert_eq "shutdown of a disabled service: stop" "1" "$stop_called"
	unset -f stop enabled
fi

printf "\n##\n## 06: dnsmasq_instance_append_force_dns_port\n##\n\n"

rm -f "$__uci_store"/*
__cfg_package="dhcp"

uci_set "dhcp" "cfg01" ".type" "dnsmasq"
uci_set "dhcp" "cfg01" "port" "53"
force_dns_port="53 853"

dnsmasq_instance_append_force_dns_port "cfg01"
assert_eq "append_force_dns_port: already present port 53 not duplicated" "53 853" "$force_dns_port"

uci_set "dhcp" "cfg03" ".type" "dnsmasq"
uci_set "dhcp" "cfg03" "port" "0"
dnsmasq_instance_append_force_dns_port "cfg03"
assert_eq "append_force_dns_port: disabled dnsmasq port 0 ignored" "53 853" "$force_dns_port"

uci_set "dhcp" "cfg02" ".type" "dnsmasq"
uci_set "dhcp" "cfg02" "port" "5353"
dnsmasq_instance_append_force_dns_port "cfg02"
assert_eq "append_force_dns_port: new port 5353 appended" "53 853 5353" "$force_dns_port"

# Non-dnsmasq type should fail
uci_set "dhcp" "badcfg" ".type" "other"
dnsmasq_instance_append_force_dns_port "badcfg"
assert_rc "append_force_dns_port: rejects non-dnsmasq section" 1 $?

printf "\n##\n## 07: append_parm / append_bool / xappend\n##\n\n"

# Test xappend
PROG_param=""
xappend "-r https://dns.google/dns-query"
assert_eq "xappend adds parameter" " -r https://dns.google/dns-query" "$PROG_param"
xappend "-p 5053"
assert_eq "xappend appends parameter" " -r https://dns.google/dns-query -p 5053" "$PROG_param"

printf "\n##\n## 07b: append_boot (force_ip_family)\n##\n\n"

rm -f "$__uci_store"/*
__cfg_package="https-dns-proxy"
uci_set "https-dns-proxy" "inst" "bootstrap_dns" "1.1.1.1,2606:4700:4700::1111"

# auto: keep both families, no -4
PROG_param=""; force_ip_family="auto"
append_boot "inst" 'bootstrap_dns' '-b' "$DEFAULT_BOOTSTRAP"
assert_eq "append_boot auto keeps both families, no -4" " -b 1.1.1.1,2606:4700:4700::1111" "$PROG_param"

# ipv4: v4 only + -4
PROG_param=""; force_ip_family="ipv4"
append_boot "inst" 'bootstrap_dns' '-b' "$DEFAULT_BOOTSTRAP"
assert_eq "append_boot ipv4 keeps v4 and adds -4" " -b 1.1.1.1 -4" "$PROG_param"

# ipv6: v6 only, no -4
PROG_param=""; force_ip_family="ipv6"
append_boot "inst" 'bootstrap_dns' '-b' "$DEFAULT_BOOTSTRAP"
assert_eq "append_boot ipv6 keeps v6, no -4" " -b 2606:4700:4700::1111" "$PROG_param"

# forced ipv6 but config bootstrap has only v4 → fall back to CF/Google v6
uci_set "https-dns-proxy" "v4only" "bootstrap_dns" "1.1.1.1,8.8.8.8"
PROG_param=""; force_ip_family="ipv6"
append_boot "v4only" 'bootstrap_dns' '-b' "$DEFAULT_BOOTSTRAP"
assert_eq "append_boot ipv6 falls back to CF/Google v6" \
	" -b 2606:4700:4700::1111,2606:4700:4700::1001,2001:4860:4860::8888,2001:4860:4860::8844" "$PROG_param"

# forced ipv4 but config bootstrap has only v6 → fall back to CF/Google v4 + -4
uci_set "https-dns-proxy" "v6only" "bootstrap_dns" "2606:4700:4700::1111"
PROG_param=""; force_ip_family="ipv4"
append_boot "v6only" 'bootstrap_dns' '-b' "$DEFAULT_BOOTSTRAP"
assert_eq "append_boot ipv4 falls back to CF/Google v4 and adds -4" \
	" -b 1.1.1.1,1.0.0.1,8.8.8.8,8.8.4.4 -4" "$PROG_param"

unset force_ip_family
rm -f "$__uci_store"/*

printf "\n##\n## 08: UCI migration script\n##\n\n"

MIGRATION_SCRIPT="./files/etc/uci-defaults/50-https-dns-proxy-migrate-options.sh"
if [ -f "$MIGRATION_SCRIPT" ]; then
	# Create a test config with old option names
	MIGRATE_CONF="$TESTDIR/migrate_config"
	cat > "$MIGRATE_CONF" << 'CONF'
config main 'config'
	option update_dnsmasq_config '*'
	option wan6_trigger '0'
	option procd_fw_src_interfaces 'lan'
	option use_http1 '0'
	option use_ipv6_resolvers_only '1'

config https-dns-proxy 'disabled_family'
	option force_ipv6_resolvers '0'
CONF

	# Run the migration sed commands against our test file
	sed -i "s|update_dnsmasq_config|dnsmasq_config_update|" "$MIGRATE_CONF"
	sed -i "s|wan6_trigger|procd_trigger_wan6|" "$MIGRATE_CONF"
	sed -i "s|procd_fw_src_interfaces|force_dns_src_interface|" "$MIGRATE_CONF"
	sed -i "s|use_http1|force_http1|" "$MIGRATE_CONF"
	sed -i "s|use_ipv6_resolvers_only|force_ipv6_resolvers|" "$MIGRATE_CONF"
	sed -i "s|option force_ipv6_resolvers '1'|option force_ip_family 'ipv6'|" "$MIGRATE_CONF"
	sed -i "/option force_ipv6_resolvers/d" "$MIGRATE_CONF"

	grep -q "dnsmasq_config_update" "$MIGRATE_CONF"
	assert_rc "migration: update_dnsmasq_config → dnsmasq_config_update" 0 $?

	grep -q "procd_trigger_wan6" "$MIGRATE_CONF"
	assert_rc "migration: wan6_trigger → procd_trigger_wan6" 0 $?

	grep -q "force_dns_src_interface" "$MIGRATE_CONF"
	assert_rc "migration: procd_fw_src_interfaces → force_dns_src_interface" 0 $?

	grep -q "force_http1" "$MIGRATE_CONF"
	assert_rc "migration: use_http1 → force_http1" 0 $?

	grep -q "option force_ip_family 'ipv6'" "$MIGRATE_CONF"
	assert_rc "migration: enabled force_ipv6_resolvers → force_ip_family=ipv6" 0 $?

	grep -q "force_ipv6_resolvers" "$MIGRATE_CONF"
	assert_rc "migration: force_ipv6_resolvers option retired" 1 $?

	grep -qw "use_ipv6_resolvers_only" "$MIGRATE_CONF"
	assert_rc "migration: old name use_ipv6_resolvers_only removed" 1 $?

	[ "$(grep -c 'option force_ip_family' "$MIGRATE_CONF")" = "1" ]
	assert_rc "migration: disabled force_ipv6_resolvers dropped (defaults to auto)" 0 $?

	# Verify old names are gone
	grep -q "update_dnsmasq_config" "$MIGRATE_CONF"
	assert_rc "migration: old name update_dnsmasq_config removed" 1 $?

	grep -q "wan6_trigger" "$MIGRATE_CONF"
	# procd_trigger_wan6 contains wan6_trigger, so need exact match
	grep -qw "wan6_trigger" "$MIGRATE_CONF"
	assert_rc "migration: old name wan6_trigger removed (word match)" 1 $?

	grep -q "use_http1" "$MIGRATE_CONF"
	# force_http1 contains the chars but not the old prefix
	grep -qw "use_http1" "$MIGRATE_CONF"
	assert_rc "migration: old name use_http1 removed (word match)" 1 $?
else
	echo "  SKIP: migration script not found at $MIGRATION_SCRIPT"
fi

printf "\n##\n## 08b: uci-defaults cleanup of a polluted backup\n##\n\n"

CLEANUP_SCRIPT="./files/etc/uci-defaults/51-https-dns-proxy-clean-backup.sh"
CLEANUP_ROOT="$TESTDIR/cleanup-root"
mkdir -p "$CLEANUP_ROOT/etc/rc.d"
cleanup_enable() { : > "$CLEANUP_ROOT/etc/rc.d/S20https-dns-proxy"; }
cleanup_disable() { rm -f "$CLEANUP_ROOT/etc/rc.d/S20https-dns-proxy"; }
cleanup_reset() {
	rm -f "$__uci_store"/*
	: > "$__uci_commit_log"
	cleanup_enable
	uci_set "https-dns-proxy" "config" ".type" "main"
	uci_set "https-dns-proxy" "config" "dnsmasq_config_update" '*'
	__cfg_package="dhcp"
}
# hdp_instance <name> [listen_addr] [listen_port]
hdp_instance() {
	uci_set "https-dns-proxy" "$1" ".type" "https-dns-proxy"
	[ -n "$2" ] && uci_set "https-dns-proxy" "$1" "listen_addr" "$2"
	[ -n "$3" ] && uci_set "https-dns-proxy" "$1" "listen_port" "$3"
	return 0
}
dnsmasq_instance() { uci_set "dhcp" "$1" ".type" "dnsmasq"; }
# Run the real uci-defaults file with the mock UCI.
cleanup_run() (
	IPKG_INSTROOT="$CLEANUP_ROOT"
	# shellcheck disable=SC1090
	. "$CLEANUP_SCRIPT"
)
cleanup_committed() { grep -q 'dhcp' "$__uci_commit_log" 2>/dev/null; }

# ── The service ran through the upgrade, the backup is polluted ──

cleanup_reset
hdp_instance cfg01 '' 5053
hdp_instance cfg02 '' 5054
dnsmasq_instance dns0
uci_set "dhcp" "dns0" "server" '/mask.icloud.com/ /mask-h2.icloud.com/ /use-application-dns.net/ 127.0.0.1#5053 127.0.0.1#5054'
uci_set "dhcp" "dns0" "doh_server" '/mask.icloud.com/ /mask-h2.icloud.com/ /use-application-dns.net/ 127.0.0.1#5053 127.0.0.1#5054'
uci_set "dhcp" "dns0" "doh_backup_server" '/mask.icloud.com/ /mask-h2.icloud.com/ /use-application-dns.net/ 127.0.0.1#5053 127.0.0.1#5054'

cleanup_run
assert_rc "cleanup backup: returns 0" 0 $?
assert_eq "cleanup backup: polluted backup becomes empty" "" "$(uci_get "dhcp" "dns0" "doh_backup_server")"
[ -f "$(_uci_file "dhcp" "dns0" "doh_backup_server")" ]
assert_rc "cleanup backup: the empty backup option is kept" 0 $?
assert_eq "cleanup backup: server is left to the service" '/mask.icloud.com/ /mask-h2.icloud.com/ /use-application-dns.net/ 127.0.0.1#5053 127.0.0.1#5054' "$(uci_get "dhcp" "dns0" "server")"
cleanup_committed
assert_rc "cleanup backup: commits dhcp when it changes it" 0 $?

# ── Harmless to repeat: a second run writes nothing ──

: > "$__uci_commit_log"
cleanup_run
assert_rc "cleanup repeat: returns 0" 0 $?
assert_eq "cleanup repeat: backup stays empty" "" "$(uci_get "dhcp" "dns0" "doh_backup_server")"
cleanup_committed
assert_rc "cleanup repeat: no commit" 1 $?

# ── A clean backup with the user's own canary stays ──

cleanup_reset
hdp_instance cfg01 '' 5053
dnsmasq_instance dns0
uci_set "dhcp" "dns0" "server" '/use-application-dns.net/ 127.0.0.1#5053'
uci_set "dhcp" "dns0" "doh_backup_server" '/use-application-dns.net/'
cleanup_run
assert_rc "cleanup clean backup: returns 0" 0 $?
assert_eq "cleanup clean backup: user's canary stays" '/use-application-dns.net/' "$(uci_get "dhcp" "dns0" "doh_backup_server")"
assert_eq "cleanup clean backup: server is untouched" '/use-application-dns.net/ 127.0.0.1#5053' "$(uci_get "dhcp" "dns0" "server")"
cleanup_committed
assert_rc "cleanup clean backup: no commit" 1 $?

# ── The user's own entries stay when the backup is polluted ──

cleanup_reset
hdp_instance cfg01 '' 5053
hdp_instance cfg02 '' 5054
dnsmasq_instance dns0
uci_set "dhcp" "dns0" "doh_server" '/mask.icloud.com/ 127.0.0.1#5053 127.0.0.1#5054 /use-application-dns.net/'
uci_set "dhcp" "dns0" "doh_backup_server" '/mask.icloud.com/ /lan.example/192.0.2.5 127.0.0.1#5053 127.0.0.1#5353 /use-application-dns.net/ 9.9.9.9 127.0.0.1#5054'
cleanup_run
assert_rc "cleanup user entries: returns 0" 0 $?
assert_eq "cleanup user entries: only the service's entries go" '/lan.example/192.0.2.5 127.0.0.1#5353 9.9.9.9' "$(uci_get "dhcp" "dns0" "doh_backup_server")"

# ── A listener neither tracked nor configured stays ──

cleanup_reset
hdp_instance cfg01 '' 5053
hdp_instance cfg02 '' 5054
dnsmasq_instance dns0
uci_set "dhcp" "dns0" "doh_server" '127.0.0.1#5053 127.0.0.1#5054'
uci_set "dhcp" "dns0" "doh_backup_server" '/mask.icloud.com/ 127.0.0.1#5053 127.0.0.1#5054 127.0.0.1#5055'
cleanup_run
assert_rc "cleanup unknown listener: returns 0" 0 $?
assert_eq "cleanup unknown listener: 127.0.0.1#5055 stays" '127.0.0.1#5055' "$(uci_get "dhcp" "dns0" "doh_backup_server")"

# ── A tracked listener of a deleted instance goes, an unknown one stays ──

cleanup_reset
hdp_instance cfg01 '' 5053
dnsmasq_instance dns0
uci_set "dhcp" "dns0" "doh_server" '127.0.0.1#5053 127.0.0.1#5055'
uci_set "dhcp" "dns0" "doh_backup_server" '127.0.0.1#5053 127.0.0.1#5055 127.0.0.1#5056'
cleanup_run
assert_eq "cleanup tracked listener: tracked 5055 goes, untracked 5056 stays" '127.0.0.1#5056' "$(uci_get "dhcp" "dns0" "doh_backup_server")"

# ── Address mapping and the port counter ──

cleanup_reset
hdp_instance cfg01 '0.0.0.0' 5053
hdp_instance cfg02 '::' ''
hdp_instance cfg03 '' ''
dnsmasq_instance dns0
uci_set "dhcp" "dns0" "doh_server" ''
uci_set "dhcp" "dns0" "doh_backup_server" '/mask.icloud.com/ 127.0.0.1#5053 ::1#5054 127.0.0.1#5055 127.0.0.1#5056'
cleanup_run
assert_rc "cleanup addresses: returns 0" 0 $?
assert_eq "cleanup addresses: 0.0.0.0, :: and the counter are recognized" '127.0.0.1#5056' "$(uci_get "dhcp" "dns0" "doh_backup_server")"

# ── dnsmasq_config_update selects the instances ──

cleanup_two_instances() {
	cleanup_reset
	hdp_instance cfg01 '' 5053
	dnsmasq_instance d0
	dnsmasq_instance d1
	uci_set "dhcp" "d0" "doh_server" '127.0.0.1#5053'
	uci_set "dhcp" "d1" "doh_server" '127.0.0.1#5053'
	uci_set "dhcp" "d0" "doh_backup_server" '/mask.icloud.com/ 127.0.0.1#5053'
	uci_set "dhcp" "d1" "doh_backup_server" '/mask.icloud.com/ 127.0.0.1#5053'
}

cleanup_two_instances
uci_set "https-dns-proxy" "config" "dnsmasq_config_update" '1'
cleanup_run
assert_eq "cleanup index: only @dnsmasq[1] is cleaned" '/mask.icloud.com/ 127.0.0.1#5053' "$(uci_get "dhcp" "d0" "doh_backup_server")"
assert_eq "cleanup index: selected instance's backup is emptied" "" "$(uci_get "dhcp" "d1" "doh_backup_server")"

cleanup_two_instances
uci_set "https-dns-proxy" "config" "dnsmasq_config_update" 'd0'
cleanup_run
assert_eq "cleanup name: selected name is cleaned" "" "$(uci_get "dhcp" "d0" "doh_backup_server")"
assert_eq "cleanup name: the other instance is untouched" '/mask.icloud.com/ 127.0.0.1#5053' "$(uci_get "dhcp" "d1" "doh_backup_server")"

cleanup_two_instances
uci_set "https-dns-proxy" "config" "dnsmasq_config_update" '*'
cleanup_run
assert_eq "cleanup wildcard: both instances are cleaned" "" "$(uci_get "dhcp" "d0" "doh_backup_server")"
assert_eq "cleanup wildcard: the second instance is cleaned too" "" "$(uci_get "dhcp" "d1" "doh_backup_server")"

cleanup_two_instances
uci_set "https-dns-proxy" "config" "dnsmasq_config_update" '-'
uci_set "dhcp" "d0" "server" '127.0.0.1#5053'
cleanup_run
assert_rc "cleanup disabled updates: returns 0" 0 $?
assert_eq "cleanup -: the user's own 127.0.0.1#5053 stays" '127.0.0.1#5053' "$(uci_get "dhcp" "d0" "server")"
assert_eq "cleanup -: backup is untouched" '/mask.icloud.com/ 127.0.0.1#5053' "$(uci_get "dhcp" "d0" "doh_backup_server")"
cleanup_committed
assert_rc "cleanup -: no commit" 1 $?

cleanup_two_instances
uci_set "https-dns-proxy" "config" "dnsmasq_config_update" ''
cleanup_run
assert_eq "cleanup empty option: backup is untouched" '/mask.icloud.com/ 127.0.0.1#5053' "$(uci_get "dhcp" "d0" "doh_backup_server")"
cleanup_committed
assert_rc "cleanup empty option: no commit" 1 $?

# ── The old script stopped first: server holds the entries ──

cleanup_reset
hdp_instance cfg01 '' 5053
dnsmasq_instance dns0
uci_set "dhcp" "dns0" "server" '/mask.icloud.com/ /lan.example/192.0.2.5 127.0.0.1#5053 127.0.0.1#5353 /use-application-dns.net/ 9.9.9.9'
cleanup_run
assert_rc "cleanup server: returns 0" 0 $?
assert_eq "cleanup server: service entries go, the user's stay" '/lan.example/192.0.2.5 127.0.0.1#5353 9.9.9.9' "$(uci_get "dhcp" "dns0" "server")"
cleanup_committed
assert_rc "cleanup server: commits dhcp when it changes it" 0 $?

# ── The same with the service disabled: nothing changes ──

cleanup_reset
cleanup_disable
hdp_instance cfg01 '' 5053
dnsmasq_instance dns0
uci_set "dhcp" "dns0" "server" '127.0.0.1#5053'
cleanup_run
assert_rc "cleanup disabled: returns 0" 0 $?
assert_eq "cleanup disabled: the user's resolver stays" '127.0.0.1#5053' "$(uci_get "dhcp" "dns0" "server")"
cleanup_committed
assert_rc "cleanup disabled: no commit" 1 $?

# ── Fresh installation: no backup, no server, nothing to do ──

cleanup_reset
hdp_instance cfg01 '' 5053
dnsmasq_instance dns0
cleanup_run
assert_rc "cleanup fresh install: returns 0" 0 $?
assert_eq "cleanup fresh install: no server option" "" "$(uci_get "dhcp" "dns0" "server")"
[ ! -f "$(_uci_file "dhcp" "dns0" "doh_backup_server")" ]
assert_rc "cleanup fresh install: no backup option is created" 0 $?
cleanup_committed
assert_rc "cleanup fresh install: no commit" 1 $?

# ── The same, selected by index and by name ──

cleanup_two_servers() {
	cleanup_reset
	hdp_instance cfg01 '' 5053
	dnsmasq_instance d0
	dnsmasq_instance d1
	uci_set "dhcp" "d0" "doh_server" '127.0.0.1#5053'
	uci_set "dhcp" "d1" "doh_server" '127.0.0.1#5053'
	uci_set "dhcp" "d0" "server" '/mask.icloud.com/ 127.0.0.1#5053'
	uci_set "dhcp" "d1" "server" '/mask.icloud.com/ 127.0.0.1#5053'
}

cleanup_two_servers
uci_set "https-dns-proxy" "config" "dnsmasq_config_update" '1'
cleanup_run
assert_eq "cleanup server, index: unselected instance is untouched" '/mask.icloud.com/ 127.0.0.1#5053' "$(uci_get "dhcp" "d0" "server")"
assert_eq "cleanup server, index: selected instance is cleaned" "" "$(uci_get "dhcp" "d1" "server")"

cleanup_two_servers
uci_set "https-dns-proxy" "config" "dnsmasq_config_update" 'd0'
cleanup_run
assert_eq "cleanup server, name: selected name is cleaned" "" "$(uci_get "dhcp" "d0" "server")"
assert_eq "cleanup server, name: the other instance is untouched" '/mask.icloud.com/ 127.0.0.1#5053' "$(uci_get "dhcp" "d1" "server")"

# ── Flow: polluted backup, the cleanup if present, then create, add, prune, restore ──

rm -f "$__uci_store"/*
cleanup_enable
uci_set "https-dns-proxy" "config" ".type" "main"
uci_set "https-dns-proxy" "config" "dnsmasq_config_update" '*'
uci_set "https-dns-proxy" "config" "force_dns" '1'
uci_set "https-dns-proxy" "config" "canary_domains_icloud" '1'
uci_set "https-dns-proxy" "config" "canary_domains_mozilla" '1'
uci_set "https-dns-proxy" "config" "listen_addr" '127.0.0.1'
hdp_instance cfg01 '' 5053
hdp_instance cfg02 '' 5054
dnsmasq_instance dns0
uci_set "dhcp" "dns0" "noresolv" '1'
uci_set "dhcp" "dns0" "doh_backup_noresolv" '-1'
uci_set "dhcp" "dns0" "server" '/mask.icloud.com/ /mask-h2.icloud.com/ /use-application-dns.net/ 127.0.0.1#5053 127.0.0.1#5054 /lan.example/192.0.2.5 127.0.0.1#5353 9.9.9.9'
uci_set "dhcp" "dns0" "doh_server" '127.0.0.1#5053 127.0.0.1#5054'
uci_set "dhcp" "dns0" "doh_backup_server" '/mask.icloud.com/ /mask-h2.icloud.com/ /use-application-dns.net/ 127.0.0.1#5053 127.0.0.1#5054'

if [ -f "$CLEANUP_SCRIPT" ]; then
	cleanup_run
fi
canaryDomains=''
active_doh_servers=''
load_package_config
dhcp_backup 'create'
dnsmasq_doh_server '@dnsmasq[0]' 'add' '127.0.0.1' '5053'
dhcp_backup 'prune'
dhcp_backup 'restore'
assert_eq "flow: after the cleanup, create/add/prune/restore leave only the user's entries in server" '/lan.example/192.0.2.5 127.0.0.1#5353 9.9.9.9' "$(uci_get "dhcp" "dns0" "server")"
canaryDomains=''

printf "\n##\n## 09: load_package_config defaults\n##\n\n"

rm -f "$__uci_store"/*
__cfg_package="https-dns-proxy"

# Set up minimal config with defaults
uci_set "https-dns-proxy" "config" "canary_domains_icloud" "1"
uci_set "https-dns-proxy" "config" "canary_domains_mozilla" "1"
uci_set "https-dns-proxy" "config" "force_dns" "1"
uci_set "https-dns-proxy" "config" "procd_trigger_wan6" "0"
uci_set "https-dns-proxy" "config" "force_http1" "0"
uci_set "https-dns-proxy" "config" "force_http3" "0"
uci_set "https-dns-proxy" "config" "force_ip_family" "auto"

# Reset globals before load
canary_domains_icloud=""
canary_domains_mozilla=""
force_dns=""
procd_trigger_wan6=""

load_package_config

assert_eq "load_package_config: canary_domains_icloud=1" "1" "$canary_domains_icloud"
assert_eq "load_package_config: canary_domains_mozilla=1" "1" "$canary_domains_mozilla"
assert_eq "load_package_config: force_dns=1" "1" "$force_dns"
assert_eq "load_package_config: global_user defaults to nobody" "nobody" "$global_user"
assert_eq "load_package_config: global_group defaults to nogroup" "nogroup" "$global_group"
assert_eq "load_package_config: global_listen_addr defaults to 127.0.0.1" "127.0.0.1" "$global_listen_addr"
assert_eq "load_package_config: global_force_ip_family=auto" "auto" "$global_force_ip_family"

# Canary domains should be populated
echo "$canaryDomains" | grep -q "mask.icloud.com"
assert_rc "load_package_config: iCloud canary domains added" 0 $?
echo "$canaryDomains" | grep -q "use-application-dns.net"
assert_rc "load_package_config: Mozilla canary domains added" 0 $?

# ── Test with canary domains disabled ──
rm -f "$__uci_store"/*
uci_set "https-dns-proxy" "config" "canary_domains_icloud" "0"
uci_set "https-dns-proxy" "config" "canary_domains_mozilla" "0"
uci_set "https-dns-proxy" "config" "force_dns" "0"
uci_set "https-dns-proxy" "config" "procd_trigger_wan6" "0"
uci_set "https-dns-proxy" "config" "force_http1" "0"
uci_set "https-dns-proxy" "config" "force_http3" "0"
uci_set "https-dns-proxy" "config" "force_ip_family" "auto"

canaryDomains=""
load_package_config

assert_eq "load_package_config: canary disabled → canaryDomains empty" "" "$canaryDomains"
assert_eq "load_package_config: force_dns=0 → unset" "" "$force_dns"

printf "\n##\n## 9b: service_started/service_stopped exit code (issue #11)\n##\n\n"

# These run only for the procd_set_config_changed side effect. When force_dns and
# notrack_dns are both empty the guard test is false; without an explicit
# 'return 0' the function's exit status (1) becomes the exit code of
# start/reload/restart, so a successful restart wrongly reports failure.
force_dns='' notrack_dns=''
service_started; assert_rc "service_started returns 0 when force_dns/notrack_dns empty" 0 $?
service_stopped; assert_rc "service_stopped returns 0 when force_dns/notrack_dns empty" 0 $?
force_dns='1' notrack_dns=''
service_started; assert_rc "service_started returns 0 when force_dns set" 0 $?

printf "\n##\n## 9c: reset (network change: reload, no SIGUSR1)\n##\n\n"

# reset must reload the service and never signal SIGUSR1: the upstream daemon
# has no handler, so the signal would kill the instances (issue #207).
__reset_signal_args="$TESTDIR/reset_signal_args"
__reset_reload_args="$TESTDIR/reset_reload_args"
: > "$__reset_signal_args"; : > "$__reset_reload_args"
reload() { printf 'yes %s' "$*" > "$__reset_reload_args"; return 0; }
procd_send_signal() { printf '%s' "$*" > "$__reset_signal_args"; return 0; }
reset 'on_interface_trigger' >/dev/null 2>&1
assert_rc "reset returns 0" 0 $?
assert_eq "reset reloads with its argument" "yes on_interface_trigger" "$(cat "$__reset_reload_args")"
assert_eq "reset does not signal instances" "" "$(cat "$__reset_signal_args")"

unset -f procd_send_signal reload

printf "\n##\n## 9d: service_triggers (interface.update, no guessed WAN, issue adblock-fast#32)\n##\n\n"

# Triggers must use the exact 'interface.update' type (procd prefix-matches
# 'interface.*', which includes 'interface.down'), and with no WAN found must
# fall back to a raw trigger instead of registering a literal 'wan'.
__trig="$TESTDIR/triggers"
mkdir -p "$TESTDIR/instroot/lib/functions"
cat > "$TESTDIR/instroot/lib/functions/network.sh" <<'NETSH'
network_flush_cache() { :; }
network_find_wan() { eval "$1=\"$__test_wan\""; }
network_find_wan6() { eval "$1=\"$__test_wan6\""; }
NETSH
procd_add_interface_trigger() { printf 'iface %s %s %s\n' "$1" "$2" "$4" >> "$__trig"; }
procd_add_raw_trigger() { printf 'raw %s %s\n' "$1" "$4" >> "$__trig"; }
procd_add_config_trigger() { printf 'config %s\n' "$1" >> "$__trig"; }
__saved_instroot="$IPKG_INSTROOT"; IPKG_INSTROOT="$TESTDIR/instroot"

: > "$__trig"; hdp_boot_flag='true'
service_triggers >/dev/null 2>&1
assert_eq "boot: raw interface.update trigger" "raw interface.update reload" "$(cat "$__trig")"

: > "$__trig"; hdp_boot_flag=''; __test_wan='wan1'; __test_wan6=''; procd_trigger_wan6=''
service_triggers >/dev/null 2>&1
assert_eq "WAN found: interface.update trigger on it" "iface interface.update wan1 reset
config config.change" "$(cat "$__trig")"

: > "$__trig"; __test_wan='wan1'; __test_wan6='wan1_6'; procd_trigger_wan6='1'
service_triggers >/dev/null 2>&1
assert_eq "WAN and WAN6 found: a trigger on each" "iface interface.update wan1 reset
iface interface.update wan1_6 reset
config config.change" "$(cat "$__trig")"

: > "$__trig"; __test_wan=''; __test_wan6=''; procd_trigger_wan6='1'
service_triggers >/dev/null 2>&1
assert_eq "no WAN found: raw trigger, no literal wan" "raw interface.update reset
config config.change" "$(cat "$__trig")"

IPKG_INSTROOT="$__saved_instroot"; hdp_boot_flag=''; procd_trigger_wan6=''
procd_add_interface_trigger() { :; }
procd_add_raw_trigger() { :; }
procd_add_config_trigger() { :; }

printf "\n##\n## 10: notrack_nft (regression: missing nftables.d/ruleset-post dir)\n##\n\n"

# Reset state — ensure parent dir does NOT exist (this is the apk-install
# bug: post-install runs `start` before fw4 has created the directory).
rm -rf "$TESTDIR/usr/share"
__nft_rc=0
: > "$__nft_calls_file"

assert_eq "notrack_nft: NOTRACK_NFT_FILE patched to test path" "$NOTRACK_TEST_FILE" "$NOTRACK_NFT_FILE"

# Pre-condition: parent dir genuinely missing
[ ! -d "$(dirname "$NOTRACK_TEST_FILE")" ]
assert_rc "notrack_nft: parent dir absent before update" 0 $?

# THE REGRESSION: previously this failed with
#   "can't create .../20-https-dns-proxy-notrack.nft: nonexistent directory"
notrack_nft update "53 5053"
assert_rc "notrack_nft update creates parent dir on first call" 0 $?

[ -f "$NOTRACK_TEST_FILE" ]
assert_rc "notrack_nft update wrote nft snippet file" 0 $?

[ -d "$(dirname "$NOTRACK_TEST_FILE")" ]
assert_rc "notrack_nft update created parent dir" 0 $?

# Content should reference the table, hook, and ports we passed
grep -q "table inet https_dns_proxy_notrack" "$NOTRACK_TEST_FILE"
assert_rc "notrack_nft snippet declares the wrapper table" 0 $?

grep -q "type filter hook output priority raw" "$NOTRACK_TEST_FILE"
assert_rc "notrack_nft snippet declares raw output hook" 0 $?

grep -q "53 5053" "$NOTRACK_TEST_FILE"
assert_rc "notrack_nft snippet contains supplied ports" 0 $?

# Syntax check should have been invoked
grep -q -- "-c -f $NOTRACK_TEST_FILE" "$__nft_calls_file"
assert_rc "notrack_nft update invokes 'nft -c -f' on the snippet" 0 $?

# ── Idempotence: same content → no extra write churn ──
# We can't easily detect a no-op write, but we can confirm the function
# still succeeds when the file already exists with matching content.
notrack_nft update "53 5053"
assert_rc "notrack_nft update idempotent on identical content" 0 $?

# ── Empty port_set → routes to remove ──
notrack_nft update ""
[ ! -f "$NOTRACK_TEST_FILE" ]
assert_rc "notrack_nft update '' removes the snippet file" 0 $?

# ── Explicit remove ──
mkdir -p "$(dirname "$NOTRACK_TEST_FILE")"
echo "stale" > "$NOTRACK_TEST_FILE"
: > "$__nft_calls_file"
notrack_nft remove
[ ! -f "$NOTRACK_TEST_FILE" ]
assert_rc "notrack_nft remove deletes the snippet file" 0 $?

grep -q "delete table inet https_dns_proxy_notrack" "$__nft_calls_file"
assert_rc "notrack_nft remove invokes 'nft delete table'" 0 $?

# ── remove is a no-op when file already absent and table already gone ──
# Mock `nft` to return non-zero so `nft list table` reports "no such table"
# (the real-world post-delete state); the new remove logic returns 0 only
# when both the file and the live table are absent.
__nft_rc=1
notrack_nft remove
assert_rc "notrack_nft remove succeeds when file and table both absent" 0 $?

# ── nft refuses the rules → fw4 must not find the file ──
notrack_nft update "abc"
assert_rc "notrack_nft update returns 1 when nft refuses the rules" 1 $?
[ ! -f "$NOTRACK_TEST_FILE" ]
assert_rc "notrack_nft update removes the snippet that nft refuses" 0 $?
__nft_rc=0

# ── an instance without a valid port is skipped ──
uci_set "$packageName" 'bad_port' 'listen_port' 'abc'
notrack_ports=''
start_instance 'bad_port' >/dev/null 2>&1
assert_rc "start_instance refuses a listen_port that is not a port" 1 $?
assert_eq "start_instance keeps it out of the notrack rules" "" "$notrack_ports"
uci_remove "$packageName" 'bad_port'

# ── option values cannot add arguments or pick any log file ──
nl="$(printf '\nx')"; nl="${nl%x}"; tab="$(printf '\t')"
for v in 'http://a -l /etc/x' "http://a${tab}-l${tab}/etc/x" "http://a${nl}-l${nl}/etc/x"; do
	uci_set "$packageName" 'inj' 'proxy_server' "$v"
	PROG_param=""; append_parm 'inj' 'proxy_server' '-t'
	assert_eq "append_parm ignores a value with whitespace" "" "$PROG_param"
done
uci_set "$packageName" 'inj' 'bootstrap_dns' "1.1.1.1${nl}-l${tab}/etc/x"
PROG_param=""; force_ip_family='auto'; append_boot 'inst_inj' 'bootstrap_dns' '-b' "$(uci_get "$packageName" 'inj' 'bootstrap_dns')"
assert_eq "append_boot keeps everything in one argument" " -b 1.1.1.1,-l,/etc/x" "$PROG_param"

global_logfile=''
for v in /var/log/hdp.log /tmp/log/hdp.log /mnt/usb/hdp.log; do
	uci_set "$packageName" 'inj' 'logfile' "$v"
	PROG_param=""; append_logfile 'inj'
	assert_eq "append_logfile allows $v" " -l $v" "$PROG_param"
done
for v in /etc/test.log /tmp/test.log /var/log/../../etc/test.log /mnt/ log '/var/log/a -l /etc/x'; do
	uci_set "$packageName" 'inj' 'logfile' "$v"
	PROG_param=""; append_logfile 'inj'
	assert_eq "append_logfile ignores $v" "" "$PROG_param"
done
global_logfile='/var/log/global.log'
PROG_param=""; append_logfile 'inst_inj'
assert_eq "append_logfile uses the global logfile" " -l /var/log/global.log" "$PROG_param"
PROG_param=""; append_logfile 'inj'
assert_eq "append_logfile falls back to the global logfile" " -l /var/log/global.log" "$PROG_param"
uci_set "$packageName" 'inj' 'logfile' '/mnt/usb/hdp.log'
PROG_param=""; append_logfile 'inj'
assert_eq "append_logfile prefers the logfile of the instance" " -l /mnt/usb/hdp.log" "$PROG_param"
global_logfile='/etc/global.log'
PROG_param=""; append_logfile 'inst_inj'
assert_eq "append_logfile ignores a global logfile elsewhere" "" "$PROG_param"
global_logfile=''

# the command line is not expanded as a file name pattern
uci_remove "$packageName" 'inj' 'proxy_server'
uci_remove "$packageName" 'inj' 'logfile'
uci_set "$packageName" 'inj' 'listen_port' '5099'
config_load "$packageName"
uci_set "$packageName" 'inj' 'proxy_server' "$TESTDIR/conf?g"
procd_set_param() { [ "$1" = 'command' ] && __command="$*"; }
start_instance 'inj' >/dev/null 2>&1
case "$__command" in *"-t $TESTDIR/conf?g"*) true;; *) false;; esac
assert_rc "start_instance does not expand wildcards" 0 $?
case $- in *f*) false;; esac
assert_rc "start_instance leaves globbing enabled" 0 $?

# listen_addr also ends up in the dnsmasq config
__command=''
config_load "$packageName"
uci_set "$packageName" 'inj' 'listen_addr' "127.0.0.1${nl}dhcp-script=/tmp/x"
start_instance 'inj' >/dev/null 2>&1
assert_rc "start_instance refuses a listen_addr with a line break" 1 $?
assert_eq "start_instance does not start it" "" "$__command"
procd_set_param() { :; }
uci_remove "$packageName" 'inj'
notrack_ports=''

# ── nft binary absent: notrack_nft is a no-op ──
# Without firewall4/nftables installed, the package should not error;
# `command -v nft` returns non-zero and notrack_nft returns 0 immediately.
rm -rf "$TESTDIR/usr/share"
__saved_nft_def="$(typeset -f nft 2>/dev/null || declare -f nft)"
unset -f nft
mkdir -p "$TESTDIR/empty-path"
__saved_path="$PATH"
PATH="$TESTDIR/empty-path"

notrack_nft update "53"
assert_rc "notrack_nft update is a no-op when nft binary is absent" 0 $?

[ ! -f "$NOTRACK_TEST_FILE" ]
assert_rc "notrack_nft did not write snippet when nft is absent" 0 $?

PATH="$__saved_path"
eval "$__saved_nft_def"

# ── mkdir failure path returns non-zero ──
# Place a regular file at the would-be parent dir so mkdir -p must fail.
# Defensive logic should return 1 instead of falling through to a broken
# redirection.
rm -rf "$TESTDIR/usr/share"
mkdir -p "$(dirname "$(dirname "$NOTRACK_TEST_FILE")")"
: > "$(dirname "$NOTRACK_TEST_FILE")"

notrack_nft update "53" 2>/dev/null
assert_rc "notrack_nft update returns 1 when parent dir cannot be created" 1 $?

[ ! -f "$NOTRACK_TEST_FILE" ]
assert_rc "notrack_nft did not write snippet on mkdir failure" 0 $?

rm -f "$(dirname "$NOTRACK_TEST_FILE")"

###############################################################################
#                         SHELL SCRIPT SYNTAX                                 #
###############################################################################

printf "\n--- Shell script syntax ---\n"
for shellscript in \
	files/etc/init.d/* \
	files/etc/uci-defaults/*; do
	[ -f "$shellscript" ] || continue
	head -1 "$shellscript" | grep -q '^#!/bin/sh' || continue
	name="${shellscript#files/}"
	n_tests=$((n_tests + 1))
	if sh -n "$shellscript" 2>/dev/null; then
		pass "sh -n $name"
	else
		fail "sh -n $name" "syntax ok" "syntax error"
		sh -n "$shellscript"
	fi
done

###############################################################################
#                               SUMMARY                                       #
###############################################################################

printf "\nRan %d tests, %d passed, %d failed\n" $n_tests $((n_tests - n_fails)) $n_fails
exit $n_fails
