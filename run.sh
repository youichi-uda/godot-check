#!/usr/bin/env bash
# godot-check: the steps of the GitHub Action, also usable on any CI or by hand.
#
#   GODOT=<godot editor binary> run.sh <project dir> [check options...]
#
# The project needs the Godot MCP Pro add-on with ci/check.gd
# (addons/godot_mcp/ci/check.gd). When it is not there, the copy next to this
# script (addon/godot_mcp) is put in for the run and taken out afterwards; a
# Godot MCP Pro add-on of an older version is moved aside meanwhile and put back.
#
# Exit code: the check's (0 passed, 1 problems, 2 could not run).
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PROJECT="${1:?usage: run.sh <project dir> [options]}"
shift
GODOT="${GODOT:-godot}"
PROJECT="$(cd "$PROJECT" && pwd)" || { echo "godot-check: no folder $1" >&2; exit 2; }
[ -f "$PROJECT/project.godot" ] || { echo "::error title=godot-check::No project.godot in $PROJECT"; exit 2; }
command -v "$GODOT" > /dev/null 2>&1 || [ -x "$GODOT" ] || { echo "::error title=godot-check::Godot not found ($GODOT). Install it first, e.g. with chickensoft-games/setup-godot."; exit 2; }

# Windows: Godot names itself by the path it was started from, and the
# processes it starts through cmd.exe (the GUT tests) are found only by a name
# that ends in .exe. setup-godot's `godot` is a link without it, so Godot is
# started as godot.exe: by that name when it is the same file (Git Bash leaves
# .exe out of what `command -v` says), else as a link to (or copy of) that very
# file, in a temporary folder that is removed afterwards.
EXE_DIR=""
case "$(uname -s)" in
	MINGW* | MSYS* | CYGWIN*)
		found="$(command -v "$GODOT" 2> /dev/null || echo "$GODOT")"
		# A file in this folder that is not on the PATH: keep its folder.
		case "$found" in */* | *\\*) ;; *) [ -e "$found" ] && found="$PWD/$found" ;; esac
		case "$found" in
			*.exe | *.EXE) ;;
			*)
				if [ -f "$found.exe" ] && [ "$found" -ef "$found.exe" ]; then
					GODOT="$found.exe"
				else
					EXE_DIR="$(mktemp -d)" || { echo "::error title=godot-check::Could not make a temporary folder."; exit 2; }
					ln "$found" "$EXE_DIR/godot.exe" 2> /dev/null || cp "$found" "$EXE_DIR/godot.exe" || { echo "::error title=godot-check::Could not give $found the name godot.exe."; exit 2; }
					GODOT="$EXE_DIR/godot.exe"
				fi
				;;
		esac
		;;
esac

ADDON="$PROJECT/addons/godot_mcp"
PUT_IN=""
ASIDE=""
restore() {
	if [ -n "$PUT_IN" ]; then
		rm -rf "$ADDON"
		PUT_IN=""
	fi
	if [ -n "$ASIDE" ]; then
		mv "$ASIDE" "$ADDON" || echo "::error title=godot-check::Could not put the project's addons/godot_mcp back. It is in $ASIDE."
		ASIDE=""
	fi
	if [ -n "$EXE_DIR" ]; then
		rm -rf "$EXE_DIR"
		EXE_DIR=""
	fi
	return 0
}
trap restore EXIT

if [ ! -f "$ADDON/ci/check.gd" ]; then
	[ -d "$HERE/addon/godot_mcp" ] || { echo "::error title=godot-check::The project has no addons/godot_mcp/ci/check.gd and this copy of godot-check has no add-on to put in."; exit 2; }
	if [ -e "$ADDON" ]; then
		tmp="$(mktemp -d)" || { echo "::error title=godot-check::Could not make a temporary folder."; exit 2; }
		mv "$ADDON" "$tmp/godot_mcp" || { echo "::error title=godot-check::Could not move the project's addons/godot_mcp aside."; exit 2; }
		ASIDE="$tmp/godot_mcp"
		echo "godot-check: the project's addons/godot_mcp has no CI check (an older version); it is moved aside for the check and put back afterwards."
	fi
	# From here on the folder is ours to remove, whether the copy works or not.
	PUT_IN=1
	mkdir -p "$PROJECT/addons" && cp -r "$HERE/addon/godot_mcp" "$ADDON" || { echo "::error title=godot-check::Could not put the add-on into the project."; exit 2; }
fi

# Godot MCP Pro stays inert in these runs: no server, no autoloads written.
export GODOT_MCP_HEADLESS_CHILD=1

echo "::group::godot --import"
"$GODOT" --headless --path "$PROJECT" --import 2>&1
rc=$?
echo "::endgroup::"
if [ $rc -ne 0 ]; then
	echo "::error title=godot-check::godot --import failed (exit code $rc)."
	exit 2
fi

"$GODOT" --headless --path "$PROJECT" --script res://addons/godot_mcp/ci/check.gd -- "$@"
rc=$?
restore
exit $rc
