// Runs the actual Dart-embedded extractor against synthetic HTML in Chromium.
// Usage: node test/extraction_dom_test.mjs (CHROME_BIN can override the browser).
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const source = readFileSync(new URL('../lib/services/extraction_js.dart', import.meta.url), 'utf8');
const js = source.match(/const String kExtractChapterJs = r"""([\s\S]*?)""";/)?.[1];
assert.ok(js, 'Extractor not found');
const browser = process.env.CHROME_BIN || 'google-chrome';
const dir = mkdtempSync(join(tmpdir(), 'chapterflow-extraction-'));

function extract(markup) {
  const file = join(dir, 'fixture.html');
  writeFileSync(file, '<!doctype html><meta charset="utf-8"><title>Fixture</title>' +
    markup + '<script>document.documentElement.setAttribute("data-extraction", ' +
    'encodeURIComponent(' + js.trim().replace(/;\s*$/, '') + '));</script>');
  const run = spawnSync(browser, [
    '--headless', '--no-sandbox', '--disable-gpu', '--disable-background-networking',
    '--user-data-dir=' + join(dir, 'profile'), '--dump-dom', pathToFileURL(file).href,
  ], { encoding: 'utf8', timeout: 30000 });
  assert.equal(run.status, 0, run.error?.message || run.stderr);
  const encoded = run.stdout.match(/data-extraction="([^"]+)"/)?.[1];
  assert.ok(encoded, 'Extractor did not return a result');
  return JSON.parse(decodeURIComponent(encoded));
}

const paragraph = 'A synthetic chapter passage with sufficient text to exceed the minimum extraction length.';
try {
  const uu = extract('<div class="content"><h2>Website header</h2>' +
    '<div class="readtitle">An unnumbered chapter title</div>' +
    '<div class="readcotent">' + paragraph +
    '<br><br>Second paragraph.<div class="ad">Unwanted advertising</div></div></div>');
  assert.equal(uu.chapterEvidence, true);
  assert.equal(uu.chapterTitle, 'An unnumbered chapter title');
  assert.equal(uu.bodyText, paragraph + '\n\nSecond paragraph.');

  const generic = extract('<h1>Chapter 12</h1><div id="chaptercontent">' + paragraph + '</div>');
  assert.equal(generic.chapterEvidence, true);
  assert.equal(generic.chapterNumber, '12');
  assert.equal(generic.bodyText, paragraph);

  const nonChapter = extract('<div class="content">' + paragraph + '</div>');
  assert.equal(nonChapter.chapterEvidence, false);
  console.log('Chapter extraction DOM fixtures passed');
} finally {
  rmSync(dir, { recursive: true, force: true });
}
