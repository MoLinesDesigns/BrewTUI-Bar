import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, copyFileSync, readFileSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { test } from 'node:test';
import { updateFormulaRelease } from './tap-formula.mjs';

const sha = 'a'.repeat(64);
const formula = `class BrewtuiBar < Formula
  url "https://registry.npmjs.org/brewtui-bar/-/brewtui-bar-5.2.5.tgz"
  sha256 "${'b'.repeat(64)}"
  license "MIT"
  revision 1

  depends_on "node"
end
`;

test('resyncing the published version preserves its packaging revision', () => {
  const updated = updateFormulaRelease(formula, '5.2.5', sha);
  assert.match(updated, /revision 1/);
  assert.match(updated, new RegExp(`sha256 "${sha}"`));
  assert.equal(updateFormulaRelease(updated, '5.2.5', sha), updated);
});

test('a new upstream version resets the packaging revision', () => {
  const updated = updateFormulaRelease(formula, '5.2.6', sha);
  assert.match(updated, /brewtui-bar-5\.2\.6\.tgz/);
  assert.doesNotMatch(updated, /revision/);
  assert.match(updated, /license "MIT"\n\n  depends_on "node"/);
});

test('formulae without a revision stay without one', () => {
  const updated = updateFormulaRelease(formula.replace('  revision 1\n', ''), '5.2.6', sha);
  assert.doesNotMatch(updated, /revision/);
});

test('old templates cannot silently reintroduce a versioned runtime', () => {
  for (const runtime of ['node@22', 'node@24']) {
    assert.throws(() => updateFormulaRelease(formula.replace('depends_on "node"', `depends_on "${runtime}"`), '5.2.6', sha), /runtime policy/);
  }
  assert.throws(() => updateFormulaRelease(formula.replace('  depends_on "node"\n', ''), '5.2.6', sha), /runtime policy/);
});

test('malformed release metadata fails before producing a formula', () => {
  assert.throws(() => updateFormulaRelease(formula, 'latest', sha), /Invalid/);
  assert.throws(() => updateFormulaRelease(formula, '5.2.6', 'bad'), /Invalid/);
  assert.throws(() => updateFormulaRelease(formula.replace('  sha256', '  missing'), '5.2.6', sha), /Cannot locate/);
  assert.throws(() => updateFormulaRelease(formula.replace('brewtui-bar-5.2.5.tgz', 'missing.tgz'), '5.2.6', sha), /Cannot locate/);
});

test('sync-tap preserves packaging changes and rejects stale templates without partial writes', () => {
  const root = mkdtempSync(join(tmpdir(), 'brewtui-tap-test-'));
  try {
    mkdirSync(join(root, 'scripts'));
    mkdirSync(join(root, 'Casks'));
    mkdirSync(join(root, 'Formula'));
    for (const file of ['version-sync.mjs', 'tap-formula.mjs']) {
      copyFileSync(new URL(file, import.meta.url), join(root, 'scripts', file));
    }
    writeFileSync(join(root, 'package.json'), '{"version":"5.2.5"}');
    const cask = join(root, 'Casks', 'brewtui-bar.rb');
    const formulaPath = join(root, 'Formula', 'brewtui-bar.rb');
    writeFileSync(cask, 'cask "brewtui-bar" do\n  version "5.2.5"\n  sha256 "old"\nend\n');
    writeFileSync(formulaPath, formula);
    // Published artifacts are deterministic fixtures; no network or real tap writes.
    writeFileSync(join(root, 'fetch.mjs'), 'globalThis.fetch = async () => new Response("artifact");');
    const run = () => spawnSync(process.execPath, ['--import', join(root, 'fetch.mjs'), join(root, 'scripts', 'version-sync.mjs'), 'sync-tap'], {
      encoding: 'utf8', env: { ...process.env, BREWTUI_TAP_PATH: root },
    });
    assert.equal(run().status, 0);
    assert.match(readFileSync(formulaPath, 'utf8'), /revision 1/);
    writeFileSync(join(root, 'package.json'), '{"version":"5.2.6"}');
    assert.equal(run().status, 0);
    assert.doesNotMatch(readFileSync(formulaPath, 'utf8'), /revision/);
    const before = readFileSync(cask, 'utf8');
    writeFileSync(formulaPath, formula.replace('depends_on "node"', 'depends_on "node@22"'));
    const result = run();
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /runtime policy/);
    assert.equal(readFileSync(cask, 'utf8'), before);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
