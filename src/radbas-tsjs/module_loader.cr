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
  #
  # :nodoc:
  module ModulePath
    # Resolves *specifier*, imported by the module *base*, to a module name.
    # Names are used as written: no extension is added.
    #
    # - `./x` and `../x` resolve against *base*'s directory; a path that
    #   leaves the root is rejected.
    # - Bare specifiers are allowed only if listed in *allowed*.
    # - Anything else (absolute paths, URLs, `qjs:std`, `node:fs`) is rejected.
    def self.resolve(base : String, specifier : String, allowed : Set(String)) : String
      if relative?(specifier)
        path = join(directory(base), specifier)
        path || raise ModuleNotFoundError.new(specifier, "module specifier escapes the module root: #{specifier}")
      elsif allowed.includes?(specifier)
        specifier
      else
        reason = if absolute?(specifier)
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

    def self.absolute?(specifier : String) : Bool
      specifier.starts_with?('/') || specifier.includes?(':')
    end

    private def self.directory(base : String) : String
      index = base.rindex('/')
      index ? base[0, index] : ""
    end

    # Joins and normalizes both parts; nil if the result would leave the root.
    private def self.join(directory : String, specifier : String) : String?
      parts = [] of String
      {directory, specifier}.each do |path|
        path.split('/') do |part|
          case part
          when "", "." then next
          when ".."
            return if parts.empty?
            parts.pop
          else
            parts << part
          end
        end
      end
      parts.join('/')
    end
  end

  # Where a context's modules come from: the engine's module hooks ask it for
  # names and code. Pure Crystal, no engine access. Internal.
  #
  # :nodoc:
  abstract class Modules
    # The module name for *specifier*, imported by the module *base*.
    abstract def normalize(base : String, specifier : String) : String

    # The JavaScript of module *name*. *type* is its `type` import attribute.
    abstract def load(name : String, type : String?) : String

    # Only `{ type: "json" }` is supported.
    def check_attributes(attributes : Hash(String, JSON::Any)) : Nil
      return if attributes.empty? || attributes == {"type" => JSON::Any.new("json")}
      raise ScriptError.new("TypeError", "unsupported import attributes #{attributes.to_json}: only { type: \"json\" } is supported")
    end
  end

  # The modules of a run: below a virtual root, served by the context's
  # module loader, cached for the run.
  #
  # :nodoc:
  class VirtualModules < Modules
    property resolver : Context::ModuleResolver?
    @allowed = Set(String).new
    @sources = {} of String => Source

    def initialize(@transform : Runtime::Transform?, @budget : Budget)
    end

    def allow(name : String) : Nil
      raise ArgumentError.new("not a bare specifier: #{name}") if ModulePath.relative?(name)
      @allowed << name
    end

    # The specifier that imports *name* (relative to the root, or an allowed
    # bare name) from the top level.
    def root_specifier(name : String) : String
      if ModulePath.relative?(name) || ModulePath.absolute?(name) || @allowed.includes?(name)
        name
      else
        "./#{name}"
      end
    end

    def normalize(base : String, specifier : String) : String
      name = ModulePath.resolve(base, specifier, @allowed)
      return name if @sources.has_key?(name)
      if source = resolve_source(name)
        @sources[name] = source
        return name
      end
      if ModulePath.relative?(specifier) && File.extname(name).empty?
        hint = "relative specifiers need the file extension, e.g. #{specifier}.ts"
        raise ModuleNotFoundError.new(specifier, "module not found: #{specifier} (#{hint})")
      end
      raise ModuleNotFoundError.new(specifier)
    end

    def load(name : String, type : String?) : String
      source = @sources[name]? || resolve_source(name) || raise ModuleNotFoundError.new(name)
      if type == "json" && !source.kind.json?
        raise ScriptError.new("TypeError", "#{name} isn't a JSON module but was imported with type: \"json\"")
      end
      code(name, source)
    end

    private def resolve_source(name : String) : Source?
      resolver = @resolver
      raise ModuleNotFoundError.new(name, "no module loader is set, so #{name} can't be imported") unless resolver
      resolver.call(name)
    end

    private def code(name : String, source : Source) : String
      case source.kind
      in .javascript?
        source.code
      in .typescript?
        transform = @transform || raise UsageError.new("#{name} is TypeScript, but this runtime has no transform; serve JavaScript")
        transform.call(source.code, name, @budget.deadline)
      in .json?
        begin
          JSONReader.parse(source.code)
        rescue ex : JSON::ParseException
          raise SyntaxError.new(ex.message.to_s.sub(/ at line \d+, column \d+$/, ""), name, ex.line_number, ex.column_number)
        end
        # JSON.parse at runtime, not a literal: `{"__proto__": …}` must stay
        # an own property.
        "export default JSON.parse(#{source.code.to_json});\n"
      end
    end
  end

  # For syntax checks: every import resolves to an empty module, so a module
  # compiles without its imports.
  #
  # :nodoc:
  class StubModules < Modules
    def normalize(base : String, specifier : String) : String
      specifier
    end

    def load(name : String, type : String?) : String
      ""
    end
  end
end

# Module name normalizer (`JSModuleNormalizeFunc`). Returns a js_malloc'ed
# name, or NULL with a pending exception.
fun __tsjs_module_normalize(ctx : Radbas::TSJS::LibQuickJS::JSContext, base : LibC::Char*, name : LibC::Char*, opaque : Void*) : LibC::Char*
  begin
    Box(Radbas::TSJS::Context).unbox(opaque).normalize_module(String.new(base), String.new(name))
  rescue
    Pointer(LibC::Char).null
  end
end

# Module loader (`JSModuleLoaderFunc2`). Returns the compiled module, or NULL
# with a pending exception.
fun __tsjs_module_load(
  ctx : Radbas::TSJS::LibQuickJS::JSContext,
  name : LibC::Char*,
  opaque : Void*,
  attributes : Radbas::TSJS::LibQuickJS::JSValue,
) : Radbas::TSJS::LibQuickJS::JSModuleDef
  begin
    Box(Radbas::TSJS::Context).unbox(opaque).load_module(String.new(name), attributes)
  rescue
    Pointer(Void).null
  end
end

# Import attribute check (`JSModuleCheckSupportedImportAttributes`).
fun __tsjs_module_check_attributes(
  ctx : Radbas::TSJS::LibQuickJS::JSContext,
  opaque : Void*,
  attributes : Radbas::TSJS::LibQuickJS::JSValue,
) : LibC::Int
  begin
    Box(Radbas::TSJS::Context).unbox(opaque).check_import_attributes(attributes)
  rescue
    -1
  end
end
