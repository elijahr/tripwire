# `std/strutils` is needed for the string `in` operator used by the
# negative refc+threads build subtask in `task test` (design §8.1 F2,
# Task 3.9), as well as the bounded test runner below.
import std/[os, strutils]

# Package

version = "0.0.2"
author = "elijahr <elijahr+tripwire@gmail.com>"
description = "Test mocking framework with three-guarantee enforcement"
license = "MIT"
srcDir = "src"

# Dependencies

requires "nim >= 2.0"
requires "parsetoml >= 0.7.0"

# Bounded test runner
#
# std/unittest has no per-test timeout, so every suite runs under a wall-clock
# bound enforced here. Compilation is unbounded; execution is wrapped in GNU
# `timeout --kill-after=10 <secs>` with stdin redirected from the null device so
# a suite can never block on a TTY read. Without GNU `timeout`/`gtimeout` (stock
# macOS, Windows) it falls back to scripts/bounded_run.nim, a portable Nim
# runner with the same semantics; `TRIPWIRE_FORCE_PORTABLE_TIMEOUT=1` forces
# that fallback. Override the budget with
# `TRIPWIRE_TEST_TIMEOUT=<secs>`; `=0` disables the bound for
# local debugging only.

const
  DefaultSuiteTimeoutSec = 300
  TimeoutEnvVar = "TRIPWIRE_TEST_TIMEOUT"
  ForcePortableEnvVar = "TRIPWIRE_FORCE_PORTABLE_TIMEOUT"

proc suiteTimeoutSec(default: int): int =
  if not existsEnv(TimeoutEnvVar):
    return default
  let raw = getEnv(TimeoutEnvVar).strip()
  try:
    result = parseInt(raw)
  except ValueError:
    quit("ERROR: " & TimeoutEnvVar & "='" & raw & "' is not an integer", 1)
  if result < 0:
    quit("ERROR: " & TimeoutEnvVar & " must be >= 0 (got " & raw & ")", 1)

proc gnuTimeoutExe(): string =
  ## Resolve a GNU-compatible `timeout` (empty when absent or when the portable
  ## runner is forced). Windows' `timeout.exe` fails the `--version` probe.
  if getEnv(ForcePortableEnvVar) == "1":
    return ""
  for candidate in ["gtimeout", "timeout"]:
    let exe = findExe(candidate)
    if exe.len > 0 and gorgeEx(quoteShell(exe) & " --version").exitCode == 0:
      return exe

var portableRunnerBuilt = false

proc portableRunner(): string =
  ## Compile scripts/bounded_run.nim once per nimble invocation (nim's own
  ## cache keeps repeat builds cheap): the fallback bound for hosts without GNU
  ## `timeout` (stock macOS, Windows).
  let
    src = thisDir() / "scripts" / "bounded_run.nim"
    dir = thisDir() / "nimcache" / "tools"
  result = dir / "bounded_run" & ExeExt
  if not portableRunnerBuilt:
    mkDir dir
    # Build under a unique name, then rename into place: concurrent nimble runs
    # (e.g. `just test` + `just test-fast`) never see a half-written binary.
    # NimScript has no pid/clock: take a per-process token from the shell
    # (`$$` is the pid of that shell; cmd.exe's %RANDOM% on Windows).
    when defined(windows):
      const tokenCmd = "echo %RANDOM%%RANDOM%%RANDOM%"
    else:
      const tokenCmd = "echo $$"
    let
      token = gorgeEx(tokenCmd).output.strip()
      tmp = dir / ("bounded_run_" & token & ExeExt)
    try:
      let (output, code) =
        gorgeEx("nim c --hints:off -o:" & quoteShell(tmp) & " " & quoteShell(src))
      if code != 0:
        quit(
          "ERROR: cannot build the portable bounded runner " & src &
            "; refusing to run test suites unbounded (install GNU coreutils, or set " &
            TimeoutEnvVar & "=0 to opt out for local debugging)\n" & output,
          1,
        )
      try:
        mvFile(tmp, result)
      except OSError:
        # Windows cannot replace a running binary; the existing one is equivalent.
        if not fileExists(result):
          quit("ERROR: cannot install the portable bounded runner at " & result, 1)
    finally:
      if fileExists(tmp):
        rmFile(tmp)
    portableRunnerBuilt = true

proc pruneTestBinaries() =
  ## Remove compiled test binaries without an extension left in tests/.
  for file in listFiles("tests"):
    let (_, _, ext) = splitFile(file)
    if ext.len == 0 and file.fileExists:
      try:
        rmFile(file)
      except OSError:
        discard

proc runSuite(
    file: string,
    timeoutSec = DefaultSuiteTimeoutSec,
    extraCompileFlags = "",
    removeSourceAfterCompile = false,
) =
  ## Compile `file`, then execute it under a wall-clock bound. The compiled
  ## binary is removed afterwards whether the suite passes, fails, or times out.
  ## With `removeSourceAfterCompile` the generated source is deleted as soon as
  ## it is compiled, so it cannot outlive a killed or timed-out run.
  let
    secs = suiteTimeoutSec(timeoutSec)
    gnu =
      if secs == 0:
        ""
      else:
        gnuTimeoutExe()
    portable =
      if secs == 0 or gnu.len > 0:
        ""
      else:
        portableRunner()
    bin = thisDir() / "nimcache" / "bin" / splitFile(file).name & ExeExt
  when defined(windows):
    const devNull = "NUL"
  else:
    const devNull = "/dev/null"
  try:
    var compileCmd = "nim c --hints:off"
    if extraCompileFlags.len > 0:
      compileCmd.add " " & extraCompileFlags
    compileCmd.add " -o:" & quoteShell(bin) & " " & quoteShell(file)
    exec compileCmd
    if removeSourceAfterCompile and fileExists(file):
      rmFile(file)
    # No early `return` in this try: on Nim >= 2.4 a `return` inside try/finally
    # trips the NimScript VM assertion `savedPC < 0` (vm.nim), so branch instead.
    if secs == 0:
      echo "WARNING: " & TimeoutEnvVar & "=0; running " & file & " unbounded"
      exec quoteShell(bin) & " < " & devNull
    elif portable.len > 0:
      # No shell constructs: the helper nulls stdin, enforces the bound and
      # prints the TIMEOUT report itself.
      exec quoteShell(portable) & " " & $secs & " " & quoteShell(file) & " " &
        quoteShell(bin)
    else:
      let bounded =
        quoteShell(gnu) & " --kill-after=10 " & $secs & " " & quoteShell(bin) & " < " &
        devNull
      when defined(windows):
        exec bounded
      else:
        # The report is assembled by printf so the literal marker never appears in
        # the command text that nimscript echoes on any non-zero exit.
        exec bounded & " || { rc=$?; if [ $rc -eq 124 ] || [ $rc -eq 137 ]; then " &
          "printf '%sOUT: %s exceeded %ss\\n' TIME " & quoteShell(file) & " " & $secs &
          " >&2; fi; exit $rc; }"
  finally:
    if fileExists(bin):
      rmFile(bin)

# Tasks

task test, "Run the full test matrix (each suite bounded by a wall-clock timeout)":
  try:
    # Cell 1: refc + sync
    runSuite(
      "tests/all_tests.nim",
      extraCompileFlags = "--mm:refc --define:tripwireActive --import:tripwire/auto",
    )
    # Cell 2: orc + sync
    runSuite(
      "tests/all_tests.nim",
      extraCompileFlags = "--mm:orc --define:tripwireActive --import:tripwire/auto",
    )
    # Cell 3: refc + unittest2
    runSuite(
      "tests/all_tests.nim",
      extraCompileFlags =
        "--mm:refc --define:tripwireActive --define:tripwireUnittest2 --import:tripwire/auto",
    )
    # Cell 4: orc + unittest2
    runSuite(
      "tests/all_tests.nim",
      extraCompileFlags =
        "--mm:orc --define:tripwireActive --define:tripwireUnittest2 --import:tripwire/auto",
    )
    # Cell 5: test_osproc_arrays.nim runs standalone — aggregating its
    # wrappers into all_tests.nim pushes cap_counter's 15-rewrite cap
    # (Defense 3).
    runSuite(
      "tests/test_osproc_arrays.nim",
      extraCompileFlags = "--mm:orc --define:tripwireActive",
    )
    # Cell 5b: test_firewall.nim runs standalone for the same reason as
    # cell 5 — its `tripwirePluginIntercept`-backed wrapper proc pushes
    # the aggregate one rewrite past the 15-cap.
    runSuite(
      "tests/test_firewall.nim",
      extraCompileFlags = "--mm:orc --define:tripwireActive --import:tripwire/auto",
    )
    # Cell 5c: test_auto_umbrella.nim runs standalone for the same
    # reason as cells 5 and 5b. Its “auto-only consumer” regression-guard
    # tests each emit a fresh TRM rewrite (one for the wrapper proc, one
    # for the firewall behavioral check), pushing the aggregate over the
    # 15-cap. Standalone, the cap is never approached.
    runSuite(
      "tests/test_auto_umbrella.nim",
      extraCompileFlags = "--mm:orc --define:tripwireActive --import:tripwire/auto",
    )
    # Cell 5d: test_outside_sandbox_guard.nim runs standalone for the
    # same reason as 5/5b/5c. The test exercises A4'''.4 outside-sandbox
    # guard semantics with two passthrough/no-passthrough TRM wrappers,
    # plus a thread-isolation case (case 6) that requires --threads:on.
    # Use --mm:arc --threads:on (mirroring cell 7) so case 6 has the
    # runtime support it needs. pytest-tripwire parity: guard='warn' activates
    # purely from tripwire.toml — no compile-time define required.
    runSuite(
      "tests/test_outside_sandbox_guard.nim",
      extraCompileFlags =
        "--mm:arc --threads:on --define:tripwireActive --import:tripwire/auto",
    )
    # Cell 5e: test_firewall_reserved_keys.nim runs standalone (CI-time
    # convention enforcement). Asserts no Plugin.name shadows the
    # reserved [tripwire.firewall] sibling keys (`default`, `allow`,
    # `guard`). Standalone so cap_counter cross-pollination from those
    # imports stays out of the cells 1-4 aggregate.
    #
    # The `chronos_httpclient` and `websock` plugin modules
    # unconditionally `import chronos` / `import websock` at module top,
    # so they only compile when the matching `-d:chronos` / `-d:websock`
    # define is active AND the package is installed. The test file
    # gates those imports under `when defined(...)` blocks (and runs
    # their name checks only when those defines are active), so the
    # default cell here covers the always-installed plugin subset
    # (mock, httpclient, osproc). The chronos/websock variants get
    # exercised under cells 6 / 6b / 6d which set those defines.
    runSuite(
      "tests/test_firewall_reserved_keys.nim",
      extraCompileFlags = "--mm:orc --define:tripwireActive",
    )
    if existsEnv("TRIPWIRE_TEST_CHRONOS"):
      runSuite(
        "tests/test_firewall_reserved_keys.nim",
        extraCompileFlags = "--mm:orc --define:tripwireActive --define:chronos",
      )
    if existsEnv("TRIPWIRE_TEST_WEBSOCK"):
      runSuite(
        "tests/test_firewall_reserved_keys.nim",
        extraCompileFlags =
          "--mm:orc --define:tripwireActive --define:chronos --define:websock",
      )
    # Cell 6: orc + chronos — opt-in via env var because chronos isn't in
    # `requires`. Set TRIPWIRE_TEST_CHRONOS=1 to enable; otherwise skip
    # the chronos cell.
    if existsEnv("TRIPWIRE_TEST_CHRONOS"):
      runSuite(
        "tests/all_tests.nim",
        extraCompileFlags =
          "--mm:orc --define:tripwireActive --define:chronos --import:tripwire/auto",
      )
    # Cell 6b: orc + chronos httpclient firewall plugin (standalone).
    # The chronos httpclient plugin's two firewall TRMs (`send`,
    # `fetch(uri)`) plus this test file's wrapper helpers push the
    # all_tests aggregate over Defense 3's 15-rewrites-per-compilation
    # -unit cap, so the file lives in its own cell. Same env-var gate as
    # cell 6 (chronos isn't in `requires`). Standalone-cell precedent:
    # test_osproc_arrays.nim / test_firewall.nim / test_auto_umbrella.nim.
    if existsEnv("TRIPWIRE_TEST_CHRONOS"):
      runSuite(
        "tests/test_chronos_httpclient_firewall.nim",
        extraCompileFlags =
          "--mm:orc --define:tripwireActive --define:chronos --import:tripwire/auto",
      )
    # Cell 6c: orc + chronos firewall raises-clause regression guard
    # (standalone). Pins the fix that lets tripwire's firewall hot path
    # compose with chronos `async: (raises: [...])` consumers (e.g.,
    # paperplanes' src/transport/http_real.nim). Compile-only test:
    # if the firewall leaks any CatchableError into a TRM expansion, the
    # strict-raises proc in this file fails to type-check. Standalone
    # cell because its two TRM rewrites would push the chronos aggregate
    # past Defense 3's 15-cap if co-located with cell 6 / 6b.
    if existsEnv("TRIPWIRE_TEST_CHRONOS"):
      runSuite(
        "tests/test_firewall_raises_compat.nim",
        extraCompileFlags =
          "--mm:orc --define:tripwireActive --define:chronos --import:tripwire/auto",
      )
    # Cell 6d: orc + websock client firewall plugin (standalone).
    # Mirrors the chronos plugin's standalone-cell layout (cell 6b).
    # The websock plugin's single `nfwebsockConnect(uri)` TRM plus this
    # test file's wrapper helpers stay clear of Defense 3's 15-rewrite
    # cap on its own; co-locating with chronos cells risks aggregating
    # over. Opt-in via `TRIPWIRE_TEST_WEBSOCK=1` (websock isn't in
    # `requires`). The websock library transitively requires chronos, so
    # we set both `-d:chronos` and `-d:websock` together; the chronos
    # plugin is harmless when also active in the same compilation unit.
    if existsEnv("TRIPWIRE_TEST_WEBSOCK"):
      runSuite(
        "tests/test_websock_firewall.nim",
        extraCompileFlags =
          "--mm:orc --define:tripwireActive --define:chronos --define:websock --import:tripwire/auto",
      )
    # Cell 7: arc + threads (v0.2 WI3, design §8.1, M-matrix). Runs the
    # main all_tests.nim aggregate under --mm:arc --threads:on to exercise
    # the v0.2 thread-safety amendment at the aggregate level, then runs
    # each tests/threads/*.nim file directly to cover the thread primitive
    # surface TODAY. The per-file invocations are redundant once Task 5.0.5
    # (WI5) aggregates tests/threads/*.nim imports into tests/all_tests.nim;
    # keep them here until that lands so cell #7 has meaningful thread
    # coverage today.
    #
    # --mm:arc (NOT --gc:orc) because Nim 2.2.6's orc cycle collector
    # SIGSEGVs during ref-Verifier teardown after a child thread has
    # pushed/popped the shared verifier (see spike/threads/
    # v02_gc_safety_REPORT.md Addendum). Design §8.1 lists arc and orc as
    # co-equal supported memory managers; arc is selected here to unblock
    # the matrix cell given 2.2.6's orc issue. The impl plan's literal
    # spec cited orc; this nimble task reflects the pragmatic choice made
    # in the spike report addendum.
    runSuite(
      "tests/all_tests.nim",
      extraCompileFlags =
        "--mm:arc --threads:on --define:tripwireActive --define:tripwireUnittest2 --import:tripwire/auto",
    )
    # Per-file thread tests — pending Task 5.0.5 aggregation. Each runs
    # under --mm:arc --threads:on for the same reason as the aggregate
    # invocation above.
    for threadTest in [
      "tests/threads/test_tripwire_thread_primitives_compile.nim",
      "tests/threads/test_tripwire_thread_basic.nim",
      "tests/threads/test_tripwire_thread_multi.nim",
      "tests/threads/test_tripwire_thread_exception.nim",
      "tests/threads/test_tripwire_thread_nested_sandbox.nim",
      "tests/threads/test_tripwire_thread_nested_sandbox_spawn.nim",
      "tests/threads/test_tripwire_thread_reject_chronos.nim",
      "tests/threads/test_tripwire_thread_reject_nested.nim",
    ]:
      runSuite(
        threadTest,
        extraCompileFlags =
          "--mm:arc --threads:on --define:tripwireActive --import:tripwire/auto",
      )
    # Negative refc+threads build subtask (design §8.1 F2, M-matrix). Uses
    # `nim check` (front-end type-check only) via gorgeEx so the
    # {.error.} at src/tripwire/threads.nim lines 23-26 fires without
    # triggering C codegen. Asserts exit code != 0 AND the expected error
    # text appears in stderr/output.
    let negBuild = gorgeEx(
      "nim check --mm:refc --threads:on --define:tripwireActive " &
        "tests/threads/test_refc_threads_rejected.nim"
    )
    doAssert negBuild.exitCode != 0,
      "refc+threads negative build unexpectedly succeeded; F2 guard in " &
        "src/tripwire/threads.nim (lines 23-26) did not fire"
    # Match the full leading phrase so a future reorder (e.g.,
    # "--gc:arc or --gc:orc") still satisfies the assertion. The stable
    # semantic is "tripwireThread requires" + some GC list; both the
    # current and the reordered forms include that phrase.
    doAssert "tripwireThread requires --gc:orc or --gc:arc" in negBuild.output,
      "refc+threads negative build failed as expected, but the error " &
        "output did not contain the expected F2 message " &
        "(\"tripwireThread requires --gc:orc or --gc:arc\"). Output was:\n" &
        negBuild.output
  finally:
    pruneTestBinaries()

task testFast, "Run one config for quick iteration (bounded timeout)":
  try:
    runSuite(
      "tests/all_tests.nim",
      extraCompileFlags = "--mm:orc --define:tripwireActive --import:tripwire/auto",
    )
  finally:
    pruneTestBinaries()

task test_defenses, "Run the Defense-1 compile-fail check":
  # NimScript has no execShellCmd; gorgeEx returns (output, exitCode).
  let r = gorgeEx("nim c --dry-run tests/fixtures/defense1_probe.nim")
  doAssert r.exitCode != 0, "Defense 1 did not fire as expected"
