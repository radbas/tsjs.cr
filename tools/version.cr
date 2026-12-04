# Prints the linked QuickJS-ng version. CI builds this with --static to prove
# that the shard links statically (glibc and musl).
require "../src/tsjs"

puts TSJS.quickjs_version
