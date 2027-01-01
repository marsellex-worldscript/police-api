import {mkdir, readFile, writeFile} from 'node:fs/promises';
import {basename, dirname, resolve} from 'node:path';
import {fileURLToPath} from 'node:url';

const repo = fileURLToPath(new URL('..',import.meta.url));
const edge = resolve(repo,'edge/site-saves');
const destination = process.argv[2];
if (!destination) throw new Error('Usage: node scripts/build-site-saves.mjs <output-directory>');
const output = resolve(destination);
if (output === edge || output === repo) throw new Error('Use a separate build directory.');
const seen = new Map();

async function copyModule(file) {
  if (seen.get(basename(file)) === file) return;
  if (seen.has(basename(file))) throw new Error(`Duplicate module name: ${basename(file)}`);
  seen.set(basename(file),file);
  const source = await readFile(file,'utf8');
  await writeFile(resolve(output,basename(file)),source);
  for (const match of source.matchAll(/(?:from\s+|import\s*)['"](\.\/[a-zA-Z0-9_.-]+\.(?:mjs|js))['"]/g)) {
    const dependency = resolve(dirname(file),match[1]);
    if (dependency === resolve(edge,'server.js')) {
      await copyModule(resolve(repo,'server.js'));
    } else {
      await copyModule(dependency);
    }
  }
}

await mkdir(output,{recursive:true});
for (const file of ['index.ts','render-only.js','deno.json']) {
  await copyModule(resolve(edge,file));
}
console.log(`Prepared ${seen.size} files for site-saves in ${output}`);
