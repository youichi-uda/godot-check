# godot-check

A GitHub Action that checks a Godot 4 project on every push and pull request, without opening the editor. Every check is free and can be turned off on its own.

[日本語の説明は下にあります。](#日本語)

| Check | id | Finds | Default |
|---|---|---|---|
| Broken references | `broken_references` | `ext_resource`, `preload`, `load` and project settings that point at files that are not there, with the likely new place | error |
| UIDs | `uid` | two files with one UID, a UID that leads to another file than its path, unknown UIDs (Godot's "invalid UID" warning), `.uid` / `.import` files that are not in Git | error / warning |
| File names in the wrong case | `file_name_case` | `res://art/hero.png` when the file is `Art/Hero.png`: works on Windows and macOS, breaks on Linux, Android, the web and in the exported game | error |
| Scripts | `scripts` | GDScript that does not compile, with file and line | error |
| GDScript warnings | `gdscript_warnings` | the warnings of Godot's own analyzer, as the script editor shows them, following the project's Debug > GDScript settings (a warning set to "error" fails) | warning |
| Export presets | `export_presets` | files a preset exports that are not there, passwords in `export_presets.cfg`, presets without an export path | error / warning |
| Scenes that include each other | `circular_dependencies` | scenes Godot cannot load because they instance each other | error |
| Heavy scenes | `scene_complexity` | scenes with more nodes or deeper nesting than a limit you set, instanced scenes counted in | warning |
| Unused files | `unused_resources` | files nothing refers to | note |
| Tests | `tests` | runs the project's [GUT](https://github.com/bitwes/Gut) tests; a failed test is shown at its line | error |

Results appear as annotations on the changed lines, as a table in the job summary, and as JUnit and JSON reports.

## Use

```yaml
# .github/workflows/godot-check.yml
name: godot-check
on: [push, pull_request]
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: youichi-uda/godot-check@v0
        with:
          project: .            # folder of project.godot
          godot-version: 4.8.0  # 4.4 or later
```

Inputs:

| Input | Default | |
|---|---|---|
| `project` | `.` | folder of `project.godot` |
| `godot-version` | `4.8.0` | installed with [chickensoft-games/setup-godot](https://github.com/chickensoft-games/setup-godot). Leave it empty if Godot is already installed as `godot` |
| `fail-on` | (empty) | `error`, `warning` or `never`. Empty: `fail_on` in the settings file, else `error` |
| `config` | | settings file, default `res://godot-check.cfg` |

Outputs: `junit` and `json`, the paths of the reports. To keep them, add `actions/upload-artifact` with `path: ${{ steps.<id>.outputs.json }}`.

Exit code: 0 passed, 1 problems found, 2 the check could not run.

## Turning checks off, and other settings

Put `godot-check.cfg` in the folder of `project.godot`. Every line is optional; [godot-check.example.cfg](godot-check.example.cfg) lists them all with their defaults.

```ini
[godot_check]
fail_on="error"
skip=PackedStringArray("tests", "unused_resources")
exclude=PackedStringArray("res://tools/*", "res://tests/fixtures/*")

[severity]
; off, info, warning or error
export_presets="warning"
gdscript_warnings="off"

[scene_complexity]
max_nodes=2000
max_depth=20
```

The file is a Godot `ConfigFile`, so Godot reads it without anything else installed. On the command line, `--skip=id,id` and `--only=id,id` do the same as `skip` and `only`.

## Other CI, or your own machine

`run.sh` does what the Action does:

```bash
GODOT=/path/to/godot bash run.sh path/to/project --fail-on=error --junit=report.xml
```

The tests of godot-check itself: `node test/ci_check.mjs /path/to/godot` (Godot 4.4 or later, Git and bash).

## How it works, and what it cannot see

- **What of your project runs.** The checks read the files and have Godot load scripts and scenes without instantiating them; loading a script runs its `static var` initializers, as Godot's own `--check-only` does. But `godot --import` and the `gdscript_warnings` check start Godot's editor without a window, and the editor runs the project's enabled editor plugins and `@tool` scripts. The `tests` check runs your tests. So treat godot-check like a build of the project: on pull requests from forks, use the `pull_request` trigger (not `pull_request_target`), give the job no secrets, and keep `permissions:` read-only.
- **Run `--import` first.** The Action does this for you. UIDs are looked up in the cache that the import writes.
- **The checks are GDScript files** in `addon/godot_mcp/`. The Action copies them into the project for the run, under `addons/godot_mcp/`, and removes them afterwards. If the project already has a Godot MCP Pro add-on without these checks, it is moved aside meanwhile and put back.
- **Paths built at run time** (`"res://levels/%d.tscn" % n`) are not seen. A path that only appears in a string is a warning, not an error: the game may write that file itself. A path written on the line after `load(` is also taken as such a string.
- **C# scripts are not compiled.** Build them in a step of their own. gdUnit4 tests have their own Action, [gdUnit4-action](https://github.com/MikeSchulze/gdUnit4-action).
- **The `.uid` comparison needs Git.** Without a Git checkout, that part is skipped and the summary says so.

## Godot MCP Pro

godot-check is made by the makers of [Godot MCP Pro](https://y1uda.itch.io/godot-mcp-pro?utm_source=godot-check&utm_medium=readme), a separate add-on that lets your AI assistant work in the Godot editor. The checks here come from its add-on. In the editor, it can repair what godot-check finds, such as broken references and UIDs, and shows you a diff first. godot-check does not need it.

## License

MIT. See [LICENSE](LICENSE).

godot-check is made by abyo software. It is not affiliated with or endorsed by the Godot Foundation. godot-check uses the GODOT® name under a permissive license granted by the Godot Foundation.

---

## 日本語

godot-check は、Godot 4 のプロジェクトを、push と pull request のたびにエディタを開かずに検査する GitHub Action です。検査はどれも無料で、1 つずつ Off にできます。

### 検査の一覧

| 検査 | id | 見つけるもの | 既定 |
|---|---|---|---|
| 参照切れ | `broken_references` | 無いファイルを指す `ext_resource`、`preload`、`load`、プロジェクト設定。移った先の候補も出す | 誤り |
| UID | `uid` | UID が重なる、UID が別のファイルへ行く、不明な UID（Godot の「invalid UID」）、`.uid` / `.import` が Git に無い | 誤り／警告 |
| ファイル名の大文字小文字 | `file_name_case` | ファイルは `Art/Hero.png` なのに `res://art/hero.png` と書いてある。Windows と macOS では動くが、Linux、Android、Web、書き出したゲームでは壊れる | 誤り |
| スクリプト | `scripts` | コンパイルできない GDScript（ファイルと行） | 誤り |
| GDScript の警告 | `gdscript_warnings` | Godot 自身の解析の警告。エディタと同じものが、プロジェクトの設定のとおりに出る（「誤り」にした警告は失敗） | 警告 |
| 書き出しの設定 | `export_presets` | 書き出すファイルが無い、`export_presets.cfg` にパスワードがある、書き出し先が無い | 誤り／警告 |
| シーンの循環 | `circular_dependencies` | 互いを含むため Godot が読めないシーン | 誤り |
| 重いシーン | `scene_complexity` | ノード数や深さが上限を超えるシーン（入れ子のシーンも数える） | 警告 |
| 使われていないファイル | `unused_resources` | どこからも参照されないファイル | 注記 |
| 試験 | `tests` | プロジェクトの GUT の試験を回し、失敗をその行に出す | 誤り |

結果は、変わった行への注記、ジョブの要約の表、JUnit と JSON の報告として出ます。

### 使い方

上の「Use」の YAML を `.github/workflows/godot-check.yml` に置きます。

### Off にする・設定を変える

`project.godot` と同じフォルダーに `godot-check.cfg` を置きます。

- 検査を止める: `[godot_check]` の `skip`、または `[severity]` で id を `"off"` にする。
- 失敗の基準: `fail_on` を `"warning"` などにする。
- 重いシーンの上限: `[scene_complexity]` の `max_nodes` と `max_depth`。
- 外すフォルダー: `exclude`。

全部の項目と既定の値は [godot-check.example.cfg](godot-check.example.cfg) にあります。

### プロジェクトの何が動くか

検査そのものは、ファイルを読み、スクリプトとシーンを読み込むだけです（実体は作りません）。ただし次のものは動きます。

- `godot --import` と `gdscript_warnings` の検査は、画面の無い Godot のエディタを起動します。そのエディタの中で、プロジェクトで有効にしたエディタ用プラグインと `@tool` のスクリプトが動きます。
- `tests` の検査は、プロジェクトの試験を回します。

ですから、プロジェクトのビルドと同じように扱ってください。fork からの pull request には `pull_request`（`pull_request_target` ではなく）を使い、ジョブに秘密情報を渡さず、`permissions:` は読み取りだけにします。

### できないこと

- 実行時に組み立てるパスは見えません。
- 文字列に書かれただけのパスは、誤りではなく警告になります。
- C# はコンパイルしません。
- gdUnit4 の試験は、gdUnit4-action を使ってください。

### Godot MCP Pro について

godot-check は、[Godot MCP Pro](https://y1uda.itch.io/godot-mcp-pro?utm_source=godot-check&utm_medium=readme-ja) の作り手が作っています。Godot MCP Pro は、AI アシスタントが Godot エディタで作業できるようにする、別のアドオンです。godot-check が見つけた参照切れや UID の問題を、差分を見せてから直せます。godot-check を使うのに Godot MCP Pro は要りません。

### ライセンスと注意書き

MIT です。godot-check は abyo software が作っています。Godot Foundation とは提携しておらず、その公認も受けていません。「GODOT®」の名前は、Godot Foundation が認めている許諾の範囲で使っています。
