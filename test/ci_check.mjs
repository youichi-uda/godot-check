#!/usr/bin/env node
// Tests of godot-check (addons/godot_mcp/ci/check.gd) and of the Action
// (action.yml, run.sh), against a real Godot, without an editor.
//
//   node mcp/addon_tests/ci_check.mjs <godot editor binary>   (Godot MCP Pro)
//   node test/ci_check.mjs <godot editor binary>              (godot-check repository)
//
// Each case builds a throwaway project in the temp folder. Exits 1 on any
// failure.
import { execFileSync, spawnSync } from "node:child_process";
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const MCP = join(HERE, "..");
// The add-on that is tested, and the Action around it. In Godot MCP Pro the
// Action is built first (build.mjs); in the godot-check repository both are
// there, and build.mjs rewrites these two lines.
const ADDON_SRC = join(HERE, "..", "addon", "godot_mcp");
const ACTION_SRC = join(HERE, "..");
const EDITION = /^const NAME := "(\w+)"$/m.exec(readFileSync(join(ADDON_SRC, "ci", "edition.gd"), "utf8"))[1];
const GODOT = process.argv[2];
if (!GODOT) throw new Error("usage: ci_check.mjs <godot editor binary>");
const [MAJOR, MINOR] = execFileSync(GODOT, ["--version"], { encoding: "utf8" }).trim().split(".").map(Number);
const ABSTRACT = MAJOR > 4 || MINOR >= 5;  // @abstract came with Godot 4.5
const PNG = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==", "base64");

// A stand-in for GUT's command line (the real GUT is tested in godot-check-e2e):
// writes a JUnit report with one passing and one failing test.
const FAKE_GUT = `extends SceneTree
func _initialize() -> void:
	var junit := ""
	for a in OS.get_cmdline_args():
		if a.begins_with("-gjunit_xml_file="):
			junit = a.trim_prefix("-gjunit_xml_file=")
	var f := FileAccess.open(junit, FileAccess.WRITE)
	f.store_string('<?xml version="1.0"?><testsuites><testsuite name="res://test/test_a.gd" tests="2" failures="1" skipped="0"><testcase name="test_ok" status="pass" time="0.1"/><testcase name="test_bad" status="fail" time="0.1"><failure message="failed"><![CDATA[Expected 1, got 2 at line 7]]></failure></testcase></testsuite></testsuites>')
	f.close()
	quit(1)
`;

let failures = 0;
let checks = 0;
function expect(ok, what) {
  checks++;
  if (ok) console.log(`PASS ${what}`);
  else { failures++; console.log(`FAIL ${what}`); }
}

function project(name, files) {
  const dir = mkdtempSync(join(tmpdir(), `godot-check-${name}-`));
  writeFileSync(join(dir, "project.godot"), `config_version=5\n\n[application]\n\nconfig/name="${name}"\n${files["project.godot+"] ?? ""}`);
  for (const [path, body] of Object.entries(files)) {
    if (path === "project.godot+") continue;
    mkdirSync(dirname(join(dir, path)), { recursive: true });
    writeFileSync(join(dir, path), body);
  }
  return dir;
}

function withAddon(dir) {
  cpSync(ADDON_SRC, join(dir, "addons", "godot_mcp"), { recursive: true });
  return dir;
}

function godot(dir, args) {
  return spawnSync(GODOT, ["--headless", "--path", dir, ...args], { encoding: "utf8", timeout: 300000 });
}

function check(dir, extra = []) {
  const json = join(dir, "..", `${dir.split(/[\\/]/).pop()}.json`);
  const r = godot(dir, ["--script", "res://addons/godot_mcp/ci/check.gd", "--", "--no-github", `--json=${json}`, ...extra]);
  return { code: r.status, out: r.stdout + r.stderr, report: existsSync(json) ? JSON.parse(readFileSync(json, "utf8")) : null };
}

function has(report, check, severity, file, line) {
  return report.findings.some((f) => f.check === check && f.severity === severity && f.file === file && (line === undefined || f.line === line));
}

function git(dir, ...args) {
  execFileSync("git", ["-C", dir, "-c", "user.email=test@example.com", "-c", "user.name=test", "-c", "core.autocrlf=false", ...args], { stdio: "ignore" });
}

// ── 1. Every kind of problem ─────────────────────────────────────────────────
{
  const dir = withAddon(project("broken", {
    "art/used.png": PNG,
    "art/unused.png": PNG,
    "scenes/main.tscn": `[gd_scene load_steps=4 format=3]

[ext_resource type="Texture2D" path="res://art/used.png" id="1"]
[ext_resource type="Texture2D" path="res://art/missing.png" id="2"]
[ext_resource type="PackedScene" path="res://scenes/a.tscn" id="3"]

[node name="Main" type="Node2D"]

[node name="S" type="Sprite2D" parent="."]
texture = ExtResource("1")

[node name="S2" type="Sprite2D" parent="."]
texture = ExtResource("2")

[node name="A" parent="." instance=ExtResource("3")]
`,
    "scenes/a.tscn": `[gd_scene load_steps=2 format=3]\n\n[ext_resource type="PackedScene" path="res://scenes/b.tscn" id="1"]\n\n[node name="A" type="Node2D"]\n\n[node name="B" parent="." instance=ExtResource("1")]\n`,
    "scenes/b.tscn": `[gd_scene load_steps=2 format=3]\n\n[ext_resource type="PackedScene" path="res://scenes/a.tscn" id="1"]\n\n[node name="B" type="Node2D"]\n`,
    "bad.gd": "extends Node\nfunc _ready():\n\tvar x = \n",
    "ignored/.gdignore": "",
    "ignored/x.tscn": `[gd_scene load_steps=2 format=3]\n\n[ext_resource type="PackedScene" path="res://ignored/y.tscn" id="1"]\n\n[node name="X" type="Node"]\n\n[node name="Y" parent="." instance=ExtResource("1")]\n`,
    "ignored/y.tscn": `[gd_scene load_steps=2 format=3]\n\n[ext_resource type="PackedScene" path="res://ignored/x.tscn" id="1"]\n\n[node name="Y" type="Node"]\n\n[node name="X" parent="." instance=ExtResource("1")]\n`,
    "ignored/unused.png": PNG,
    // A cycle through an ignored folder is still reported (see below).
    "loop/p.tscn": `[gd_scene load_steps=2 format=3]\n\n[ext_resource type="PackedScene" path="res://ignored/q.tscn" id="1"]\n\n[node name="P" type="Node"]\n\n[node name="Q" parent="." instance=ExtResource("1")]\n`,
    "ignored/q.tscn": `[gd_scene load_steps=2 format=3]\n\n[ext_resource type="PackedScene" path="res://loop/p.tscn" id="1"]\n\n[node name="Q" type="Node"]\n\n[node name="P" parent="." instance=ExtResource("1")]\n`,
    ...(ABSTRACT ? { "abstract.gd": "@abstract\nclass_name AbstractThing\nextends Node\n" } : {}),
    "save.gd": "extends Node\nfunc save():\n\tFileAccess.open(\"res://saves/slot1.json\", FileAccess.WRITE)\n",
    "export_presets.cfg": `[preset.0]

name="Windows Desktop"
platform="Windows Desktop"
runnable=true
export_filter="resources"
export_files=PackedStringArray("res://scenes/main.tscn", "res://scenes/gone.tscn")
export_path=""

[preset.0.options]

codesign/password="hunter2"
`,
    "project.godot+": `run/main_scene="res://scenes/main.tscn"\n`,
  }));
  godot(dir, ["--import"]);
  const { code, report, out } = check(dir);
  expect(code === 1, `broken project: exit code 1 (got ${code})`);
  expect(report?.edition === EDITION, `broken project: edition ${EDITION}`);
  if (report) {
    expect(has(report, "broken_references", "error", "scenes/main.tscn", 4), "missing ext_resource is an error at its line");
    expect(has(report, "broken_references", "warning", "save.gd", 3), "a path only named in a string is a warning");
    expect(has(report, "scripts", "error", "bad.gd", 3), "parse error with file and line");
    expect(!report.findings.some((f) => f.file === "abstract.gd"), "an @abstract class is no error");
    expect(has(report, "export_presets", "error", "export_presets.cfg", 12), "password in export_presets.cfg");
    expect(has(report, "export_presets", "error", "export_presets.cfg", 1), "exported file not there");
    expect(has(report, "export_presets", "warning", "export_presets.cfg", 1), "preset without export path");
    expect(has(report, "circular_dependencies", "error", "scenes/a.tscn"), "scenes that include each other");
    expect(has(report, "unused_resources", "info", "art/unused.png"), "unused file is a note");
    expect(!report.findings.some((f) => f.file === "art/used.png"), "a used file is not reported");
    expect(!report.findings.some((f) => f.check !== "circular_dependencies" && f.file.startsWith("ignored/"))
      && !report.findings.some((f) => f.check === "circular_dependencies" && f.message.includes("ignored/x.tscn")), "nothing only in a folder with a .gdignore is reported");
    expect(has(report, "circular_dependencies", "error", "loop/p.tscn"), "a cycle through a .gdignore folder is still reported, at the scene outside it");
    expect(report.checks.scene_complexity.state === "ran", "scene complexity ran");
    expect(report.checks.uid.note.includes("Git"), "uid: says it did not compare with Git outside a repository");
    expect(!out.includes("Nonexistent function 'get_edited_scene_root'"), "no editor call without an editor");
  }
  const strict = check(dir, ["--fail-on=never"]);
  expect(strict.code === 0, "--fail-on=never: exit code 0");
  const junitOf = (extra) => {
    const x = join(dir, "..", `${dir.split(/[\\/]/).pop()}.xml`);
    check(dir, [`--junit=${x}`, ...extra]);
    return existsSync(x) ? readFileSync(x, "utf8") : "";
  };
  expect(/<testsuites[^>]* failures="0"/.test(junitOf(["--fail-on=never"])), "JUnit: no failures when nothing fails the run (--fail-on=never)");
  const noCfg = check(dir, ["--config=res://nope.cfg"]);
  expect(noCfg.code === 2 && noCfg.out.includes("nope.cfg"), "a settings file that was asked for and is not there: exit code 2");
  const noDir = godot(dir, ["--script", "res://addons/godot_mcp/ci/check.gd", "--", "--no-github", "--fail-on=never", `--json=${join(dir, "no", "such", "dir", "r.json")}`]);
  expect(noDir.status === 2, `a report that cannot be written: exit code 2 (got ${noDir.status})`);
  writeFileSync(join(dir, "godot-check.cfg"), `[severity]\nscripts="off"\nexport_presets="warning"\n\n[godot_check]\nexclude=PackedStringArray("res://scenes/*")\n`);
  const cfg = check(dir);
  expect(cfg.report?.checks.scripts.state === "off", "settings file: a check turned off");
  expect(cfg.report && !cfg.report.findings.some((f) => f.file.startsWith("scenes/")), "settings file: excluded folder");
  writeFileSync(join(dir, "godot-check.cfg"), `[godot_check]\nonly=PackedStringArray("circular_dependencies")\nexclude=PackedStringArray("res://scenes/a.tscn")\n`);
  const part = check(dir);
  expect(part.report && has(part.report, "circular_dependencies", "error", "scenes/b.tscn"), "settings file: a cycle with one scene excluded is reported at the other");
  expect(cfg.report && cfg.report.findings.filter((f) => f.check === "export_presets").every((f) => f.severity === "warning"), "settings file: severity changed");
}

// ── 1b. JUnit follows --fail-on: a project with only a warning and a note ────
{
  const dir = withAddon(project("junit", {
    "art/unused.png": PNG,
    "save.gd": "extends Node\nfunc save():\n\tFileAccess.open(\"res://saves/slot1.json\", FileAccess.WRITE)\n",
  }));
  godot(dir, ["--import"]);
  const junitOf = (failOn) => {
    const x = join(dir, "..", `${dir.split(/[\\/]/).pop()}-${failOn}.xml`);
    if (existsSync(x)) rmSync(x);
    check(dir, [`--junit=${x}`, `--fail-on=${failOn}`, "--only=broken_references,unused_resources"]);
    return existsSync(x) ? readFileSync(x, "utf8") : "";
  };
  const fails = (xml, id) => new RegExp(`<testcase[^>]*name="${id}"[^>]*>\\s*<failure`).test(xml);
  const w = junitOf("warning");
  const e = junitOf("error");
  expect(fails(w, "broken_references") && !fails(w, "unused_resources"), "JUnit: with --fail-on=warning a warning is a failure, a note is not");
  expect(!fails(e, "broken_references") && e.includes("slot1.json"), "JUnit: with --fail-on=error the warning is no failure, and is still in the report");
}

// ── 2. UIDs, in a Git repository ─────────────────────────────────────────────
{
  const dir = withAddon(project("uids", { "a.png": PNG, "b.png": PNG, "c.png": PNG, "s.gd": "extends Node\n" }));
  godot(dir, ["--import"]);
  const uidOf = (f) => /uid="([^"]+)"/.exec(readFileSync(join(dir, f), "utf8"))[1];
  const ua = uidOf("a.png.import");
  const ub = uidOf("b.png.import");
  writeFileSync(join(dir, "main.tscn"), `[gd_scene load_steps=4 format=3 uid="uid://cmainmainmain"]

[ext_resource type="Texture2D" uid="uid://bogusbogus12" path="res://a.png" id="1"]
[ext_resource type="Texture2D" uid="${ua}" path="res://b.png" id="2"]
[ext_resource type="Script" path="res://s.gd" id="3"]

[node name="Main" type="Node2D"]
script = ExtResource("3")
`);
  writeFileSync(join(dir, "dup.tscn"), `[gd_scene format=3 uid="uid://cmainmainmain"]\n\n[node name="Dup" type="Node"]\n`);
  writeFileSync(join(dir, "c.png.import"), readFileSync(join(dir, "c.png.import"), "utf8").replace(/^uid=.*$/m, `uid="${ub}"`));
  writeFileSync(join(dir, ".gitignore"), ".godot/\naddons/godot_mcp/\n");
  git(dir, "init", "-q");
  git(dir, "add", "-A");
  git(dir, "rm", "-q", "--cached", "s.gd.uid");
  git(dir, "commit", "-qm", "init");
  godot(dir, ["--import"]);
  const { report } = check(dir);
  if (!report) expect(false, "uids: a report");
  else {
    expect(has(report, "uid", "error", "b.png") && has(report, "uid", "error", "c.png"), "two files with one UID");
    expect(has(report, "uid", "error", "main.tscn", 1) && has(report, "uid", "error", "dup.tscn", 1), "two scenes with one UID");
    expect(has(report, "uid", "error", "main.tscn", 4), "a UID that leads to another file");
    expect(has(report, "uid", "warning", "main.tscn", 3), "an unknown UID (Godot's \"invalid UID\")");
    expect(has(report, "uid", "warning", "s.gd"), ".uid file not in Git");
    expect(!report.findings.some((f) => f.file === "a.png" && f.check === "uid"), "a.png itself is fine");
  }
}

// ── 3. A sound project passes ────────────────────────────────────────────────
{
  const dir = withAddon(project("sound", {
    "icon.png": PNG,
    "main.gd": "extends Node2D\nfunc _ready() -> void:\n\tprint(Util.value)\n",
    "util.gd": "extends Node\nvar value := 1\n",
    "main.tscn": `[gd_scene load_steps=3 format=3]\n\n[ext_resource type="Script" path="res://main.gd" id="1"]\n[ext_resource type="Texture2D" path="res://icon.png" id="2"]\n\n[node name="Main" type="Node2D"]\nscript = ExtResource("1")\n\n[node name="Icon" type="Sprite2D" parent="."]\ntexture = ExtResource("2")\n`,
    "export_presets.cfg": `[preset.0]\n\nname="Linux"\nplatform="Linux"\nexport_filter="all_resources"\nexport_path="build/game.x86_64"\n\n[preset.0.options]\n\n`,
    "project.godot+": `run/main_scene="res://main.tscn"\n\n[autoload]\n\nUtil="*res://util.gd"\n`,
  }));
  godot(dir, ["--import"]);
  writeFileSync(join(dir, ".gitignore"), ".godot/\naddons/godot_mcp/\n");
  git(dir, "init", "-q");
  git(dir, "add", "-A");
  git(dir, "commit", "-qm", "init");
  const { code, report, out } = check(dir);
  expect(code === 0, `sound project: exit code 0 (got ${code})`);
  expect(report && report.counts.error === 0 && report.counts.warning === 0, `sound project: no errors or warnings ${report ? JSON.stringify(report.findings.slice(0, 3)) : out.slice(-400)}`);
}

// ── 3b. GDScript warnings from the language server; --skip / --only ─────────
{
  const dir = withAddon(project("warnings", {
    "w.gd": "extends Node\nfunc f(a):\n\tvar unused = 1\n\tvar x: int = 2.5\n\treturn x\n",
    "ok.gd": "extends Node\nfunc g() -> int:\n\treturn 1\n",
    "project.godot+": "\n[debug]\n\ngdscript/warnings/narrowing_conversion=2\n\n[editor_plugins]\n\nenabled=PackedStringArray(\"res://addons/godot_mcp/plugin.cfg\")\n",
  }));
  godot(dir, ["--import"]);
  const before = readFileSync(join(dir, "project.godot"), "utf8");
  const { code, report } = check(dir, ["--only=gdscript_warnings,scripts"]);
  if (existsSync(join(ADDON_SRC, "plugin.cfg"))) {
    expect(readFileSync(join(dir, "project.godot"), "utf8") === before, "warnings: the enabled plugin stays inert in the analyzer's editor (project.godot unchanged)");
  }
  expect(code === 1, `warnings: exit code 1 because a warning is set to error (got ${code})`);
  if (report) {
    expect(has(report, "gdscript_warnings", "warning", "w.gd", 2) && has(report, "gdscript_warnings", "warning", "w.gd", 3), "warnings: UNUSED_PARAMETER and UNUSED_VARIABLE with their lines");
    expect(report.findings.some((f) => f.file === "w.gd" && f.line === 4 && f.severity === "error"), "warnings: a warning the project sets to error fails");
    expect(!report.findings.some((f) => f.file === "ok.gd"), "warnings: a clean script has none");
    expect(report.checks.uid.state === "off" && report.checks.scripts.state === "ran", "--only runs only the named checks");
  }
  const skipped = check(dir, ["--skip=gdscript_warnings"]);
  expect(skipped.report?.checks.gdscript_warnings.state === "off", "--skip turns a check off");
  const wrong = check(dir, ["--skip=nonsense"]);
  expect(wrong.code === 2, "--skip with an unknown check: exit code 2");
}

// ── 3c. Tests: a stand-in for GUT's command line (the real GUT is not here) ──
{
  const dir = withAddon(project("tests", { "addons/gut/gut_cmdln.gd": FAKE_GUT, "test/test_a.gd": "extends Node\n" }));
  godot(dir, ["--import"]);
  const { code, report } = check(dir, ["--only=tests"]);
  expect(code === 1, `tests: a failed test fails the check (got ${code})`);
  expect(report && has(report, "tests", "error", "test/test_a.gd", 7), "tests: the failed test with its script and line");
  expect(report?.checks.tests.note === "2 tests, 1 passed", `tests: totals in the note (${report?.checks.tests.note})`);
  const none = withAddon(project("notests", { "main.gd": "extends Node\n" }));
  godot(none, ["--import"]);
  const n = check(none, ["--only=tests"]);
  expect(n.code === 0 && n.report?.checks.tests.note.includes("no GUT"), "tests: a project without GUT passes and says so");
}

// ── 3d. File names in the wrong case ────────────────────────────────────────
{
  const dir = withAddon(project("case", {
    "Art/Hero.png": PNG,
    "main.tscn": `[gd_scene load_steps=2 format=3]\n\n[ext_resource type="Texture2D" path="res://art/hero.png" id="1"]\n\n[node name="Main" type="Sprite2D"]\ntexture = ExtResource("1")\n`,
    "main.gd": "extends Node\nconst HERO = preload(\"res://Art/Hero.png\")\nvar other = load(\"res://Art/hero.PNG\")\nvar text = \"res://art/HERO.png\"\nvar later = load(\n\t\"res://art/HERO.png\")\n",
    "project.godot+": `run/main_scene="res://Main.tscn"\n`,
  }));
  godot(dir, ["--import"]);
  const { report } = check(dir, ["--only=file_name_case"]);
  if (!report) expect(false, "case: a report");
  else {
    expect(has(report, "file_name_case", "error", "main.tscn", 3), "case: ext_resource with other capitals");
    expect(has(report, "file_name_case", "error", "main.gd", 3), "case: load() with other capitals");
    expect(!has(report, "file_name_case", "error", "main.gd", 2), "case: the exact name is fine");
    expect(has(report, "file_name_case", "warning", "main.gd", 4) && !has(report, "file_name_case", "error", "main.gd", 4), "case: a path only named in a string is a warning");
    // The scan reads one line at a time: a path on the line after load( is
    // taken for a plain string, so it is a warning (known limit).
    expect(has(report, "file_name_case", "warning", "main.gd", 6), "case: load( with the path on the next line is a warning (known limit)");
    expect(report.findings.some((f) => f.file === "project.godot" && f.line > 0), "case: a project setting, with its line");
  }
}

// ── 4. Not imported: the check refuses ───────────────────────────────────────
{
  const dir = withAddon(project("fresh", { "main.gd": "extends Node\n" }));
  const { code, out } = check(dir);
  expect(code === 2 && out.includes("--import"), "not imported: exit code 2 and says to import first");
}

// ── 5. The Action, through run.sh, on a project with an older add-on ───────
{
  let action = ACTION_SRC;
  if (!action) {
    // Godot MCP Pro: build the godot-check repository first, with both
    // spellings of --out.
    const tmp = mkdtempSync(join(tmpdir(), "godot-check-action-"));
    const build = join(MCP, "ci-action", "build.mjs");
    execFileSync(process.execPath, [build, `--out=${join(tmp, "eq")}`], { stdio: "ignore" });
    expect(existsSync(join(tmp, "eq", "action.yml")), "build.mjs --out=<dir>");
    execFileSync(process.execPath, [build, "--out", join(tmp, "a")], { stdio: "ignore" });
    action = join(tmp, "a");
    // A link as --out, also written "link/" and "link/.": refused, and what it
    // leads to is left alone.
    const target = join(tmp, "target");
    mkdirSync(target);
    writeFileSync(join(target, "keep.txt"), "keep");
    const link = join(tmp, "link");
    try { symlinkSync(target, link, "junction"); } catch { /* no links here */ }
    if (existsSync(link)) {
      for (const spelled of [link, link + "/", link + "/."]) {
        const r = spawnSync(process.execPath, [build, "--out", spelled], { encoding: "utf8" });
        expect(r.status !== 0 && existsSync(join(target, "keep.txt")), `build.mjs refuses a link as --out (${spelled.slice(tmp.length)})`);
      }
    }
    expect(existsSync(join(action, "action.yml")) && existsSync(join(action, "test", "ci_check.mjs")), "build.mjs --out <dir>: action.yml at the top, and the tests");
  }
  const dir = project("action", {
    "scenes/main.tscn": `[gd_scene load_steps=2 format=3]\n\n[ext_resource type="Texture2D" path="res://art/missing.png" id="1"]\n\n[node name="Main" type="Sprite2D"]\ntexture = ExtResource("1")\n`,
    "addons/godot_mcp/plugin.cfg": "[plugin]\n\nname=\"Godot MCP Pro\"\nversion=\"1.20.0\"\nscript=\"plugin.gd\"\n",
    "addons/gut/gut_cmdln.gd": FAKE_GUT,
    "test/test_a.gd": "extends Node\n",
  });
  // On Windows, Godot as setup-godot installs it: a name without .exe. The
  // tests are started through cmd.exe, which needs the .exe (run.sh sees to it).
  let godot = GODOT;
  let binDir = null;
  if (process.platform === "win32") {
    // GODOT may be a name on the PATH; the real editor, not the _console.exe
    // wrapper (which needs its own name next to the editor).
    let file = GODOT;
    if (!existsSync(file)) {
      const where = spawnSync("where", [GODOT], { encoding: "utf8" });
      file = (where.stdout || "").split(/\r?\n/).find((l) => l.trim()) ?? GODOT;
    }
    const real = file.replace(/_console\.exe$/i, ".exe");
    binDir = mkdtempSync(join(tmpdir(), "godot-check-bin-"));
    godot = join(binDir, "godot");
    cpSync(existsSync(real) ? real : file, godot);
  }
  const json = join(dir, "..", `${dir.split(/[\\/]/).pop()}-action.json`);
  let r;
  try {
    r = spawnSync("bash", [join(action, "run.sh"), dir, "--no-github", `--json=${json}`], { encoding: "utf8", env: { ...process.env, GODOT: godot }, timeout: 600000 });
  } finally {
    if (binDir) rmSync(binDir, { recursive: true, force: true });
  }
  const report = existsSync(json) ? JSON.parse(readFileSync(json, "utf8")) : null;
  expect(report?.edition === "free", "Action: edition free");
  expect(report && Object.values(report.checks).every((c) => c.state !== "pro"), "Action: every check runs (none is kept for Pro)");
  expect(r.status === 1 && report && has(report, "broken_references", "error", "scenes/main.tscn", 3), "Action: finds the broken reference");
  expect(report?.checks.tests.note === "2 tests, 1 passed", `Action: the tests run${process.platform === "win32" ? ", with Godot named without .exe" : ""} (${report?.checks.tests.note})`);
  if (r.status !== 1 || !report) console.log(`  run.sh said: ${(r.stdout + r.stderr).slice(-1500)}`);
  expect(readFileSync(join(dir, "addons", "godot_mcp", "plugin.cfg"), "utf8").includes("1.20.0") && !existsSync(join(dir, "addons", "godot_mcp", "ci")), "Action: the project's older add-on is back, the check's copy is gone");
}

console.log(`RESULT ${checks - failures}/${checks} passed`);
process.exit(failures === 0 ? 0 : 1);
