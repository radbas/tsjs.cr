// Copies the licence of every package in the Sucrase bundle to vendor/sucrase/,
// using esbuild's metafile to find them. Run by `npm run bundle`.
import { readFileSync, writeFileSync, mkdirSync, rmSync, existsSync, readdirSync } from "node:fs";
import { join } from "node:path";

const meta = JSON.parse(readFileSync("meta.json", "utf8"));
const packages = new Set();
for (const input of Object.keys(meta.inputs)) {
  const match = input.match(/node_modules\/((?:@[^/]+\/)?[^/]+)/);
  if (match) packages.add(match[1]);
}

const dest = "../../vendor/sucrase";
rmSync(dest, { recursive: true, force: true });
mkdirSync(dest, { recursive: true });
const lines = [];
for (const name of [...packages].sort()) {
  const dir = join("node_modules", name);
  const pkg = JSON.parse(readFileSync(join(dir, "package.json"), "utf8"));
  const file = readdirSync(dir).find((f) => /^licen[cs]e/i.test(f));
  if (!file) throw new Error(`no licence file in ${name}`);
  writeFileSync(join(dest, `${name.replace("/", "__")}.LICENSE`), readFileSync(join(dir, file)));
  lines.push(`${name} ${pkg.version} (${pkg.license})`);
}
writeFileSync(join(dest, "PACKAGES"), lines.join("\n") + "\n");
rmSync("meta.json");
console.log(`licences of ${lines.length} packages copied to vendor/sucrase`);
