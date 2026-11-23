# zig-anything Ruby driver. The codec is prepended when the file is written.
#
#   driver.rb analyze <file.rb>          print analyze@1 JSON
#   driver.rb original <unit.json>       JSONL requests on stdin -> outcomes
#   driver.rb port <unit.json>           same, through the generated wrapper
#   driver.rb bench <unit.json> <cases.jsonl> <ms>
require "stringio"

# The protocol is UTF-8 whatever the locale says.
Encoding.default_external = Encoding::UTF_8
$stdin.set_encoding(Encoding::UTF_8)
$stdout.set_encoding(Encoding::UTF_8)

def za_analyze(path)
  src = File.read(path)
  lines = src.lines
  functions = []
  risks = []
  mod = nil
  module_function_all = false
  mf_names = []
  src.scan(/^\s*module_function\s+(.+)$/) { |m| m[0].scan(/:(\w+[?!]?)/) { |n| mf_names << n[0] } }
  top = nil
  lines.each_with_index do |line, i|
    # Only definitions inside the first top-level module count.
    if (t = line[/^(?:module|class)\s+([A-Z]\w*(?:::[A-Z]\w*)*)/, 1])
      top = t
      mod ||= t if line.start_with?("module")
    end
    next unless top && top == mod
    module_function_all = true if line =~ /^\s*module_function\s*$/
    m = line.match(/^\s*def\s+(self\.)?([a-z_]\w*[?!]?)\s*(?:\((.*)\))?\s*$/)
    next unless m
    is_self = !m[1].nil?
    name = m[2]
    next unless is_self || module_function_all || mf_names.include?(name)
    next if name.start_with?("_")
    doc = {}
    ret = "any"
    j = i - 1
    while j >= 0 && lines[j] =~ /^\s*#/
      if (d = lines[j].match(/@param\s+(\w+)\s+\[([^\]]+)\]/))
        doc[d[1]] = d[2]
      end
      if (d = lines[j].match(/@return\s+\[([^\]]+)\]/))
        ret = d[1]
      end
      j -= 1
    end
    params = []
    ok = true
    (m[3] || "").split(",").map(&:strip).reject(&:empty?).each do |p|
      if p.start_with?("*", "&") || p.include?(":")
        risks << { line: i + 1, kind: "signature", detail: "#{name}: splat, block or keyword parameter '#{p}'; skipped" }
        ok = false
        break
      end
      pname = p.split("=")[0].strip
      params << { name: pname, type: za_type(doc[pname] || "any") }
    end
    next unless ok
    functions << { name: name, params: params, returns: za_type(ret), line: i + 1 }
  end
  src.each_line.with_index do |line, i|
    risks << { line: i + 1, kind: "nondeterministic", detail: "uses #{$1}" } if line =~ /\b(rand|Random|Time\.now|SecureRandom)\b/
    risks << { line: i + 1, kind: "io", detail: "uses #{$1}" } if line =~ /\b(puts|print|File\.|IO\.|gets)\b/
  end
  $stdout.write(JSON.generate({ schema: "zig-anything/analyze@1", lang: "ruby", source: path, module: mod, functions: functions, risks: risks }) + "\n")
end

def za_type(t)
  t = t.strip
  return "list[#{za_type(t[/^Array<(.+)>$/, 1])}]" if t =~ /^Array<.+>$/
  return "dict[str, #{za_type(t[/^Hash\{String\s*=>\s*(.+)\}$/, 1])}]" if t =~ /^Hash\{String\s*=>\s*.+\}$/
  { "String" => "str", "Integer" => "int", "Float" => "float", "Numeric" => "num", "Boolean" => "bool",
    "true, false" => "bool", "Array" => "list[any]", "Hash" => "dict[str, any]", "nil" => "None" }[t] || "any"
end

def za_call(mod, name, args)
  { "ok" => ZaCodec.enc(mod.public_send(name, *args)) }
rescue Exception => e # rubocop:disable Lint/RescueException
  { "err" => { "type" => e.class.name, "message" => e.message.to_s } }
end

def za_load_original(unit)
  ENV["ZIG_ANYTHING_IMPORTING"] = "1"
  require File.expand_path(unit["source"])
  ENV.delete("ZIG_ANYTHING_IMPORTING")
  Object.const_get(unit["module"])
end

def za_load_port(unit)
  ENV["ZIG_ANYTHING_MODE"] = "new"
  ENV["ZIG_ANYTHING_STRICT"] = "1"
  require File.expand_path(unit["wrapper"])
  Object.const_get("ZigAnything_#{unit['name']}")
end

def za_serve(mod, out)
  $stdin.each_line do |line|
    line = line.strip
    next if line.empty?
    req = JSON.parse(line)
    res = if mod.respond_to?(req["fn"])
            za_call(mod, req["fn"], req["args"].map { |a| ZaCodec.dec(a) })
          else
            { "err" => { "type" => "ZartUnknownFunction", "message" => req["fn"] } }
          end
    $stdout = StringIO.new
    out.write(JSON.generate(res, allow_nan: false) + "\n")
    out.flush
  end
end

# za_stats of the port library (dlopen returns the wrapper's handle), or nil.
def za_native_stats(path)
  return nil if path.nil? || path.empty?
  require "fiddle"
  lib = Fiddle.dlopen(File.expand_path(path))
  {
    read: Fiddle::Function.new(lib["za_stats"], [Fiddle::TYPE_VOIDP], Fiddle::TYPE_VOID),
    reset: Fiddle::Function.new(lib["za_stats_reset"], [], Fiddle::TYPE_VOID),
    buf: Fiddle::Pointer.malloc(40, Fiddle::RUBY_FREE),
  }
rescue Fiddle::DLError
  nil
end

def za_read_stats(stats)
  stats[:read].call(stats[:buf])
  stats[:buf][0, 40].unpack("Q<5")
end

def za_bench(unit, cases_path, min_ms, out)
  orig = za_load_original(unit)
  port = za_load_port(unit)
  by_fn = Hash.new { |h, k| h[k] = [] }
  File.foreach(cases_path) do |line|
    next if line.strip.empty?
    c = JSON.parse(line)
    by_fn[c["fn"]] << c["args"].map { |a| ZaCodec.dec(a) } unless c["flaky"]
  end
  stats = za_native_stats(ENV["ZIG_ANYTHING_LIB"])
  rows = by_fn.keys.sort.map do |name|
    list = by_fn[name]
    row = { fn: name, calls: list.size }
    [["original", orig], ["port", port]].each do |side, mod|
      rounds = 0
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      elapsed = 0
      loop do
        list.each { |a| mod.public_send(name, *a) rescue nil }
        rounds += 1
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
        break if elapsed * 1000 >= min_ms
      end
      row["#{side}_ns"] = (elapsed * 1e9 / (rounds * [1, list.size].max)).to_i
      one_pass = -> { list.each { |a| mod.public_send(name, *a) rescue nil } }
      # Ruby objects allocated per call (the port's native memory is in za_stats).
      before = GC.stat(:total_allocated_objects)
      one_pass.call
      row["#{side}_host_objects"] = ((GC.stat(:total_allocated_objects) - before).to_f / [1, list.size].max).round(3)
      if side == "port" && stats
        stats[:reset].call
        base = za_read_stats(stats)
        one_pass.call
        s = za_read_stats(stats)
        row["port_native_allocs"] = (s[1].to_f / [1, list.size].max).round(3)
        row["port_native_peak"] = [0, s[4] - base[3]].max
      end
    end
    row
  end
  out.write(JSON.generate({ schema: "zig-anything/bench@1", functions: rows }) + "\n")
end

mode, arg, arg2, arg3 = ARGV
if mode == "analyze"
  za_analyze(arg)
else
  unit = JSON.parse(File.read(arg))
  out = $stdout
  $stdout = StringIO.new
  case mode
  when "original" then za_serve(za_load_original(unit), out)
  when "port" then za_serve(za_load_port(unit), out)
  when "bench" then za_bench(unit, arg2, arg3.to_i, out)
  else
    warn "unknown mode #{mode}"
    exit 2
  end
end
