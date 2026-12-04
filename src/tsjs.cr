require "./tsjs/lib_quickjs"
require "./tsjs/lib_quickjs/value"
require "./tsjs/errors"
require "./tsjs/value"
require "./tsjs/runtime"
require "./tsjs/module_loader"
require "./tsjs/context"
require "./tsjs/host_function"

# Runs TypeScript in Crystal.
#
# TypeScript is lowered to JavaScript with Sucrase and run in an embedded
# QuickJS-ng engine, sandboxed and with limits. See README.md.
module TSJS
  VERSION = "0.1.0"

  # Version of the linked QuickJS-ng engine, e.g. `"0.15.1"`.
  def self.quickjs_version : String
    String.new(LibQuickJS.JS_GetVersion)
  end

  # :nodoc:
  def self.transform_cached(source : String, filename : String) : String
    raise UnsupportedError.new("TypeScript modules aren't supported yet: #{filename}")
  end
end
