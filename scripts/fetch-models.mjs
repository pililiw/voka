// Put the Core ML models listed in data/models.json under data/, downloading them from Hugging Face
// at the pinned revision. Every file is checked against its SHA-256; downloads are cached by hash in
// ~/.cache/voka-models (or $VOKA_MODELS_CACHE), so a model is fetched once per machine.
//   node scripts/fetch-models.mjs
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const CACHE = process.env.VOKA_MODELS_CACHE || path.join(os.homedir(), '.cache', 'voka-models');
const models = JSON.parse(fs.readFileSync(path.join(ROOT, 'data/models.json'), 'utf8'));

const sha256 = (file) => createHash('sha256').update(fs.readFileSync(file)).digest('hex');
const matches = (file, hash) => fs.existsSync(file) && sha256(file) === hash;

async function download(url, hash) {
  const cached = path.join(CACHE, hash);
  if (matches(cached, hash)) return cached;
  let data;
  for (let attempt = 1; ; attempt++) {
    try {
      const response = await fetch(url);
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      data = Buffer.from(await response.arrayBuffer());
      break;
    } catch (error) {
      if (attempt === 3) throw new Error(`${url}: ${error.message}`);
      await new Promise((resolve) => setTimeout(resolve, 2000 * attempt));
    }
  }
  const actual = createHash('sha256').update(data).digest('hex');
  if (actual !== hash) throw new Error(`${url}: SHA-256 ${actual}, expected ${hash}`);
  fs.mkdirSync(CACHE, { recursive: true });
  const partial = `${cached}.${process.pid}`;
  fs.writeFileSync(partial, data);
  fs.renameSync(partial, cached);
  return cached;
}

for (const [name, model] of Object.entries(models)) {
  const target = path.join(ROOT, 'data', name);
  const files = Object.entries(model.files);
  if (files.every(([file, hash]) => matches(path.join(target, file), hash))) continue;
  console.log(`fetching ${name} from ${model.repository}@${model.revision.slice(0, 7)}`);
  fs.rmSync(target, { recursive: true, force: true });
  for (const [file, hash] of files) {
    const url = `https://huggingface.co/${model.repository}/resolve/${model.revision}/${model.path}/${file}`;
    const destination = path.join(target, file);
    fs.mkdirSync(path.dirname(destination), { recursive: true });
    fs.copyFileSync(await download(url, hash), destination);
  }
}
