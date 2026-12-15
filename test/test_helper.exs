# `capture_log: true` wraps every test in `ExUnit.CaptureLog`.
# Passing tests stay silent; if a test fails, the captured log
# is included in the failure report.
#
# Several modules (notably `Image.Plug` itself, the four
# provider URL parsers, and `Image.Plug.Pipeline.Interpreter`)
# log at `:error` / `:warning` level on negative-path inputs
# that are part of normal test coverage — malformed URLs,
# unsupported options, missing sources, etc. Without this
# flag the test output is hundreds of red log lines that
# look alarming but are by design.
#
# A message that is asserted with `assert_receive` may take more than the
# default 100 ms to arrive on a busy machine.
#
# Tests tagged `:jxl` need a libvips that writes JPEG XL, which the libvips
# that vix ships precompiled does not; tests tagged `:no_jxl` check what is
# served without it. Each runs only where it applies.
jxl_excluded =
  if Image.encodes?(:jxl) do
    [:no_jxl]
  else
    [:jxl]
  end

ExUnit.start(capture_log: true, assert_receive_timeout: 5_000, exclude: jxl_excluded)
