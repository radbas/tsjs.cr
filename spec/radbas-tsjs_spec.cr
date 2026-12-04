require "./spec_helper"
require "yaml"

describe Radbas::TSJS do
  it "takes its version from shard.yml" do
    Radbas::TSJS::VERSION.should eq(YAML.parse(File.read("#{__DIR__}/../shard.yml"))["version"].as_s)
  end

  it "links the vendored QuickJS-ng" do
    Radbas::TSJS.quickjs_version.should eq(File.read("#{__DIR__}/../vendor/quickjs/VERSION").strip)
  end

  it "reports the Sucrase version of the bundle" do
    banner = File.read_lines("#{__DIR__}/../src/radbas-tsjs/sucrase/bundle.js").first
    banner.should contain("Sucrase #{Radbas::TSJS::Transformer::SUCRASE_VERSION} ")
  end
end
