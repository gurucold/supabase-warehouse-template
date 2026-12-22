#!/usr/bin/env bash
# Sourced by the operator commands that show a name or another text of the database on the terminal (scripts/pairing-code.sh,
# scripts/break-glass-admin.sh, scripts/restore-users.sh). WH-759.
#
# HIDDEN_SIGNS is a PostgreSQL regular expression for signs nobody sees but a terminal or a reader of the text obeys: control characters
# (a terminal takes them as commands), marks that turn the direction of the text, and marks without width. Give it to psql with
# `-v "hidden=$HIDDEN_SIGNS"` and use regexp_replace(<text>, :'hidden', ' ', 'g'). The two joiners U+200C and U+200D stay: Gujarati is
# written with them.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  echo 'scripts/shown-text.sh is a sourced helper, not a command.' >&2
  exit 1
fi
# shellcheck disable=SC2034   # read by the scripts that source this file
HIDDEN_SIGNS='[\u0001-\u001F\u007F-\u009F\u00AD\u061C\u200B\u200E\u200F\u2028-\u202E\u2060-\u206F\uFEFF\uFFF9-\uFFFB]+'
