#!/bin/bash
# SymbiOS - Debian-based server management platform
# Copyright (c) 2026, Oliver Bohlen
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.

# symbios-file-sort-az.sh - Sort directory entries into a-z/0-9 buckets.
#
# General-purpose successor of the legacy media-tools "az" helper. It keeps
# the hardlink-preserving directory merge, the underscore bucket for names
# with non-alphanumeric characters and the optional case-insensitive merge.

function f_usage {
  cat << EOF
Usage: $(basename "$0") <directory> [-i]
Sort files and directories in <directory> into A-Z, a-z and 0-9 buckets.
Entries whose names do not start with a letter or digit go to '_'.
With -i, lowercase buckets are merged into the matching uppercase bucket.
Options:
  -h, --help   Show this help and exit 0
  -i           Merge lowercase buckets into uppercase buckets
Exit codes: 0 ok, 1 technical error, 2 usage error
EOF
}

function f_fail_usage {
  local f_msg="$1"
  [[ -z "${f_msg}" ]] || printf '%s\n' "${f_msg}" >&2
  f_usage >&2
  exit 2
}

case "${1:-}" in
  -h|--help)
    f_usage
    exit 0
    ;;
esac

[[ $# -ge 1 ]] || f_fail_usage "Missing directory argument."
[[ $# -le 2 ]] || f_fail_usage "Too many arguments."
g_sort_dir="$1"
g_ignore_case=0
if [[ $# -eq 2 ]]
then
  [[ "$2" == "-i" ]] || f_fail_usage "Unknown option: $2"
  g_ignore_case=1
fi

g_file_script_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
if [[ -r /etc/bash/gaboshlib.include ]]
then
  # shellcheck disable=SC1091
  source /etc/bash/gaboshlib.include
fi
if [[ ! -r "${g_file_script_dir}/symbios-lib.sh" ]]
then
  printf 'symbios-file-sort-az.sh: cannot read symbios-lib.sh\n' >&2
  exit 1
fi
# shellcheck disable=SC1090
source "${g_file_script_dir}/symbios-lib.sh"

for f_helper in g_echo g_echo_error g_echo_note
do
  if ! declare -F "${f_helper}" >/dev/null 2>&1
  then
    printf 'symbios-file-sort-az.sh: gaboshlib helper %s is missing\n' "${f_helper}" >&2
    exit 1
  fi
done

[[ -d "${g_sort_dir}" ]] || {
  g_echo_error "Not a directory: ${g_sort_dir}"
  exit 1
}
cd "${g_sort_dir}" || exit 1

# Merge an entry into its bucket. Directories keep their hardlinked contents.
function f_sort_entry {
  local f_prefix="$1"
  local f_entry="$2"
  local f_children=()

  mkdir -p "${f_prefix}"
  if [[ -d "${f_prefix}/${f_entry}" ]]
  then
    shopt -s nullglob
    f_children=( "${f_entry}"/* )
    shopt -u nullglob
    if (( ${#f_children[@]} > 0 ))
    then
      cp -lr "${f_children[@]}" "${f_prefix}/${f_entry}"/ && rm -r "${f_entry}"
    fi
  else
    mv -- "${f_entry}" "${f_prefix}"/
  fi
}

# Sort all entries by their first character, preserving the legacy order.
function f_sort_letters {
  local f_prefix f_entries=() f_entry
  for f_prefix in A B C D E F G H I J K L M N O P Q R S T U V W X Y Z \
                  a b c d e f g h i j k l m n o p q r s t u v w x y z 0 1 2 3 4 5 6 7 8 9
  do
    shopt -s nullglob
    f_entries=( "${f_prefix}"?* )
    shopt -u nullglob
    for f_entry in "${f_entries[@]}"
    do
      [[ -e "${f_entry}" || -L "${f_entry}" ]] || continue
      f_sort_entry "${f_prefix}" "${f_entry}"
    done
  done
}

# Move names with other leading characters into the underscore bucket.
function f_sort_special {
  local f_entries=()
  shopt -s nullglob
  f_entries=( ??* )
  shopt -u nullglob
  if (( ${#f_entries[@]} > 0 ))
  then
    mkdir -p _
    mv -- "${f_entries[@]}" _/
  fi
}

# Legacy -i parity: fold lowercase buckets into their uppercase bucket.
function f_merge_case {
  local f_lower f_upper f_children=()
  for f_lower in a b c d e f g h i j k l m n o p q r s t u v w x y z
  do
    f_upper="${f_lower^^}"
    [[ -d "${f_lower}" ]] || continue
    shopt -s nullglob
    f_children=( "${f_lower}"/* )
    shopt -u nullglob
    if (( ${#f_children[@]} > 0 )) && [[ -d "${f_upper}" ]]
    then
      mv -- "${f_children[@]}" "${f_upper}"/
    fi
    rmdir "${f_lower}" 2>/dev/null || true
  done
}

f_sort_letters
f_sort_special
if (( g_ignore_case == 1 ))
then
  f_merge_case
fi
g_echo_note "Sorted ${g_sort_dir}"
