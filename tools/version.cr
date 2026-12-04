# Prints the linked QuickJS-ng version. CI builds this with --static to prove
# that the shard links statically (glibc and musl).
require "../src/radbas-tsjs"

puts Radbas::TSJS.quickjs_version
