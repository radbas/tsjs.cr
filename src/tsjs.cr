require "./tsjs/lib_quickjs"
require "./tsjs/lib_quickjs/value"
require "./tsjs/errors"
require "./tsjs/json_reader"
require "./tsjs/runtime"
require "./tsjs/module_loader"
require "./tsjs/context"
require "./tsjs/host_function"
require "./tsjs/transformer"

# Runs TypeScript in Crystal.
#
# Erasable TypeScript is stripped to JavaScript with Sucrase and run in an
# embedded QuickJS-ng engine, sandboxed and with limits. See README.md.
module TSJS
  VERSION = {{ `shards version #{__DIR__}`.chomp.stringify }}

  # Version of the linked QuickJS-ng engine, e.g. `"0.18.0"`.
  def self.quickjs_version : String
    String.new(LibQuickJS.JS_GetVersion)
  end
end
