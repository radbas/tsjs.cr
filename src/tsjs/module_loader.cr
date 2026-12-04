module TSJS
  # Module source returned by a `Context#module_loader`.
  #
  # ```
  # TSJS::Source.new(code, :typescript)
  # TSJS::Source.for("lib/util.ts", code) # kind from the extension
  # ```
  record Source, code : String, kind : Kind do
    enum Kind
      Typescript
      Javascript
      Json
    end

    # A source whose kind follows *name*'s extension: `.ts`/`.mts` are
    # TypeScript, `.json` is JSON, anything else JavaScript.
    def self.for(name : String, code : String) : Source
      kind = case File.extname(name)
             when ".ts", ".mts" then Kind::Typescript
             when ".json"       then Kind::Json
             else                    Kind::Javascript
             end
      new(code, kind)
    end
  end

  # Specifier resolution on virtual module names. Internal.
  #
  # Module names are POSIX-style paths relative to a virtual root, such as
  # `flows/notify.ts`. Nothing touches the filesystem.
  module ModuleLoader
    # Tried in this order for every specifier; the resolver is asked for each
    # candidate until one exists.
    EXTENSIONS = ["", ".ts", ".mts", ".js", ".mjs", ".json"]

    UNSUPPORTED_EXTENSIONS = {".tsx", ".jsx", ".cts", ".cjs"}

    # Resolves *specifier*, imported by the module *base*, to a module path
    # (before extensions are tried).
    #
    # - `./x` and `../x` resolve against *base*'s directory; `..` above the
    #   root is rejected.
    # - Bare specifiers are allowed only if listed in *allowed*.
    # - Anything else (absolute paths, URLs, `qjs:std`, `node:fs`) is rejected.
    def self.resolve(base : String, specifier : String, allowed : Set(String)) : String
      if relative?(specifier)
        path = join(directory(base), specifier)
        raise ModuleNotFoundError.new(specifier, "module specifier escapes the module root: #{specifier}") unless path
        reject_unsupported(specifier, path)
        path
      elsif allowed.includes?(specifier)
        specifier
      else
        reason = if specifier.starts_with?('/') || specifier.includes?(':')
                   "absolute paths, URLs and scheme specifiers can't be imported"
                 else
                   "bare specifier isn't allowed (see Context#allow_module)"
                 end
        raise ModuleNotFoundError.new(specifier, "#{reason}: #{specifier}")
      end
    end

    def self.relative?(specifier : String) : Bool
      specifier.starts_with?("./") || specifier.starts_with?("../")
    end

    # The candidate module names for a resolved *path*.
    def self.candidates(path : String) : Array(String)
      EXTENSIONS.map { |ext| path + ext }
    end

    def self.reject_unsupported(specifier : String, path : String) : Nil
      ext = File.extname(path)
      if UNSUPPORTED_EXTENSIONS.includes?(ext)
        raise ModuleNotFoundError.new(specifier, "unsupported module type #{ext} (JSX and CommonJS aren't supported): #{specifier}")
      end
    end

    private def self.directory(base : String) : String
      index = base.rindex('/')
      index ? base[0, index] : ""
    end

    # Joins and normalizes; nil if the result would leave the root.
    private def self.join(directory : String, specifier : String) : String?
      parts = [] of String
      directory.split('/') { |part| parts << part unless part.empty? || part == "." }
      specifier.split('/') do |part|
        case part
        when "", "." then next
        when ".."
          return if parts.empty?
          parts.pop
        else
          parts << part
        end
      end
      parts.join('/')
    end
  end
end

# Module name normalizer (`JSModuleNormalizeFunc`). Returns a js_malloc'ed
# name, or NULL with a pending exception.
fun __tsjs_module_normalize(ctx : LibQuickJS::JSContext, base : LibC::Char*, name : LibC::Char*, opaque : Void*) : LibC::Char*
  begin
    TSJS::Context.from(ctx).normalize_module(String.new(base), String.new(name))
  rescue
    Pointer(LibC::Char).null
  end
end

# Module loader (`JSModuleLoaderFunc2`). Returns the compiled module, or NULL
# with a pending exception.
fun __tsjs_module_load(ctx : LibQuickJS::JSContext, name : LibC::Char*, opaque : Void*, attributes : LibQuickJS::JSValue) : LibQuickJS::JSModuleDef
  begin
    TSJS::Context.from(ctx).load_module(String.new(name), attributes)
  rescue
    Pointer(Void).null
  end
end

# Import attribute check (`JSModuleCheckSupportedImportAttributes`): only
# `{ type: "json" }` is supported.
fun __tsjs_module_check_attributes(ctx : LibQuickJS::JSContext, opaque : Void*, attributes : LibQuickJS::JSValue) : LibC::Int
  begin
    TSJS::Context.from(ctx).check_import_attributes(attributes)
  rescue
    -1
  end
end
