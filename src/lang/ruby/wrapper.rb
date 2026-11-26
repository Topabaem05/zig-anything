
# ---- zig-anything wrapper for unit "__UNIT__". Generated; do not edit.
#
# Calls the Zig port through its C ABI. Numbers, booleans, nil, UTF-8 text
# and arrays of them go typed through the unit's C extension (za_call_v,
# built by `zig-anything build` when the Ruby headers are there), everything
# else as codec JSON with Fiddle (za_call_id, or za_call with older builds),
# with the same results and errors. Environment, read once
# (refresh_config! re-reads it):
#   ZIG_ANYTHING_TYPED=0                  keep every call on JSON
#   ZIG_ANYTHING_MODE=old|shadow|new      default new
#   ZIG_ANYTHING_UNIT___UNITENV__=original   kill switch for this unit
#   ZIG_ANYTHING_STRICT=1                 never fall back to the original
#   ZIG_ANYTHING_LIB___UNITENV__=path     use another build of the library
#   ZIG_ANYTHING_SHADOW_LOG / ZIG_ANYTHING_FALLBACK_LOG   log files
require "fiddle"

module ZigAnything___UNIT__
  UNIT = "__UNIT__"
  FUNCTIONS = __FUNCTIONS__
  # Ported classes: name => methods, and name => the original class.
  CLASSES = JSON.parse(__CLASSES_Q__)
  CLASS_OWNERS = JSON.parse(__CLASS_OWNERS_Q__)
  # Literal defaults per callable ("f", "Class.new", "Class#m"): nil for a
  # required parameter, "\u0000" for a default that is not a literal.
  DEFAULTS = JSON.parse(__DEFAULTS_Q__)
  UNFILLABLE = "\u0000"

  # `args` with omitted trailing arguments filled from the literal defaults;
  # nil when a default is not a literal; raises Ruby's ArgumentError when a
  # required argument is missing or there are too many.
  def self.fill(key, args)
    defs = DEFAULTS[key]
    return args if defs.nil? || args.size == defs.size
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected #{defs.count(&:nil?) == defs.size ? defs.size : "#{defs.count(&:nil?)}..#{defs.size}"})" if args.size > defs.size
    missing = defs[args.size..]
    if missing.include?(nil)
      req = defs.count(&:nil?)
      raise ArgumentError, "wrong number of arguments (given #{args.size}, expected #{req}#{defs.size > req ? "..#{defs.size}" : ''})"
    end
    return nil if missing.include?(UNFILLABLE)
    args + missing.map { |d| eval(d, TOPLEVEL_BINDING) } # rubocop:disable Security/Eval -- literals from the source
  end
  # Batch classes: [class name, function, position of the batched parameter].
  BATCHES = __BATCHES__
  TARGET = "__MODULE__"
  LIB_DIR = File.expand_path(__LIB_DIR_REL__, __dir__)
  # Fiddle before Ruby 3.0 (macOS system Ruby 2.6) has no fixed-width types.
  # C int is 32 bits on every target, and a negative type means unsigned.
  I32 = defined?(Fiddle::TYPE_INT32_T) ? Fiddle::TYPE_INT32_T : Fiddle::TYPE_INT
  U32 = defined?(Fiddle::TYPE_UINT32_T) ? Fiddle::TYPE_UINT32_T : -Fiddle::TYPE_INT

  # Environment, read when the wrapper loads; call refresh_config! after
  # changing it at run time.
  def self.refresh_config!
    @cfg = {
      mode: ENV["ZIG_ANYTHING_MODE"] || "new",
      off: ENV["ZIG_ANYTHING_UNIT___UNITENV__"] == "original",
      strict: ENV["ZIG_ANYTHING_STRICT"] == "1",
      lib: ENV["ZIG_ANYTHING_LIB___UNITENV__"],
      shadow_log: ENV["ZIG_ANYTHING_SHADOW_LOG"],
      fallback_log: ENV["ZIG_ANYTHING_FALLBACK_LOG"],
    }
  end

  def self.cfg
    @cfg || refresh_config!
  end

  # For `zig-anything shadow`: this module's mode, without touching ENV.
  def self.set_mode!(mode, shadow_log = nil)
    cfg[:mode] = mode
    cfg[:shadow_log] = shadow_log if shadow_log
  end

  def self.lib_path
    return cfg[:lib] if cfg[:lib]
    ext = RUBY_PLATFORM.include?("darwin") ? "dylib" : "so"
    File.join(LIB_DIR, "lib__LIB_BASE__.#{ext}")
  end

  def self.load!
    @fns ||= begin
      lib = Fiddle.dlopen(lib_path)
      v = Fiddle::Function.new(lib["za_abi_version"], [], U32).call
      raise LoadError, "zig-anything: unsupported ABI version #{v}" unless v == 1
      fns = {
        call: Fiddle::Function.new(lib["za_call"], [Fiddle::TYPE_VOIDP, Fiddle::TYPE_SIZE_T, Fiddle::TYPE_VOIDP, Fiddle::TYPE_SIZE_T, Fiddle::TYPE_VOIDP], Fiddle::TYPE_VOIDP),
        free: Fiddle::Function.new(lib["za_free"], [Fiddle::TYPE_VOIDP, Fiddle::TYPE_SIZE_T], Fiddle::TYPE_VOID),
      }
      if (on = (lib["za_obj_new"] rescue nil))
        up = Fiddle::TYPE_UINTPTR_T
        fns[:obj_new] = Fiddle::Function.new(on, [U32, Fiddle::TYPE_VOIDP, U32, Fiddle::TYPE_VOIDP, U32], I32)
        fns[:obj_call] = Fiddle::Function.new(lib["za_obj_call"], [up, Fiddle::TYPE_VOIDP, U32, Fiddle::TYPE_VOIDP, U32, Fiddle::TYPE_VOIDP, U32], I32)
        fns[:obj_free] = Fiddle::Function.new(lib["za_obj_free"], [up], Fiddle::TYPE_VOID)
        fns[:fetch_tagged] = Fiddle::Function.new(lib["za_fetch_tagged"], [Fiddle::TYPE_VOIDP, U32], U32)
      end
      id = (lib["za_call_id"] rescue nil)
      if id && same_order?(lib)
        u32 = U32
        fns[:id] = Fiddle::Function.new(id, [u32, Fiddle::TYPE_VOIDP, u32, Fiddle::TYPE_VOIDP, u32], I32)
        fns[:native] = load_native(lib)
        fns[:fetch] = Fiddle::Function.new(lib["za_fetch_tagged"], [Fiddle::TYPE_VOIDP, u32], u32)
        if (bn = (lib["za_batch_new"] rescue nil))
          up = Fiddle::TYPE_UINTPTR_T
          fns[:batch_new] = Fiddle::Function.new(bn, [u32, u32, Fiddle::TYPE_VOIDP, u32], up)
          fns[:batch_run] = Fiddle::Function.new(lib["za_batch_run"], [up, Fiddle::TYPE_VOIDP, u32, u32, Fiddle::TYPE_VOIDP, u32], I32)
          fns[:batch_fetch] = Fiddle::Function.new(lib["za_batch_fetch"], [up, Fiddle::TYPE_VOIDP, u32], u32)
          fns[:batch_free] = Fiddle::Function.new(lib["za_batch_free"], [up], Fiddle::TYPE_VOID)
        end
      end
      fns
    end
  end

  # The unit's C extension (ZaNative___UNIT__), or nil: not built, built for
  # another Ruby, or ZIG_ANYTHING_TYPED=0.
  def self.load_native(lib)
    return nil if ENV["ZIG_ANYTHING_TYPED"] == "0"
    cv = (lib["za_call_v"] rescue nil) or return nil
    require "rbconfig"
    ext = File.join(LIB_DIR, "za_rb___UNIT__.#{RbConfig::CONFIG["DLEXT"]}")
    return nil unless File.exist?(ext)
    require ext
    ZaNative___UNIT__.init(cv)
    ZaNative___UNIT__
  rescue LoadError, StandardError
    nil
  end

  # True when the library lists the functions in the order of FUNCTIONS.
  def self.same_order?(lib)
    u32 = U32
    count = Fiddle::Function.new(lib["za_fn_count"], [], u32).call
    return false unless count == FUNCTIONS.size
    name_fn = Fiddle::Function.new(lib["za_fn_name"], [u32, Fiddle::TYPE_VOIDP, u32], I32)
    buf = Fiddle::Pointer.malloc(512, Fiddle::RUBY_FREE)
    FUNCTIONS.each_with_index.all? do |n, i|
      len = name_fn.call(i, buf, 512)
      len >= 0 && buf[0, len] == n
    end
  end

  FIDS = FUNCTIONS.each_with_index.to_h
  SAFE = 1 << 53
  BUF_KEY = :"za_buf_#{UNIT}"
  # Reused generator state: JSON.generate sets one up on every call.
  JSON_STATE = JSON::State.new(allow_nan: false)

  def self.exc_class(name)
    c = Object.const_get(name) rescue nil
    return c if c.is_a?(Class) && c <= Exception
    (@custom ||= {})[name] ||= Class.new(StandardError) { define_singleton_method(:name) { name } }
  end

  # Flat scalars go through one JSON.generate call; anything else through the codec.
  def self.payload(args)
    simple = args.all? do |a|
      case a
      when Float then a.finite?
      when Integer then a.abs <= SAFE
      when String then a.ascii_only? || (a.encoding == Encoding::UTF_8 && a.valid_encoding?)
      when true, false, nil then true
      else false
      end
    end
    return JSON_STATE.generate(args) if simple
    "[" + args.map { |a| ZaCodec.dumps(a) }.join(",") + "]"
  end

  def self.call_port(name, args)
    f = load!
    if (nat = f[:native])
      v = nat.call(FIDS[name], args)
      return v unless v.instance_of?(nat::Miss)
      case v.rc
      when 1
        e = JSON.parse(v.text)
        raise exc_class(e["type"]), e["message"]
      when 2 then return ZaCodec.dec(JSON.parse(v.text, quirks_mode: true))
      when 3 then nil # an argument the codec sends as a marker: the JSON path below
      else raise NoMemoryError, "zig-anything: the port ran out of memory"
      end
    end
    payload = payload(args)
    if (id = f[:id])
      buf = (Thread.current[BUF_KEY] ||= [Fiddle::Pointer.malloc(1 << 16, Fiddle::RUBY_FREE), 1 << 16])
      n = id.call(FIDS[name], payload, payload.bytesize, buf[0], buf[1])
      if n < 0
        raise NoMemoryError, "zig-anything: za_call_id ran out of memory" if n == -(1 << 31)
        cap = [buf[1] * 2, -n].max
        buf = Thread.current[BUF_KEY] = [Fiddle::Pointer.malloc(cap, Fiddle::RUBY_FREE), cap]
        n = f[:fetch].call(buf[0], cap)
      end
      data = buf[0][0, n].force_encoding("UTF-8")
      v = JSON.parse(data.byteslice(1, n - 1))
      return ZaCodec.dec(v) if data.getbyte(0) == 111
      raise exc_class(v["type"]), v["message"]
    end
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

  # A tagged result ('o' + value or 'e' + error, as za_call_id writes it).
  def self.tagged(n, buf)
    f = load!
    if n < 0
      raise NoMemoryError, "zig-anything: the port ran out of memory" if n == -(1 << 31)
      cap = [buf[1] * 2, -n].max
      buf = Thread.current[BUF_KEY] = [Fiddle::Pointer.malloc(cap, Fiddle::RUBY_FREE), cap]
      n = f[:fetch_tagged].call(buf[0], cap)
    end
    data = buf[0][0, n].force_encoding("UTF-8")
    v = JSON.parse(data.byteslice(1, n - 1))
    return ZaCodec.dec(v) if data.getbyte(0) == 111
    raise exc_class(v["type"]), v["message"]
  end

  def self.obj_buf
    Thread.current[BUF_KEY] ||= [Fiddle::Pointer.malloc(1 << 16, Fiddle::RUBY_FREE), 1 << 16]
  end

  # A new object of class `name` in the port; returns its handle.
  def self.obj_new(name, args)
    f = load!
    raise LoadError, "zig-anything: the library has no object entry points (rebuild it)" unless f[:obj_new]
    payload = payload(args)
    buf = obj_buf
    tagged(f[:obj_new].call(FIDS[name], payload, payload.bytesize, buf[0], buf[1]), buf)
  end

  def self.obj_call(h, m, args)
    f = load!
    payload = payload(args)
    buf = obj_buf
    tagged(f[:obj_call].call(h, m, m.bytesize, payload, payload.bytesize, buf[0], buf[1]), buf)
  end

  # Frees the port's object when Ruby collects its proxy (no reference to it).
  def self.obj_finalizer(h)
    f = @fns
    proc { f[:obj_free].call(h) if f }
  end

  def self.log(key, text)
    File.open(cfg[key], "a") { |f| f.puts(text) } if cfg[key]
  end

  def self.loaded?
    !@fns.nil?
  end

  FUNCTIONS.each do |n|
    next if CLASSES.key?(n)
    define_singleton_method(n) do |*args|
      full = fill(n, args)
      raise ArgumentError, "zig-anything: #{n} needs its default arguments here (they are not literals)" if full.nil?
      call_port(n, full)
    end
  end

  # ZigAnything_<unit>::<Class>: the original's methods, objects in the port.
  CLASSES.each do |cname, methods|
    k = Class.new do
      define_method(:initialize) do |*args|
        w = ZigAnything___UNIT__
        full = w.fill("#{cname}.new", args)
        raise ArgumentError, "zig-anything: #{cname}.new needs its default arguments here (they are not literals)" if full.nil?
        @__za_h = w.obj_new(cname, full)
        ObjectSpace.define_finalizer(self, w.obj_finalizer(@__za_h))
      end
      methods.each do |m|
        define_method(m) do |*a|
          w = ZigAnything___UNIT__
          full = w.fill("#{cname}##{m}", a)
          raise ArgumentError, "zig-anything: #{cname}##{m} needs its default arguments here (they are not literals)" if full.nil?
          w.obj_call(@__za_h, m, full)
        end
      end
    end
    const_set(cname, k)
  end

  # The original methods, saved by install (batches loop over them when the
  # port is off).
  ORIGINALS = {}

  # Keeps `items` in the Zig port. `run(*args)` calls the function over every
  # item, with the item at the batched position and `args` around it, on up
  # to `threads` threads (0: one per CPU), and returns the array of results;
  # the first failing item raises its error, as a loop would. Without the
  # port (mode old, kill switch, no library) it loops over the original.
  class Batch
    attr_reader :items

    def self.finalizer(free, h)
      proc { free.call(h) }
    end

    def initialize(items, threads: 0)
      @items = items.to_a
      @threads = threads
      @h = nil
      w = ZigAnything___UNIT__
      c = w.cfg
      return if c[:mode] == "old" || c[:off]
      begin
        f = w.load!
        raise LoadError, "zig-anything: the library has no batch entry points (rebuild it)" unless f[:id] && f[:batch_new]
      rescue LoadError, StandardError, Fiddle::DLError => e
        raise if c[:strict]
        w.log(:fallback_log, "#{UNIT}.#{self.class.fn} batch load: #{e.message}")
        return
      end
      payload = "[" + @items.map { |x| ZaCodec.dumps(x) }.join(",") + "]"
      h = f[:batch_new].call(w::FIDS[self.class.fn], self.class.param, payload, payload.bytesize).to_i
      raise NoMemoryError, "zig-anything: za_batch_new failed" if h.zero?
      @h = h
      @f = f
      ObjectSpace.define_finalizer(self, self.class.finalizer(f[:batch_free], h))
    end

    def size
      @items.size
    end
    alias length size

    def run(*args)
      return loop_over(args) if @h.nil?
      payload = ZigAnything___UNIT__.payload(args)
      buf = (Thread.current[BUF_KEY] ||= [Fiddle::Pointer.malloc(1 << 16, Fiddle::RUBY_FREE), 1 << 16])
      n = @f[:batch_run].call(@h, payload, payload.bytesize, @threads, buf[0], buf[1])
      if n < 0
        raise NoMemoryError, "zig-anything: za_batch_run ran out of memory" if n == -(1 << 31)
        cap = -n
        buf = [Fiddle::Pointer.malloc(cap, Fiddle::RUBY_FREE), cap]
        n = @f[:batch_fetch].call(@h, buf[0], cap)
      end
      data = buf[0][0, n].force_encoding("UTF-8")
      v = JSON.parse(data.byteslice(1, n - 1))
      return ZaCodec.dec(v) if data.getbyte(0) == 111
      raise ZigAnything___UNIT__.exc_class(v["type"]), v["message"]
    end

    def close
      return if @h.nil?
      ObjectSpace.undefine_finalizer(self)
      @f[:batch_free].call(@h)
      @h = nil
    end

    private

    def loop_over(args)
      fn = self.class.fn
      orig = ORIGINALS[fn] || ->(*a) { ZigAnything___UNIT__.call_port(fn, a) }
      p = self.class.param
      before = args[0, p]
      after = args[p..] || []
      @items.map { |x| orig.call(*before, x, *after) }
    end
  end

  BATCHES.each do |cls, fn, param|
    k = Class.new(Batch)
    k.define_singleton_method(:fn) { fn }
    k.define_singleton_method(:param) { param }
    const_set(cls, k)
  end

  # Routes calls of TARGET.<fn> to the port; the original stays reachable
  # through `super` for old/shadow modes and fallback.
  def self.install
    target = Object.const_get(TARGET)
    wrapper = self
    FUNCTIONS.each { |f| ORIGINALS[f] ||= target.method(f) if target.respond_to?(f) }
    BATCHES.each { |cls, _, _| target.const_set(cls, const_get(cls)) unless target.const_defined?(cls, false) }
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
          c = wrapper.cfg
          mode = c[:mode]
          full = wrapper.fill(n, args)
          return super(*args) if full.nil?
          args = full
          return wrapper.call_port(n, args) if mode == "new" && !c[:off] && wrapper.loaded?
          return super(*args) if mode == "old" || c[:off]
          begin
            wrapper.load!
          rescue LoadError, StandardError, Fiddle::DLError => e
            raise if c[:strict]
            wrapper.log(:fallback_log, "#{UNIT}.#{n} load: #{e.message}")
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
            wrapper.log(:shadow_log, JSON.generate({ unit: UNIT, fn: n, original: want[0, 2], port: got[0, 2] })) if want[0, 2] != got[0, 2]
            raise want[2] if want[0] == "err"
            return ZaCodec.dec(JSON.parse(want[1]))
          end
          wrapper.call_port(n, args)
        end
      end
    end
    target.singleton_class.prepend(ov)
    install_classes
  end

  # The original classes: `new` makes the object in the port (mode new) and
  # the ported methods call it; otherwise the original's own code runs.
  def self.install_classes
    wrapper = self
    CLASSES.each do |cname, methods|
      klass = (Object.const_get(CLASS_OWNERS[cname]) rescue nil)
      next unless klass.is_a?(Class)
      pm = Module.new do
        define_method(:initialize) do |*args|
          c = wrapper.cfg
          full = wrapper.fill("#{cname}.new", args)
          if c[:mode] == "new" && !c[:off] && full
            begin
              wrapper.load!
              @__za_h = wrapper.obj_new(cname, full)
              ObjectSpace.define_finalizer(self, wrapper.obj_finalizer(@__za_h))
              return
            rescue LoadError, Fiddle::DLError => e
              raise if c[:strict]
              wrapper.log(:fallback_log, "#{UNIT}.#{cname} load: #{e.message}")
            end
          end
          super(*args)
        end
        methods.each do |m|
          define_method(m) do |*a|
            full = @__za_h && wrapper.fill("#{cname}##{m}", a)
            full ? wrapper.obj_call(@__za_h, m, full) : super(*a)
          end
        end
      end
      klass.prepend(pm)
    end
  end
end
