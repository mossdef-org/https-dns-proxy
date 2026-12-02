processConfig() {

# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - #
#
# This function is coded to strict (b)ash syntax
#  The builtin 'test ([]) and 'conditional constructs' are followed by a
#  'control operator' and an opening 'brace', a 'command list' ({}).
#  This 'style' avoids the need for '\<newline>' continuation.
#
# - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - #

#
# calling signatures ('ctx' is the last positional parameter and is NOT processed as one):
#	0 - , ctx
#		echo all 'section [section ... ]' (of 'type' - if set in the passed ctx)
#	1 - 'packagename [type]' ('/etc/config/xxx')
#		echo new ctx (context / 'handle')
#	2 - 'section' '([option | list]) name', ctx 
#		echo 'section option' name / value pair
#	3 - '+ | - | *', 'section' '[option [value | (value)] | option=value | {option:value}]', ctx)
#		no '(value)' required to delete (remove) a UCI [option | list] item
#		operators '*' unconditionally adds the UCI [option | list] item
#		return with the UCI command exit status
#
# 'echo' == pass 'result' through stdout ('capture' with '$()')
#
	[[ ! $# =~ [0-4] ]] && {
		[ ${PROC_CFG_V+set} ] &&
			echo "Invalid number of arguments passed: $# (acceptable range is 0:4). $@"
		return 1
		}

	case $# in
		(0) # no ctx passed
			[ ${PROC_CFG_V+set} ] &&
				echo "'ctx' missing. arg: $#"
			return 1
			;;

		(1) # return all 'package' sections | section(s) of 'type'
			local _c _j _k _r _t _curNS
# This HERE document employs a redirection operator ('<<-') that strips leading 'tabs'
			read -r _c _t <<- ALTO
			$1
			ALTO
			. /usr/share/libubox/jshn.sh
			json_set_namespace "tmpNS" _curNS
			[ $_t ] && {
# JSON strings require quoted key/value pairs, and are expanded for variable substitution then 
# quote removal by the shell. Without escaping the quotes the string is invalid JSON
				_j=$(ubus -S call uci get "{ \"config\": \"$_c\", \"type\": \"$_t\" }")
				} ||
				_j=$(ubus -S call uci get "{ \"config\": \"$_c\" }")
			[ "$_j" ] || {
				[ ${PROC_CFG_V+set} ] &&
					echo "'config' ($_c) and / or 'type' ($_t) not defined or invalid."
				return 1
				}
			json_load "$_j"
			json_get_keys _k
			json_select $_k # open enclosing (top) object
			json_get_keys _k
			echo $_k
			json_cleanup
			json_set_namespace $_curNS
			;;

		(2) # create ctx
# when a UCI 'package' (configuration) file name AND type is passed,
#  the returned 'ctx' must always be quoted to avoid 'word splitting'
# validate /etc/config/'package'
			[ -f /etc/config/$1 ] && {
				echo "$@"
				} || {
				[ ${PROC_CFG_V+set} ] &&
					echo "/etc/config/$1 does not exist."
				return 1
				}
		;;

		(3) # echo [option | list] of 'section' using a ubus (rpcd) UCI method
			local _c _j _k _t _curNS
# extract the 'config' value from the passed 'ctx'
			_c=${3% *} # remove everything after a blank
			. /usr/share/libubox/jshn.sh
			json_set_namespace "tmpNS" _curNS
			_j=$(ubus -S call uci get "{ \"config\": \"$_c\", \"section\": \"$1\", \"option\": \"$2\" }")
			[ "$_j" ] || {
				[ ${PROC_CFG_V+set} ] &&
					echo "'config' ($_c) and / or 'section' ($1) and / or 'option' ($2) not defined or invalid."
				return 1
				}
			json_load "$_j"
			json_get_keys _k # previous 'option' parameter returns one (1) key
			_k=${_k# *} # 'keys' are 'space' delimited, so remove leading space(s)
# ash does not support indirect expansion ('${!var}')
# type ('T_') of 'J(SON)_V(alue)_' key [string | array]
# could this 'eval' be replaced with 'json_is_a()' or 'json_get_type()'?
#			eval _t=\$${JSON_PREFIX}"T_J_V_"${_k}
#			[ $_t = "array" ] && {
			json_is_a "array" &&
			json_get_values _v $_k ||
#			} || {
			json_get_var _v $_k
#			}
			json_cleanup
			json_set_namespace $_curNS
			echo $_v
		;;

		(4) # call UCI shell wrappers to update 'package' (configuration)
# no ubus (rpcd) UCI methods for [add | remove]_list
			local _c _counterCmd _curNS _j _k _o _t _uciCmd _v
			. /usr/share/libubox/jshn.sh
			json_set_namespace "tmpNS" _curNS # determine UCI [ option | list ]
# process 'o=v' | 'o (v)' | 'o v' | '{o}'
			[[ "$3" =~ "[= ({]" ]] && {  # test for (and extract) UCI 'option' value
				_v=${3#*[= (]} # remove everything before a '= ('
				_v=${_v#(} # remove any leading '('
				_v=${_v%)} # remove any trailing ')'
				}
			[[ ${_v:0:1} == "{" ]] && { # a JSON string was passed ('{}')
				json_load "$_v" # determine if the UCI item is 'list' (array) | 'option' (string)
				json_get_keys _k # JSON should return one (1) key
				_k=${_k# *} # 'keys' are 'space' delimited, so remove leading space(s)
				[ $(echo $_k | wc -w) -ne 1 ] && {
					[ ${PROC_CFG_V+set} ] &&
						echo "Unexpected key/value pairs passed. $_v"
					return 1
					}
				json_is_a $_k "array" && {
					json_get_values _v $_k # process a list item (array)
					_t="array"
					} || {
					json_get_var _v $_k # process an option item (string)
					_t="string"
					}
				json_cleanup
				_o=$_k # set the UCI 'option' with the JSON 'key' value
				}
			_c=${4% *} # extract the UCI 'package' (configuration) name from the passed 'ctx'
			[ -z $_t ] && { # the UCI type ([option | list]) is unknown (JSON string not passed)
				_o=${3%[= (]*} # extract the UCI [option | list] name
				_o=${_o%% *} # remove trailing blank(s)
#
# this UBUS/UCI method returns a UCI 'list' item as a JSON array and 'option' as a JSON string
#  deleting (removing) a UCI 'list' item requires its 'value' (to select the element) and
#  a 'value' is not required to delete a UCI 'option' item
# N.B. - deleting a 'list' item WITHOUT a 'value' removes the item and ALL its elements
#
				_j=$(ubus -S call uci get "{ \"config\": \"$_c\", \"section\": \"$2\", \"option\": \"$_o\" }")
#
# UCI ignores duplicate 'option' items but will append a duplicate 'list' value
#
# - - - operators '+', '-' and '*' (unconditional add) - - - -
#
# the first two are self-explanatory with the exception of '-' when the item is not configured, throw an error
#
# when an 'unconditional add' operator ('*') is passed with a key/value pair (KV) ['o=v' | 'o (v)' | 'o v')
#  the type of the item is (possibly) unknown (not configured) which is required for UCI items of type 'list'
#
# logic of processing an 'unconditional add' operator -
#
# » a KV names the target item - attempt to 'get' from UCI, in a (UBUS) JSON string, the item type propery
#  when a 'get' for item fails - throw an error (subsequent '-' and '+' operations are possibly incorrect)
#
# N.B. - UCI does not expose a method to identify the type of an item ['list' | 'option'] (call 'json_is_a()')
#
# N.B. - when an 'unconditional add' directive it passed it is recommended to also pass a JSON object ('{}') 
#
				[ "$_j" ] || { # exit staus of UBUS is always '0', so test if a JSON text was returned :( 
					[ ${PROC_CFG_V+set} ] &&
						echo "'config' ($_c) and / or 'section' ($2) and / or 'option' ($_o) not defined or invalid."
# need decision logic here for 'unconditional add' calls with string arg ('o=v' | 'o (v)' | 'o v')
					return 1
					}
				json_load "$_j"
#				json_select "value" # UCI call with 'option' parameter returns one (1) key under a 'value' {}
#				json_get_keys _k
#				_k=${_k# *} # 'keys' are 'space' delimited, so remove leading space(s)
#				json_select $_k
# >>> ash does not support indirect expansion ('${!var}')
# >>> type ('T_') of 'J(SON)_V(alue)_' key [string | array]
#				eval _t=\$${JSON_PREFIX}"T_J_V_"${_k} 
				_t="string" # set a default 'type'
				json_is_a "value" "array" &&
					_t="array"
				json_cleanup
				json_set_namespace $_curNS
				}
			[ $_t = "array" ] && { # UCI 'list' item
				[ $1 = "-" ] && {
					_uciCmd="del_list" # requires 4 arg
				} || { # '+' or '*' operations
					_uciCmd="add_list" # requires 4 arg
				}
			}
			[ $_t = "string" ] && { # UCI 'option' item
				[ $1 = "-" ] && {
					_uciCmd="delete" # requires 3 arg
				} || { # '+' or '*' operations
					_uciCmd="set" # requires 4 arg
				}
			}
#			. /lib/config/uci.sh
			[ "$1" = "*" ] && { # attempt removal before an unconditional addition

_debug 4 "Unconditional call to processConfig({config: $_c, section: $2, option: $_o, value: $_v})."

				_counterCmd=${_uciCmd/add/del} # UCI 'list' item
				_counterCmd=${_counterCmd/set/delete} # UCI 'option' item
				uci -q $_counterCmd $_c.$2.$_o=$_v # discard 'Entry not found' message

_debug 4 "Attempted UCI call: 'uci -q $_counterCmd $_c.$2.$_o=$_v'."

				}
			uci -q $_uciCmd $_c.$2.$_o=$_v # return no message (always succeeds)
		;;

	esac
	return 0
}

# - - - - - - - - - #
