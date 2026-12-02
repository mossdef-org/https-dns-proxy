# - - - - - - - - - - 
de_re_composeJSON() {
. /usr/share/libubox/jshn.sh
	local _arrays _curNS _e _fields _k _nameSpace _o _oCur=$2 _passedString="${1# }" _string _t _tbl
	for _o in $_passedString
		do
		json_get_type _t $_o
		case $_t in
			("object") # only 'containing' {}s are valid in the outer loop
#  
#  process the 'contained' {}
#  
				json_select $_o # address the 'contained' {}
				json_get_keys _k
#  
#  UCI has no concept of {}s
#   JSON array = 'list'
#	JSON boolean | int| string = 'option'
#  
				for _e in $_k
					do
					json_get_type _t $_e
					case $_t in
					(object) # {}s are invalid here (try recursing)
						de_re_composeJSON $_e $_o # recurse and process 'contained' {}
					;;
					(array)
						json_get_values _v $_e # UCI 'list' items values contain no 'space' characters
						_v=${_v// /,}
						_arrays="$_arrays $_e:$_t=$_v"
					;;
					(boolean|int|null|string)
						[ $_t == "null" ] && {
							_t="string"
							_v=
							}
						json_get_var _v $_e
						_fields="$_fields $_e:$_t=$_v"
					;;
					esac
					done
#
# at the recursing entrance to this function local variable _oCur is the name of a 'containing' {}
#
				[ $_oCur ] && [ $JSON_PREFIX = $_oCur ] &&
					continue
				json_set_namespace ${_oCur:+${_oCur}_}$_o _curNS
				json_init
				json_add_object $_o
				json_add_fields $_fields
				for _array in $_arrays
					do
					_name=${_array%%=*}
					_name=${_name# }
					_type=${_name#*:}
					_name=${_name%%:*}
					_value="${_array#*=}"
					_value="${_value//,/ }"
					json_add_array $_name
					for _string in $_value
						do
						json_add_string "" $_string
						done
					json_close_array
					done
				unset _arrays _fields _oContaining
				json_close_object # not strictly necessary
				json_set_namespace $_curNS # restore 'holding' {}
			;;
			(*) # other JSON types are invalid in this switch
				continue
			;;
		esac
		json_select ".."
		done
}
# - - - - - - - - - - 

# - - - - - - - - - - 
match_merge_JSON() {
# $1 = 'source' (UCI items) NS
#	the 'child' {} must be set with 'json_select()'
#
# $2 = 'target' (non-default JSON description) NS
#	the 'child' {} will be set with 'json_select()' based 
#	upon the format of the NS. When a 'delimiter' of '_' is
#	detected the RHS is the {} otherwise the NS value is used
#
# $3 = variable of the caller to receive unmatched items (optional)
	local _source=$1 _target=$2 _arraysSEQ _arraysString _c _childObject _curSEQ _f _force _i _kSource _kTarget _n _s _t _v
	json_set_namespace $_target
	json_select # parent {}
	[[ $_target == *"_"* ]] && [ $JSON_SIBLING ] && # test for 'contained {}' ('_' + suffix)
# was a 'sibling' NS set and does it exist?
# update the variable with the label of the 'sibling'
		eval JSON_SIBLING=${_target%_*}_$JSON_SIBLING
	_childObject=${_target#*_}
	json_select $_childObject
	json_get_keys _kTarget 
	json_set_namespace $_source # child {}s are not present
	json_get_keys _kSource # at this level a JSON element = UCI item
# iterate over 'source' UCI items and apply configured values to the
#  'target' NS
	for _i in $_kSource 
		do
		[[ ${_i:0:1} == "_" ]] &&
			{
			_kSource=${_kSource/$_i /} # remove UCI / UBUS item from UCI keys
			continue
			}
# process matched items or when JSON_FORCE is present
		if [[ "$_kTarget" == *" $_i "* || "$_kTarget" == *" $_i"* ]] || [ ${JSON_FORCE+set} ]
			then 
			{
			:
			}
		elif [ $JSON_SIBLING ]
			then
			json_set_namespace $JSON_SIBLING
			json_select # parent {}
			json_select ${JSON_SIBLING#*_}
			json_get_var _v $_i
			if [ $? ]
				then # test presence of this UCI item in a sibling {}
				{
				:
				}
				else
				continue
			fi
		else
			{
			continue
			}
		fi
		_kSource=${_kSource/ $_i/} # remove matched item from UCI keys (and leading 'space)
		json_set_namespace $_source
		json_get_type _t $_i
		case $_t in
			(array)
				json_get_values _v $_i # UCI 'list' items values contain no 'space' characters
				_v=${_v// /,}
				json_set_namespace $_target
				eval _arrays_$JSON_PREFIX=\"$_i:$_t=$_v \$_arrays_$JSON_PREFIX\"
			;;
			(boolean|int|null|string)
				[ $_t == "null" ] &&
					{
					_t="string"
					_v=
					}
				json_get_var _v $_i
				json_set_namespace $_target
				eval _fields_$JSON_PREFIX=\"$_i:$_t=$_v \$_fields_$JSON_PREFIX\"
			;;
		esac
		done
	json_set_namespace $_target
#
# 'eval' is necessary because 'ash / sh' does not support indirect referencing
#
	eval json_add_fields \$_fields_$JSON_PREFIX # overlays existing global variables in the NS
	eval _curSEQ=\$${JSON_PREFIX}JSON_SEQ # persist the 'table' counter for the NS
	eval _arraysString=\$_arrays_$JSON_PREFIX # copy the string ('eval' of a loop is not possible)
	for _f in $_arraysString # iterate over the string of 'array' fields
		do
# extract the CSV string, remove commas and loop over the value(s) of the item 
		_v="${_f#*=}"
		_v="${_v//,/ }"	
		_n=${_f%%:*} # extract the UCI item name
		json_get_var _arraySEQ $_n # (the 'helper' function prefixes the NS) item name ('J_An')
		[ $_arraySEQ ] && # do nothing when the JSON array is not defined
			{
			_arraySEQ=${_arraySEQ#J_A}
			eval _c=\$${JSON_PREFIX}S_J_A$_arraySEQ # 'S_J_An' is the # of array elements
			[ $_c ] || _c=0 # initialise when the array is empty (null)
			let _arraySEQ-- # 'json_add_array()' will increment the counter
			let ${JSON_PREFIX}JSON_SEQ=$_arraySEQ # update the 'table' number to overlay the 'array'
			_f=$(echo $_v | wc -w)
			[ $_f -lt $_c ] &&
				{
				let _f++
# unset 'J_An' environment variables > # of strings to add
				for _i in $(seq $_f $_c)
					do
					eval unset ${JSON_PREFIX}J_A$_i
					done
				}
			}
		json_add_array $_n # name of array element
		for _s in $_v
			do
			json_add_string "" $_s
			done
		json_close_array
# remove the array from the 'keys' of the 'containing {}' (duplicates confuse the 'jshn.sh' library)
		eval _c=\$${JSON_PREFIX}JSON_CUR # nested 'eval' are not possible
		eval ${JSON_PREFIX}K_$_c=\${${JSON_PREFIX}K_$_c% $_n}
		eval ${JSON_PREFIX}JSON_SEQ=$_curSEQ # restore the SEQ counter in the NS
		done
	[ ${3:+set} ] &&
		eval $3=\"$_kSource\" # return unmatched items(s)
}
# - - - - - - - - - - 

# - - - - - - - - - - 
build_unmatched () {
	local _curNS=$2 _k _unMatched=$1 _prevNS _t _v
		json_set_namespace "unMatched" _curNS
		json_init
		json_add_object "unMatched"
		for _k in ${_unMatched# }
			do
			json_set_namespace $_curNS _prevNS
			json_get_type _t $_k
			json_set_namespace $_prevNS _curNS
			case $_t in
			(array)
				json_set_namespace $_curNS _prevNS
				json_get_values _v $_k # UCI 'list' items values contain no 'space' characters
				json_set_namespace $_prevNS _curNS
				json_add_array $_k
				for _s in $_v
					do
					json_add_string "" $_s
					done
				json_close_array
			;;
			(boolean|int|null|string)
				[ $_t == "null" ] &&
					{
					_t="string"
					_v=
					}
				json_set_namespace $_curNS _prevNS
				json_get_var _v $_k
				json_set_namespace $_prevNS _curNS
				eval json_add_${_t} $_k $_v
			;;
			esac
			done
		json_close_object
		json_select "unMatched" # set child {} pointer
}
# - - - - - - - - - - 
