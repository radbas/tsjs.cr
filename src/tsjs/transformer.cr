module TSJS
  # Strips the types from erasable TypeScript with Sucrase, running in its
  # own QuickJS runtime: user memory and time budgets stay clean, and
  # transforms can run while a user script runs.
  #
  # Not thread-safe; `TSJS.transform` and `TSJS.check` share a pool.
  class Transformer
    # Version of the bundled Sucrase, from vendor/sucrase/PACKAGES.
    SUCRASE_VERSION = {{ read_file("#{__DIR__}/../../vendor/sucrase/PACKAGES").lines.select(&.starts_with?("sucrase "))[0].split(" ")[1] }}

    # The Sucrase bundle (tools/sucrase, `make sucrase`).
    BUNDLE = {{ read_file("#{__DIR__}/sucrase/bundle.js") }}

    # Sucrase runs trusted code on bounded input; the limits only guard
    # against runaway memory.
    MEMORY_LIMIT = 512_i64 * 1024 * 1024
    STACK_SIZE   = 2_i64 * 1024 * 1024

    @closed = false

    # Compiles the bundle: once per transformer, not per transform.
    def initialize
      @runtime = Runtime.new(memory_limit: MEMORY_LIMIT, stack_size: STACK_SIZE)
      LibQuickJS.JS_UpdateStackTop(@runtime.raw)
      @context = Context.new(@runtime)
      begin
        @context.eval(BUNDLE + "\nglobalThis.__tsjs_transform = transformTypeScript;\n", "sucrase.js", module: true)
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
    # runtime code, `import x =`, `export =`), `UnsupportedError` for `.tsx`,
    # `.jsx`, `.cts` and `.cjs`.
    def transform(source : String, filename : String = "<input>.ts") : String
      check_supported(filename)
      LibQuickJS.JS_UpdateStackTop(@runtime.raw)
      result = @context.call("__tsjs_transform", [source, filename])
      if error = result["error"]?
        raise sucrase_error(error, filename)
      end
      result["code"].as_s
    end

    # Transforms, then compiles the result as a module without running it:
    # Sucrase doesn't validate every JavaScript syntax error. Imports aren't
    # resolved. Returns the JavaScript.
    def check(source : String, filename : String = "<input>.ts") : String
      code = transform(source, filename)
      context = Context.new(@runtime)
      begin
        context.compile_check(code, filename)
      ensure
        context.free
        LibQuickJS.JS_RunGC(@runtime.raw)
      end
      code
    end

    def close : Nil
      return if @closed
      @closed = true
      @context.free
      @runtime.close
    end

    private def check_supported(filename : String) : Nil
      ext = File.extname(filename)
      if ModuleLoader::UNSUPPORTED_EXTENSIONS.includes?(ext)
        raise UnsupportedError.new("unsupported source type #{ext} (JSX and CommonJS aren't supported): #{filename}")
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

  class Context
    @permissive_imports = false

    # Compiles *code* as a module without running it. Imports resolve to
    # empty modules, so only the syntax is checked.
    protected def compile_check(code : String, filename : String) : Nil
      @permissive_imports = true
      LibQuickJS.JS_FreeValue(@raw, compile(code, filename, LibQuickJS::JS_EVAL_TYPE_MODULE))
    end
  end

  # Transformed code by TypeScript source, least recently used first.
  # Internal.
  #
  # Keyed by the source itself rather than a digest: no collisions, and no
  # OpenSSL dependency (Crystal's SHA-256 links libcrypto, which a static
  # build would then need).
  class TransformCache
    def initialize(@capacity : Int32)
      @entries = {} of String => String
      @mutex = Mutex.new
    end

    def fetch(source : String, & : -> String) : String
      key = source
      @mutex.synchronize do
        if code = @entries.delete(key)
          # Re-insert: Hash keeps insertion order, so the first key is the
          # least recently used.
          return @entries[key] = code
        end
      end
      code = yield
      @mutex.synchronize do
        @entries[key] = code
        @entries.delete(@entries.first_key) if @entries.size > @capacity
      end
      code
    end

    def clear : Nil
      @mutex.synchronize { @entries.clear }
    end

    def size : Int32
      @mutex.synchronize { @entries.size }
    end
  end

  # Number of transformers behind `TSJS.transform` and `TSJS.check`. Set it
  # before the first transform; they are created lazily.
  class_property transformer_pool_size : Int32 = 1

  @@transformers : Channel(Transformer)?
  @@transformer_count = Atomic(Int32).new(0)
  @@transformer_init = Mutex.new
  @@transform_cache = TransformCache.new(256)

  # Transforms TypeScript to JavaScript (see `Transformer#transform`).
  #
  # ```
  # TSJS.transform("const x: number = 1", filename: "flows/notify.ts") # => "const x = 1"
  # ```
  def self.transform(source : String, filename : String = "<input>.ts") : String
    with_transformer(&.transform(source, filename))
  end

  # Transforms and compiles without running, for the save path: reports
  # every syntax error with its location. Returns the JavaScript.
  def self.check(source : String, filename : String = "<input>.ts") : String
    with_transformer(&.check(source, filename))
  end

  # The module loader's transform: cached by source.
  #
  # :nodoc:
  def self.transform_cached(source : String, filename : String) : String
    @@transform_cache.fetch(source) { transform(source, filename) }
  end

  # :nodoc:
  def self.transform_cache : TransformCache
    @@transform_cache
  end

  private def self.with_transformer(&)
    pool = transformer_channel
    transformer = checkout(pool)
    healthy = true
    begin
      yield transformer
    rescue ex : SyntaxError | UnsupportedError
      raise ex
    rescue ex
      # The transformer's engine may be in a bad state (e.g. out of memory):
      # replace it.
      healthy = false
      raise ex
    ensure
      if healthy
        pool.send(transformer)
      else
        transformer.close
        @@transformer_count.sub(1)
      end
    end
  end

  private def self.transformer_channel : Channel(Transformer)
    @@transformers || @@transformer_init.synchronize do
      @@transformers ||= Channel(Transformer).new(transformer_pool_size)
    end
  end

  private def self.checkout(pool : Channel(Transformer)) : Transformer
    select
    when transformer = pool.receive
      transformer
    else
      if @@transformer_count.add(1) < transformer_pool_size
        begin
          Transformer.new
        rescue ex
          @@transformer_count.sub(1)
          raise ex
        end
      else
        @@transformer_count.sub(1)
        pool.receive
      end
    end
  end
end
