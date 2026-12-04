# tsjs.cr

Runs TypeScript in Crystal. TypeScript is lowered to JavaScript with
[Sucrase](https://github.com/alangpierce/sucrase) and run in an embedded
[QuickJS-ng](https://github.com/quickjs-ng/quickjs) engine, sandboxed and with
limits.

Work in progress; see [PLAN.md](PLAN.md).

## Installation

```yaml
dependencies:
  tsjs:
    github: radbas/tsjs.cr
```

`shards install` compiles the vendored engine (`make -C ext`), which needs
only `cc` and `ar`.

## Licence

MIT. QuickJS-ng (vendor/quickjs/LICENSE) and Sucrase are MIT-licensed too.
