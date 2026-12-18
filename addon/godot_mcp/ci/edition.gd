## Which checks this copy of the CI check runs.
##
## The add-on inside Godot MCP Pro is "pro"; the public godot-check Action is
## built from it with NAME = "free" (mcp/ci-action/build.mjs). Since the owner's
## decision of 2026-12-18 the Action runs every check: build.mjs writes all of
## them into FREE_CHECKS. A check left out of FREE_CHECKS would be listed in the
## summary as part of Godot MCP Pro, and not run.

const NAME := "free"

const FREE_CHECKS := ["broken_references", "uid", "file_name_case", "scripts", "gdscript_warnings", "export_presets", "circular_dependencies", "scene_complexity", "unused_resources", "tests"]

const PRO_URL := "https://y1uda.itch.io/godot-mcp-pro?utm_source=godot-check&utm_medium=ci-summary"
