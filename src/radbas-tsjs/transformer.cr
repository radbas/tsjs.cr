module Radbas::TSJS
  # Strips the types from erasable TypeScript with Sucrase, running in its
  # own long-lived QuickJS engine: user limits stay clean, and transforms can
  # run while a user script runs (from its module loader).
  #
  # Not thread-safe: one fiber at a time. `Radbas::TSJS.transform` and
  # `Radbas::TSJS.check` share a pool of them.
  class Transformer
    # Version of the bundled Sucrase, from vendor/sucrase/PACKAGES.
    SUCRASE_VERSION = {{ read_file("#{__DIR__}/../../vendor/sucrase/PACKAGES").lines.select(&.starts_with?("sucrase "))[0].split(" ")[1] }}

    # The Sucrase bundle (tools/sucrase, `make sucrase`).
    BUNDLE = {{ read_file("#{__DIR__}/sucrase/bundle.js") }}

    # Sucrase is trusted code; the limits guard against runaway input.
    MEMORY_LIMIT    = 512_i64 * 1024 * 1024
    STACK_SIZE      = 2_i64 * 1024 * 1024
    STARTUP_TIMEOUT = 30.seconds

    @closed = false

    # Compiles the bundle: once per transformer, not per transform.
    def initialize
      runtime = Runtime.new(memory_limit: MEMORY_LIMIT, stack_size: STACK_SIZE, timeout: STARTUP_TIMEOUT, transform: nil)
      @context = Context.new(runtime)
      begin
        @context.run(STARTUP_TIMEOUT) do
          @context.eval(BUNDLE + "\nglobalThis.__tsjs_transform = transformTypeScript;\n", "sucrase.js", module: true)
        end
      rescue ex
        close
        raise ex
      end
    end

    # Transforms TypeScript to JavaScript. Line numbers are kept, so stack
    # traces of the result point at the TypeScript lines.
    #
    # Raises `SyntaxError` (with 1-based line and column) for invalid or
    # non-erasable TypeScript (enums, parameter properties, namespaces with
    # runtime code, `import x =`, `export =`), and `TimeoutError` after
    # *timeout*. *filename* only names the source in errors.
    def transform(source : String, filename : String = "<input>.ts", timeout : Time::Span = Radbas::TSJS.transform_timeout) : String
      raise UsageError.new("transformer is closed") if @closed
      result = @context.run(timeout) { @context.call("__tsjs_transform", [source, filename]) }
      if error = result["error"]?
        raise sucrase_error(error, filename)
      end
      result["code"].as_s
    rescue TimeoutError
      raise TimeoutError.new("transforming #{filename} took longer than #{timeout}")
    end

    # Transforms, then compiles the result as a module without running it:
    # Sucrase doesn't validate every JavaScript syntax error. Imports aren't
    # resolved. Returns the JavaScript.
    def check(source : String, filename : String = "<input>.ts", timeout : Time::Span = Radbas::TSJS.transform_timeout) : String
      code = transform(source, filename, timeout)
      Transformer.compile_check(code, filename, timeout)
      code
    end

    def close : Nil
      return if @closed
      @closed = true
      @context.free
    end

    CHECK_RUNTIME = Runtime.new(transform: nil)

    # Compiles *code* as a module in a throwaway engine whose imports all
    # resolve to empty modules, so only the syntax is checked.
    protected def self.compile_check(code : String, filename : String, timeout : Time::Span) : Nil
      context = Context.new(CHECK_RUNTIME, StubModules.new)
      begin
        context.run(timeout) { context.compile_only(code, filename) }
      ensure
        context.free
      end
    end

    # Sucrase errors carry `loc` (1-based line and column) and read
    # "Error transforming <file>: <message> (<line>:<column>)".
    private def sucrase_error(error : JSON::Any, filename : String) : SyntaxError
      message = error["message"].as_s.sub(/\AError transforming .*?: /, "")
      line = error["line"].as_i?
      column = error["column"].as_i?
      if match = message.match(/\s*\((\d+):(\d+)\)\z/)
        message = message[0, match.begin]
        line ||= match[1].to_i
        column ||= match[2].to_i
      end
      SyntaxError.new(message, filename, line, column)
    end
  end

  # Transformed code by TypeScript source, least recently used first, up to
  # a total size in bytes. Internal.
  #
  # Keyed by the source itself rather than a digest: no collisions, and no
  # OpenSSL dependency (Crystal's SHA-256 links libcrypto, which a static
  # build would then need).
  #
  # :nodoc:
  class TransformCache
    getter max_bytes : Int64

    def initialize(@max_bytes : Int64)
      @entries = {} of String => String
      @bytes = 0_i64
      @mutex = Mutex.new
    end

    def fetch(source : String, & : -> String) : String
      @mutex.synchronize do
        if code = @entries.delete(source)
          # Re-insert: Hash keeps insertion order, so the first key is the
          # least recently used.
          return @entries[source] = code
        end
      end
      code = yield
      add(source, code)
      code
    end

    def clear : Nil
      @mutex.synchronize do
        @entries.clear
        @bytes = 0_i64
      end
    end

    def size : Int32
      @mutex.synchronize { @entries.size }
    end

    def bytes : Int64
      @mutex.synchronize { @bytes }
    end

    private def add(source : String, code : String) : Nil
      size = entry_size(source, code)
      return if size > @max_bytes
      @mutex.synchronize do
        return if @entries.has_key?(source)
        @entries[source] = code
        @bytes += size
        while @bytes > @max_bytes
          oldest, oldest_code = @entries.shift
          @bytes -= entry_size(oldest, oldest_code)
        end
      end
    end

    private def entry_size(source : String, code : String) : Int64
      source.bytesize.to_i64 + code.bytesize
    end
  end

  # Time limit of one transform.
  class_property transform_timeout : Time::Span = 10.seconds

  # Largest TypeScript source that is transformed, in bytes; larger ones
  # raise `SourceTooLargeError`.
  class_property max_source_size : Int32 = 2 * 1024 * 1024

  @@transformer_pool_size : Int32 = System.cpu_count.clamp(1, 4).to_i32
  # One slot per transformer: nil until the slot's transformer is created,
  # and again after a broken one was dropped.
  @@pool : Channel(Transformer?)?
  @@pool_init = Mutex.new
  @@transform_cache = TransformCache.new(32_i64 * 1024 * 1024)

  # Number of transformers behind `Radbas::TSJS.transform` and
  # `Radbas::TSJS.check` (default: CPU count, 1 to 4). They are created
  # lazily, one per concurrent transform.
  def self.transformer_pool_size : Int32
    @@transformer_pool_size
  end

  # Sets the pool size. Raises `UsageError` once the pool is in use.
  def self.transformer_pool_size=(size : Int32) : Int32
    raise ArgumentError.new("transformer_pool_size must be >= 1") if size < 1
    @@pool_init.synchronize do
      raise UsageError.new("transformer_pool_size can't change once the pool is in use") if @@pool
      @@transformer_pool_size = size
    end
  end

  # Transforms TypeScript to JavaScript (see `Transformer#transform`).
  #
  # ```
  # Radbas::TSJS.transform("const x: number = 1", filename: "flows/notify.ts") # => "const x = 1"
  # ```
  #
  # Waiting for a transformer and the transform itself end at *deadline*
  # (and the transform after `transform_timeout`) with `TimeoutError`.
  def self.transform(source : String, filename : String = "<input>.ts", deadline : Time::Instant? = nil) : String
    check_source_size(source, filename)
    with_transformer(deadline) { |transformer, timeout| transformer.transform(source, filename, timeout) }
  end

  # Transforms and compiles without running, for the save path: reports
  # every syntax error with its location. Returns the JavaScript, which a
  # module loader can serve as `Source.new(js, :javascript)`.
  def self.check(source : String, filename : String = "<input>.ts", deadline : Time::Instant? = nil) : String
    check_source_size(source, filename)
    with_transformer(deadline) { |transformer, timeout| transformer.check(source, filename, timeout) }
  end

  # The module loader's transform: cached by source.
  #
  # :nodoc:
  def self.transform_cached(source : String, filename : String, deadline : Time::Instant? = nil) : String
    check_source_size(source, filename)
    @@transform_cache.fetch(source) { transform(source, filename, deadline) }
  end

  # :nodoc:
  def self.transform_cache : TransformCache
    @@transform_cache
  end

  private def self.check_source_size(source : String, filename : String) : Nil
    return if source.bytesize <= max_source_size
    raise SourceTooLargeError.new("#{filename} is #{source.bytesize} bytes; TypeScript sources may have at most #{max_source_size}")
  end

  private def self.with_transformer(deadline : Time::Instant?, &)
    pool = transformer_pool
    transformer = checkout(pool, deadline)
    begin
      timeout = transform_timeout
      if deadline
        left = deadline - Time.instant
        raise TimeoutError.new unless left.positive?
        timeout = left if left < timeout
      end
    rescue ex
      pool.send(transformer)
      raise ex
    end

    begin
      transformer ||= Transformer.new
      yield transformer, timeout
    rescue ex : SyntaxError
      raise ex
    rescue ex
      # The engine may be in a bad state (out of memory, interrupted): drop
      # it. The slot gets a new transformer on its next use.
      transformer.try(&.close)
      transformer = nil
      raise ex
    ensure
      pool.send(transformer)
    end
  end

  private def self.checkout(pool : Channel(Transformer?), deadline : Time::Instant?) : Transformer?
    return pool.receive unless deadline
    left = deadline - Time.instant
    raise TimeoutError.new unless left.positive?
    select
    when transformer = pool.receive
      transformer
    when timeout(left)
      raise TimeoutError.new("timed out waiting for a TypeScript transformer")
    end
  end

  private def self.transformer_pool : Channel(Transformer?)
    @@pool || @@pool_init.synchronize do
      @@pool ||= Channel(Transformer?).new(@@transformer_pool_size).tap do |pool|
        @@transformer_pool_size.times { pool.send(nil) }
      end
    end
  end
end
