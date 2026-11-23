
# ---- zig-anything wrapper for unit "__UNIT__". Generated; do not edit.
#
# Calls the Zig port through its C ABI (za_call) with Fiddle. Environment:
#   ZIG_ANYTHING_MODE=old|shadow|new      default new
#   ZIG_ANYTHING_UNIT___UNITENV__=original   kill switch for this unit
#   ZIG_ANYTHING_STRICT=1                 never fall back to the original
#   ZIG_ANYTHING_LIB___UNITENV__=path     use another build of the library
#   ZIG_ANYTHING_SHADOW_LOG / ZIG_ANYTHING_FALLBACK_LOG   log files
require "fiddle"

module ZigAnything___UNIT__
  UNIT = "__UNIT__"
  FUNCTIONS = __FUNCTIONS__
  TARGET = "__MODULE__"
  LIB_DIR = File.expand_path(__LIB_DIR_REL__, __dir__)

  def self.lib_path
    return ENV["ZIG_ANYTHING_LIB___UNITENV__"] if ENV["ZIG_ANYTHING_LIB___UNITENV__"]
    ext = RUBY_PLATFORM.include?("darwin") ? "dylib" : "so"
    File.join(LIB_DIR, "lib__LIB_BASE__.#{ext}")
  end

  def self.load!
    @fns ||= begin
      lib = Fiddle.dlopen(lib_path)
      v = Fiddle::Function.new(lib["za_abi_version"], [], Fiddle::TYPE_UINT32_T).call
      raise LoadError, "zig-anything: unsupported ABI version #{v}" unless v == 1
      {
        call: Fiddle::Function.new(lib["za_call"], [Fiddle::TYPE_VOIDP, Fiddle::TYPE_SIZE_T, Fiddle::TYPE_VOIDP, Fiddle::TYPE_SIZE_T, Fiddle::TYPE_VOIDP], Fiddle::TYPE_VOIDP),
        free: Fiddle::Function.new(lib["za_free"], [Fiddle::TYPE_VOIDP, Fiddle::TYPE_SIZE_T], Fiddle::TYPE_VOID),
      }
    end
  end

  def self.exc_class(name)
    c = Object.const_get(name) rescue nil
    return c if c.is_a?(Class) && c <= Exception
    (@custom ||= {})[name] ||= Class.new(StandardError) { define_singleton_method(:name) { name } }
  end

  def self.call_port(name, args)
    f = load!
    payload = "[" + args.map { |a| ZaCodec.dumps(a) }.join(",") + "]"
    out_len = Fiddle::Pointer.malloc(Fiddle::SIZEOF_SIZE_T, Fiddle::RUBY_FREE)
    ptr = f[:call].call(name, name.bytesize, payload, payload.bytesize, out_len)
    ptr = Fiddle::Pointer.new(ptr.to_i)
    raise NoMemoryError, "zig-anything: za_call returned no result" if ptr.null?
    len = out_len[0, Fiddle::SIZEOF_SIZE_T].unpack1("J")
    data = ptr[0, len].force_encoding("UTF-8")
    f[:free].call(ptr, len)
    res = JSON.parse(data)
    return ZaCodec.dec(res["ok"]) if res.key?("ok")
    raise exc_class(res["err"]["type"]), res["err"]["message"]
  end

  def self.log(var, text)
    File.open(ENV[var], "a") { |f| f.puts(text) } if ENV[var]
  end

  FUNCTIONS.each do |n|
    define_singleton_method(n) { |*args| call_port(n, args) }
  end

  # Routes calls of TARGET.<fn> to the port; the original stays reachable
  # through `super` for old/shadow modes and fallback.
  def self.install
    target = Object.const_get(TARGET)
    wrapper = self
    # Aliases (`alias split shellsplit`) are bound to the original body, so
    # they need their own wrapper: method name -> ported function.
    names = FUNCTIONS.to_h { |f| [f, f] }
    target.singleton_methods.each do |m|
      orig = target.method(m).original_name.to_s
      names[m.to_s] ||= orig if FUNCTIONS.include?(orig)
    end
    ov = Module.new do
      names.each do |meth, n|
        define_method(meth) do |*args|
          mode = ENV["ZIG_ANYTHING_MODE"] || "new"
          return super(*args) if mode == "old" || ENV["ZIG_ANYTHING_UNIT___UNITENV__"] == "original"
          begin
            wrapper.load!
          rescue LoadError, StandardError, Fiddle::DLError => e
            raise if ENV["ZIG_ANYTHING_STRICT"] == "1"
            wrapper.log("ZIG_ANYTHING_FALLBACK_LOG", "#{UNIT}.#{n} load: #{e.message}")
            return super(*args)
          end
          if mode == "shadow"
            want = begin
              ["ok", ZaCodec.dumps(super(*args))]
            rescue StandardError => e
              ["err", e.class.name, e]
            end
            got = begin
              ["ok", ZaCodec.dumps(wrapper.call_port(n, args))]
            rescue StandardError => e
              ["err", e.class.name]
            end
            wrapper.log("ZIG_ANYTHING_SHADOW_LOG", JSON.generate({ unit: UNIT, fn: n, original: want[0, 2], port: got[0, 2] })) if want[0, 2] != got[0, 2]
            raise want[2] if want[0] == "err"
            return ZaCodec.dec(JSON.parse(want[1]))
          end
          wrapper.call_port(n, args)
        end
      end
    end
    target.singleton_class.prepend(ov)
  end
end
