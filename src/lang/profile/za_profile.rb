# zig-anything profiler for Ruby. Generated; do not edit.
#   ZIG_ANYTHING_PROFILE_OUT=<out.json> ruby -r<this file> <script> [args...]
# Traces calls of methods defined in files under the current folder: calls,
# self and inclusive seconds, and callers.
require "json"

module ZigAnythingProfile
  ROOT = File.realpath(Dir.pwd) + "/"
  HERE = File.realpath(__FILE__)
  STATS = Hash.new { |h, k| h[k] = { calls: 0, self: 0.0, incl: 0.0, callers: Hash.new { |c, x| c[x] = [0, 0.0] } } }
  STACK = []
  CLOCK = Process::CLOCK_MONOTONIC
  START = Process.clock_gettime(CLOCK)
  CPU0 = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)

  def self.ours?(path)
    path && path.start_with?(ROOT) && path != HERE && !path.include?("/vendor/") && !path.include?("/gems/")
  end

  TRACE = TracePoint.new(:call, :return) do |tp|
    path = tp.path && (File.realpath(tp.path) rescue tp.path)
    next unless ours?(path)
    if tp.event == :call
      owner = tp.defined_class
      name = owner && owner.singleton_class? ? "#{owner.inspect.sub(/\A#<Class:(.*)>\z/, '\1')}.#{tp.method_id}" : "#{owner}##{tp.method_id}"
      STACK << [[name, path, tp.lineno], Process.clock_gettime(CLOCK), 0.0]
    elsif (top = STACK.pop)
      key, t0, child = top
      dt = Process.clock_gettime(CLOCK) - t0
      s = STATS[key]
      s[:calls] += 1
      s[:incl] += dt unless STACK.any? { |f| f[0] == key }
      s[:self] += dt - child
      if (up = STACK.last)
        up[2] += dt
        c = s[:callers][up[0]]
        c[0] += 1
        c[1] += dt
      end
    end
  end
  TRACE.enable

  at_exit do
    TRACE.disable
    wall = Process.clock_gettime(CLOCK) - START
    cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - CPU0
    functions = STATS.map do |(name, file, line), s|
      callers = s[:callers].sort_by { |_, v| -v[1] }.first(5).map { |(cn, cf, cl), (n, t)| { name: cn, file: cf, line: cl, calls: n, time: t } }
      { name: name, file: file, line: line, calls: s[:calls], self: s[:self], incl: s[:incl], callers: callers }
    end
    File.write(ENV.fetch("ZIG_ANYTHING_PROFILE_OUT"), JSON.generate({ lang: "ruby", wall: wall, cpu: cpu, exit: 0, functions: functions, native: [] }))
  end
end
