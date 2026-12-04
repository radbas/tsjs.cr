require "./spec_helper"

describe TSJS do
  it "links QuickJS-ng 0.15.1" do
    TSJS.quickjs_version.should eq("0.15.1")
  end

  it "matches the vendored version" do
    TSJS.quickjs_version.should eq(File.read("#{__DIR__}/../vendor/quickjs/VERSION").strip)
  end
end
