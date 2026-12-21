#!/usr/bin/env node
// Canonical digest for the ordered SDL patch recipe.  This is intentionally
// byte-sensitive: changing a patch, its name, or its position creates a new
// build identity which must be embedded in and locked beside libSDL3.so.

import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const DOMAIN = Buffer.from('AMCL-SDL3-PATCHSET-V1\0', 'utf8');
const ZERO = Buffer.from([0]);

export function parseSdl3PatchSeries(seriesText) {
  const names = String(seriesText ?? '').split(/\r?\n/)
    .map(line => line.trim())
    .filter(line => line && !line.startsWith('#'));
  const seen = new Set();
  for (const name of names) {
    if (!/^\d{4}-[A-Za-z0-9._-]+\.patch$/.test(name) ||
        name.includes('..') || name.includes('/') || name.includes('\\')) {
      throw new Error(`invalid SDL patch-series entry: ${name}`);
    }
    if (seen.has(name)) throw new Error(`duplicate SDL patch-series entry: ${name}`);
    seen.add(name);
  }
  if (names.length === 0) throw new Error('SDL patch series is empty');
  return names;
}

export function digestSdl3PatchTexts(seriesText, patchTexts) {
  const names = parseSdl3PatchSeries(seriesText);
  const hash = createHash('sha256');
  hash.update(DOMAIN);
  for (const name of names) {
    const bytes = patchTexts instanceof Map
      ? patchTexts.get(name) : patchTexts?.[name];
    if (bytes === undefined) throw new Error(`missing SDL patch bytes: ${name}`);
    hash.update(Buffer.from(name, 'utf8'));
    hash.update(ZERO);
    hash.update(Buffer.isBuffer(bytes) ? bytes : Buffer.from(String(bytes), 'utf8'));
    hash.update(ZERO);
  }
  return { sha256: hash.digest('hex'), names };
}

// 目标相对官方 SDL 源树，源相对 AMCL；两种角色共用的头只声明一次。
export function readSdl3SourceCopies(root = ROOT, controller = false) {
  const manifest = JSON.parse(readFileSync(join(root, 'prebuilt/sdl3/upstream/source-headers.json'), 'utf8'));
  const destinations = new Set();
  const copies = [];
  for (const section of ['common', controller ? 'controller' : 'window']) {
    const headers = manifest[section];
    if (!headers || typeof headers !== 'object' || Array.isArray(headers)) {
      throw new Error('invalid SDL header section: ' + section);
    }
    for (const [destination, file] of Object.entries(headers)) {
      const implementation = section === 'window' && destination === 'src/video/openharmony/SDL_openharmonyamcl.c'
        && file === 'prebuilt/sdl3/upstream/window/SDL_openharmonyamcl.c';
      if (!implementation && (!/^src\/(?:[A-Za-z0-9_]+\/)*[A-Za-z0-9_]+\.h$/.test(destination) ||
          typeof file !== 'string' || !/^(?:entry\/src\/main\/cpp|prebuilt\/sdl3\/upstream\/shared)\/(?:[A-Za-z0-9_]+\/)*[A-Za-z0-9_]+\.h$/.test(file))) {
        throw new Error('invalid SDL header mapping: ' + destination);
      }
      if (destinations.has(destination)) throw new Error('duplicate SDL header destination: ' + destination);
      destinations.add(destination);
      copies.push({ file, destination });
    }
  }
  return copies.sort((a, b) => a.destination < b.destination ? -1 : a.destination > b.destination ? 1 : 0);
}

export function readWindowPatches(root = ROOT) {
  const directory = join(root, 'prebuilt/sdl3/upstream');
  return parseSdl3PatchSeries(readFileSync(join(directory, 'series'), 'utf8'))
    .map(name => ({ name, text: readFileSync(join(directory, name), 'utf8').replaceAll('\r\n', '\n') }));
}

export function readWindowImplementation(root = ROOT) {
  const mapping = readSdl3SourceCopies(root).find(row => row.destination === 'src/video/openharmony/SDL_openharmonyamcl.c');
  if (!mapping) throw new Error('Missing SDL window input implementation');
  return readFileSync(join(root, mapping.file), 'utf8').replaceAll('\r\n', '\n');
}

export function computeSdl3PatchsetDigest(root = ROOT, controller = false) {
  const patchRoot = join(root, 'prebuilt/sdl3/upstream');
  const names = parseSdl3PatchSeries(readFileSync(join(patchRoot, controller ? 'series-controller' : 'series'), 'utf8'));
  const hash = createHash('sha256').update(DOMAIN);
  for (const name of names) {
    hash.update(name).update(ZERO).update(readFileSync(join(patchRoot, name))).update(ZERO);
  }
  const headerCopies = readSdl3SourceCopies(root, controller);
  for (const { file, destination } of headerCopies) {
    const data = readFileSync(join(root, file), 'utf8').replaceAll('\r\n', '\n');
    hash.update(file).update(ZERO).update(destination).update(ZERO).update(data).update(ZERO);
  }
  return { names, sha256: hash.digest('hex'), headerCopies };
}

export function sdl3PatchsetMarker(sha256) {
  if (!/^[0-9a-f]{64}$/.test(String(sha256 ?? ''))) {
    throw new Error('SDL patchset marker requires 64 lowercase hex characters');
  }
  return Buffer.from(`amclps${sha256}`, 'ascii');
}

export function artifactEmbedsSdl3Patchset(bytes, sha256) {
  return Buffer.from(bytes).includes(sdl3PatchsetMarker(sha256));
}

if (process.argv[1] && resolve(process.argv[1]) ===
    resolve(fileURLToPath(import.meta.url))) {
  const report = computeSdl3PatchsetDigest(ROOT, process.argv.includes('--controller'));
  if (process.argv.includes('--json')) console.log(JSON.stringify(report));
  else console.log(report.sha256);
}
