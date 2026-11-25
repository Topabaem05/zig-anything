# zig-anything Ruby driver. The codec is prepended when the file is written.
#
#   driver.rb analyze <file.rb>          print analyze@1 JSON
#   driver.rb original <unit.json>       JSONL requests on stdin -> outcomes
#   driver.rb port <unit.json>           same, through the generated wrapper
#   driver.rb bench <unit.json> <cases.jsonl> <ms>
require "stringio"
require "ripper"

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
  # Lines inside class bodies (from `class` to the `end` at its indentation):
  # their methods are instance methods, analyzed with the class.
  in_class = Array.new(lines.size, false)
  lines.each_with_index do |line, i|
    next unless (cm = line.match(/^(\s*)class\s+[A-Z]/))
    ind = cm[1]
    j = i + 1
    j += 1 while j < lines.size && lines[j] !~ /^#{ind}end\b/
    (i..[j, lines.size - 1].min).each { |k| in_class[k] = true }
  end
  lines.each_with_index do |line, i|
    next if in_class[i]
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
      param = { name: pname, type: za_type(doc[pname] || "any") }
      if p.include?("=")
        param[:optional] = true
        dflt = p.split("=", 2)[1].strip
        param[:default] = (dflt =~ /\A(-?\d+(\.\d+)?|nil|true|false|"[^"\\#]*"|'[^'\\]*')\z/) ? dflt : nil
      end
      params << param
    end
    next unless ok
    functions << { name: name, params: params, returns: za_type(ret), line: i + 1 }
  end
  za_classes(src, lines, functions, risks)
  src.each_line.with_index do |line, i|
    risks << { line: i + 1, kind: "nondeterministic", detail: "uses #{$1}" } if line =~ /\b(rand|Random|Time\.now|SecureRandom)\b/
    risks << { line: i + 1, kind: "io", detail: "uses #{$1}" } if line =~ /\b(puts|print|File\.|IO\.|gets)\b/
  end
  $stdout.write(JSON.generate({ schema: "zig-anything/analyze@1", lang: "ruby", source: path, module: mod, functions: functions, risks: risks }) + "\n")
end

def za_const_name(node)
  return nil unless node.is_a?(Array)
  return node[1] if node[0] == :@const
  return [za_const_name(node[1]), za_const_name(node[2])].compact.join("::") if node[0] == :const_path_ref
  node.each { |c| (n = za_const_name(c)) && (return n) }
  nil
end

# YARD tags in the comment lines just above `line` (1-based).
def za_yard(lines, line)
  doc = {}
  ret = "any"
  j = line - 2
  while j >= 0 && lines[j] =~ /^\s*#/
    if (d = lines[j].match(/@param\s+(\w+)\s+\[([^\]]+)\]/))
      doc[d[1]] = d[2]
    end
    if (d = lines[j].match(/@return\s+\[([^\]]+)\]/))
      ret = d[1]
    end
    j -= 1
  end
  [doc, ret]
end

# Parameters of a Ripper :params node, or nil when the bridge cannot carry
# them (splats, keywords, blocks).
def za_ripper_params(node, doc)
  node = node[1] if node && node[0] == :paren
  return [] if node.nil?
  _, req, opt, rest, post, kw, kwrest, blk = node
  return nil if rest || (post && !post.empty?) || (kw && !kw.empty?) || kwrest || blk
  out = []
  (req || []).each { |p| return nil unless p[0] == :@ident; out << { name: p[1], type: za_type(doc[p[1]] || "any") } }
  (opt || []).each do |p, d|
    param = { name: p[1], type: za_type(doc[p[1]] || "any"), optional: true }
    lit = za_literal(d)
    param[:default] = lit if lit
    out << param
  end
  out
end

# Ruby source of a literal default (number, string, true/false/nil), or nil.
def za_literal(d)
  return nil unless d.is_a?(Array)
  case d[0]
  when :@int, :@float then d[1]
  when :unary then (d[1] == :-@ && (x = za_literal(d[2])) && x =~ /\A[\d.]/) ? "-#{x}" : nil
  when :var_ref then %w[nil true false].include?(d[1][1]) ? d[1][1] : nil
  when :string_literal
    parts = d[1].is_a?(Array) ? d[1][1..] : []
    return '""' if parts.nil? || parts.empty?
    parts.all? { |x| x[0] == :@tstring_content } ? parts.map { |x| x[1] }.join.inspect : nil
  end
end

# Classes (top level or in modules): a unit entry of kind "class" with the
# parameters of `initialize` and the public instance methods. Singleton
# methods, private/protected methods and splat or keyword parameters stay
# in Ruby as risks.
def za_classes(src, lines, functions, risks)
  sexp = Ripper.sexp(src)
  return unless sexp
  walk = lambda do |node, ns|
    return unless node.is_a?(Array)
    if node[0] == :module
      walk.call(node[2], ns + [za_const_name(node[1])])
      return
    end
    if node[0] == :class
      short = za_const_name(node[1])
      full = (ns + [short]).join("::")
      line = node[1].flatten.find { |x| x.is_a?(Integer) } || 0
      # `class String ... end` reopens a core class: not a class to port.
      if ns.empty? && Object.const_defined?(short)
        risks << { line: line, kind: "class", detail: "reopens the core class #{short}; kept in Ruby" }
        return
      end
      risks << { line: line, kind: "class", detail: "class #{full} has a superclass: only its own methods are ported" } if node[2]
      vis = :public
      params = []
      methods = []
      ok = true
      (node[3][1] || []).each do |st|
        next unless st.is_a?(Array)
        case st[0]
        when :vcall, :var_ref
          name = st[1][1]
          vis = name.to_sym if %w[private protected public].include?(name)
        when :def
          mname = st[1][1]
          mline = st[1][2][0]
          doc, ret = za_yard(lines, mline)
          ps = za_ripper_params(st[2], doc)
          if mname == "initialize"
            if ps.nil?
              risks << { line: mline, kind: "class", detail: "#{full}.new takes splat, keyword or block parameters; kept in Ruby" }
              ok = false
            else
              params = ps
            end
            next
          end
          if vis != :public || mname.end_with?("=")
            risks << { line: mline, kind: "class", detail: "#{full}##{mname} is #{vis == :public ? 'a setter' : vis}; kept in Ruby" }
            next
          end
          if ps.nil?
            risks << { line: mline, kind: "class", detail: "#{full}##{mname} takes splat, keyword or block parameters; kept in Ruby" }
            next
          end
          methods << { name: mname, params: ps, returns: za_type(ret), line: mline }
        when :defs
          risks << { line: st[3][2][0], kind: "class", detail: "#{full}.#{st[3][1]} is a class method; kept in Ruby" }
        when :command
          # `private def x`: that method stays private.
          if st[1][1] == "private" || st[1][1] == "protected"
            risks << { line: st[1][2][0], kind: "class", detail: "#{full}: #{st[1][1]} method kept in Ruby" }
          end
        end
      end
      functions << { name: short, kind: "class", owner: full, params: params, methods: methods, returns: short, line: line } if ok
      return
    end
    node.each { |c| walk.call(c, ns) if c.is_a?(Array) }
  end
  walk.call(sexp, [])
end

def za_type(t)
  t = t.strip
  # [String, nil]: an optional value.
  if (m = t.match(/\A(.+?)\s*,\s*nil\z/) || t.match(/\Anil\s*,\s*(.+)\z/))
    inner = za_type(m[1])
    return inner == "any" ? "any" : "#{inner}?"
  end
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
  unit["module"] ? Object.const_get(unit["module"]) : Object
end

# A class case: construct, then call each method in turn; the outcome is the
# outcome of each call, up to the first error.
def za_script(cls, init, calls)
  obj = begin
    cls.new(*init.map { |a| ZaCodec.dec(a) })
  rescue Exception => e # rubocop:disable Lint/RescueException
    return { "err" => { "type" => e.class.name, "message" => e.message.to_s } }
  end
  steps = []
  calls.each do |m, args|
    begin
      steps << { "ok" => ZaCodec.enc(obj.public_send(m, *args.map { |a| ZaCodec.dec(a) })) }
    rescue Exception => e # rubocop:disable Lint/RescueException
      steps << { "err" => { "type" => e.class.name } }
      break
    end
  end
  { "ok" => steps }
end

def za_load_port(unit)
  ENV["ZIG_ANYTHING_MODE"] = "new"
  ENV["ZIG_ANYTHING_STRICT"] = "1"
  require File.expand_path(unit["wrapper"])
  Object.const_get("ZigAnything_#{unit['name']}")
end

def za_serve(mod, out, unit = {}, port = false)
  classes = {}
  (unit["functions"] || []).each do |f|
    next unless f["kind"] == "class"
    classes[f["name"]] = port ? mod.const_get(f["name"]) : Object.const_get(f["owner"])
  end
  $stdin.each_line do |line|
    line = line.strip
    next if line.empty?
    req = JSON.parse(line)
    res = if (cls = classes[req["fn"]])
            za_script(cls, req["args"][0], req["args"][1])
          elsif mod.respond_to?(req["fn"])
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
  when "original" then za_serve(za_load_original(unit), out, unit, false)
  when "port" then za_serve(za_load_port(unit), out, unit, true)
  when "bench" then za_bench(unit, arg2, arg3.to_i, out)
  else
    warn "unknown mode #{mode}"
    exit 2
  end
end
