#!/bin/sh
# One-time repair of dnsmasq lists written by 2026.05.06 and older. With an empty server list
# they saved the running list as the user's on the first reload after a start, with the service's
# own listeners and canary domains. The service keeps every entry of doh_backup_server, so these
# never go away.
# A list is touched only if it holds a listener of the service: tracked in doh_server, or of a
# configured instance. An unknown listener stays, it may be the user's own resolver.
# uci-defaults files run in a subshell, so nothing here leaks.
# shellcheck disable=SC3043,SC2317,SC2329

own='' port=5053 changed='' enabled='' global_addr='' update=''
for i in "${IPKG_INSTROOT}"/etc/rc.d/S??https-dns-proxy; do [ -e "$i" ] && enabled=1; done

# The address and port start_instance() and dnsmasq_doh_server() derive for an instance
add_listener() {
	local addr listen_port
	config_get addr "$1" 'listen_addr' "$global_addr"
	config_get listen_port "$1" 'listen_port' "$port"
	case "$addr" in
		0.0.0.0|::ffff:0.0.0.0) addr='127.0.0.1';;
		::) addr='::1';;
	esac
	own="$own ${addr}#${listen_port}"
	port=$((port+1))
}

clean_instance() {
	local cfg="$1" option='doh_backup_server' keep='' found='' i mine
	[ "$(uci_get 'dhcp' "$cfg")" = 'dnsmasq' ] || return 0
	if ! uci_get 'dhcp' "$cfg" "$option" >/dev/null 2>&1; then
		# No backup: the old script was stopped and put it back into server. With the
		# service disabled a listener there may be the user's own resolver.
		[ -n "$enabled" ] || return 0
		option='server'
	fi
	mine=" $own $(uci_get 'dhcp' "$cfg" 'doh_server') "
	for i in $(uci_get 'dhcp' "$cfg" "$option"); do
		case "$i" in
			/mask.icloud.com/|/mask-h2.icloud.com/|/use-application-dns.net/) continue;;
			*'#'*) case "$mine" in *" $i "*) found=1; continue;; esac;;
		esac
		keep="$keep $i"
	done
	[ -n "$found" ] || return 0
	uci_remove 'dhcp' "$cfg" "$option"
	for i in $keep; do uci_add_list 'dhcp' "$cfg" "$option" "$i"; done
	# An empty backup is one empty element: without the option the next start saves the running list
	[ -n "$keep" ] || [ "$option" = 'server' ] || uci_add_list 'dhcp' "$cfg" "$option" ''
	changed=1
}

config_load 'https-dns-proxy'
config_get global_addr 'config' 'listen_addr' '127.0.0.1'
config_get update 'config' 'dnsmasq_config_update' '*'
config_foreach add_listener 'https-dns-proxy'
config_load 'dhcp'
case "$update" in
	''|'-') ;;
	'*') config_foreach clean_instance 'dnsmasq';;
	*)
		for i in $update; do
			if [ -n "$(uci_get 'dhcp' "@dnsmasq[$i]")" ]; then
				clean_instance "@dnsmasq[$i]"
			else
				clean_instance "$i"
			fi
		done
	;;
esac
[ -z "$changed" ] || uci_commit 'dhcp'
