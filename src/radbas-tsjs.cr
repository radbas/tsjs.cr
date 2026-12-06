require "./radbas-tsjs/lib_quickjs"
require "./radbas-tsjs/lib_quickjs/value"
require "./radbas-tsjs/errors"
require "./radbas-tsjs/json_reader"
require "./radbas-tsjs/cancel_token"
require "./radbas-tsjs/budget"
require "./radbas-tsjs/error_bridge"
require "./radbas-tsjs/json_bridge"
require "./radbas-tsjs/module_loader"
require "./radbas-tsjs/host_function"
require "./radbas-tsjs/rejections"
require "./radbas-tsjs/runtime"
require "./radbas-tsjs/context"
require "./radbas-tsjs/transformer"

# Runs TypeScript in Crystal.
#
# Erasable TypeScript is stripped to JavaScript with Sucrase and run in an
# embedded QuickJS-ng engine, sandboxed and with limits. See README.md.
module Radbas::TSJS
  VERSION = {{ `shards version #{__DIR__}`.chomp.stringify }}

  # Version of the linked QuickJS-ng engine, e.g. `"0.18.0"`.
  def self.quickjs_version : String
    String.new(LibQuickJS.JS_GetVersion)
  end
end
