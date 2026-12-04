module Radbas::TSJS
  # Module source returned by a `Context#module_loader`.
  #
  # ```
  # Radbas::TSJS::Source.new(code, :typescript)
  # Radbas::TSJS::Source.for("lib/util.ts", code) # kind from the extension
  # ```
  record Source, code : String, kind : Kind do
    enum Kind
      Typescript
      Javascript
      Json
    end

    # A source whose kind follows *name*'s extension: `.ts` and `.mts` are
    # TypeScript, `.js` and `.mjs` JavaScript, `.json` JSON. Raises
    # `ArgumentError` for any other name; use `Source.new` with a kind.
    def self.for(name : String, code : String) : Source
      kind = case File.extname(name)
             when ".ts", ".mts" then Kind::Typescript
             when ".js", ".mjs" then Kind::Javascript
             when ".json"       then Kind::Json
             else
               raise ArgumentError.new("can't tell the source kind of #{name.inspect} from its extension; use Source.new(code, kind)")
             end
      new(code, kind)
    end
  end

  # Specifier resolution on virtual module names. Internal.
  #
  # Module names are POSIX-style paths relative to a virtual root, such as
  # `flows/notify.ts`. Nothing touches the filesystem.
  module ModuleLoader
    # Resolves *specifier*, imported by the module *base*, to a module name.
    # Names are used as written: no extension is added.
    #
    # - `./x` and `../x` resolve against *base*'s directory; `..` above the
    #   root is rejected.
    # - Bare specifiers are allowed only if listed in *allowed*.
    # - Anything else (absolute paths, URLs, `qjs:std`, `node:fs`) is rejected.
    def self.resolve(base : String, specifier : String, allowed : Set(String)) : String
      if relative?(specifier)
        path = join(directory(base), specifier)
        path || raise ModuleNotFoundError.new(specifier, "module specifier escapes the module root: #{specifier}")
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
fun __tsjs_module_normalize(ctx : Radbas::TSJS::LibQuickJS::JSContext, base : LibC::Char*, name : LibC::Char*, opaque : Void*) : LibC::Char*
  begin
    Radbas::TSJS::Context.from(ctx).normalize_module(String.new(base), String.new(name))
  rescue
    Pointer(LibC::Char).null
  end
end

# Module loader (`JSModuleLoaderFunc2`). Returns the compiled module, or NULL
# with a pending exception.
fun __tsjs_module_load(ctx : Radbas::TSJS::LibQuickJS::JSContext, name : LibC::Char*, opaque : Void*, attributes : Radbas::TSJS::LibQuickJS::JSValue) : Radbas::TSJS::LibQuickJS::JSModuleDef
  begin
    Radbas::TSJS::Context.from(ctx).load_module(String.new(name), attributes)
  rescue
    Pointer(Void).null
  end
end

# Import attribute check (`JSModuleCheckSupportedImportAttributes`): only
# `{ type: "json" }` is supported.
fun __tsjs_module_check_attributes(ctx : Radbas::TSJS::LibQuickJS::JSContext, opaque : Void*, attributes : Radbas::TSJS::LibQuickJS::JSValue) : LibC::Int
  begin
    Radbas::TSJS::Context.from(ctx).check_import_attributes(attributes)
  rescue
    -1
  end
end
