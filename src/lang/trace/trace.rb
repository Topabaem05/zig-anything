# ---- zig-anything test tracer for Ruby. Generated; do not edit.
# Loaded with RUBYOPT=-r<this file> while zig-anything runs your test
# command. Calls of the unit's ported module functions defined in the unit's
# source file append {"fn":..,"args":[..]} to $ZIG_ANYTHING_TRACE_OUT.
module ZigAnythingTrace
  TARGET = File.expand_path(ENV.fetch("ZIG_ANYTHING_TRACE_SOURCE", ""))
  FUNCS = ENV.fetch("ZIG_ANYTHING_TRACE_FUNCS", "").split(",").map(&:to_sym)
  OUT = ENV.fetch("ZIG_ANYTHING_TRACE_OUT", "")
  SEEN = {}

  def self.repr?(v)
    case v
    when Hash then v.key?("$repr") || v.values.any? { |x| repr?(x) }
    when Array then v.any? { |x| repr?(x) }
    else false
    end
  end

  TRACE = TracePoint.new(:call) do |tp|
    next unless FUNCS.include?(tp.method_id) && tp.path && File.expand_path(tp.path) == TARGET
    begin
      params = tp.parameters
      next if params.any? { |kind, _| !%i[req opt].include?(kind) }
      vals = params.map { |_, n| tp.binding.local_variable_get(n) }
      enc = vals.map { |v| ZaCodec.enc(v) }
      next if repr?(enc)
      line = JSON.generate({ "fn" => tp.method_id.to_s, "args" => enc }, allow_nan: false)
      next if SEEN.key?(line) || SEEN.size >= 100_000
      SEEN[line] = true
      File.open(OUT, "a") { |f| f.write(line + "\n") }
    rescue StandardError
      nil
    end
  end
  TRACE.enable unless OUT.empty?
end
