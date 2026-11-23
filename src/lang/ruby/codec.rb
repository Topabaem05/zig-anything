# zig-anything value codec for Ruby (JSON plus marker objects).
# Shared by the driver and by every generated wrapper.
require "json"
require "base64"
require "set"

module ZaCodec
  SAFE = 1 << 53

  def self.enc(v)
    case v
    when nil, true, false then v
    when Integer then v.abs > SAFE ? { "$int" => v.to_s } : v
    when Float
      return { "$nan" => 1 } if v.nan?
      return { "$inf" => v > 0 ? 1 : -1 } if v.infinite?
      return { "$negzero" => 1 } if v.zero? && (1.0 / v) < 0
      v
    when String
      # Ruby compares an ASCII-only binary string equal to the same UTF-8
      # string, so only non-ASCII binary data needs $bytes.
      if (v.encoding == Encoding::BINARY && !v.ascii_only?) || !v.dup.force_encoding("UTF-8").valid_encoding?
        { "$bytes" => Base64.strict_encode64(v) }
      elsif v.encoding == Encoding::BINARY
        v.dup.force_encoding("UTF-8")
      else
        v.encode("UTF-8")
      end
    when Symbol then { "$sym" => v.to_s }
    when Array then v.map { |x| enc(x) }
    when Set then { "$set" => v.map { |x| enc(x) }.sort_by { |x| JSON.generate(x) } }
    when Hash
      if v.keys.all? { |k| k.is_a?(String) } && !(v.size == 1 && v.keys[0].start_with?("$"))
        v.to_h { |k, x| [k, enc(x)] }
      else
        { "$map" => v.map { |k, x| [enc(k), enc(x)] } }
      end
    else { "$repr" => v.inspect }
    end
  end

  def self.dec(v)
    case v
    when Array then v.map { |x| dec(x) }
    when Hash
      if v.size == 1
        k, x = v.first
        case k
        when "$nan" then return Float::NAN
        when "$inf" then return x >= 0 ? Float::INFINITY : -Float::INFINITY
        when "$negzero" then return -0.0
        when "$int" then return Integer(x)
        when "$bytes" then return Base64.strict_decode64(x).force_encoding(Encoding::BINARY)
        when "$tuple" then return x.map { |y| dec(y) }
        when "$map" then return x.to_h { |a, b| [dec(a), dec(b)] }
        when "$set" then return Set.new(x.map { |y| dec(y) })
        when "$sym" then return x.to_sym
        when "$undef" then return nil
        end
      end
      v.to_h { |k, x| [k, dec(x)] }
    else v
    end
  end

  def self.dumps(v)
    JSON.generate(enc(v), allow_nan: false)
  end
end
