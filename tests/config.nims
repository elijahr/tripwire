# Test build flags. `nimble test` passes these via the task command line,
# but direct `nim c -r tests/test_x.nim` also honors this file.
import std/os

let repoRoot = parentDir(thisDir())
switch("path", repoRoot / "src")
switch("warning", "UnusedImport:off")
switch("trmacros", "on") # required — TRMs drive tripwire interception

# Project-scoped test cache & binary isolation (prevents ~/.cache/nim and tests/ pollution)
let testCacheRoot = getEnv("NIMCACHE", repoRoot / "nimcache") / "tests"
switch("nimcache", testCacheRoot / projectName())
switch("outdir", repoRoot / "nimcache" / "bin")
