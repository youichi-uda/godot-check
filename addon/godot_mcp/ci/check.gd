extends SceneTree

## godot-check: checks a Godot project in CI, without an editor.
##
##   godot --headless --path <project> --import
##   godot --headless --path <project> --script res://addons/godot_mcp/ci/check.gd -- [options]
##
## Run --import first: UIDs are looked up in the cache it writes.
##
## Options (after --):
##   --github              GitHub annotations on stdout (default when GITHUB_ACTIONS=true)
##   --no-github           no annotations
##   --summary=<file>      Markdown summary, appended (default: $GITHUB_STEP_SUMMARY)
##   --junit=<file>        JUnit XML
##   --json=<file>         JSON
##   --path-prefix=<dir/>  put before res:// paths in reports, when the project
##                         is not at the top of the repository (e.g. game/)
##   --config=<res://...>  settings file (default res://godot-check.cfg)
##   --fail-on=error|warning|never
##   --skip=<id,id>        do not run these checks (ids below)
##   --only=<id,id>        run only these checks
##
## Exit code: 0 passed, 1 findings at or above --fail-on, 2 the check could not run.
##
## Nothing here runs the game, except the project's own tests (the tests check). Loading a script runs its static variable
## initializers, as Godot's own --check-only does.

const ADDON := "res://addons/godot_mcp/"
const Edition := preload("res://addons/godot_mcp/ci/edition.gd")
const VERSION := "0.1.0"

## In the order they run. Severity: what a finding of the check is, unless the
## settings file says otherwise.
const CHECKS := [
	{"id": "broken_references", "title": "Broken references", "severity": "error"},
	{"id": "uid", "title": "UIDs", "severity": "error"},
	{"id": "file_name_case", "title": "File names in the wrong case", "severity": "error"},
	{"id": "scripts", "title": "Scripts that do not compile", "severity": "error"},
	{"id": "gdscript_warnings", "title": "GDScript warnings", "severity": "warning"},
	{"id": "export_presets", "title": "Export presets", "severity": "error"},
	{"id": "circular_dependencies", "title": "Scenes that include each other", "severity": "error"},
	{"id": "scene_complexity", "title": "Heavy scenes", "severity": "warning"},
	{"id": "unused_resources", "title": "Unused files", "severity": "info"},
	{"id": "tests", "title": "Tests (GUT)", "severity": "error"},
]
const SEVERITIES := ["info", "warning", "error"]
const MAX_ANNOTATIONS := 50
const MAX_ROWS := 200

var _args := {}
var _cfg := ConfigFile.new()
var _findings: Array = []
var _status := {}  # check id -> {state, note, seconds}
var _in_cycles := {}  # scene paths that are part of a cycle
var _scene_sizes := {}  # scene path -> {nodes, depth}
var _fail_level := -1  # findings at this severity or above fail; -1: none do


func _initialize() -> void:
	_main.call_deferred()


func _main() -> void:
	_args = _parse_args(OS.get_cmdline_user_args())
	# The editors and Godot processes started from here (the language server,
	# --check-only, the tests) inherit this: Godot MCP Pro stays inert in them,
	# so it neither starts its server nor writes autoloads into project.godot.
	OS.set_environment("GODOT_MCP_HEADLESS_CHILD", "1")
	var cfg_path := str(_args.get("config", "res://godot-check.cfg"))
	if _args.has("config") and not FileAccess.file_exists(cfg_path):
		_fatal("There is no settings file %s." % cfg_path)
		return
	if FileAccess.file_exists(cfg_path) and _cfg.load(cfg_path) != OK:
		_fatal("Could not read the settings file %s." % cfg_path)
		return
	if not FileAccess.file_exists("res://.godot/uid_cache.bin"):
		_fatal("The project has not been imported. Run `godot --headless --path <project> --import` first: UIDs are looked up in what it writes.")
		return
	var fail_on := str(_args.get("fail-on", _setting("godot_check", "fail_on", "error")))
	if not fail_on in ["error", "warning", "never"]:
		_fatal("--fail-on must be error, warning or never, not '%s'." % fail_on)
		return
	_fail_level = SEVERITIES.find(fail_on) if fail_on != "never" else -1
	var ids := CHECKS.map(func(c: Dictionary) -> String: return c["id"])
	var skip := _id_list("skip")
	var only := _id_list("only")
	for id: String in skip + only:
		if not id in ids:
			_fatal("There is no check '%s'. The checks are: %s." % [id, ", ".join(PackedStringArray(ids))])
			return

	for check: Dictionary in CHECKS:
		var id: String = check["id"]
		var severity := _severity_of(id)
		if severity == "off" or id in skip or (not only.is_empty() and not id in only):
			_status[id] = {"state": "off", "note": "turned off in the settings" if severity == "off" else "turned off (--skip / --only)"}
			continue
		if Edition.NAME == "free" and not id in Edition.FREE_CHECKS:
			_status[id] = {"state": "pro", "note": "part of Godot MCP Pro"}
			continue
		var started := Time.get_ticks_msec()
		var before := _findings.size()
		var note: String = await call("_check_" + id)
		var capped := _cfg.has_section_key("severity", id)
		for i: int in range(before, _findings.size()):
			var f: Dictionary = _findings[i]
			f["check"] = id
			if not f.has("severity"):
				f["severity"] = severity
			elif capped and SEVERITIES.find(f["severity"]) > SEVERITIES.find(severity):
				f["severity"] = severity  # the settings lowered this check
		_status[id] = {"state": "failed" if note.begins_with("FAILED: ") else "ran", "note": note.trim_prefix("FAILED: "), "seconds": (Time.get_ticks_msec() - started) / 1000.0}

	_findings = _findings.filter(func(f: Dictionary) -> bool: return not _excluded(str(f.get("file", ""))))
	var failed_checks := _status.values().filter(func(s: Dictionary) -> bool: return s["state"] == "failed").size()
	var at_or_above := _findings.filter(_fails).size()
	var result := "error" if failed_checks > 0 else ("failed" if at_or_above > 0 else "passed")

	_print_console(result)
	var github := str(OS.get_environment("GITHUB_ACTIONS")) == "true"
	if _args.has("github"):
		github = true
	if _args.has("no-github"):
		github = false
	if github:
		_print_annotations()
	var written := true
	var summary := str(_args.get("summary", OS.get_environment("GITHUB_STEP_SUMMARY")))
	if not summary.is_empty():
		written = _append_file(summary, _markdown(result)) and written
	if _args.has("junit"):
		written = _write_file(str(_args["junit"]), _junit()) and written
	if _args.has("json"):
		written = _write_file(str(_args["json"]), JSON.stringify(_json(result), "  ")) and written
	if not written:
		quit(2)  # a report that was asked for is missing
		return
	quit(2 if result == "error" else (1 if result == "failed" else 0))


# ── Checks. Each adds findings and returns a note ("" or "FAILED: why"). ─────

## An @abstract class (Godot 4.5+) compiles but cannot be instantiated.
func _is_abstract(path: String) -> bool:
	var s: Script = ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE)
	return s != null and s.has_method("is_abstract") and bool(s.call("is_abstract"))


func _check_broken_references() -> String:
	var cmd := _command("reference_commands.gd")
	if cmd == null:
		return "FAILED: reference_commands.gd is missing from the add-on"
	# The whole scan, not the tool's first 1000: the verdict and the exclusions
	# need every finding; the reports limit what they show.
	var out: Dictionary = cmd.call("_scan", "res://", _include_addons())
	var incomplete: bool = cmd.get("_incomplete")
	cmd.queue_free()
	for b: Dictionary in out.get("broken", []):
		var target := str(b.get("path", "")) if not str(b.get("path", "")).is_empty() else str(b.get("uid", ""))
		var what := str(b.get("setting", b.get("kind", "")))
		target = target.c_escape()
		var msg := ("%s is not there (%s)." if b.get("problem") == "missing" else "%s was not imported: the import failed or the file is damaged (%s).") % [target, what]
		var finding := {"file": b.get("file", ""), "line": b.get("line", 0)}
		if b.get("kind") == "string":
			# Only written in a text, not loaded there: often a file the game
			# writes at run time, or a path for another project.
			if b.get("problem") == "missing":
				msg = "%s is named in a string and is not there. If it is loaded at run time, it is missing; if the game writes it, or it is meant for another project, exclude it." % target
			finding["severity"] = "warning"
		var candidates: Array = b.get("candidates", [])
		if not candidates.is_empty():
			var names := candidates.slice(0, 3).map(func(c: Variant) -> String: return str(c.get("path", c)) if c is Dictionary else str(c))
			msg += " It may be: %s." % ", ".join(PackedStringArray(names))
		finding["message"] = msg
		_add(finding)
	for o: Dictionary in out.get("outdated", []):
		_add({"file": o.get("file", ""), "line": o.get("line", 0), "severity": "warning",
			"message": "%s is an old path. It still works because the UID leads to %s. Saving the file in Godot writes the new path." % [o.get("path", ""), o.get("now_at", "")]})
	return "the project has too many files: not all were looked into" if incomplete else ""


func _check_uid() -> String:
	var owners := {}  # uid text -> [files]
	var files := _files(func(p: String) -> bool: return true, true)
	for path: String in files:
		var ext := path.get_extension().to_lower()
		if ext in ["tscn", "tres"]:
			var head := _first_line(path)
			var own := _attr(head, "uid")
			if head.begins_with("[gd_") and own.begins_with("uid://"):
				_own(owners, own, path)
			_check_written_uids(path)
		elif ext == "uid":
			_own(owners, _read(path).strip_edges(), path.trim_suffix(".uid"))
		elif ext == "import":
			for line: String in _read(path).split("\n"):
				if line.begins_with("uid="):
					_own(owners, line.trim_prefix("uid=").strip_edges().trim_prefix("\"").trim_suffix("\""), path.trim_suffix(".import"))
					break
	for uid: String in owners:
		var list: Array = owners[uid]
		if list.size() > 1:
			for path: String in list:
				var others := list.filter(func(p: String) -> bool: return p != path)
				_add({"file": path, "line": 1, "message": "%s is also the UID of %s. Godot finds only one of them by this UID. Give one of them a new UID (duplicate the file in Godot, or delete its .uid and import again)." % [uid, ", ".join(PackedStringArray(others))]})
	return _check_uid_files_in_git()


## A path written with other capital letters than the file has. Windows and
## macOS find the file anyway, so it works in the editor there; Linux, Android,
## the web and the exported .pck do not.
func _check_file_name_case() -> String:
	var refs := _command("reference_commands.gd")
	if refs == null:
		return "FAILED: reference_commands.gd is missing from the add-on"
	var exact := {}
	var lower := {}  # lower case path -> path as it is on disk
	for path: String in _files(func(p: String) -> bool: return true, false):
		exact[path] = true
		lower[path.to_lower()] = path
	var sources: Array = []
	for file: String in refs.call("_project_files", _include_addons()):
		for ref: Dictionary in refs.call("_references_of", file):
			ref["file"] = file
			sources.append(ref)
	for ref: Dictionary in refs.call("_project_settings_references"):
		ref["file"] = "res://project.godot"
		sources.append(ref)
	refs.queue_free()
	for ref: Dictionary in sources:
		var target := str(ref.get("path", "")).split("::")[0]
		if not target.begins_with("res://") or exact.has(target):
			continue
		var on_disk: String = lower.get(target.to_lower(), "")
		if on_disk.is_empty():
			continue  # not there at all: the broken references check reports it
		var where := str(ref.get("setting", ""))
		var finding := {"file": ref["file"], "line": int(ref.get("line", 0)) if where.is_empty() else _line_of(_read("res://project.godot"), where.substr(where.find("/") + 1) + "="),
			"message": "%s is written %s, but the file is %s. Windows and macOS find it anyway; Linux, Android, the web and the exported game do not." % [on_disk.get_file(), target, on_disk]}
		if ref.get("kind") == "string":
			finding["severity"] = "warning"  # only named in a string: it may never be loaded
		_add(finding)
	return ""


## In one .tscn/.tres: an ext_resource whose path is there but whose UID does
## not lead to it.
func _check_written_uids(path: String) -> void:
	var lines := _read(path).split("\n")
	for i: int in lines.size():
		var line: String = lines[i]
		if not line.begins_with("[ext_resource"):
			continue
		var uid := _attr(line, "uid")
		var target := _attr(line, "path")
		if not uid.begins_with("uid://") or target.is_empty() or not FileAccess.file_exists(target):
			continue
		var id := ResourceUID.text_to_id(uid)
		if id == ResourceUID.INVALID_ID or not ResourceUID.has_id(id):
			_add({"file": path, "line": i + 1, "severity": "warning",
				"message": "The UID %s of %s is unknown, so Godot falls back to the path and warns (\"invalid UID\"). Open and save %s in Godot to write the right UID." % [uid, target, path.get_file()]})
			continue
		var by_uid := ResourceUID.get_id_path(id)
		if by_uid != target and FileAccess.file_exists(by_uid):
			_add({"file": path, "line": i + 1,
				"message": "The UID %s leads to %s, but the path says %s. Godot loads %s." % [uid, by_uid, target, by_uid]})


## Godot 4.4+ keeps the UID of a script or shader in <file>.uid and that of an
## imported file in <file>.import. Not in Git, a clone gets new UIDs, and every
## reference by UID to the file breaks there.
func _check_uid_files_in_git() -> String:
	var info := Engine.get_version_info()
	var out: Array = []
	var dir := ProjectSettings.globalize_path("res://")
	if OS.execute("git", ["-c", "core.quotepath=off", "-C", dir, "ls-files", "--", "."], out, false) != 0 or out.is_empty():
		return "not compared with Git: this is no Git repository, or git did not answer"
	var tracked := {}
	for name: String in str(out[0]).split("\n", false):
		tracked["res://" + name.strip_edges()] = true
	if tracked.size() == 0:
		return "not compared with Git: no file of the project is in Git"
	var missing := {"uid": [], "import": []}
	for path: String in tracked:
		if _skipped(path) or _excluded(path):
			continue
		var ext := path.get_extension().to_lower()
		var sidecar := ""
		if ext in ["gd", "gdshader", "gdshaderinc", "cs"] and (info["major"] > 4 or info["minor"] >= 4):
			sidecar = path + ".uid"
		elif FileAccess.file_exists(path + ".import"):
			sidecar = path + ".import"
		if not sidecar.is_empty() and FileAccess.file_exists(sidecar) and not tracked.has(sidecar):
			missing[sidecar.get_extension()].append(path)
	for kind: String in missing:
		var files: Array = missing[kind]
		files.sort()
		if files.size() <= 5:
			for path: String in files:
				_add({"file": path, "line": 0, "severity": "warning",
					"message": "%s.%s is not in Git. Each clone then gives %s a new UID: Godot warns \"invalid UID\" there, and what refers to it only by UID breaks. Commit %s.%s." % [path.get_file(), kind, path.get_file(), path.get_file(), kind]})
			continue
		var ignored := OS.execute("git", ["-C", dir, "check-ignore", "-q", "--", ProjectSettings.globalize_path(files[0]) + "." + kind], [], false) == 0
		var shown := ", ".join(PackedStringArray(files.slice(0, 5).map(func(p: String) -> String: return p.trim_prefix("res://"))))
		_add({"file": files[0], "line": 0, "severity": "warning",
			"message": "%d .%s files are not in Git%s (%s, …). Each clone then gives these files new UIDs: Godot warns \"invalid UID\" there, and what refers to them only by UID breaks. Commit the .%s files%s." % [files.size(), kind, " because .gitignore leaves them out" if ignored else "", shown, kind, " (remove *.%s from .gitignore)" % kind if ignored else ""]})
	return ""


func _check_scripts() -> String:
	var suspects: Array = []
	var cs := 0
	for path: String in _files(func(p: String) -> bool: return p.get_extension().to_lower() in ["gd", "cs"], false):
		if path.get_extension().to_lower() == "cs":
			cs += 1
			continue
		var s: Script = ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE)
		if s == null or not s.can_instantiate():
			suspects.append(path)  # an error, or an @abstract class
	var godot := OS.get_executable_path()
	var project := ProjectSettings.globalize_path("res://")
	var error_line := RegEx.create_from_string("(?:SCRIPT ERROR|ERROR): ((?:Parse|Compile) Error: .*)")
	var where := RegEx.create_from_string("at: .*\\((res://.*):(\\d+)\\)")
	for path: String in suspects:
		var out: Array = []
		var code := OS.execute(godot, ["--headless", "--path", project, "--check-only", "--script", path], out, true)
		var text := str(out[0] if not out.is_empty() else "")
		var lines := text.split("\n")
		var found := false
		for i: int in lines.size():
			var m := error_line.search(lines[i])
			if m == null:
				continue
			var file := path
			var line := 0
			if i + 1 < lines.size():
				var w := where.search(lines[i + 1])
				if w != null:
					file = w.get_string(1)
					line = w.get_string(2).to_int()
			_add({"file": file, "line": line, "message": m.get_string(1).strip_edges()})
			found = true
		if found or _is_abstract(path):
			continue
		# Not instantiable, not @abstract, and no error line we know: still a
		# script that does not work. Show what Godot said.
		var said := ""
		for l: String in lines:
			if "ERROR" in l:
				said = l.strip_edges()
				break
		if code == -1:
			said = "the check could not start Godot"
		_add({"file": path, "line": 0, "message": "Godot could not compile this script%s." % ((": " + said) if not said.is_empty() else "")})
	return "%d C# scripts not checked (they need a build)" % cs if cs > 0 else ""


## Godot's own analyzer, through the language server of a headless editor
## started for this: the warnings the script editor shows, as the project's
## Debug > GDScript settings set them (a warning set to "error" fails).
func _check_gdscript_warnings() -> String:
	var lsp := _command("gdscript_lint_commands.gd")
	if lsp == null:
		return "FAILED: gdscript_lint_commands.gd is missing from the add-on"
	var scripts := _files(func(p: String) -> bool: return p.get_extension().to_lower() == "gd", false)
	if scripts.is_empty():
		lsp.queue_free()
		return "no GDScript files"
	var port := 6100 + randi() % 800
	var editor := OS.create_process(OS.get_executable_path(), ["--headless", "--editor", "--path", ProjectSettings.globalize_path("res://"), "--lsp-port", str(port)])
	if editor <= 0:
		lsp.queue_free()
		return "FAILED: could not start a headless editor for the language server"
	var note := await _lsp_warnings(lsp, port, scripts)
	OS.kill(editor)
	lsp.queue_free()
	return note


func _lsp_warnings(lsp: Node, port: int, scripts: Array) -> String:
	var timeout := int(_setting("gdscript_warnings", "timeout_sec", 120)) * 1000
	var deadline := Time.get_ticks_msec() + timeout
	var tcp := StreamPeerTCP.new()
	while Time.get_ticks_msec() < deadline:
		if tcp.get_status() == StreamPeerTCP.STATUS_NONE or tcp.get_status() == StreamPeerTCP.STATUS_ERROR:
			tcp = StreamPeerTCP.new()
			tcp.connect_to_host("127.0.0.1", port)
		tcp.poll()
		if tcp.get_status() == StreamPeerTCP.STATUS_CONNECTED:
			break
		await create_timer(0.25).timeout
	if tcp.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		return "FAILED: the language server of the headless editor did not answer within %d s" % (timeout / 1000)
	var root_uri: String = lsp.call("_file_uri", ProjectSettings.globalize_path("res://").trim_suffix("/"))
	var reader := {"buf": PackedByteArray()}
	lsp.call("_lsp_send", tcp, {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"processId": null, "rootUri": root_uri, "capabilities": {}}})
	# Another editor on this port would announce gdscript_client/changeWorkspace:
	# its analysis is of another project, so nothing is sent to it.
	var seen := {"workspace": ""}
	var init: Dictionary = await lsp.call("_lsp_wait", tcp, reader, deadline, func(m: Dictionary) -> bool:
		if m.get("method", "") == "gdscript_client/changeWorkspace":
			seen["workspace"] = str(m.get("params", {}).get("path", ""))
		return m.get("id", null) is float and int(m["id"]) == 1)
	if init.is_empty():
		tcp.disconnect_from_host()
		return "FAILED: the language server on port %d did not answer initialize" % port
	var other := str(seen["workspace"])
	if not other.is_empty() and lsp.call("_norm_dir", other) != lsp.call("_norm_dir", ProjectSettings.globalize_path("res://")):
		tcp.disconnect_from_host()
		return "FAILED: the language server on port %d belongs to another project (%s). Run the check again." % [port, other]
	lsp.call("_lsp_send", tcp, {"jsonrpc": "2.0", "method": "initialized", "params": {}})
	var waiting := {}  # uri key -> res path
	for path: String in scripts:
		var uri: String = lsp.call("_file_uri", ProjectSettings.globalize_path(path))
		waiting[lsp.call("_uri_key", uri)] = path
		lsp.call("_lsp_send", tcp, {"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": uri, "languageId": "gdscript", "version": 1, "text": _read(path)}}})
	var is_diagnostics := func(m: Dictionary) -> bool: return m.get("method") == "textDocument/publishDiagnostics"
	while not waiting.is_empty() and Time.get_ticks_msec() < deadline:
		var msg: Dictionary = await lsp.call("_lsp_wait", tcp, reader, deadline, is_diagnostics)
		if msg.is_empty():
			break
		var key: String = lsp.call("_uri_key", str(msg["params"].get("uri", "")))
		if not waiting.has(key):
			continue
		var path: String = waiting[key]
		waiting.erase(key)
		for d: Dictionary in msg["params"].get("diagnostics", []):
			var severity := int(d.get("severity", 2))
			var code := str(d.get("code", ""))
			if severity == 1 and code.is_empty():
				continue  # a compile error: the scripts check reports it
			var finding := {"file": path, "line": int(d.get("range", {}).get("start", {}).get("line", -1)) + 1,
				"message": "%s%s" % [("%s: " % code) if not code.is_empty() else "", str(d.get("message", ""))]}
			if severity == 1:
				finding["severity"] = "error"  # the project treats this warning as an error
			_add(finding)
	tcp.disconnect_from_host()
	if not waiting.is_empty():
		return "FAILED: no answer for %d of %d scripts (e.g. %s)" % [waiting.size(), scripts.size(), waiting.values()[0]]
	return ""


func _check_export_presets() -> String:
	var path := "res://export_presets.cfg"
	if not FileAccess.file_exists(path):
		_add({"file": "res://project.godot", "line": 0, "severity": "warning",
			"message": "There is no export_presets.cfg, so an export in CI has no presets. If the project is exported in CI, commit export_presets.cfg (Project > Export)."})
		return ""
	var presets := ConfigFile.new()
	if presets.load(path) != OK:
		_add({"file": path, "line": 0, "message": "Godot cannot read export_presets.cfg."})
		return ""
	var text := _read(path)
	for section: String in presets.get_sections():
		if section.ends_with(".options") or not section.begins_with("preset."):
			continue
		var name := str(presets.get_value(section, "name", section))
		var line := _line_of(text, "[%s]" % section)
		if str(presets.get_value(section, "export_path", "")).is_empty():
			_add({"file": path, "line": line, "severity": "warning",
				"message": "The preset \"%s\" has no export path. `godot --export-release \"%s\" <file>` still works, but the editor's Export All skips it." % [name, name]})
		var filter := str(presets.get_value(section, "export_filter", "all_resources"))
		if filter in ["resources", "scenes"]:
			for file: Variant in presets.get_value(section, "export_files", PackedStringArray()):
				if not FileAccess.file_exists(str(file)):
					_add({"file": path, "line": line, "message": "The preset \"%s\" exports %s, which is not there." % [name, file]})
		var options := section + ".options"
		if presets.has_section(options):
			for key: String in presets.get_section_keys(options):
				if "password" in key.to_lower() and not str(presets.get_value(options, key, "")).is_empty():
					_add({"file": path, "line": _line_of(text, key + "="),
						"message": "The preset \"%s\" has a password in %s, and export_presets.cfg is usually committed. Empty it here and set it in CI from a secret (Godot 4.3+ keeps it in .godot/export_credentials.cfg)." % [name, key]})
	return ""


func _check_circular_dependencies() -> String:
	var cmd := _command("analysis_commands.gd")
	if cmd == null:
		return "FAILED: analysis_commands.gd is missing from the add-on"
	var r: Dictionary = await cmd.get_commands()["detect_circular_dependencies"].call({"include_addons": _include_addons()})
	cmd.queue_free()
	if r.has("error"):
		return "FAILED: " + str(r["error"].get("message", r["error"]))
	for cycle: Array in r["result"].get("circular_dependencies", []):
		if cycle.all(func(p: Variant) -> bool: return _in_gdignore(str(p))):
			continue  # all in folders Godot leaves out (.gdignore); a cycle through one is still reported
		for scene: Variant in cycle:
			_in_cycles[str(scene)] = true
		# The ring, without the first scene repeated at its end, begun at its
		# first scene outside .gdignore folders and exclusions: the finding is
		# there, whatever order the scenes were found in.
		var ring: Array = cycle.slice(0, cycle.size() - 1) if cycle.size() > 1 and str(cycle[-1]) == str(cycle[0]) else cycle.duplicate()
		var at := -1  # a scene that is neither in a .gdignore folder nor excluded
		var outside := -1  # else one that is at least not in a .gdignore folder
		for i: int in ring.size():
			if _in_gdignore(str(ring[i])):
				continue
			if outside == -1:
				outside = i
			if not _excluded(str(ring[i])):
				at = i
				break
		at = at if at != -1 else maxi(outside, 0)
		ring = ring.slice(at) + ring.slice(0, at)
		var first := str(ring[0])
		var next := str(ring[1]) if ring.size() > 1 else first
		_add({"file": first, "line": _line_of(_read(first), "path=\"%s\"" % next),
			"message": "These scenes include each other: %s. Godot cannot load them." % " -> ".join(PackedStringArray(ring + [first]))})
	return ""


## From the saved scene's state, with instanced scenes counted in. Nothing is
## instantiated, so no script of the game runs.
func _check_scene_complexity() -> String:
	var max_nodes := int(_setting("scene_complexity", "max_nodes", 1000))
	var max_depth := int(_setting("scene_complexity", "max_depth", 15))
	var checked := 0
	for path: String in _files(func(p: String) -> bool: return p.get_extension().to_lower() == "tscn", false):
		if _in_cycles.has(path):
			continue
		var size := _scene_size(path, [])
		if size.is_empty():
			continue
		checked += 1
		if int(size["nodes"]) > max_nodes:
			_add({"file": path, "line": 0, "message": "%d nodes, with instanced scenes (limit %d). Split it, or load parts when they are needed." % [size["nodes"], max_nodes]})
		if int(size["depth"]) > max_depth:
			_add({"file": path, "line": 0, "message": "Nested %d levels deep (limit %d)." % [size["depth"], max_depth]})
	return "scenes measured: %d" % checked


func _scene_size(path: String, stack: Array) -> Dictionary:
	if _scene_sizes.has(path):
		return _scene_sizes[path]
	if path in stack or _in_cycles.has(path):
		return {}
	var packed := ResourceLoader.load(path, "PackedScene") as PackedScene
	if packed == null:
		return {}
	var state := packed.get_state()
	var nodes := 0
	var depth := 0
	for i: int in state.get_node_count():
		var at := state.get_node_path(i)
		var d := 0 if str(at) == "." else at.get_name_count()
		nodes += 1
		var instance := state.get_node_instance(i)
		if instance != null and not instance.resource_path.is_empty():
			var sub := _scene_size(instance.resource_path, stack + [path])
			if not sub.is_empty():
				nodes += int(sub["nodes"]) - 1  # its root is this node
				d += int(sub["depth"])
		depth = maxi(depth, d)
	_scene_sizes[path] = {"nodes": nodes, "depth": depth}
	return _scene_sizes[path]


func _check_unused_resources() -> String:
	var cmd := _command("analysis_commands.gd")
	if cmd == null:
		return "FAILED: analysis_commands.gd is missing from the add-on"
	var r: Dictionary = await cmd.get_commands()["find_unused_resources"].call({"include_addons": _include_addons()})
	cmd.queue_free()
	if r.has("error"):
		return "FAILED: " + str(r["error"].get("message", r["error"]))
	var ignore: Array = Array(_setting("unused_resources", "ignore", PackedStringArray()))
	for path: Variant in r["result"].get("unused_resources", []):
		if ignore.any(func(g: String) -> bool: return str(path).match(g)) or _in_gdignore(str(path)):
			continue
		_add({"file": path, "line": 0, "message": "No scene, resource, script or setting refers to it. Paths put together at run time are not seen: check before deleting."})
	return ""


## The project's GUT tests, through GUT's own command line, in a child process.
## gdUnit4 has its own Action (MikeSchulze/gdUnit4-action); it is not run here.
func _check_tests() -> String:
	if not FileAccess.file_exists("res://addons/gut/gut_cmdln.gd"):
		if DirAccess.dir_exists_absolute("res://addons/gdUnit4"):
			return "gdUnit4 is not run here: use MikeSchulze/gdUnit4-action in a step of its own"
		return "no GUT in the project (addons/gut)"
	var cmd := _command("headless_commands.gd")
	if cmd == null:
		return "FAILED: headless_commands.gd is missing from the add-on"
	var params := {"timeout_sec": float(_setting("tests", "timeout_sec", 600))}
	var dirs: Variant = _setting("tests", "dirs", PackedStringArray())
	if not Array(dirs).is_empty():
		params["dirs"] = Array(dirs)
	elif not FileAccess.file_exists("res://.gutconfig.json"):
		var found := ["res://test", "res://tests"].filter(func(d: String) -> bool: return DirAccess.dir_exists_absolute(d))
		if found.is_empty():
			_add({"file": "res://project.godot", "line": 0, "severity": "warning", "message": "GUT is installed, but there is no res://test, res://tests or .gutconfig.json. Set [tests] dirs in the settings."})
			cmd.queue_free()
			return ""
		params["dirs"] = found
	var r: Dictionary = await cmd.get_commands()["run_gut_tests"].call(params)
	cmd.queue_free()
	if r.has("error"):
		return "FAILED: " + str(r["error"].get("message", r["error"])) + " " + str(r["error"].get("data", {}).get("suggestion", ""))
	var out: Dictionary = r["result"]
	if out.get("timed_out", false):
		_add({"file": "res://addons/gut/gut_cmdln.gd", "line": 0, "message": "The tests did not finish within %d s. Raise [tests] timeout_sec in the settings." % int(params["timeout_sec"])})
		return ""
	if out.get("no_tests", false):
		_add({"file": "res://project.godot", "line": 0, "severity": "warning", "message": "GUT ran no test. Set [tests] dirs in the settings, or add .gutconfig.json."})
		return ""
	var failed := 0
	for suite: Dictionary in out.get("suites", []):
		for case: Dictionary in suite.get("cases", []):
			if str(case.get("status", "")) == "fail" or (case.has("message") and str(case.get("status", "")) != "pending" and str(case.get("status", "")) != "pass"):
				failed += 1
				var detail := str(case.get("detail", "")).strip_edges()
				var at := RegEx.create_from_string("at line (\\d+)").search(detail + " " + str(case.get("message", "")))
				_add({"file": str(suite.get("script", "")), "line": at.get_string(1).to_int() if at != null else 0,
					"message": "%s failed: %s" % [case.get("name", "?"), (str(case.get("message", "")) + " " + detail).strip_edges().left(300)]})
	if failed == 0 and not out.get("passed", false):
		_add({"file": "res://addons/gut/gut_cmdln.gd", "line": 0, "message": "GUT ended with exit code %s and no failed test in its report. Its output ends: %s" % [out.get("exit_code", "?"), str(out.get("raw_output", "")).right(300)]})
	var totals: Dictionary = out.get("totals", {})
	return "%d tests, %d passed" % [int(totals.get("tests", 0)), int(totals.get("passing", 0))] if not totals.is_empty() else ""


# ── Reports ──────────────────────────────────────────────────────────────────

func _print_console(result: String) -> void:
	print("godot-check %s (%s) on Godot %s" % [VERSION, Edition.NAME, Engine.get_version_info()["string"]])
	for f: Dictionary in _sorted():
		print("%-7s %s%s  [%s] %s" % [f["severity"].to_upper(), _shown(f["file"]), (":%d" % f["line"]) if int(f["line"]) > 0 else "", f["check"], f["message"]])
	var counts := _counts()
	print("godot-check: %s (%d errors, %d warnings, %d notes)" % [result.to_upper(), counts["error"], counts["warning"], counts["info"]])
	for check: Dictionary in CHECKS:
		var s: Dictionary = _status.get(check["id"], {})
		if s.get("state") == "failed":
			printerr("godot-check: the check %s could not run: %s" % [check["id"], s.get("note", "")])


func _print_annotations() -> void:
	# GitHub shows 10 of each kind per step and 50 per job; the summary has all.
	var kind := {"error": "error", "warning": "warning", "info": "notice"}
	var all := _sorted()
	if all.size() > MAX_ANNOTATIONS:
		print("::notice title=godot-check::%d more findings are in the job summary and the reports." % (all.size() - MAX_ANNOTATIONS))
	for f: Dictionary in all.slice(0, MAX_ANNOTATIONS):
		var props := "file=%s" % _escape_prop(_shown(f["file"]))
		if int(f["line"]) > 0:
			props += ",line=%d" % int(f["line"])
		props += ",title=%s" % _escape_prop("godot-check: " + _title(f["check"]))
		print("::%s %s::%s" % [kind[f["severity"]], props, _escape_data(f["message"])])


func _markdown(result: String) -> String:
	var counts := _counts()
	var icon: String = {"passed": "✅", "failed": "❌", "error": "⚠️"}[result]
	var md := "## %s godot-check: %s\n\n" % [icon, {"passed": "passed", "failed": "found problems", "error": "a check could not run"}[result]]
	md += "%d errors, %d warnings, %d notes · Godot %s · godot-check %s\n\n" % [counts["error"], counts["warning"], counts["info"], Engine.get_version_info()["string"], VERSION]
	md += "| Check | Result | Errors | Warnings | Notes |\n|---|---|---:|---:|---:|\n"
	var pro: Array = []
	for check: Dictionary in CHECKS:
		var id: String = check["id"]
		var s: Dictionary = _status.get(id, {})
		var mine := _findings.filter(func(f: Dictionary) -> bool: return f["check"] == id)
		var e := mine.filter(func(f: Dictionary) -> bool: return f["severity"] == "error").size()
		var w := mine.filter(func(f: Dictionary) -> bool: return f["severity"] == "warning").size()
		var n := mine.size() - e - w
		var state := str(s.get("state", ""))
		if state == "pro":
			pro.append(check["title"])
		var shown: String = {"ran": "❌" if e > 0 else ("⚠️" if w > 0 else "✅"), "off": "off", "pro": "in Godot MCP Pro", "failed": "could not run"}.get(state, state)
		var note := str(s.get("note", ""))
		md += "| %s | %s%s | %s | %s | %s |\n" % [check["title"], shown, (" · " + _md_cell(note)) if not note.is_empty() and state in ["ran", "failed"] else "", e if state == "ran" else "", w if state == "ran" else "", n if state == "ran" else ""]
	var sorted := _sorted()
	md += _md_rows("Problems", sorted.filter(func(f: Dictionary) -> bool: return f["severity"] != "info"), true)
	md += _md_rows("Notes", sorted.filter(func(f: Dictionary) -> bool: return f["severity"] == "info"), false)
	if Edition.NAME == "free":
		if not pro.is_empty():
			md += "\nNot checked here: %s. These checks are part of [Godot MCP Pro](%s).\n" % [", ".join(PackedStringArray(pro)), Edition.PRO_URL]
		if counts["error"] + counts["warning"] > 0:
			md += "\nGodot MCP Pro lets your AI assistant repair broken references and UIDs in the editor, with a diff first: [Godot MCP Pro](%s).\n" % Edition.PRO_URL
	elif _findings.any(func(f: Dictionary) -> bool: return f["check"] in ["broken_references", "uid"] and f["severity"] != "info"):
		md += "\nTo fix broken references in the editor, ask your AI assistant to run `find_broken_references`, then `repair_references` (Godot MCP Pro).\n"
	return md + "\n"


func _md_rows(title: String, rows: Array, open: bool) -> String:
	if rows.is_empty():
		return ""
	var md := "\n<details%s><summary>%s (%d)</summary>\n\n| | File | |\n|---|---|---|\n" % [" open" if open else "", title, rows.size()]
	for f: Dictionary in rows.slice(0, MAX_ROWS):
		md += "| %s | `%s%s` | %s |\n" % [{"error": "❌", "warning": "⚠️", "info": "ℹ️"}[f["severity"]], _shown(f["file"]), (":%d" % f["line"]) if int(f["line"]) > 0 else "", _md_cell(f["message"])]
	if rows.size() > MAX_ROWS:
		md += "\n…and %d more: see the JSON or JUnit report.\n" % (rows.size() - MAX_ROWS)
	return md + "\n</details>\n"


func _junit() -> String:
	var tally := {"failures": 0, "errors": 0, "skipped": 0}
	var x := ""
	for check: Dictionary in CHECKS:
		var id: String = check["id"]
		var s: Dictionary = _status.get(id, {})
		x += "    <testcase classname=\"godot-check\" name=\"%s\" time=\"%.3f\">\n" % [id, float(s.get("seconds", 0.0))]
		var mine := _findings.filter(func(f: Dictionary) -> bool: return f["check"] == id)
		var errors := mine.filter(_fails)  # the findings that fail the run (--fail-on)
		var state := str(s.get("state", ""))
		if state in ["off", "pro"]:
			tally["skipped"] += 1
			x += "      <skipped message=\"%s\"/>\n" % _xml(str(s.get("note", "")))
		elif state == "failed":
			tally["errors"] += 1
			x += "      <error message=\"%s\"/>\n" % _xml(str(s.get("note", "")))
		elif not errors.is_empty():
			tally["failures"] += 1
			x += "      <failure message=\"%d found\">%s</failure>\n" % [errors.size(), _xml("\n".join(PackedStringArray(errors.map(_line_text))))]
		# A check that could not run has no <failure>: what it found is all shown here.
		var others := mine if state == "failed" else mine.filter(func(f: Dictionary) -> bool: return not _fails(f))
		if not others.is_empty():
			x += "      <system-out>%s</system-out>\n" % _xml("\n".join(PackedStringArray(others.map(_line_text))))
		x += "    </testcase>\n"
	var counts := "tests=\"%d\" failures=\"%d\" errors=\"%d\" skipped=\"%d\"" % [CHECKS.size(), tally["failures"], tally["errors"], tally["skipped"]]
	return "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<testsuites name=\"godot-check\" %s>\n  <testsuite name=\"godot-check\" %s>\n%s  </testsuite>\n</testsuites>\n" % [counts, counts, x]


func _json(result: String) -> Dictionary:
	var checks := {}
	for check: Dictionary in CHECKS:
		checks[check["id"]] = _status.get(check["id"], {})
	return {"tool": "godot-check", "version": VERSION, "edition": Edition.NAME, "godot": Engine.get_version_info()["string"],
		"result": result, "counts": _counts(), "checks": checks,
		"findings": _sorted().map(func(f: Dictionary) -> Dictionary:
			var g := f.duplicate()
			g["file"] = _shown(f["file"])
			return g)}


# ── Helpers ──────────────────────────────────────────────────────────────────

func _fails(f: Dictionary) -> bool:
	return _fail_level != -1 and SEVERITIES.find(f["severity"]) >= _fail_level


func _parse_args(args: PackedStringArray) -> Dictionary:
	var out := {}
	for a: String in args:
		if not a.begins_with("--"):
			continue
		var eq := a.find("=")
		if eq == -1:
			out[a.substr(2)] = true
		else:
			out[a.substr(2, eq - 2)] = a.substr(eq + 1)
	return out


func _fatal(message: String) -> void:
	printerr("godot-check: " + message)
	if str(OS.get_environment("GITHUB_ACTIONS")) == "true":
		print("::error title=godot-check::" + _escape_data(message))
	quit(2)


## --skip / --only, and the same lists from the settings ([godot_check] skip / only).
func _id_list(name: String) -> Array:
	var raw: Variant = _args.get(name, _setting("godot_check", name, ""))
	var list: Array = Array(raw) if raw is PackedStringArray or raw is Array else str(raw).split(",", false)
	return list.map(func(s: Variant) -> String: return str(s).strip_edges()).filter(func(s: String) -> bool: return not s.is_empty())


func _setting(section: String, key: String, default: Variant) -> Variant:
	return _cfg.get_value(section, key, default)


func _severity_of(id: String) -> String:
	var default: String = CHECKS.filter(func(c: Dictionary) -> bool: return c["id"] == id)[0]["severity"]
	var s := str(_setting("severity", id, default))
	return s if s in SEVERITIES or s == "off" else default


func _include_addons() -> bool:
	return bool(_setting("godot_check", "include_addons", false))


func _excluded(path: String) -> bool:
	for glob: Variant in _setting("godot_check", "exclude", PackedStringArray()):
		if path.match(str(glob)):
			return true
	return false


## In a folder (or below one) that has a .gdignore: Godot leaves it out.
func _in_gdignore(path: String) -> bool:
	var dir := path.get_base_dir()
	while dir.begins_with("res://") and dir != "res://":
		if FileAccess.file_exists(dir.path_join(".gdignore")):
			return true
		dir = dir.get_base_dir()
	return false


func _skipped(path: String) -> bool:
	return path.begins_with(ADDON) or (path.begins_with("res://addons/") and not _include_addons())


func _command(file: String) -> Node:
	if not FileAccess.file_exists(ADDON + "commands/" + file):
		return null
	var cmd: Node = load(ADDON + "commands/" + file).new()
	root.add_child(cmd)
	return cmd


## Project files that `want` accepts, without .godot, hidden folders and
## folders with a .gdignore. `sidecars` keeps .uid and .import files.
func _files(want: Callable, sidecars: bool) -> Array:
	var out: Array = []
	var dirs: Array = ["res://"]
	while not dirs.is_empty():
		var at: String = dirs.pop_back()
		var dir := DirAccess.open(at)
		if dir == null or FileAccess.file_exists(at.path_join(".gdignore")):
			continue
		for d: String in dir.get_directories():
			var sub := at.path_join(d)
			if not d.begins_with(".") and not _skipped(sub + "/"):
				dirs.append(sub)
		for f: String in dir.get_files():
			var path := at.path_join(f)
			var ext := f.get_extension().to_lower()
			if (sidecars or not ext in ["uid", "import"]) and want.call(path):
				out.append(path)
	out.sort()
	return out


func _own(owners: Dictionary, uid: String, path: String) -> void:
	if not uid.begins_with("uid://"):
		return
	if not owners.has(uid):
		owners[uid] = []
	if not path in owners[uid]:
		owners[uid].append(path)


func _attr(line: String, name: String) -> String:
	var at := line.find(" %s=\"" % name)
	if at == -1:
		return ""
	at += name.length() + 3
	var end := line.find("\"", at)
	return line.substr(at, end - at) if end != -1 else ""


func _read(path: String) -> String:
	var f := FileAccess.open(path, FileAccess.READ)
	return f.get_as_text() if f != null else ""


func _first_line(path: String) -> String:
	var f := FileAccess.open(path, FileAccess.READ)
	return f.get_line() if f != null else ""


func _line_of(text: String, needle: String) -> int:
	var at := text.find(needle)
	return 0 if at == -1 else text.substr(0, at).count("\n") + 1


func _add(f: Dictionary) -> void:
	f["file"] = str(f.get("file", ""))
	f["line"] = int(f.get("line", 0))
	_findings.append(f)


func _counts() -> Dictionary:
	var c := {"error": 0, "warning": 0, "info": 0}
	for f: Dictionary in _findings:
		c[f["severity"]] += 1
	return c


func _sorted() -> Array:
	var out := _findings.duplicate()
	out.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		var sa := SEVERITIES.find(a["severity"])
		var sb := SEVERITIES.find(b["severity"])
		if sa != sb:
			return sa > sb
		if a["file"] != b["file"]:
			return a["file"] < b["file"]
		return a["line"] < b["line"])
	return out


func _shown(path: String) -> String:
	if not path.begins_with("res://"):
		return path
	return str(_args.get("path-prefix", "")) + path.trim_prefix("res://")


func _title(id: String) -> String:
	for check: Dictionary in CHECKS:
		if check["id"] == id:
			return check["title"]
	return id


func _line_text(f: Dictionary) -> String:
	return "%s%s: %s" % [_shown(f["file"]), (":%d" % f["line"]) if int(f["line"]) > 0 else "", f["message"]]


func _escape_data(s: String) -> String:
	return s.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


func _escape_prop(s: String) -> String:
	return _escape_data(s).replace(":", "%3A").replace(",", "%2C")


func _md_cell(s: String) -> String:
	return s.replace("|", "\\|").replace("\n", " ")


func _xml(s: String) -> String:
	return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace("\"", "&quot;")


func _write_file(path: String, text: String) -> bool:
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		printerr("godot-check: could not write %s" % path)
		return false
	f.store_string(text)
	f.close()
	return _written(path, text.to_utf8_buffer().size())


func _append_file(path: String, text: String) -> bool:
	var f := FileAccess.open(path, FileAccess.READ_WRITE) if FileAccess.file_exists(path) else FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		printerr("godot-check: could not write %s" % path)
		return false
	f.seek_end()
	var had := f.get_position()
	f.store_string(text)
	f.close()
	return _written(path, had + text.to_utf8_buffer().size())


## Closing writes what was buffered, and that can fail (a full disk): the file
## is measured again.
func _written(path: String, size: int) -> bool:
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null or f.get_length() != size:
		printerr("godot-check: could not write all of %s" % path)
		return false
	return true
