# FAQ

**Does zig-anything translate code to Zig?**
No. It records the original and checks the port against it. A person or a coding agent writes the port.
`go` can run an agent, but it does not call a model itself.

**What does "the same behavior" mean?**
It means the result is the same in every recorded case. It tells apart ints and floats, key order, NaN and -0, error types
(Go: messages too) and C crash signals. It proves nothing about inputs that
are not recorded. `fuzz` and `--inputs` widen the range.

**What if the original has a bug?**
The original is the reference, so the port copies that bug too. You decide whether to fix it. To fix it, fix the original
first and `record` again (the write error in tcli is an example).

**What if the recording goes stale?**
`record` stores the SHA-256 of the original file. When the original changes, `diff` and `gate` fail and
tell you to record again. The hash leaves out the block that `enable` adds.

**What if two runs give different results?**
Unit mode marks that case flaky and leaves it out of the check. App mode replaces differing tokens with `{{*}}` and
differing line ranges with `...`. The normalizers mask timestamps and UUIDs first.

**Why is my port slower than the original?**
Each call passes values as JSON, and that costs time (Python about 6 µs, JS about 1.5 µs). When one function
takes a few hundred ns, this cost is larger. When `bench` says "port a bigger unit", port the larger code that calls those functions.
C units link the same symbols directly, without JSON.

**Can I use `@ptrCast` in port.zig?**
`gate` blocks it. Only the generated `bridge.zig` and `zart.zig` contain unsafe code. If you really need it,
write `// INFALLIBLE: reason` on the same line or the line just above.

**How do I return an error?**
Return a Zig error with the same name as the original exception (`error.ValueError`, `error.RangeError`,
`error.ArithmeticException`). Set the message with `zart.message(...)`. Go uses `error.GoError` for returned
errors and `error.GoPanic` for panics.

**Can I commit the recording files to git?**
Yes, we recommend it. The same input gives the same file (no timestamps, temporary paths or random numbers).
You can leave out `zig-anything/.drivers/` and `zig-anything/.cache/`.

**Does it run on Windows?**
The tool builds for Windows, but the drivers use fork and POSIX paths, so it targets Linux and
macOS.
