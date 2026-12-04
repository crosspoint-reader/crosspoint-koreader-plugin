// Builds dist/crosspoint-koreader.zip from crosspoint.koplugin/.
// Store-only, fixed timestamp: the same sources always give the same bytes.
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { crc32 } from 'node:zlib';

const files = ['_meta.lua', 'main.lua', 'background.lua', 'worker.lua', 'transport.lua', 'sync.lua', 'annotations.lua', 'library_annotations.lua', 'progress_hook.lua', 'cacert.pem', 'README.md'];
const entries = files.map(name => ({
  name: `crosspoint.koplugin/${name}`,
  data: readFileSync(new URL(`../crosspoint.koplugin/${name}`, import.meta.url)),
}));
entries.push({ name: 'crosspoint.koplugin/LICENSE', data: readFileSync(new URL('../LICENSE', import.meta.url)) });

// Fixed DOS date (2026-01-01) for reproducible archives.
const DOS_DATE = ((2026 - 1980) << 9) | (1 << 5) | 1;

/** Minimal store-only ZIP archive (local headers + central directory + EOCD). */
function buildZip(entries) {
  const chunks = [];
  const central = [];
  let offset = 0;
  for (const e of entries) {
    const name = Buffer.from(e.name, 'utf8');
    const crc = crc32(e.data) >>> 0;

    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0); // local file header signature
    local.writeUInt16LE(20, 4); // version needed
    local.writeUInt16LE(0, 6); // flags
    local.writeUInt16LE(0, 8); // method: stored
    local.writeUInt16LE(0, 10); // time
    local.writeUInt16LE(DOS_DATE, 12); // date
    local.writeUInt32LE(crc, 14);
    local.writeUInt32LE(e.data.length, 18); // compressed size
    local.writeUInt32LE(e.data.length, 22); // uncompressed size
    local.writeUInt16LE(name.length, 26);
    local.writeUInt16LE(0, 28); // extra length
    chunks.push(local, name, e.data);

    const cen = Buffer.alloc(46);
    cen.writeUInt32LE(0x02014b50, 0); // central directory signature
    cen.writeUInt16LE(20, 4); // version made by
    cen.writeUInt16LE(20, 6); // version needed
    cen.writeUInt16LE(0, 8); // flags
    cen.writeUInt16LE(0, 10); // method
    cen.writeUInt16LE(0, 12); // time
    cen.writeUInt16LE(DOS_DATE, 14); // date
    cen.writeUInt32LE(crc, 16);
    cen.writeUInt32LE(e.data.length, 20);
    cen.writeUInt32LE(e.data.length, 24);
    cen.writeUInt16LE(name.length, 28);
    cen.writeUInt32LE(offset, 42); // local header offset
    central.push(cen, name);

    offset += local.length + name.length + e.data.length;
  }
  const cd = Buffer.concat(central);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0); // end of central directory signature
  eocd.writeUInt16LE(entries.length, 8); // entries on this disk
  eocd.writeUInt16LE(entries.length, 10); // total entries
  eocd.writeUInt32LE(cd.length, 12);
  eocd.writeUInt32LE(offset, 16); // central directory offset
  return Buffer.concat([...chunks, cd, eocd]);
}

mkdirSync(new URL('../dist/', import.meta.url), { recursive: true });
writeFileSync(new URL('../dist/crosspoint-koreader.zip', import.meta.url), buildZip(entries));
console.log('Created dist/crosspoint-koreader.zip');
