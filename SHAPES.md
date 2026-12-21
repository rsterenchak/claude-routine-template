# Project shapes

How to start a repo for each shape `onboard.sh` resolves, so that preflight comes
back clean and onboarding writes the right workflows.

<!--
  PARSING CONTRACT — the PWA's Repo setup picker reads this file live from
  raw.githubusercontent.com and parses four markers. Reword them and the picker
  degrades SILENTLY: rows render with missing chips and no gotchas, and nothing
  errors. Adding a shape, by contrast, needs no client change at all.

    ## <shape-name>          → one picker row (heading text is the row label)
    **Template:** `owner/x`  → TEMPLATE chip + the copyable value
    **Onboarding adds:**     → the chip list, up to the end of that paragraph
    **Gotchas**              → the amber list; every `- ` bullet until the next
                               heading or `---`

  A section with no `**Template:**` line is labelled CLI, and its copyable value
  is the first fenced code block.

    ### <variant-name>       → OPTIONAL. When a section contains `### ` blocks,
                               render them as a segmented control inside the
                               expanded row, each with its own fenced blocks.
                               Sections with none render exactly as before.

  Inside a variant, the FIRST fenced block is the scaffold command and every
  block after it is an edit block. Each gets its own copy control.

    **N · Label** ...        → bold line immediately before a fence, rendered as
                               that block's caption. Everything after the bold
                               run is caption detail. Keeps the file path and the
                               explanation OUT of the copied text.

  Variants read as a numbered sequence, in the order the user performs them.
  Fenced blocks contain ONLY what should be pasted — no `#` or `//` comment naming
  the file, no explanation, both of which copy with the code. Reasoning goes in
  Gotchas; step-specific detail goes in the caption line. A section containing `least-proven` gets the
  warning glyph; one containing `**No shape exists.**` is dimmed and labelled
  NO SHAPE.

  Prose outside these markers is free-form — only the four markers are load-
  bearing, plus the `## ` heading level.
-->

Every `##` section below is one shape.

Templates are **pre-onboard**: real starter code and nothing else. No `CLAUDE.md`,
no `TODO.md`, no workflows — those are what onboarding adds, and leaving them out
is what makes a fresh repo's preflight show a full `create[]` list.

Two courses have no shape because the pipeline does not apply. **Version Control
(D197)** is GitLab-based with screenshot deliverables. **UI Design / UX Design**
onboard as `repo-only` and work fine, but the deliverables are wireframes and
Figma files — the pipeline's value is code PRs, so expect little from it there.

---

## build-pipeline

Bundled web app published to `gh-pages`. Angular, React, Vue, the PWA itself.

**No template** — framework scaffolds are versioned and go stale, and the one
setting that matters (`--base-href` / `--base`) is repo-name-specific and can't
be baked in. Use the framework's own CLI.

Create the repo on GitHub first (empty, with a README so `main` exists), open a
Codespace on it, then scaffold in place. Generating into the current directory
avoids a subfolder that would push the config a level deep and leave every
workflow carrying `working-directory: my-app`.

**Onboarding adds:** `deploy.yml`, `test.yml`, a manifest generator.
Pages source: `gh-pages`, root.

### vanilla

Plain JS with a build step — no framework. Vite's `vanilla` template is the
scaffold; there is no reason to hand-write a webpack config for a new project.
(`toDoList_TOP` uses webpack because it predates this, not because webpack is
the better choice today.)

**1 · Scaffold** — in the empty repo. The scaffolder refuses a dirty directory,
so do this before adding anything else.

```bash
npm create vite@latest . -- --template vanilla
npm install
npm install -D vitest
```

**2 · Edit `package.json`** — inside `scripts`

```jsonc
"build": "vite build --base=/my-app/",
"test:run": "vitest run"
```

**3 · Commit and push**, then Check from the app.

Vite outputs to `dist/` already, so there is no `outputPath` equivalent to fix.
`vanilla-ts` is the same thing with TypeScript if that is wanted.

### angular

**1 · Scaffold** — in the empty repo, both lines

```bash
npm install -g @angular/cli
ng new my-app --routing --style=css --directory . --skip-git
```

**2 · Answer the prompts**

- Server-Side Rendering (SSR/SSG)? — **No**. It emits a `server/` build alongside
  `browser/`, which Pages can't run and which breaks the `outputPath` flatten.
- Which AI tools to configure? — **None**. It writes its own `CLAUDE.md`, and
  onboarding never overwrites an existing file, so yours would be skipped.

**3 · Edit `angular.json`** — inside `projects.<name>.architect.build.options`,
beside `browser` and `tsConfig`

```jsonc
"outputPath": { "base": "dist", "browser": "" }
```

**4 · Edit `package.json`** — inside `scripts`, beside the existing `test`

```jsonc
"build": "ng build --base-href /my-app/",
"test:run": "ng test --no-watch"
```

**5 · Commit and push**, then Check from the app.

### react

**1 · Scaffold** — in the empty repo

```bash
npm create vite@latest . -- --template react
npm install
npm install -D vitest
```

**2 · Edit `package.json`** — inside `scripts`

```jsonc
"build": "vite build --base=/my-app/",
"test:run": "vitest run"
```

Vite already outputs to `dist/`, so there is no `angular.json` equivalent to edit.
`matchingGame-test` is a working reference.

### vue

**1 · Scaffold** — in the empty repo. Interactive: choose **Vitest** when asked
about unit testing, or there is no test gate.

```bash
npm create vue@latest .
npm install
```

**2 · Edit `package.json`** — inside `scripts`

```jsonc
"build": "vite build --base=/my-app/",
"test:run": "vitest run"
```

Vue writes its own `test:unit`. Add `test:run` alongside it rather than renaming —
detection looks for `test:run`, then `test:ci`, then `test`.

**Gotchas**
- **Apply the edits before preflighting.** `test_command` is read straight from
  `package.json`, so preflighting first bakes the wrong command into the report,
  and onboarding writes it into `test.yml`. Files are never overwritten, so fixing
  it means hand-editing `test.yml` or deleting and re-onboarding.
- **Put each edit in the file its label names.** A `scripts` entry pasted into
  `angular.json` overwrites the `test` target, and every `ng` command then fails
  with `Skipping invalid target value; expected an object`.
- **Angular 21 uses Vitest, not Karma.** `--browsers=ChromeHeadless` is a Karma
  flag and `@angular/build:unit-test` rejects it. `--no-watch` is the single-run
  flag. Verified on CLI 21.2.20 / Vitest 4.1.10.
- **Preflight cannot verify these edits.** Its Angular warning fires on
  `angular.json` merely existing, so it reads identically on a correct repo and a
  broken one. Only a deploy that renders proves `outputPath`.
- `--base-href` / `--base` must match the repo name. Project Pages serve from
  `/<repo>/` and every framework hardcodes `/`, so assets 404 without it.
- Add a `404.html` copy of `index.html` if the app routes — Pages has no SPA
  rewrite, so deep links 404 on refresh.
- Commit the lockfile. `test.yml` uses `cache: npm` with
  `cache-dependency-path`; without it `setup-node` fails before any test runs.

---

## served-from-source

Static site with no build step. The files in the repo are the files the browser
gets. Plain HTML/CSS/JS coursework.

**Template:** `rsterenchak/template-served-from-source`

**Onboarding adds:** `manifest.yml` (regenerates the source manifest and commits
it to the repo root), `test.yml`. Pages source: `main`, root.

**Gotchas**
- The absence of a `build` script is what separates this from build-pipeline.
  Add one and the repo becomes build-pipeline.
- `"type": "module"` selects the `.cjs` manifest generator over the `.js` one.
- Deleting `package.json` still resolves to served-from-source, but you lose the
  test gate and PRs auto-merge with nothing checking them.
- Ships with a `package-lock.json`. Keep it.

---

## console

Cross-platform .NET console app. Software I, DSA practice, anything with a
runnable `Main`.

**Template:** `rsterenchak/template-console`

**Onboarding adds:** `test.yml` (dotnet test on ubuntu), `manifest.yml`,
`run-capture.yml`. Pages source: `gh-pages`, root (manifest files only — no app deploy).

**Gotchas**
- **Exactly one `OutputType=Exe` project.** `run-capture.yml` auto-discovers the
  single non-test runnable project; a second makes it ambiguous and the Capture
  card returns nothing. New executables belong in new repos.
- `.csproj`/`.sln` must be within two directories of the root or the repo isn't
  detected as .NET at all and silently becomes `repo-only`.
- Keep the `.sln` at the root so `WORKING_DIR` stays `.`.
- `Microsoft.NET.Test.Sdk` is the marker that tells a test project from a
  runnable one.

---

## desktop

WinForms or WPF. Software I and II.

**Template:** `rsterenchak/template-desktop` — app (`net10.0-windows`), a plain
`net10.0` Core library, and an xUnit project that references Core only. Rename
`DesktopApp` to the project's name before onboarding; the template README has
the commands.

**Onboarding adds:** `test.yml` running on **windows-latest**, `manifest.yml`.
No `run-capture.yml` — `dotnet run` on a GUI app opens a window and hangs a
headless runner.

**Gotchas**
- `<UseWindowsForms>true</UseWindowsForms>` (or `<UseWPF>`, or a `net*-windows`
  TFM) is the routing signal. Without it the repo resolves to `console` and
  `dotnet build` fails on ubuntu — the Windows Desktop targeting packs ship with
  the SDK only on Windows.
- **Tests must target plain `net10.0`.** The routine runs on ubuntu and runs
  `dotnet test` as its baseline check. A `net*-windows` test project builds
  there (with `EnableWindowsTargeting`) but cannot RUN — its test host needs the
  `Microsoft.WindowsDesktop.App` runtime — so every run stops at "baseline test
  failure". Testable logic lives in the Core library, which must never
  reference `System.Windows.Forms`; the tests reference Core only. Verify from a
  Codespace before onboarding: `dotnet test` passing there means the routine's
  baseline will pass, since both are Linux.
- Keep testable logic out of the `Form`. CI can't instantiate one, so form
  entries get no automated coverage — click-test them, and open new forms in
  the Visual Studio designer (Shift+F7) once to confirm they load.
- Coursework graded in Visual Studio: record designer-compatible forms
  (`Form.cs` + `Form.Designer.cs`, only designer-serializable code in
  `InitializeComponent`) as a convention in the repo's `CLAUDE.md` before the
  first form entry, or runs copy the template's code-built placeholder.
- Visual Studio creates `<Form>.resx` the first time a form opens in the
  designer. Commit them — they are a normal part of a WinForms project. Its
  `.vs/` cache is ignored by the template's `.gitignore`.
- **Submission zip:** package only the Visual Studio parts, leaving every
  pipeline file out —
  `git archive -o <Name>_submission.zip HEAD <Name>.sln global.json src tests`.
  Nothing pipeline-related may live in those paths: no comments in `.csproj`
  files, none in source. Extract the zip to a fresh folder and F5 it in Visual
  Studio before submitting.
- windows-latest is slower and costs more Actions minutes than console; Windows
  minutes count double against a private repo's quota.

---

## maui

.NET mobile. Mobile Application Development.

**No template** — `dotnet new maui` generates a multi-target `.csproj`,
`Platforms/` folders, XAML pages, and resource directories.

**1 · Install the workload** — on Linux and Codespaces this is `maui-android`,
NOT `maui`. The `maui` meta-workload is Windows/macOS only and fails with
"Workload ID maui isn't supported on this platform". `maui-android` brings the
build tools, the Android libraries, and the project templates.

```bash
dotnet workload install maui-android
```

**2 · Scaffold** — into `src/`, so the solution has somewhere to sit

```bash
dotnet new maui -n MyApp -o src/MyApp
```

**3 · Create the solution** — `--format sln` is required

```bash
dotnet new sln -n MyApp --format sln
dotnet sln add src/MyApp/MyApp.csproj
```

**4 · Add a class library for testable logic** — a test project cannot reference
the MAUI project directly (`net10.0` vs `net10.0-android`, "incompatible targeted
frameworks"). A plain `net10.0` library both can reference is the way through,
and it forces logic out of the XAML code-behind, which CI cannot instantiate
anyway.

```bash
dotnet new classlib -o src/MyApp.Core
dotnet sln add src/MyApp.Core/MyApp.Core.csproj
dotnet add src/MyApp reference src/MyApp.Core
```

**5 · Add the test project** — without one there is no CI gate and PRs auto-merge
with nothing checking them

```bash
dotnet new xunit -o tests/MyApp.Tests
dotnet add tests/MyApp.Tests reference src/MyApp.Core
dotnet sln add tests/MyApp.Tests/MyApp.Tests.csproj
```

Put something real in `MyApp.Core` and test it. `dotnet new xunit` scaffolds an
empty `[Fact]` that passes trivially and proves nothing about whether the gate
runs. Verify locally with `dotnet test` before pushing — note that builds only
the library and the tests, not the Android head, so a green local run does not
predict a green CI run.

**6 · Ignore build output**

```bash
printf 'bin/\nobj/\n' > .gitignore
```

**7 · Commit and push**, then Check from the app.

**Onboarding adds:** `test.yml` (MAUI Android build on ubuntu), `manifest.yml`.
No Capture card — there is no runnable head.

**Gotchas**
- **Target `net10.0`.** .NET 8 and 9 both reach end of support on 2026-11-10;
  .NET 10 is the current LTS through Nov 2028 and is what the runner images,
  Codespaces, and `dotnet new` all produce. The templates and the onboarding
  default were moved off `net8.0` for this reason. A rubric that specifies a
  framework version overrides this.
- **`dotnet new sln` defaults to `.slnx` on SDK 10.** `onboard.sh` and `test.yml`
  both locate the solution with `find -maxdepth 2 -name '*.sln'`, which does not
  match `.slnx`. Without `--format sln` the solution is invisible: `WORKING_DIR`
  falls back to whichever `.csproj` is found first — arbitrary between `src/` and
  `tests/` — and `test.yml` builds `.` instead of the solution. Applies to every
  .NET shape, not just maui.
- **Three projects, not two.** The class library exists because a `net10.0` test
  project cannot reference a `net10.0-android` app — `dotnet add reference` fails
  with "incompatible targeted frameworks". Anything worth testing lives in the
  library; the MAUI project keeps only the UI.
- **Detection routes on the `-android` / `-ios` / `-maccatalyst` TFMs**, checked
  BEFORE the desktop signal. That order is load-bearing: a MAUI multi-target
  usually also lists `net*-windows`, which would otherwise send the repo to the
  windows-latest workflow that cannot build MAUI at all.
- **Android head only.** iOS and Mac Catalyst cannot build on ubuntu.
- **Keep logic out of the XAML code-behind.** CI cannot instantiate a page.
- **Verified end to end** on `test-maui`: preflight resolved `maui` (not desktop),
  `test.yml` built the Android head for `net10.0-android` and passed 2/2 xUnit,
  and the run uploaded an 84MB APK artifact. Total wall clock 2m48s — slow next
  to console's 21s, so expect a wait per entry. The workflow auto-discovers the
  MAUI project and reads the exact `-android` TFM from the csproj, so nothing is
  hardcoded to a .NET version.

---

## ios

Native iPhone app in an Xcode project. Swift, SwiftUI, SpriteKit, WidgetKit.

**Template:** `rsterenchak/template-ios` — a SwiftUI app, a unit-test target, a
UI-test target and a shared scheme, one folder down, with the account's team and
`com.rsterenchak.<AppName>` as the bundle id. Its placeholder name is
`AppTemplate`; a repo created through onboarding with an app name has it
replaced everywhere, and no Mac is needed to create one.

**Onboarding adds:** `test.yml` (build and test on a macOS runner),
`testflight.yml`, `scripts/xcode-test.sh`, `scripts/testflight-upload.sh`,
`scripts/ios-config.sh`. No manifest and no Pages.

**Gotchas**
- **It needs a Mac runner.** Xcode does not exist on Linux. `claude-run.yml`,
  `test.yml` and `testflight.yml` take their runner from the repository variable
  `CI_RUNNER`, which onboarding sets to `xcode-27`. The repo has to be allowed to
  use that runner. Setting the variable needs `ONBOARD_PAT` to carry
  "Variables: read and write"; without it onboarding prints the manual step, and
  until the variable exists every Claude run fails at its test step.
- **Detection needs the `.xcodeproj`, and no `package.json` or .NET project.** A
  repo made from the template has one from its first commit. A repo with only a
  README resolves to `repo-only`: push the Xcode project first, or pick `ios` at
  the shape prompt. A React Native or MAUI repo keeps its own shape even though
  it has an `ios/` folder.
- **Rename before the first build when you use the template by hand.** "Use this
  template" on GitHub leaves the app called `AppTemplate`.
  `create-repo.sh --rename-only <dir> <AppName>` renames a clone; creating the
  repo through onboarding does it for you.
- **The app name is a Swift module name**: letters, digits and underscores,
  starting with a letter. The repo name can differ from it. An underscore in the
  name becomes a hyphen in the bundle id, which allows no underscores.
- **Replace the placeholder icon** (`AppIcon.png`) before a build goes to
  testers. It is there so an upload passes validation.
- **Share the scheme.** An unshared scheme lives in your user data, not in the
  repo. Preflight warns when the project has none.
- **Have a test target, or say so.** `xcodebuild test` fails on a scheme with no
  tests. Until there is one, set `IOS_SKIP_TESTS=1` in `scripts/ios-config.sh`,
  and know that nothing then checks a change before it merges.
- **TestFlight needs three secrets**: `ASC_KEY_ID`, `ASC_ISSUER_ID` and
  `ASC_KEY_P8`, an App Store Connect API key. One key works for every app on the
  account. One-tap onboarding copies them from this repo's secrets; a laptop run
  asks for the ids and the path to the `.p8` file. Until all three are set,
  `testflight.yml` passes without uploading.
- **Create the app record in App Store Connect before the first upload**, with
  the same bundle id as the Xcode project. The key can make certificates and
  profiles; it does not make the app.
- **Try the signing before the first real upload.** Actions > TestFlight > Run
  workflow > `skip_upload` builds, signs and checks, and uploads nothing.
- **App-specific values go in `scripts/ios-config.sh`.** The two scripts are
  managed copies and a refresh overwrites them; the config file is written once
  and never touched again. With it empty the scripts use the one project in the
  repo, the scheme named after it, the bundle ids in the built app and each
  target's `CODE_SIGN_ENTITLEMENTS`.
- **Entitlements are read by target name.** The upload script looks up each
  bundle's entitlements file under the target named like the product
  (`MyApp.app` > target `MyApp`). A target whose product has a different name
  needs its file named in `scripts/ios-config.sh`, or it ships without them.
  Set `IOS_REQUIRED_ENTITLEMENT` to an App Group id and the upload stops when a
  bundle lacks it.
- **A TestFlight build stops opening 90 days after upload.** `testflight.yml`
  runs on the first of each month for that reason.
- **No Structure tab.** The manifest generator reads no Swift, so nothing is
  published and the file picker stays in free-text mode, as on `repo-only`. Fill
  in "Key files" in `CLAUDE.md`.

---

## sql

Schema and migrations, no application code. Advanced Data Management.

**Template:** `rsterenchak/template-sql`

**Onboarding adds:** `manifest.yml` running the generator in SQL mode, which
publishes a table outline the Structure tab reads. No test workflow — nothing to
run. Pages source: `main`, root.

**Gotchas**
- `.sql` files must be within four directories of the root.
- Keep `CREATE TABLE` statements conventional so the SQL lens can parse them into
  a column outline. Exotic DDL still runs, it just won't appear in the lens.
- `.sql` at the repo root is the easy case — `srcPrefix` ends up blank and
  matches the registry row. In a subfolder, both must be set to the same value.

---

## repo-only

Storage repo: notes, research, planning, write-ups. UI Design, UX Design,
Software Design & QA.

**Template:** `rsterenchak/template-repo-only`

**Onboarding adds:** the routine, triage, and `TODO.md`. No test, deploy, or
manifest.

**Gotchas**
- **Don't add a `src/` folder.** It's read as a web-source signal and routes the
  repo to served-from-source, which then gets a Node `test.yml` it can't satisfy.
  Use `notes/` or anything else.
- No CI gate, so PRs auto-merge with no status check. Fine unless the repo has
  branch protection requiring one.

---

## python

**No shape exists.** A Python repo with `src/` trips the served-from-source rule
and gets a Node `test.yml` it can't run.

Until a shape is added, override to `repo-only` at the shape prompt and accept no
CI gate — which is a real cost on algorithm code, where a test gate is worth the
most.

Adding it would mean: `pip install -r requirements.txt` / `pytest`, no build, no
Pages, and a `.py` extension in the manifest generator.
