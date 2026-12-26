# Releasing

What a commit has to pass before it gets a version number. A version that is out never changes: a mistake gets the next number.

1. **The whole suite.** `swift test` on macOS.
2. **The kill tests under load.** Five runs of `CrashTests` with every core busy and a disk writer going. The number of arbitrary kills that landed while a save was still running is reported, not asserted.
3. **The mutation check.** `scripts/mutations.py` removes one claim at a time; `swift test` must fail for each. A mutation that survives gets a test, or is listed in `docs/CRASH_SAFETY.md` with the reason no test can reach it.
4. **iOS.** The library builds for iOS, and `PortableTests` pass in an iPhone simulator. Starting `test.yml` by hand does both.

`scripts/release-checks.sh` does 1 to 3 and ends with an error if any of them failed. The `Release checks` workflow runs 1 to 3 and builds the library for iOS, on a macOS runner, when a `release/<version>` branch is pushed or when it is started by hand. The simulator tests of step 4 run only when `test.yml` is started by hand. The workflow takes 30 to 60 minutes, so run it once per version. After a change that only adds tests, start it by hand with `quick <ids>`: the whole suite, then only the mutations named.

While working, `scripts/mutations.py check` says in a second whether every row still fits the source.
