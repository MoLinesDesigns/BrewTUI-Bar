// Keep Homebrew packaging revisions independent from the upstream version.
export function updateFormulaRelease(raw, version, sha256) {
  if (!/^\d+\.\d+\.\d+$/.test(version) || !/^[a-f0-9]{64}$/.test(sha256)) {
    throw new Error('Invalid formula version or SHA-256');
  }
  const url = /brewtui-bar-(\d+\.\d+\.\d+)\.tgz/;
  const sha = /^(\s*sha256\s+)"[^"]+"/m;
  const previous = raw.match(url)?.[1];
  if (!previous || !sha.test(raw)) {
    throw new Error('Cannot locate formula tarball URL or SHA-256');
  }
  // Versioned runtimes are only appropriate for documented incompatibilities.
  // Fail before writing either tap file if an old template reintroduces one.
  const runtimes = [...raw.matchAll(/^\s*depends_on "(node(?:@[^"\s]+)?)"/gm)];
  if (runtimes.length !== 1 || runtimes[0][1] !== 'node') {
    throw new Error('BrewTUI-Bar formula must depend on "node" (Homebrew runtime policy)');
  }
  let updated = raw
    .replace(url, `brewtui-bar-${version}.tgz`)
    .replace(sha, `$1"${sha256}"`);
  if (previous !== version) {
    updated = updated.replace(/^[ \t]*revision \d+[ \t]*\r?\n/m, '');
  }
  return updated;
}
